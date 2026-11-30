#!/usr/bin/env bash
# Regression suite for linear-add-label.sh. Pins that the helper never reads the issue and never sends a label set: it
# resolves one label id from the workspace list and confirms from `issueAddLabel`'s own answer. The earlier helper read
# the set, re-sent it whole and re-read to check; Linear's label reads lag behind its writes, so a landed write read
# back as unconfirmed, and a stale first read could re-send a set missing a label another writer had just added. Also
# pins the exit contract (0, 1, 2, never linear-cli's own code), the exit-2 cases by their leading words, the near-miss
# healing that never mints, and that an unreadable label list is exit 1 and never "no such label". linear-cli is a PATH
# shim that logs every invocation; HOME is an empty dir so the script's cargo-bin PATH prepend cannot resurrect the
# real CLI.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/linear-add-label.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0

ck() { # ck <label> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — expected [$2] got [$3]"; fi
}
ck_has() { # ck_has <label> <needle> <haystack-file>
  if grep -qF -- "$2" "$3"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — missing [$2]"; fi
}
ck_lacks() { # ck_lacks <label> <needle> <haystack-file>
  if grep -qF -- "$2" "$3"; then FAIL=$((FAIL+1)); echo "FAIL: $1 — unexpected [$2]"; else PASS=$((PASS+1)); fi
}

FIX="$WORK/fix"
mkdir -p "$FIX" "$WORK/bin" "$WORK/home"

# The `labels list -t issue -o json` shape: a bare array of {color, id, name, parent}.
cat > "$FIX/labels-plain.json" <<'EOF'
[{"color":"#eb5757","id":"l-1","name":"needs decision","parent":null},{"color":"#4cb782","id":"l-2","name":"specified","parent":null},{"color":"#f2c94c","id":"l-3","name":"bug","parent":null},{"color":"#95a2b3","id":"l-4","name":"simple","parent":null}]
EOF
cat > "$FIX/labels-ambiguous.json" <<'EOF'
[{"color":"#eb5757","id":"l-1","name":"needs decision","parent":null},{"color":"#eb5757","id":"l-5","name":"needs-decision","parent":null},{"color":"#4cb782","id":"l-2","name":"specified","parent":null}]
EOF
cat > "$FIX/labels-wrapped.json" <<'EOF'
{"data":{"issueLabels":{"nodes":[{"id":"l-2","name":"specified"},{"id":"l-3","name":"bug"}]}}}
EOF
echo '{"errors":[{"message":"Authentication required"}]}' > "$FIX/labels-error.json"
echo '[]' > "$FIX/labels-empty.json"

# LABELS_FIX is the workspace label list; LABELS='!N:text' makes `labels list` exit N with text on stderr. MUTATE
# scripts the `api mutate` answer: the `+`-joined label ids the answer lists (`-` for none), `!N:text` to exit N with
# text on stderr, or `raw:<text>` printed as the whole answer.
cat > "$WORK/bin/linear-cli" <<'EOF'
#!/bin/bash
LOG="${SHIM_LOG:?}"
printf '%s\n' "$(IFS='|'; printf '%s' "$*")" >> "$LOG"
fail() { echo "Error: ${1#*:}" >&2; exit "${1%%:*}"; }
case "${1:-} ${2:-}" in
  "labels list")
    case "${LABELS:-}" in '!'*) fail "${LABELS#!}" ;; esac
    cat "${LABELS_FIX:?}" ;;
  "api mutate")
    case "${MUTATE:?}" in
      '!'*)  fail "${MUTATE#!}" ;;
      raw:*) printf '%s\n' "${MUTATE#raw:}" ;;
      *)
        nodes=""
        if [ "$MUTATE" != "-" ]; then
          IFS=+ read -ra ids <<< "$MUTATE"
          for i in "${ids[@]}"; do nodes="$nodes${nodes:+,}{\"id\":\"$i\",\"name\":\"name-of-$i\"}"; done
        fi
        printf '{"data":{"issueAddLabel":{"success":true,"issue":{"identifier":"TT-1","labels":{"nodes":[%s]}}}}}\n' "$nodes" ;;
    esac ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/linear-cli"

