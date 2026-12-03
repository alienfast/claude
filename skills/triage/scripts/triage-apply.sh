#!/bin/zsh
# triage-apply.sh — apply ONE approved disposition batch from proposals, for exactly the ids given.
#
# Usage: triage-apply.sh --disposition cancel|ship-close|duplicate|narrow|ask-filer --ids ID,ID,... [--out DIR] [--due YYYY-MM-DD] [--dry-run]
#
# The id list is the frozen set the user approved at presentation time. An id with no pending proposal, or whose
# proposal carries a different disposition, is skipped with a message — never re-selected by verdict at apply
# time (a verdict-keyed selector once canceled four issues whose proposals landed after the approval).
#
# Per disposition:
#   cancel      evidence comment (proposal's evidence + full report), then one verified Canceled batch
#   ship-close  the issue's own commit (subject or body carries the id) → Done when a release tag contains it,
#               else Ready for Release; evidence comment first
#   duplicate   comment, `relations add <ID> <duplicate_of> -r duplicate` (moves the state on its own; read back,
#               set explicitly only if it did not land), cross-comment on the canonical
#   narrow      comment recording what shipped and what remains; the description is NOT rewritten here
#   ask-filer   an issue someone else filed goes on the requester hold: the hold first (triage-requester.sh: the
#               `needs requester` label, the filer as assignee, --due as the due date, default seven days out), then
#               the marker, then the ask LAST, so it is the newest thing on the issue. The ask is the date and the
#               consequence on its first line, a one-line lead, the proposal's questions and one closing line (reply
#               in a comment, then unassign yourself: the hold is keyed on the label and the reply, so an answered
#               issue need not sit on the requester's list until the next run) — nothing else, and the script refuses
#               more than three questions or one over 160 characters. The engineering evidence stays in the marker and the report in the applied proposal:
#               both are re-derived by the scan that reads the reply. An issue the viewer filed keeps the keeper's
#               shape: the questions in a comment and the `needs decision` label.
# Markers: narrow and ask-filer get their standalone marker through triage-apply-markers.sh (a held ask's before the
# ask itself, the rest at the end of the batch); cancel, ship-close and duplicate leave the pool, so their proposals
# are filed under applied/ without a marker.
#
# Every id is re-read live first (pool-gate.zsh): an issue that left the pool or was claimed since the scan is skipped and its
# proposal dropped, never written to.
#
# The requester hold: a cancel of a held issue re-reads it live first. A comment or description edit newer than the
# scan saw drops the proposal so the next scan reads the reply, and an unanswered ask is never canceled before its
# date. Every other disposition releases a hold it finds (narrow through its marker, in triage-apply-markers.sh): the
# requester answered, or the issue left the pool. Each ask
# and each unanswered cancel is appended to DIR/triage-requester-events.ndjson, which triage-requester-notify.sh
# turns into one message per requester. An event's url is the ask comment's own link, so the message lands the
# requester on the questions; it falls back to the issue's link when the comment cannot be read back.
#
# The ask's first line, `**Answer needed by <date>`, is parsed by requester-facts.jq: change both together.
set -o pipefail
export PATH="$HOME/.cargo/bin:$PATH"
HERE=${0:A:h}; SCRIPTS=$HERE/../../../scripts
OUT="tmp"; DISP=""; IDS=""; DRY=0; DUE=""
Q_COUNT_MAX=3; Q_CHARS_MAX=160
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --disposition) DISP="$2"; shift 2 ;;
    --ids) IDS="$2"; shift 2 ;;
    --due) DUE="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done
