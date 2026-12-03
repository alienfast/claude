#!/usr/bin/env bash
# Functional suite for triage-scan.sh — the /triage scan's agent invocation. Drives the real script against a fixture checkout
# with a stub `claude` that records its argv, so the flags that make the unattended pass read-only are pinned where they are
# passed, not only where they are described: --restricted (the settings files' allow rules are ignored), --strict-mcp-config
# (no MCP server), the --disallowedTools deny list beside the read allow-list, and --add-dir on the out dir --restricted would
# otherwise confine the file tools away from. Measured 2026-10-05: without --restricted a headless scan agent inherited the
# keeper's user-level allow rules — rm, mv, cp, tee, pnpm, bundle exec rspec, linear-cli — each prompt-free under dontAsk.
#
# GROW THIS SUITE, NEVER PRUNE IT. A flag dropped from the invocation reopens the write surface silently; add the case WITH the fix.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/triage-scan.sh"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
trap 'exit 130' INT TERM

command -v jq >/dev/null 2>&1 || { echo "triage-scan.test: jq is required" >&2; exit 2; }
command -v zsh >/dev/null 2>&1 || { echo "triage-scan.test: zsh is required" >&2; exit 2; }

pass=0; fail=0
ck() { # ck <label> <argument> <argv-file> — the exact argument must be one line of the recorded argv
  if grep -qFx -- "$2" "$3"; then pass=$((pass+1)); echo "  PASS  $1"
  else fail=$((fail+1)); echo "  FAIL  $1"; echo "        want argv line: $2"; fi
}
ckeq() { # ckeq <label> <want> <got>
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1"
  else fail=$((fail+1)); echo "  FAIL  $1 (want '$2' got '$3')"; fi
}

# The script prepends $HOME/.cargo/bin to PATH, so the stub lives there under a faked HOME — the one place guaranteed to outrank
# a real claude. Nothing else under ~ is reached: the digest the script would fetch through ~/.claude/scripts/linear-context.sh
# is pre-written below.
FAKEHOME="$ROOT/home"; mkdir -p "$FAKEHOME/.cargo/bin"
ARGV="$ROOT/claude.argv"
cat > "$FAKEHOME/.cargo/bin/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$TRIAGE_TEST_ARGV"
printf '{"structured_output":{"sha":"abcdef0123","issues":[{"id":"TT-1","disposition":"keep","verdict":"ACCURATE","evidence":"stub"}]},"total_cost_usd":0,"is_error":false}'
STUB
chmod +x "$FAKEHOME/.cargo/bin/claude"

R="$ROOT/repo"; mkdir -p "$R"
git -C "$R" init -q
git -C "$R" config user.email t@example.com
git -C "$R" config user.name t
git -C "$R" config commit.gpgsign false
echo a > "$R/f"; git -C "$R" add -A; git -C "$R" commit -q -m base

OUT="$ROOT/out"; mkdir -p "$OUT"
printf '%s\n' '{"id":"TT-1","title":"t","stage":"Backlog","lane":"uncertified","class":"touched","claimed":false,"subjects":["app/x.rb"],"labels":[],"created":"2026-10-01T00:00:00Z","creator":"t"}' > "$OUT/triage-cheap.ndjson"
echo "# TT-1 digest" > "$OUT/triage-digest-TT-1.md"

echo "== the agent invocation carries the read-only flags =="
out=$(cd "$R" && HOME="$FAKEHOME" TRIAGE_TEST_ARGV="$ARGV" zsh "$SCRIPT" --out "$OUT" --max-groups 1 2>&1); rc=$?
ckeq "the scan ran one group to completion" 0 "$rc"
if [ ! -f "$ARGV" ]; then
  echo "  FAIL  the stub claude was never invoked"; echo "$out"; fail=$((fail+1))
  echo; echo "triage-scan: $pass passed, $fail failed"; exit 1
fi
ck "--restricted: the settings files' allow rules are ignored" '--restricted' "$ARGV"
ck "--strict-mcp-config: no MCP server starts" '--strict-mcp-config' "$ARGV"
ck "--permission-mode dontAsk: an unlisted command is refused, never prompted" 'dontAsk' "$ARGV"
ck "the tools stay Bash,Read,Grep,Glob" 'Bash,Read,Grep,Glob' "$ARGV"
ck "the allow-list still carries the Linear read the deny list must not shadow" 'Bash(linear-cli api query:*)' "$ARGV"
ck "the allow-list carries cd: the trial's only denials were compound reads opening with it" 'Bash(cd:*)' "$ARGV"
ck "--disallowedTools is passed" '--disallowedTools' "$ARGV"
for d in 'Bash(rm:*)' 'Bash(mv:*)' 'Bash(tee:*)' 'Bash(pnpm:*)' 'Bash(bundle exec:*)' 'Bash(./tools/ci:*)' 'Bash(git stash:*)' 'Bash(git restore:*)' 'Bash(git checkout:*)' \
         'Bash(linear-cli issues update:*)' 'Bash(linear-cli issues create:*)' 'Bash(linear-cli issues delete:*)' 'Bash(linear-cli issues comment:*)' 'Bash(linear-cli issues assign:*)' \
         'Bash(linear-cli comments create:*)' 'Bash(linear-cli comments delete:*)' 'Bash(linear-cli relations add:*)' 'Bash(linear-cli labels create:*)' 'Bash(linear-cli api mutate:*)'; do
  ck "denied: $d" "$d" "$ARGV"