run() { # run <label> — resets the call log and adds <label> to TT-1 under the caller's MUTATE
  : > "$WORK/calls.log"
  SHIM_LOG="$WORK/calls.log" LABELS_FIX="${LABELS_FIX:-$FIX/labels-plain.json}" HOME="$WORK/home" PATH="$WORK/bin:$PATH" \
    "$SCRIPT" TT-1 "$1" > "$WORK/out" 2> "$WORK/err"
  echo "$?"
}
writes() { grep -c '^api|mutate' "$WORK/calls.log"; }

echo "linear-add-label.sh the write —"

rc=$(MUTATE='l-3+l-2' run specified)
ck "confirmed: exit 0"                           "0" "$rc"
ck "confirmed: silent"                           "" "$(cat "$WORK/err")"
ck_has  "confirmed: one label id is sent for the issue"        "--variable|id=TT-1|--variable|labelId=l-2" "$WORK/calls.log"
ck_has  "confirmed: by the single-label mutation"              'issueAddLabel(id: $id, labelId: $labelId)' "$WORK/calls.log"
ck "confirmed: one write"                        "1" "$(writes)"
ck_lacks "confirmed: the issue is never read"                   "issues|get" "$WORK/calls.log"
ck_lacks "confirmed: no label set is sent"                      "issues|update" "$WORK/calls.log"

rc=$(MUTATE='l-2' run Specified)
ck "case differs: exit 0"                        "0" "$rc"
ck_has  "case differs: resolves to the existing label"         "labelId=l-2" "$WORK/calls.log"
ck "case differs: silent"                        "" "$(cat "$WORK/err")"

rc=$(MUTATE='l-3+l-1' run needsdecision)
ck "near-miss: exit 0"                           "0" "$rc"
ck_has  "near-miss: heals to the existing label"               "labelId=l-1" "$WORK/calls.log"
ck_has  "near-miss: NOTE names the healing"                    "using existing label 'needs decision' (normalized match)" "$WORK/err"

rc=$(LABELS_FIX="$FIX/labels-ambiguous.json" MUTATE='l-1' run needsdecision)
ck "ambiguous near-miss: exit 2"                 "2" "$rc"
ck "ambiguous near-miss: no write"               "0" "$(writes)"
ck_has  "ambiguous near-miss: names the candidates"            "several existing labels normalize to it: needs decision, needs-decision" "$WORK/err"

rc=$(LABELS_FIX="$FIX/labels-ambiguous.json" MUTATE='l-5' run needs-decision)
ck "exact name among near-misses: exit 0"        "0" "$rc"
ck_has  "exact name among near-misses: the exact label wins"   "labelId=l-5" "$WORK/calls.log"

rc=$(LABELS_FIX="$FIX/labels-wrapped.json" MUTATE='l-2' run specified)
ck "label list in an envelope: exit 0"           "0" "$rc"
ck_has  "label list in an envelope: still resolves"            "labelId=l-2" "$WORK/calls.log"

rc=$(MUTATE='l-9' run brand-new)
ck "no such label: exit 2"                       "2" "$rc"
ck "no such label: no write"                     "0" "$(writes)"
ck_has  "no such label: says could not attach"                 "could not attach 'brand-new' to TT-1" "$WORK/err"
ck_has  "no such label: carries the create command"            'linear-cli labels create "brand-new" -t issue' "$WORK/err"
ck_lacks "no such label: nothing minted"                        "labels|create" "$WORK/calls.log"

echo "linear-add-label.sh a failed write —"