case "$DISP" in cancel|ship-close|duplicate|narrow|ask-filer) ;; *) echo "usage: --disposition cancel|ship-close|duplicate|narrow|ask-filer --ids ID,ID" >&2; exit 1 ;; esac
[ -n "$IDS" ] || { echo "--ids is required: the frozen, approved list" >&2; exit 1; }
PROP="$OUT/triage-proposals"; CHEAP="$OUT/triage-cheap.ndjson"; BODIES="$OUT/triage-apply-bodies"; EVENTS="$OUT/triage-requester-events.ndjson"
mkdir -p "$PROP/applied" "$BODIES"
DATE=$(date +%F)
[ -n "$DUE" ] || DUE=$(date -v+7d +%F 2>/dev/null || date -d '+7 days' +%F)
[[ "$DUE" == [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] ]] || { echo "--due must be YYYY-MM-DD" >&2; exit 1; }
source "$HERE/pool-gate.zsh"; export ME
first_name() { local e="$1"; e=${e%%@*}; e=${e%%.*}; printf '%s' "${(C)e}"; }
post() { [ "$DRY" -eq 1 ] && { echo "-- would post to $1:"; sed -n '1,12p' "$2"; return 0; }; "$SCRIPTS/linear-post.sh" comment "$1" "$2" >/dev/null; }
row_of() { jq -r --arg id "$1" "select(.id==\$id) | $2" "$CHEAP" | sed -n '1p'; }
# The status the script pass saw the issue in: where a reopen instruction tells the requester to move it back to.
home_of() { local st; st=$(row_of "$1" '.stage // ""'); printf '%s' "${st:-the status it was in}"; }
# Linear's collapsed section is `+++ Title` … `+++`; an HTML <details> block is stored and shown as plain text, report and all.
details() { [ -n "$1" ] && printf '\n+++ Revalidation report\n\n%s\n\n+++\n' "$1"; }
LIVE_QUERY='query($id:String!){issue(id:$id){dueDate labels{nodes{name}} comments(first:50){nodes{createdAt body url}} history(first:50){nodes{createdAt updatedDescription}}}}'
live_facts() { linear-cli api query -q -o json -v id="$1" "$LIVE_QUERY" 2>/dev/null | jq -c '.data.issue | select(. != null)' 2>/dev/null | jq -c --arg today "$DATE" -f "$HERE/requester-facts.jq" 2>/dev/null; }
release_hold() {
  [ "$(row_of "$1" '.hold // false')" = true ] || return 0
  if [ "$DRY" -eq 1 ]; then echo "-- would release the requester hold on $1"; return 0; fi
  local verdict; verdict=$(zsh "$HERE/triage-requester.sh" release "$1"); echo "  ${verdict%%$'\n'*}"
}
event() {   # $1 = asked|canceled, $2 = id, $3 = requester email, $4 = due, $5 = the ask comment's url, or empty
  [ "$DRY" -eq 1 ] && return 0
  local url="$5"; [ -n "$url" ] || url=$(row_of "$2" '.url')
  jq -cn --arg event "$1" --arg id "$2" --arg requester "$3" --arg due "$4" --arg at "$(date -u +%FT%TZ)" --arg state "$(home_of "$2")" \
    --arg title "$(row_of "$2" '.title')" --arg url "$url" '{event: $event, id: $id, title: $title, url: $url, state: $state, requester: $requester, due: $due, at: $at}' >>| "$EVENTS"
}