done
ck "--add-dir is passed" '--add-dir' "$ARGV"
ckeq "--add-dir names the out dir as an absolute path" "$(cd "$OUT" && pwd -P)" "$(grep -A1 -Fx -- '--add-dir' "$ARGV" | tail -n 1)"
ckeq "the proposal the stub returned was written" yes "$([ -s "$OUT/triage-proposals/TT-1.json" ] && echo yes || echo no)"
# Measured 2026-11-30 on linear-cli 0.3.28: `issues get` and `relations list` each returned 50 of a 51-child epic's children, with no page marker.
ckeq "the prompt reads an epic's children by raw query, with the page marker" yes "$(grep -qF -- 'children(first: 250) { pageInfo { hasNextPage }' "$ARGV" && echo yes || echo no)"
ckeq "the prompt does not read an epic's children through the CLI's 50-row page" no "$(grep -qF -- 'jq .children' "$ARGV" && echo yes || echo no)"

echo "== an unchanged row is scanned only under --include-unchanged =="
OUT2="$ROOT/out2"; mkdir -p "$OUT2"; ARGV2="$ROOT/claude2.argv"
printf '%s\n' '{"id":"TT-1","title":"t","stage":"Backlog","lane":"certified","class":"unchanged","claimed":false,"subjects":["app/x.rb"],"labels":["specified"],"created":"2026-10-01T00:00:00Z","creator":"t"}' > "$OUT2/triage-cheap.ndjson"
echo "# TT-1 digest" > "$OUT2/triage-digest-TT-1.md"
out=$(cd "$R" && HOME="$FAKEHOME" TRIAGE_TEST_ARGV="$ARGV2" zsh "$SCRIPT" --out "$OUT2" --max-groups 1 2>&1); rc=$?
ckeq "without the flag the run exits clean" 0 "$rc"
ckeq "without the flag no agent is launched for an unchanged row" no "$([ -f "$ARGV2" ] && echo yes || echo no)"
out=$(cd "$R" && HOME="$FAKEHOME" TRIAGE_TEST_ARGV="$ARGV2" zsh "$SCRIPT" --out "$OUT2" --max-groups 1 --include-unchanged 2>&1); rc=$?
ckeq "with the flag the run exits clean" 0 "$rc"
ckeq "with the flag the unchanged row gets a proposal" yes "$([ -s "$OUT2/triage-proposals/TT-1.json" ] && echo yes || echo no)"

# The schema is where an over-long ask is refused (the CLI checks --json-schema on every StructuredOutput call and the agent
# rewrites); the applier's limits only catch a hand-edited proposal. Prose alone did not hold: 16 of a 2026-12-03 scan's 41
# asks ran past 160 characters when the limit lived only in the field's description.
echo "== the schema caps each ask at the applier's limits =="
SCHEMA="$HERE/proposal.schema.json"; APPLY="$HERE/triage-apply.sh"
ckeq "the schema caps each question at the applier's Q_CHARS_MAX" "$(sed -n 's/.*Q_CHARS_MAX=\([0-9]*\).*/\1/p' "$APPLY")" "$(jq '.properties.issues.items.properties.questions.items.maxLength' "$SCHEMA")"
ckeq "the schema caps the question count at the applier's Q_COUNT_MAX" "$(sed -n 's/.*Q_COUNT_MAX=\([0-9]*\).*/\1/p' "$APPLY")" "$(jq '.properties.issues.items.properties.questions.maxItems' "$SCHEMA")"

# A pending proposal outlives its scan: on 2026-12-03 the summary still offered a 2026-11-12 cancel for an issue long since Done.
echo "== --summary lists a proposal whose issue is not in the pool file apart from its batch =="
jq -n '{id:"ZZ-9", disposition:"cancel", verdict:"STALE", evidence:"gone", scanned_at:"2026-11-12T00:00:00Z"}' > "$OUT/triage-proposals/ZZ-9.json"
sum=$(cd "$R" && HOME="$FAKEHOME" zsh "$SCRIPT" --out "$OUT" --summary 2>&1)
ckeq "the stale proposal is not offered in its disposition's batch" 0 "$(printf '%s\n' "$sum" | sed -n '/^--- by disposition/,/^--- not in the pool/p' | grep -c 'ZZ-9')"
ckeq "it is listed under its own heading" 1 "$(printf '%s\n' "$sum" | sed -n '/^--- not in the pool/,/^--- escalated/p' | grep -c 'ZZ-9')"
ckeq "nor counted under its disposition" 0 "$(printf '%s\n' "$sum" | grep -c '^  cancel: ')"
ckeq "the proposal still in the pool is counted under its own" 1 "$(printf '%s\n' "$sum" | grep -cx '  keep: 1')"

echo
echo "triage-scan: $pass passed, $fail failed"
[ "$fail" = 0 ]
