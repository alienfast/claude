#!/bin/bash
# linear-add-label.sh — add ONE issue label to a Linear issue, touching no other label.
#
# Usage: linear-add-label.sh <ISSUE-ID> <label>
#
# Why a helper: `linear-cli issues update -l` SETS the whole label set (there is no add subcommand), and a set rebuilt
# from a read can drop a label, because Linear's label reads lag behind its writes (linear skill gotcha #17). This helper
# never reads the issue. It resolves the label's id from the workspace list and sends Linear's `issueAddLabel` mutation,
# which adds that one label and answers with the issue's resulting label set; that answer is the confirmation. Measured
# 2026-11-30 with linear-cli 0.3.28: an add issued right after another answered with both labels, an add of a label
# already on the issue answered success with the set unchanged, and the mutation takes the issue identifier as its id.
#
# Exit codes:
#   0 = the mutation's own answer lists the label on the issue (including when it was already there)
#   1 = usage error, missing dependency, or the workspace's labels could not be read; nothing was written
#   2 = stderr names the case by its leading words, and a re-run is safe in each (the write adds one label and removes
#       none):
#         `could not attach`   no issue label by that name exists. Labels are never minted here; the message carries
#                              the create command. A unique near-miss (case, space/-/_) heals to the existing label
#                              with a NOTE; several near-misses refuse with "name one exactly".
#         `write failed`       the label exists and linear-cli's mutation failed; its own error line is quoted.
#         `could not confirm`  the mutation exited 0 but its answer does not list the label.
#
# Tested by linear-add-label.test.sh, with linear-cli as a PATH shim.

set -eo pipefail

# linear-cli installs to ~/.cargo/bin, which is not on a non-interactive PATH.
export PATH="$HOME/.cargo/bin:$PATH"

if [ $# -ne 2 ] || [ -z "$2" ]; then
  echo "usage: linear-add-label.sh <ISSUE-ID> <label>" >&2
  exit 1
fi

issue_id=$(printf '%s' "$1" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
label="$2"
if ! [[ "$issue_id" =~ ^[A-Z]+-[0-9]+$ ]]; then
  echo "ERROR: issue id '$issue_id' does not match ^[A-Z]+-[0-9]+\$" >&2
  exit 1
fi
if [[ "$label" == -* ]]; then
  echo "usage: linear-add-label.sh <ISSUE-ID> <label> — label must not start with '-'" >&2
  exit 1
fi
if [[ "$label" =~ [[:cntrl:]] ]]; then
  echo "usage: linear-add-label.sh <ISSUE-ID> <label> — label must not contain newlines or control characters" >&2
  exit 1
fi

for cmd in linear-cli jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: '$cmd' not found on PATH" >&2; exit 1; }
done

errf=$(mktemp)
trap 'rm -f "$errf"' EXIT
first_line() { local line; line=$(grep . "$errf" | sed -n '1p') || true; printf '%s' "${line:-no error text}"; }

# --no-cache: a label created a moment ago (the remedy `could not attach` names) is invisible to a cached list.
labels_json=$(linear-cli labels list -t issue --all --no-cache -o json 2>"$errf") || {
  echo "ERROR: could not read the workspace's issue labels — linear-cli: $(first_line). Nothing was written." >&2
  exit 1
}

# One row: <kind> TAB <label id> TAB <name(s)>. Every object carrying a string id and name counts, whatever envelope
# `labels list` wraps them in. A list with no such object is `unreadable`, never `missing`: an error envelope at exit 0
# would otherwise read as "no such label" and send the caller to create a twin of one that exists. An exact name wins
# over a near-miss; a near-miss is a match after dropping case and space/-/_, so `needsdecision` finds `needs decision`
# (a freehand twin of that label once leaked its issue past the park gate, which matches the exact string).
resolved=$(printf '%s' "$labels_json" | jq -r --arg want "$label" '
  def norm: ascii_downcase | gsub("[ _-]"; "");
  [.. | objects | select((.id | type) == "string" and (.name | type) == "string" and .id != "" and .name != "")] as $all
  | [$all[] | select((.name | ascii_downcase) == ($want | ascii_downcase))] as $exact
  | [$all[] | select((.name | norm) == ($want | norm))] as $near
  | if ($all | length) == 0 then "unreadable\t-\t-"
    elif ($exact | length) > 0 then "exact\t\($exact[0].id)\t\($exact[0].name)"
    elif ($near | map(.name) | unique | length) == 1 then "healed\t\($near[0].id)\t\($near[0].name)"
    elif ($near | length) > 1 then "ambiguous\t-\t\($near | map(.name) | unique | join(", "))"
    else "missing\t-\t-" end' 2>/dev/null) || resolved=""
IFS=$'\t' read -r kind label_id canonical <<< "$resolved"

case "$kind" in
  exact) ;;
  healed)
    echo "NOTE: requested label '$label' does not exist; using existing label '$canonical' (normalized match) instead of minting a near-miss twin." >&2 ;;
  ambiguous)
    echo "ERROR: requested label '$label' does not exist and several existing labels normalize to it: $canonical — name one exactly." >&2
    exit 2 ;;
  missing)
    echo "ERROR: could not attach '$label' to $issue_id — no issue label by that name exists, and this helper never mints one (create it deliberately: linear-cli labels create \"$label\" -t issue). Nothing was written." >&2
    exit 2 ;;
  *)
    echo "ERROR: could not read the workspace's issue labels — linear-cli labels list returned no label rows. Nothing was written." >&2
    exit 1 ;;
esac

rc=0
answer=$(linear-cli api mutate \
  'mutation($id: String!, $labelId: String!) { issueAddLabel(id: $id, labelId: $labelId) { success issue { identifier labels { nodes { id name } } } } }' \
  --variable "id=$issue_id" --variable "labelId=$label_id" 2>"$errf") || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "ERROR: write failed adding '$canonical' to $issue_id — linear-cli (exit $rc): $(first_line). The label exists, so do not create it. Re-running is safe: the write adds one label and removes none." >&2
  exit 2
fi

if printf '%s' "$answer" | jq -e --arg lid "$label_id" '
    .data.issueAddLabel | .success == true and (.issue.labels.nodes | type == "array" and any(.[]; .id == $lid))' >/dev/null 2>&1; then
  exit 0
fi
echo "ERROR: could not confirm '$canonical' on $issue_id — linear-cli exited 0 but the mutation's answer does not list the label. Unconfirmed, not failed (linear skill gotcha #17, skills/linear/references/labels.md). Re-running is safe: the write adds one label and removes none." >&2
exit 2