cancel_ids=(); marker_ids=(); applied=(); unanswered=()
for id in ${(s:,:)IDS}; do
  f="$PROP/$id.json"
  [ -s "$f" ] || { echo "skip $id: no pending proposal"; continue; }
  d=$(jq -r '.disposition' "$f"); [ "$d" = "$DISP" ] || { echo "skip $id: proposal says $d, not $DISP"; continue; }
  why=$(in_pool "$id"); gate=$?
  [ $gate -eq 2 ] && { echo "skip $id: could not re-read it (a rate limit or the network) — the proposal stays pending; re-run the batch"; continue; }
  [ $gate -eq 1 ] && { [ "$DRY" -eq 1 ] || rm -f "$f"; echo "skip $id: $why since the scan — proposal dropped; the next scan reads it if it returns to the pool"; continue; }
  sha=$(jq -r '.sha' "$f"); ev=$(jq -r '.evidence' "$f"); report=$(jq -r '.report' "$f"); body="$BODIES/$id-$DISP.md"
  case "$DISP" in
    cancel)
      answer=$(jq -r '.requester_answer // ""' "$f"); held=$(row_of "$id" '.hold // false')
      if [ "$held" = true ]; then
        live=$(live_facts "$id")
        [ -n "$live" ] || { echo "skip $id: could not re-read the issue before canceling"; continue; }
        if [ "$(printf '%s' "$live" | jq -r '.replies + .desc_edits')" -gt "$(row_of "$id" '.replies + .desc_edits')" ]; then
          [ "$DRY" -eq 1 ] || rm -f "$f"
          echo "skip $id: the requester answered after the scan — proposal dropped, the next scan reads the reply"; continue
        fi
        if [ "$answer" = unanswered ]; then
          [ "$(printf '%s' "$live" | jq -r '.hold')" = true ] || { echo "skip $id: the hold was lifted since the scan"; continue; }
          [ "$(printf '%s' "$live" | jq -r '.overdue')" = true ] || { echo "skip $id: the answer window is open until $(printf '%s' "$live" | jq -r '.due')"; continue; }
        fi
      fi
      if [ "$held" = true ] && [ "$answer" = unanswered ]; then
        # A cancel the script proposed has only the dates to say; one an agent judged quotes the reply it found no answer in.
        quoted=""; [ "$(jq -r '.model // ""' "$f")" = script ] || quoted=$'\n\n'"$ev"
        printf 'Canceled by /triage: the questions asked on %s were not answered by %s.%s\n\nTo reopen, answer them in a comment and move this issue back to %s.\n' \
          "$(row_of "$id" '.ask_at[:10]')" "$(row_of "$id" '.due')" "$quoted" "$(home_of "$id")" >| "$body"
        post "$id" "$body" && { cancel_ids+=("$id"); applied+=("$id"); unanswered+=("$id"); echo "commented $id (cancel, unanswered)"; } || echo "FAILED comment $id"
      else
        printf 'Canceled by /triage (revalidated against %s, %s): the request no longer applies or was satisfied by other work.\n\n%s\n%s' "$sha" "$DATE" "$ev" "$(details "$report")" >| "$body"
        post "$id" "$body" && { cancel_ids+=("$id"); applied+=("$id"); echo "commented $id (cancel)"; } || echo "FAILED comment $id"
      fi ;;
    ship-close)
      fix=$(git log --all --format='%h' --grep="${id}\b" | head -1); tag=""; [ -n "$fix" ] && tag=$(git tag --contains "$fix" 2>/dev/null | sort -V | head -1)
      state="Ready for Release"; [ -n "$tag" ] && state="Done"
      printf 'Closed as shipped by /triage (revalidated against %s, %s): the fix landed in %s%s while the issue never left its state.\n\n%s\n%s' "$sha" "$DATE" "${fix:-an unidentified commit}" "${tag:+, released in $tag}" "$ev" "$(details "$report")" >| "$body"
      post "$id" "$body" && echo "commented $id (ship-close → $state)" || echo "FAILED comment $id"
      [ "$DRY" -eq 1 ] || "$SCRIPTS/linear-set-state.sh" "$state" "$id" 2>&1 | tail -1
      release_hold "$id"; applied+=("$id") ;;
    duplicate)
      dup_of=$(jq -r '.duplicate_of // ""' "$f"); [ -n "$dup_of" ] || { echo "skip $id: proposal names no duplicate_of"; continue; }
      printf 'Marked duplicate of %s by /triage (revalidated against %s, %s).\n\n%s\n%s' "$dup_of" "$sha" "$DATE" "$ev" "$(details "$report")" >| "$body"
      post "$id" "$body" && echo "commented $id (duplicate of $dup_of)" || echo "FAILED comment $id"
      if [ "$DRY" -eq 0 ]; then
        linear-cli relations add "$id" "$dup_of" -r duplicate 2>&1 | tail -1
        printf 'Absorbed %s by /triage: the same defect and fix. Its revalidation report is on that issue.\n' "$id" >| "$BODIES/$dup_of-absorbs-$id.md"; post "$dup_of" "$BODIES/$dup_of-absorbs-$id.md"
        st=$(linear-cli issues get "$id" -o json -q --no-cache | jq -r '.state.name'); echo "  $id state after relation: $st"
        [ "$st" = "Duplicate" ] || "$SCRIPTS/linear-set-state.sh" Duplicate "$id" 2>&1 | tail -1
      fi
      release_hold "$id"; applied+=("$id") ;;
    narrow)
      printf 'Revalidated by /triage against %s on %s: partly shipped, a remainder stands.\n\n%s\n\nThe description still describes the original scope; a rewrite around the remainder is queued for a spec pass.\n%s' "$sha" "$DATE" "$ev" "$(details "$report")" >| "$body"
      post "$id" "$body" && { marker_ids+=("$id"); echo "commented $id (narrow)"; } || echo "FAILED comment $id" ;;
    ask-filer)
      requester=$(row_of "$id" '.creator_email // ""'); name=$(first_name "${requester:-there}")
      qs=$(jq -r '(.questions // []) | to_entries | map("\(.key+1). \(.value)") | join("\n")' "$f")
      [ -n "$qs" ] || qs="1. What outcome would make this request done, described the way you would check it in the app?"
      if [ -z "$requester" ] || [ "$requester" = "$ME" ]; then
        printf '%s, triage revalidated this against the code on %s and needs answers before it can be specified.\n\nWhat the code does today: %s\n\n%s\n\nLabeled `needs decision` until answered. It is invisible to automated pickup while the label is on.\n%s' "$name" "$DATE" "$ev" "$qs" "$(details "$report")" >| "$body"
        if post "$id" "$body"; then
          [ "$DRY" -eq 1 ] || "$SCRIPTS/linear-add-label.sh" "$id" 'needs decision' >/dev/null 2>&1
          marker_ids+=("$id"); echo "commented $id → $name (the viewer's own filing: needs decision)"
        else echo "FAILED comment $id"; fi
        continue
      fi
      # A business reader answers a short ask and skips a long one, so the limits are enforced here, not left to the prompt.
      count=$(jq -r '(.questions // []) | length' "$f"); longest=$(jq -r '[(.questions // [])[] | length] | max // 0' "$f")
      if [ "$count" -lt 1 ] || [ "$count" -gt "$Q_COUNT_MAX" ] || [ "$longest" -gt "$Q_CHARS_MAX" ]; then
        echo "skip $id: the ask must be 1 to $Q_COUNT_MAX questions of at most $Q_CHARS_MAX characters each (this proposal has $count, the longest $longest) — shorten .questions in $f with the user's approval of the wording, or rescan"; continue
      fi
      noun="quick answers"; [ "$count" -eq 1 ] && noun="quick answer"
      lead="$name, we need $count $noun before we can build this:"
      [ "$(row_of "$id" '.hold and (.ask_rounds > 0)')" = true ] && lead="$name, thank you. Still open:"
      printf '**Answer needed by %s, or this request will be canceled.**\n\n%s\n\n%s\n\nReply in a comment on this issue, then unassign yourself to clear it from your list.\n' "$DUE" "$lead" "$qs" >| "$body"
      if [ "$DRY" -eq 1 ]; then
        echo "-- would hold $id: assignee=$requester due=$DUE"; post "$id" "$body"; marker_ids+=("$id"); continue
      fi
      verdict=$(zsh "$HERE/triage-requester.sh" hold "$id" "$requester" "$DUE"); verdict=${verdict%%$'\n'*}
      case "$verdict" in HELD*) ;; *) echo "FAILED $id: $verdict"; continue ;; esac
      # The marker goes up before the ask, so the ask is the newest comment: the one the requester lands on, not a line of file paths.
      zsh "$HERE/triage-apply-markers.sh" --out "$OUT" --dispositions ask-filer --ids "$id" | tail -1
      if post "$id" "$body"; then
        applied+=("$id"); event asked "$id" "$requester" "$DUE" "$(live_facts "$id" | jq -r '.ask_url // ""')"; echo "asked $id → $requester, answer due $DUE"
      else echo "FAILED $id: on hold, but the ask did not post — the next script pass reads it as ask-undelivered"; fi ;;
  esac
