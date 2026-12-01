#!/bin/zsh
# triage-requester-notify.sh — one message per requester for what an apply session did to their requests.
#
# Usage: triage-requester-notify.sh [--out DIR] [--dry-run]
#
# Reads DIR/triage-requester-events.ndjson (every ask and every unanswered cancel triage-apply.sh recorded) and, for the
# "still waiting" section, the held rows of DIR/triage-cheap.ndjson. Each line links to the ask comment itself where its
# link is known, else to the issue. Only a requester with an event gets a message: an ask is made once and never repeated
# as a reminder. Each message is written to DIR/triage-requester-digest/<email>.md and
# handed to the project's own delivery hook at the checkout root, `.claude/triage-notify.sh <email> <file> [--dry-run]`,
# whose first stdout line is its verdict (`SENT …`, `DRY-RUN …`, or `NOT-SENT …: <reason>`). Nothing here knows how a
# project reaches its people, so a project without the hook gets the files and exit 4.
#
# A delivered requester's events move to DIR/triage-requester-events.sent.ndjson, so a re-run after a partial failure
# messages only the requesters still owed one. A dry run moves nothing, and fails on a requester the hook says it
# cannot reach, so that is found in rehearsal and not after the others were messaged.
#
# stdout: one line per requester (NOTIFIED | NOT-NOTIFIED | NO-NOTIFIER | DRY-RUN), then `notify: sent=N failed=N no-notifier=N`.
# Exit: 0 every message delivered or rehearsed, or nothing to send · 2 a delivery or a rehearsal failed · 4 no hook, the files are written
# Tested by triage-requester.test.sh.
set -o pipefail
OUT="tmp"; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done
EVENTS="$OUT/triage-requester-events.ndjson"; SENT="$OUT/triage-requester-events.sent.ndjson"; CHEAP="$OUT/triage-cheap.ndjson"; DIGEST="$OUT/triage-requester-digest"
[ -s "$EVENTS" ] || { echo "notify: nothing to send (no ask or unanswered cancel recorded in $EVENTS)"; exit 0; }
ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "run from inside the project checkout" >&2; exit 1; }
HOOK="$ROOT/.claude/triage-notify.sh"
mkdir -p "$DIGEST"
err=$(mktemp); norows=$(mktemp); trap 'rm -f "$err" "$norows"' EXIT
rows="$CHEAP"; [ -s "$CHEAP" ] || rows="$norows"

sent=0; failed=0; none=0
for who in $(jq -r '.requester' "$EVENTS" | sort -u); do
  file="$DIGEST/$who.md"
  jq -rn --arg who "$who" --slurpfile events "$EVENTS" --slurpfile rows "$rows" '
    def link: "[\(.id) \(.title | gsub("\\["; "(") | gsub("\\]"; ")"))](\(.ask_url // .url))";
    [$events[] | select(.requester == $who)] as $mine
    | ([$mine[] | select(.event == "canceled")] | unique_by(.id)) as $canceled
    | ([$mine[] | select(.event == "asked")] | group_by(.id) | map(last) | map(select(.id as $i | $canceled | all(.id != $i)))) as $asked
    | [$rows[] | select(.hold and .creator_email == $who and (.class == "awaiting-requester" or .class == "requester-silent"))
        | select(.id as $i | ($asked + $canceled) | all(.id != $i))] as $waiting
    | (($asked | length) + ($waiting | length)) as $open
    | (if $open == 1 then "**1 of your Linear requests needs an answer, or it will be canceled.**"
       elif $open > 1 then "**\($open) of your Linear requests need an answer, or they will be canceled.**"
       elif ($canceled | length) == 1 then "**1 of your Linear requests was canceled because its questions went unanswered.**"
       else "**\($canceled | length) of your Linear requests were canceled because their questions went unanswered.**" end),
      (if $open > 0 then "Answer in a comment on each issue. Replies to this message are not read." else "Replies to this message are not read." end),
      (if ($asked | length) > 0 then "", "**New questions**", "", ($asked[] | "- \(link): answer by \(.due)") else empty end),
      (if ($waiting | length) > 0 then "", "**Still waiting**", "", ($waiting[] | "- \(link): answer " + (if .class == "requester-silent" then "was due" else "by" end) + " \(.due)") else empty end),
      (if ($canceled | length) > 0 then "", "**Canceled, no answer**", "", ($canceled[] | "- \(link): to reopen, answer the questions on the issue and move it back to \(.state // "the status it was in")") else empty end)
  ' >| "$file"
  if [ ! -x "$HOOK" ]; then none=$((none+1)); echo "NO-NOTIFIER $who: $file"; continue; fi
  args=("$who" "${file:A}"); [ "$DRY" -eq 1 ] && args+=(--dry-run)
  out=$("$HOOK" "${args[@]}" 2>"$err"); rc=$?; first=${out%%$'\n'*}
  if [ "$DRY" -eq 1 ]; then
    if [ "$rc" -eq 0 ] && [[ "$first" == DRY-RUN* ]]; then echo "DRY-RUN $who"; printf '%s\n' "$out" | sed '1d; s/^/    /'
    else failed=$((failed+1)); echo "NOT-NOTIFIED $who: ${first:-the hook exited $rc and said nothing} (dry run: nothing was sent to anyone)"; fi
    continue
  fi
  if [ "$rc" -eq 0 ] && [[ "$first" == SENT* ]]; then
    sent=$((sent+1)); echo "NOTIFIED $who ($first)"
    jq -c --arg who "$who" 'select(.requester == $who)' "$EVENTS" >>| "$SENT"
    jq -c --arg who "$who" 'select(.requester != $who)' "$EVENTS" >| "$EVENTS.rest" && mv "$EVENTS.rest" "$EVENTS"
  else
    failed=$((failed+1)); reason="$first"; [ -n "$reason" ] || reason=$(grep -m1 . "$err")
    echo "NOT-NOTIFIED $who: ${reason:-the hook exited $rc and said nothing}"
  fi
done
echo "notify: sent=$sent failed=$failed no-notifier=$none"
[ "$failed" -gt 0 ] && exit 2
[ "$none" -gt 0 ] && exit 4
exit 0
