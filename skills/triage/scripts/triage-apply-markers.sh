#!/bin/zsh
# triage-apply-markers.sh — post the standalone `triage-revalidated:` marker comment for proposals, then
# move each applied proposal to DIR/triage-proposals/applied/ so a resumed apply session does not re-present it.
#
# Usage: triage-apply-markers.sh [--out DIR] [--dispositions keep,hand-to-spec] [--ids ID,ID,...] [--dry-run]
#   --dispositions   which proposal dispositions to mark (default: keep,hand-to-spec — the two that need no
#                    approval; pass the others only AFTER their batch was approved and its own writes landed)
#   --ids            restrict to these issues
#   --dry-run        print the bodies, post nothing, move nothing
#
# The marker's sha is the proposal's `sha` (what the agent measured), never HEAD at post time, and its
# subjects are the proposal's curated list — that is what the next script pass's fast path reads.
#
# Each issue is re-read live first (pool-gate.zsh): one that left the pool or was claimed since the scan gets no marker, and its
# proposal is dropped rather than filed under applied/, which would stop the scan from ever reading it again.
#
# A marked issue that the script pass saw on the requester hold has its hold released, unless the disposition is
# ask-filer (a follow-up keeps it): any other verdict means the requester's answer was enough to move the issue on.
set -o pipefail
export PATH="$HOME/.cargo/bin:$PATH"
OUT="tmp"; DISP="keep,hand-to-spec"; IDS=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --dispositions) DISP="$2"; shift 2 ;;
    --ids) IDS="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done
HERE=${0:A:h}; SCRIPTS=$HERE/../../../scripts
PROP="$OUT/triage-proposals"; CHEAP="$OUT/triage-cheap.ndjson"; mkdir -p "$PROP/applied" "$OUT/triage-markers"
source "$HERE/pool-gate.zsh"
verdict_for() { case "$1" in keep) echo keep ;; hand-to-spec) echo spec ;; ask-filer) echo filer ;; regroom) echo regroom ;; narrow) echo narrowed ;; certify) echo certified ;; *) echo "$1" ;; esac; }
ok=0; fail=0; skipped=0; left=0
for f in "$PROP"/[A-Z]*-*.json(N); do
  [ -s "$f" ] || continue
  id=$(jq -r '.id' "$f"); disp=$(jq -r '.disposition' "$f")
  case ",$DISP," in *",$disp,"*) ;; *) skipped=$((skipped+1)); continue ;; esac
  if [ -n "$IDS" ]; then case ",$IDS," in *",$id,"*) ;; *) continue ;; esac; fi
  why=$(in_pool "$id"); gate=$?
  if [ $gate -eq 2 ]; then echo "skip $id: could not re-read it (a rate limit or the network) — the proposal stays pending"; fail=$((fail+1)); continue; fi
  if [ $gate -eq 1 ]; then
    [ "$DRY" -eq 1 ] || rm -f "$f"; left=$((left+1))
    echo "skip $id: $why since the scan — proposal dropped; the next scan reads it if it returns to the pool"; continue
  fi
  sha=$(jq -r '.sha' "$f"); date=$(jq -r '.scanned_at[:10]' "$f")
  subjects=$(jq -r '(.subjects // []) | map(select(length>0)) | if length==0 then "none" else join(",") end' "$f")
  note=$(jq -r '[.evidence, (if .disposition=="hand-to-spec" and (.open_question // "") != "" then "Open for /spec: " + .open_question else empty end), (if (.renames // []) | length > 0 then "Renames: " + (.renames | join("; ")) else empty end)] | join("\n")' "$f")
  body="$OUT/triage-markers/$id.md"
  printf 'triage-revalidated: %s %s verdict=%s subjects=%s\n%s\n' "$sha" "$date" "$(verdict_for "$disp")" "$subjects" "$note" >| "$body"
  if [ "$DRY" -eq 1 ]; then echo "== $id ($disp)"; cat "$body"; continue; fi
  if "$SCRIPTS/linear-post.sh" comment "$id" "$body" >/dev/null 2>&1; then
    mv "$f" "$PROP/applied/"; ok=$((ok+1)); echo "marked $id ($disp)"
    if [ "$disp" != ask-filer ] && [ -s "$CHEAP" ] && [ "$(jq -r --arg id "$id" 'select(.id==$id) | .hold // false' "$CHEAP" | sed -n '1p')" = true ]; then
      verdict=$(zsh "$HERE/triage-requester.sh" release "$id"); echo "  ${verdict%%$'\n'*}"
    fi
  else fail=$((fail+1)); echo "FAILED $id"; fi
done
echo "markers posted=$ok failed=$fail left-the-pool=$left skipped(other dispositions)=$skipped"