done

if [ ${#cancel_ids[@]} -gt 0 ] && [ "$DRY" -eq 0 ]; then
  echo "== Canceled batch (${#cancel_ids[@]}) =="; "$SCRIPTS/linear-set-state.sh" Canceled "${cancel_ids[@]}" 2>&1 | tail -$(( ${#cancel_ids[@]} + 1 ))
fi
for id in "${cancel_ids[@]}"; do release_hold "$id"; done
for id in "${unanswered[@]}"; do event canceled "$id" "$(row_of "$id" '.creator_email')" "$(row_of "$id" '.due')" "$(row_of "$id" '.ask_url // ""')"; done
if [ ${#marker_ids[@]} -gt 0 ]; then
  args=(--out "$OUT" --dispositions "$DISP" --ids "${(j:,:)marker_ids}"); [ "$DRY" -eq 1 ] && args+=(--dry-run)
  zsh "$HERE/triage-apply-markers.sh" "${args[@]}" | tail -1
fi
if [ "$DRY" -eq 0 ]; then
  for id in "${applied[@]}"; do [ -s "$PROP/$id.json" ] && mv "$PROP/$id.json" "$PROP/applied/"; done
  echo "== read-back =="; for id in "${applied[@]}" "${marker_ids[@]}"; do linear-cli issues get "$id" -o json -q --no-cache | jq -r --arg id "$id" '"\($id): \(.state.name) [\([.labels | .. | objects | .name? | select(. != null)] | unique | join(","))]"'; done
fi