# linear-cli exits 4 on a rate limit; the helper's own codes are 0, 1 and 2.
rc=$(MUTATE='!4:RATELIMITED: slow down' run specified)
ck "rate-limited write: exit 2"                  "2" "$rc"
ck "rate-limited write: one write, no retry"     "1" "$(writes)"
ck_has  "rate-limited write: says write failed"                "write failed adding 'specified' to TT-1" "$WORK/err"
ck_has  "rate-limited write: quotes linear-cli"                "linear-cli (exit 4): Error: RATELIMITED: slow down" "$WORK/err"
ck_has  "rate-limited write: says the label exists"            "The label exists, so do not create it" "$WORK/err"
ck_lacks "rate-limited write: not the missing-label case"       "could not attach" "$WORK/err"

rc=$(MUTATE='!2:GraphQL error: Entity not found: Issue' run specified)
ck "unknown issue: exit 2"                       "2" "$rc"
ck_has  "unknown issue: quotes Linear's answer"                "Entity not found: Issue" "$WORK/err"

rc=$(MUTATE='!1:' run specified)
ck "failure with no error text: exit 2"          "2" "$rc"
ck_has  "failure with no error text: says write failed"        "write failed adding 'specified' to TT-1" "$WORK/err"

echo "linear-add-label.sh the mutation's answer —"

rc=$(MUTATE='l-3' run specified)
ck "answer lacks the label: exit 2"              "2" "$rc"
ck "answer lacks the label: one write, no retry" "1" "$(writes)"
ck_has  "answer lacks the label: says could not confirm"       "could not confirm 'specified' on TT-1" "$WORK/err"
ck_has  "answer lacks the label: unconfirmed, not failed"      "Unconfirmed, not failed" "$WORK/err"
ck_has  "answer lacks the label: points at the gotcha"         "gotcha #17" "$WORK/err"
ck_lacks "answer lacks the label: not the missing-label case"   "could not attach" "$WORK/err"

rc=$(MUTATE='-' run specified)
ck "answer lists no label: exit 2"               "2" "$rc"

rc=$(MUTATE='raw:{"data":{"issueAddLabel":{"success":false,"issue":{"identifier":"TT-1","labels":{"nodes":[{"id":"l-2","name":"specified"}]}}}}}' run specified)
ck "answer says success false: exit 2"           "2" "$rc"
ck_has  "answer says success false: says could not confirm"    "could not confirm" "$WORK/err"

rc=$(MUTATE='raw:not json' run specified)
ck "unparseable answer: exit 2"                  "2" "$rc"
ck_has  "unparseable answer: says could not confirm"           "could not confirm" "$WORK/err"

echo "linear-add-label.sh the workspace label list —"

rc=$(LABELS='!4:RATELIMITED' MUTATE='l-2' run specified)
ck "label list fails: exit 1"                    "1" "$rc"
ck "label list fails: no write"                  "0" "$(writes)"
ck_has  "label list fails: says so and quotes linear-cli"      "could not read the workspace's issue labels — linear-cli: Error: RATELIMITED" "$WORK/err"

# An error envelope at exit 0 must not read as "no such label": that message sends a caller to create the label.
rc=$(LABELS_FIX="$FIX/labels-error.json" MUTATE='l-2' run specified)
ck "error envelope for the list: exit 1"         "1" "$rc"
ck "error envelope for the list: no write"       "0" "$(writes)"
ck_lacks "error envelope for the list: not the missing-label case" "could not attach" "$WORK/err"

rc=$(LABELS_FIX="$FIX/labels-empty.json" MUTATE='l-2' run specified)
ck "empty list: exit 1"                          "1" "$rc"
ck_lacks "empty list: not the missing-label case"               "could not attach" "$WORK/err"

echo "linear-add-label.sh usage —"

rc=$(MUTATE='-' run '-l')
ck "label starting with a dash: exit 1"          "1" "$rc"
ck "label starting with a dash: nothing called"  "" "$(cat "$WORK/calls.log")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
