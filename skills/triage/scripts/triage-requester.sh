#!/bin/zsh
# triage-requester.sh — put one Linear issue on, or take it off, the `needs requester` hold.
#
# Usage: triage-requester.sh hold <ISSUE-ID> <requester-email> <YYYY-MM-DD>
#        triage-requester.sh release <ISSUE-ID>
#
# hold     adds the `needs requester` label, drops `needs decision` (an earlier ask's label: the question is the requester's, not the keeper's),
#          assigns the requester and sets the answer-by date as the due date.
# release  removes the label and clears the due date; it unassigns only while the assignee is still the issue's creator, so a person who took the
#          issue over while it waited keeps their claim.
#
# The label writes go through linear-add-label.sh and linear-remove-label.sh. The assignee and the due date go in one issueUpdate confirmed from the
# mutation's own answer, because `issues update` can report a write that did not land (linear skill gotcha #8). Every step is idempotent, so a
# re-run after a failure is safe.
#
# stdout, first line: HELD <ID> assignee=<email> due=<date> | RELEASED <ID> | NOT-HELD <ID>: <reason> | NOT-RELEASED <ID>: <reason>
# Exit: 0 confirmed · 1 usage · 2 a read or write did not confirm
# Tested by triage-requester.test.sh, with linear-cli as a PATH shim.
set -o pipefail
export PATH="$HOME/.cargo/bin:$PATH"
SCRIPTS=${0:A:h}/../../../scripts
usage() { echo "usage: triage-requester.sh hold <ISSUE-ID> <requester-email> <YYYY-MM-DD> | release <ISSUE-ID>" >&2; exit 1; }
mode="${1:-}"; id="${2:-}"
[ -n "$id" ] || usage
err=$(mktemp); trap 'rm -f "$err"' EXIT
why() { local line; line=$(grep -m1 . "$err" 2>/dev/null); printf '%s' "${line:-no error text}"; }

case "$mode" in
  hold)
    email="${3:-}"; due="${4:-}"
    [ $# -eq 4 ] && [[ "$due" == [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] ]] || usage
    found=$(linear-cli api query -q -o json --variable "email=$email" 'query($email: String!) { users(filter: { email: { eq: $email } }) { nodes { id active } } }' 2>"$err") \
      || { echo "NOT-HELD $id: could not look up $email ($(why))"; exit 2; }
    uid=$(printf '%s' "$found" | jq -r '[.data.users.nodes[]? | select(.active)][0].id // ""')
    [ -n "$uid" ] || { echo "NOT-HELD $id: no active Linear user has the email $email"; exit 2; }
    "$SCRIPTS/linear-add-label.sh" "$id" 'needs requester' >/dev/null 2>"$err" || { echo "NOT-HELD $id: $(why)"; exit 2; }
    "$SCRIPTS/linear-remove-label.sh" "$id" 'needs decision' >/dev/null 2>"$err" || { echo "NOT-HELD $id: $(why)"; exit 2; }
    answer=$(linear-cli api mutate \
      'mutation($id: String!, $uid: String!, $due: TimelessDate!) { issueUpdate(id: $id, input: { assigneeId: $uid, dueDate: $due }) { success issue { dueDate assignee { email } } } }' \
      --variable "id=$id" --variable "uid=$uid" --variable "due=$due" 2>"$err") || { echo "NOT-HELD $id: the assignee and due date write failed ($(why))"; exit 2; }
    if printf '%s' "$answer" | jq -e --arg email "$email" --arg due "$due" \
        '.data.issueUpdate | .success == true and .issue.dueDate == $due and ((.issue.assignee.email // "") | ascii_downcase) == ($email | ascii_downcase)' >/dev/null 2>&1; then
      echo "HELD $id assignee=$email due=$due"; exit 0
    fi
    echo "NOT-HELD $id: the label is on, but the mutation's answer does not show $email as assignee with the due date $due"; exit 2 ;;
  release)
    [ $# -eq 2 ] || usage
    info=$(linear-cli api query -q -o json --variable "id=$id" 'query($id: String!) { issue(id: $id) { assignee { email } creator { email } } }' 2>"$err") \
      || { echo "NOT-RELEASED $id: could not read the issue ($(why))"; exit 2; }
    [ "$(printf '%s' "$info" | jq -r '.data.issue | type')" = object ] || { echo "NOT-RELEASED $id: could not read the issue"; exit 2; }
    assignee=$(printf '%s' "$info" | jq -r '.data.issue.assignee.email // ""'); creator=$(printf '%s' "$info" | jq -r '.data.issue.creator.email // ""')
    "$SCRIPTS/linear-remove-label.sh" "$id" 'needs requester' >/dev/null 2>"$err" || { echo "NOT-RELEASED $id: $(why)"; exit 2; }
    input='{ dueDate: null }'; unassign=false
    if [ -n "$assignee" ] && [ "$assignee" = "$creator" ]; then input='{ assigneeId: null, dueDate: null }'; unassign=true; fi
    answer=$(linear-cli api mutate "mutation(\$id: String!) { issueUpdate(id: \$id, input: $input) { success issue { dueDate assignee { email } } } }" \
      --variable "id=$id" 2>"$err") || { echo "NOT-RELEASED $id: the label is off, but clearing the assignee and due date failed ($(why))"; exit 2; }
    if printf '%s' "$answer" | jq -e --argjson unassign "$unassign" \
        '.data.issueUpdate | .success == true and .issue.dueDate == null and (($unassign | not) or .issue.assignee == null)' >/dev/null 2>&1; then
      echo "RELEASED $id"; exit 0
    fi
    echo "NOT-RELEASED $id: the label is off, but the mutation's answer still shows a due date or the requester as assignee"; exit 2 ;;
  *) usage ;;
esac
