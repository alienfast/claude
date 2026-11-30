#!/bin/bash
# linear-remove-label.sh — remove ONE issue label from a Linear issue, touching no other label.
#
# Usage: linear-remove-label.sh <ISSUE-ID> <label>
#
# Mirror of linear-add-label.sh: it never reads the issue. It resolves the label's id from the workspace list and sends
# Linear's `issueRemoveLabel` mutation, which removes that one label and answers with the issue's resulting label set;
# that answer is the confirmation. Measured 2026-11-30 with linear-cli 0.3.28: removing a label the issue does not carry
# exits 1 with `Error: GraphQL error: Label not on issue` on stderr and nothing on stdout, and removing the last label
# answers with an empty set.
#
# Exit codes:
#   0 = the label is not on the issue: the mutation's own answer no longer lists it, Linear answered that it was not
#       there, or no issue label by that name exists
#   1 = usage error, missing dependency, or the workspace's labels could not be read; nothing was written
#   2 = stderr names the case by its leading words, and a re-run is safe in each (the write removes one label and
#       touches no other):
#         `write failed`       linear-cli's mutation failed for a reason other than the label being absent; its own
#                              error line is quoted.
#         `could not confirm`  the mutation exited 0 but its answer still lists the label.
#
# Tested by linear-remove-label.test.sh, with linear-cli as a PATH shim.

set -eo pipefail

# linear-cli installs to ~/.cargo/bin, which is not on a non-interactive PATH.
export PATH="$HOME/.cargo/bin:$PATH"

if [ $# -ne 2 ] || [ -z "$2" ]; then
  echo "usage: linear-remove-label.sh <ISSUE-ID> <label>" >&2
  exit 1
fi

issue_id=$(printf '%s' "$1" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
label="$2"
if ! [[ "$issue_id" =~ ^[A-Z]+-[0-9]+$ ]]; then
  echo "ERROR: issue id '$issue_id' does not match ^[A-Z]+-[0-9]+\$" >&2
  exit 1
fi
if [[ "$label" == -* ]] || [[ "$label" =~ [[:cntrl:]] ]]; then
  echo "usage: linear-remove-label.sh <ISSUE-ID> <label> — label must not start with '-' or contain control characters" >&2
  exit 1
fi

for cmd in linear-cli jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: '$cmd' not found on PATH" >&2; exit 1; }
done

errf=$(mktemp)
trap 'rm -f "$errf"' EXIT
first_line() { local line; line=$(grep . "$errf" | sed -n '1p') || true; printf '%s' "${line:-no error text}"; }

labels_json=$(linear-cli labels list -t issue --all --no-cache -o json 2>"$errf") || {
  echo "ERROR: could not read the workspace's issue labels — linear-cli: $(first_line). Nothing was written." >&2
  exit 1
}

# Same guard as linear-add-label.sh: a list with no label rows is `unreadable`, never `missing`, or an error envelope
# at exit 0 would report a label as absent that is still on the issue. The name matches case-insensitively and exactly;
# a near-miss is not healed here, so a label is never removed on a guess.
resolved=$(printf '%s' "$labels_json" | jq -r --arg want "$label" '
  [.. | objects | select((.id | type) == "string" and (.name | type) == "string" and .id != "" and .name != "")] as $all
  | [$all[] | select((.name | ascii_downcase) == ($want | ascii_downcase))] as $exact
  | if ($all | length) == 0 then "unreadable\t-\t-"
    elif ($exact | length) > 0 then "exact\t\($exact[0].id)\t\($exact[0].name)"
    else "missing\t-\t-" end' 2>/dev/null) || resolved=""
IFS=$'\t' read -r kind label_id canonical <<< "$resolved"

case "$kind" in
  exact) ;;
  missing) exit 0 ;;
  *)
    echo "ERROR: could not read the workspace's issue labels — linear-cli labels list returned no label rows. Nothing was written." >&2
    exit 1 ;;
esac

rc=0
answer=$(linear-cli api mutate \
  'mutation($id: String!, $labelId: String!) { issueRemoveLabel(id: $id, labelId: $labelId) { success issue { identifier labels { nodes { id name } } } } }' \
  --variable "id=$issue_id" --variable "labelId=$label_id" 2>"$errf") || rc=$?
if [ "$rc" -ne 0 ]; then
  # Linear's own answer that the label was not there. Reworded upstream, this falls through to `write failed`.
  if grep -F 'Label not on issue' "$errf" >/dev/null; then
    exit 0
  fi
  echo "ERROR: write failed removing '$canonical' from $issue_id — linear-cli (exit $rc): $(first_line). Re-running is safe: the write removes one label and touches no other." >&2
  exit 2
fi

if printf '%s' "$answer" | jq -e --arg lid "$label_id" '
    .data.issueRemoveLabel | .success == true and (.issue.labels.nodes | type == "array" and all(.[]; .id != $lid))' >/dev/null 2>&1; then
  exit 0
fi
echo "ERROR: could not confirm '$canonical' was removed from $issue_id — linear-cli exited 0 but the mutation's answer still lists the label, or could not be read. Unconfirmed, not failed (linear skill gotcha #17, skills/linear/references/labels.md). Re-running is safe: the write removes one label and touches no other." >&2
exit 2
