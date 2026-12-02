#!/usr/bin/env bash
# Regression suite for spec-apply.sh. Pins the write order of a full run (original check, description, metadata, state,
# extra labels, blocker edges, related edges, `specified`, comment, claim release) and each stop: a description that
# changed since the packet, a blocker edge that did not take, a label that never attached, a missing comment file. Also
# --no-certify, --keep-assignee, --no-original-check and usage. linear-cli is a PATH shim and the shared helpers are
# shims under SPEC_APPLY_HELPERS; every shim appends its call to one log. HOME is an empty dir so the script's
# cargo-bin PATH prepend cannot resurrect the real CLI.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/spec-apply.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0

ck() { # ck <label> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — expected [$2] got [$3]"; fi
}
ck_has() { # ck_has <label> <needle> <haystack-file>
  if grep -F -- "$2" "$3" >/dev/null; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — missing [$2]"; fi
}
ck_lacks() { # ck_lacks <label> <needle> <haystack-file>
  if grep -F -- "$2" "$3" >/dev/null; then FAIL=$((FAIL+1)); echo "FAIL: $1 — found [$2]"; else PASS=$((PASS+1)); fi
}

mkdir -p "$WORK/bin" "$WORK/helpers" "$WORK/home"
LOG="$WORK/calls.log"

# The label shim attaches `specified` by touching a marker the CLI shim reads; under NO_ATTACH it exits 2, as the real helper does.
for helper in linear-post.sh linear-set-state.sh linear-add-label.sh linear-remove-label.sh; do
  cat > "$WORK/helpers/$helper" <<EOF
#!/bin/bash
echo "$helper \$*" >> "$LOG"
if [ "$helper" = linear-add-label.sh ] && [ "\${2:-}" = specified ]; then
  [ -n "\${NO_ATTACH:-}" ] && exit 2
  touch "$WORK/specified"
fi
exit 0
EOF
  chmod +x "$WORK/helpers/$helper"
done

cat > "$WORK/bin/linear-cli" <<EOF
#!/bin/bash
echo "linear-cli \$*" >> "$LOG"
case "\${1:-} \${2:-}" in
  "issues get")
    labels='"bug"'
    [ -f "$WORK/specified" ] && labels='"bug","specified"'
    printf '{"identifier":"%s","title":"T","state":{"name":"Backlog"},"priority":3,"estimate":2,"assignee":null,"labels":{"nodes":[%s]},"description":%s}\n' \\
      "\${3:-}" "\$(printf '%s' "\$labels" | sed 's/"\\([a-z]*\\)"/{"name":"\\1"}/g')" "\$(cat "$WORK/live.json")" ;;
  "relations add")
    [ -n "\${FAIL_EDGE:-}" ] && [ "\${3:-}" = "\$FAIL_EDGE" ] && exit 1
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$WORK/bin/linear-cli"

printf '## Problem\n\nNew text.\n\n## Original request\n\n> The filed text.\n' > "$WORK/desc.md"
printf 'Certified.\n' > "$WORK/comment.md"
printf '"The filed text."' > "$WORK/live.json"

run() { # run <out-file> <args...>
  local out="$1"; shift
  : > "$LOG"; rm -f "$WORK/specified"
  HOME="$WORK/home" PATH="$WORK/bin:$PATH" SPEC_APPLY_HELPERS="$WORK/helpers" "$SCRIPT" "$@" > "$out" 2> "$out.err"
}
order() { grep -n -F -- "$1" "$LOG" | sed -n '1s/:.*//p'; }

# 1. The full run, in order.
run "$WORK/1.out" --id TT-1 --comment "$WORK/comment.md" --description "$WORK/desc.md" --title "A title" --priority 4 --estimate 3 \
  --state Planned --label security --blocked-by TT-5 --blocks TT-6 --related TT-7
