#!/bin/bash
# spec-apply.sh — write one confirmed spec to Linear in the order certification needs, and stop at the first step that
# does not hold. The order is the point: edges go on before `specified`, because the label is what makes an issue
# pickable and a blocker wired a moment later is a moment too late; the comment and the claim release come only after
# the label is confirmed by read-back, so an uncertified issue never carries a certification comment.
#
# Usage: spec-apply.sh --id <ID> --comment <file> [--description <file>] [--title <text>] [--priority <0-4>]
#                      [--estimate <n>] [--state <name>] [--label <name>]... [--related <ID>]... [--blocks <ID>]...
#                      [--blocked-by <ID>]... [--no-original-check] [--no-certify] [--keep-assignee]
#
#   --description      posted only after `spec-packet.py original` answers MATCH: the live description must still be the
#                      text the packet preserved. --no-original-check skips that, for an issue this run just created.
#   --no-certify       everything but the `specified` label, for an issue that stays uncertified.
#   --keep-assignee    leave the assignee alone: the issue carried one before grooming, so there is no claim to release.
#
# stdout: the verdict on the first line, then the issue's resulting state as one JSON line.
#           CERTIFIED <ID>                     applied, `specified` confirmed, claim released
#           APPLIED <ID>                       the --no-certify equivalent
#           STOPPED <ID> <step>: <reason>      nothing after that step ran; the claim is left for the caller to release
# stderr: one progress line per step.
# Exit:   0 CERTIFIED or APPLIED; 1 usage; 2 STOPPED.
#
# Tested by spec-apply.test.sh: linear-cli and the shared helpers are shims that record their calls.
set -uo pipefail
export PATH="$HOME/.cargo/bin:$PATH"

HELPERS="${SPEC_APPLY_HELPERS:-$HOME/.claude/scripts}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

id="" comment="" description="" title="" priority="" estimate="" state="" check_original=1 certify=1 release=1
labels=() related=() blocks=() blocked_by=() fields=()

usage() {
  echo "usage: spec-apply.sh --id <ID> --comment <file> [--description <file>] [--title <text>] [--priority <0-4>]" >&2
  echo "       [--estimate <n>] [--state <name>] [--label <name>]... [--related <ID>]... [--blocks <ID>]..." >&2
  echo "       [--blocked-by <ID>]... [--no-original-check] [--no-certify] [--keep-assignee]" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --id) id="${2:-}"; shift 2 ;;
    --comment) comment="${2:-}"; shift 2 ;;
    --description) description="${2:-}"; shift 2 ;;
    --title) title="${2:-}"; shift 2 ;;
    --priority) priority="${2:-}"; shift 2 ;;
    --estimate) estimate="${2:-}"; shift 2 ;;
    --state) state="${2:-}"; shift 2 ;;
    --label) labels+=("${2:-}"); shift 2 ;;
    --related) related+=("${2:-}"); shift 2 ;;
    --blocks) blocks+=("${2:-}"); shift 2 ;;
    --blocked-by) blocked_by+=("${2:-}"); shift 2 ;;
    --no-original-check) check_original=0; shift ;;
    --no-certify) certify=0; shift ;;
    --keep-assignee) release=0; shift ;;
    *) usage ;;
  esac
done
[ -n "$id" ] && [ -n "$comment" ] || usage

step() { echo "== $1" >&2; }
stopped() { echo "STOPPED $id $1: $2"; exit 2; }

[ -s "$comment" ] || stopped preflight "comment file $comment is missing or empty"
if [ -n "$description" ]; then
  [ -s "$description" ] || stopped preflight "description file $description is missing or empty"
fi

if [ -n "$description" ]; then
  if [ "$check_original" -eq 1 ]; then
    step "original"
    answer=$(python3 "$HERE/spec-packet.py" original "$id" "$description" 2>&1) || stopped original "$answer"
  fi
  step "description"
  "$HELPERS/linear-post.sh" description "$id" "$description" >&2 || stopped description "post failed"
fi

if [ -n "$title$priority$estimate" ]; then
  step "metadata"
  [ -n "$title" ] && fields+=(-T "$title")
  [ -n "$priority" ] && fields+=(-p "$priority")
  [ -n "$estimate" ] && fields+=(-e "$estimate")
  linear-cli issues update "$id" "${fields[@]}" >&2 || stopped metadata "update failed"
fi

if [ -n "$state" ]; then
  step "state $state"
  "$HELPERS/linear-set-state.sh" "$state" "$id" >&2 || stopped state "could not verify $state"
fi

for label in ${labels[@]+"${labels[@]}"}; do
  step "label $label"
  "$HELPERS/linear-add-label.sh" "$id" "$label" >&2 || echo "   label $label did not confirm; add it by hand" >&2
done

# A failed edge is reported and never stops the run for `related`; a blocker edge that did not take stops it, because
# certifying past it would make a blocked issue pickable.
for other in ${blocked_by[@]+"${blocked_by[@]}"}; do
  step "blocked by $other"
  linear-cli relations add "$other" "$id" -r blocks >&2 || stopped edges "blocker edge $other -> $id was not created"
done
for other in ${blocks[@]+"${blocks[@]}"}; do
  step "blocks $other"
  linear-cli relations add "$id" "$other" -r blocks >&2 || stopped edges "blocker edge $id -> $other was not created"
done
for other in ${related[@]+"${related[@]}"}; do
  step "related $other"
  linear-cli relations add "$id" "$other" -r related >&2 || echo "   related edge to $other not wired; add it by hand" >&2
done

if [ "$certify" -eq 1 ]; then
  step "certify"
  "$HELPERS/linear-add-label.sh" "$id" specified >&2 || "$HELPERS/linear-add-label.sh" "$id" specified >&2 || true
  "$HELPERS/linear-remove-label.sh" "$id" 'needs decision' >&2 || true
  names=$(linear-cli issues get "$id" -o json --no-cache | jq -r '[.labels.nodes[]?.name] | join("\n")')
  printf '%s\n' "$names" | grep -Fx specified >/dev/null || stopped certify "specified is not on the issue after two attempts"
fi

step "comment"
"$HELPERS/linear-post.sh" comment "$id" "$comment" >&2 || stopped comment "post failed"

if [ "$release" -eq 1 ]; then
  step "release claim"
  linear-cli issues assign "$id" >&2 || stopped release "the claim was not released"
fi

if [ "$certify" -eq 1 ]; then echo "CERTIFIED $id"; else echo "APPLIED $id"; fi
linear-cli issues get "$id" -o json --no-cache |
  jq -c '{id: .identifier, title, state: .state.name, priority, estimate, assignee: (.assignee.name // null), labels: [.labels.nodes[]?.name]}'