ck "full exit" 0 $?
ck "full verdict" "CERTIFIED TT-1" "$(sed -n '1p' "$WORK/1.out")"
ck_has "full result line" '"labels":["bug","specified"]' "$WORK/1.out"
ck_has "metadata args" "linear-cli issues update TT-1 -T A title -p 4 -e 3" "$LOG"
ck_has "blocker direction in" "linear-cli relations add TT-5 TT-1 -r blocks" "$LOG"
ck_has "blocker direction out" "linear-cli relations add TT-1 TT-6 -r blocks" "$LOG"
ck_has "needs decision cleared" "linear-remove-label.sh TT-1 needs decision" "$LOG"
steps="$(order 'linear-post.sh description') $(order 'issues update') $(order 'linear-set-state.sh Planned') $(order 'linear-add-label.sh TT-1 security') \
$(order 'relations add TT-5') $(order 'relations add TT-1 TT-7') $(order 'linear-add-label.sh TT-1 specified') $(order 'linear-post.sh comment') $(order 'issues assign TT-1')"
ck "full order is ascending" "$(printf '%s\n' $steps | sort -n | tr '\n' ' ')" "$(printf '%s\n' $steps | tr '\n' ' ')"
ck "full every step ran" 9 "$(printf '%s\n' $steps | grep -c .)"

# 2. The description changed in Linear since the packet: nothing is written.
printf '"Edited by someone since."' > "$WORK/live.json"
run "$WORK/2.out" --id TT-1 --comment "$WORK/comment.md" --description "$WORK/desc.md"
ck "changed exit" 2 $?
ck_has "changed verdict" "STOPPED TT-1 original: CHANGED" "$WORK/2.out"
ck_lacks "changed posts nothing" "linear-post.sh" "$LOG"
# ...unless the caller says the issue is its own creation.
run "$WORK/2b.out" --id TT-1 --comment "$WORK/comment.md" --description "$WORK/desc.md" --no-original-check
ck "no-original-check exit" 0 $?
ck_has "no-original-check posts" "linear-post.sh description TT-1" "$LOG"
printf '"The filed text."' > "$WORK/live.json"

# 3. A blocker edge that did not take stops before the label.
FAIL_EDGE=TT-5 run "$WORK/3.out" --id TT-1 --comment "$WORK/comment.md" --blocked-by TT-5
ck "edge exit" 2 $?
ck_has "edge verdict" "STOPPED TT-1 edges: blocker edge TT-5 -> TT-1 was not created" "$WORK/3.out"
ck_lacks "edge stops before certify" "specified" "$LOG"
# A related edge that fails is reported and the run goes on.
FAIL_EDGE=TT-1 run "$WORK/3b.out" --id TT-1 --comment "$WORK/comment.md" --related TT-7
ck "related failure exit" 0 $?
ck_has "related failure reported" "related edge to TT-7 not wired" "$WORK/3b.out.err"

# 4. The label never attaches: no certification comment, and the claim is left for the caller.
NO_ATTACH=1 run "$WORK/4.out" --id TT-1 --comment "$WORK/comment.md"
ck "unlabelled exit" 2 $?
ck_has "unlabelled verdict" "STOPPED TT-1 certify: specified is not on the issue" "$WORK/4.out"
ck_lacks "unlabelled posts no comment" "linear-post.sh comment" "$LOG"
ck_lacks "unlabelled keeps the claim" "issues assign" "$LOG"
ck "unlabelled tried twice" 2 "$(grep -c -F 'linear-add-label.sh TT-1 specified' "$LOG")"

# 5. --no-certify and --keep-assignee.
run "$WORK/5.out" --id TT-1 --comment "$WORK/comment.md" --no-certify --keep-assignee
ck "no-certify exit" 0 $?
ck "no-certify verdict" "APPLIED TT-1" "$(sed -n '1p' "$WORK/5.out")"
ck_lacks "no-certify adds no label" "specified" "$LOG"
ck_lacks "keep-assignee leaves the claim" "issues assign" "$LOG"
ck_has "no-certify still comments" "linear-post.sh comment TT-1" "$LOG"

# 6. Preflight and usage.
run "$WORK/6.out" --id TT-1 --comment "$WORK/absent.md"
ck "missing comment exit" 2 $?
ck_has "missing comment verdict" "STOPPED TT-1 preflight: comment file" "$WORK/6.out"
ck "missing comment writes nothing" 0 "$(grep -c . "$LOG")"
run "$WORK/7.out" --id TT-1
ck "usage exit" 1 $?
run "$WORK/8.out" --id TT-1 --comment "$WORK/comment.md" --bogus
ck "unknown flag exit" 1 $?

echo "spec-apply: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
