#!/usr/bin/env bash
# Regression suite for fleet-launch.sh's pre-dispatch preflight.
#
# WHY: on 2026-08-04 a 6-line uncommitted .claude/rules/bash.md edit, on a branch carrying no issue
# ID, halted all three sessions of a launch inside 8 minutes — each independently rediscovering it at
# /auto's Step 1 and calling ScheduleWakeup(stop: true). Only a human committing the file at 19:56
# saved the run; unattended, the fleet would have been 100% dead on arrival, and the failure scales
# with the session count. The check now runs ONCE, here, before anything is dispatched.
#
# `claude` is stubbed so a dispatch is observable without launching anything. The stub records every
# invocation — the refusal cases assert it was never called, which is the property that matters — and
# prints the real `--bg` output shape (2026-08-29: `backgrounded · <id>` with the id ANSI-coloured, then
# attach/logs hints) with a monotonic fake id, so the session-set cases can assert exact membership.
# `claude agents` is answered from $WORK/agents.json (empty array when absent). The ~/.claude freshness check runs
# against a fixture clone of a bare origin (CLAUDE_FRESHNESS_DIR), current except in the cases that push to it.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/fleet-launch.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0

ck() { # ck <label> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — expected [$2] got [$3]"; fi
}
ck_has() { # ck_has <label> <needle> <file>
  if grep -qF -- "$2" "$3"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — missing [$2]"; fi
}
ck_lacks() { # ck_lacks <label> <needle> <file>
  if grep -qF -- "$2" "$3"; then FAIL=$((FAIL+1)); echo "FAIL: $1 — unexpected [$2]"; else PASS=$((PASS+1)); fi
}

# ---- stub claude: records calls, never launches ----
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/claude" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "agents" ]; then cat "$WORK/agents.json" 2>/dev/null || echo '[]'; exit 0; fi
if [ "\${1:-}" = "plugin" ]; then cat "$WORK/plugins.json" 2>/dev/null || echo '[{"id":"loop-boundary@alienfast-claude","enabled":true}]'; exit 0; fi
echo "\$@" >> "$WORK/dispatches"
n=\$(( \$(cat "$WORK/seq" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$WORK/seq"
printf 'backgrounded · \033[36mab%06d\033[39m\n\033[2m  claude agents             list sessions\033[22m\n\033[2m  claude attach ab%06d    open in this terminal\033[22m\n' "\$n" "\$n"
exit 0
EOF
chmod +x "$BIN/claude"
# linear-cli stub for epic-graph.sh's walk (the epic-scope cases): EP-1 is an epic whose one child
# EP-3 is itself an epic (a valid second scope); EP-2 carries no epic label; anything else is not
# found. HOME is an empty dir so epic-graph.sh's cargo-bin PATH prepend cannot find the real CLI.
cat > "$BIN/linear-cli" <<'EOF'
#!/usr/bin/env bash
id=""; for a in "$@"; do case "$a" in id=*) id="${a#id=}" ;; esac; done
node() { printf '{"data":{"issue":{"identifier":"%s","title":"t","state":{"name":"Planned","type":"unstarted"},"team":{"key":"EP"},"labels":{"nodes":%s},"parent":null,"children":{"nodes":%s},"relations":{"nodes":[]},"inverseRelations":{"nodes":[]}}}}\n' "$1" "$2" "$3"; }
case "$id" in
  EP-1) node EP-1 '[{"name":"epic"}]' '[{"identifier":"EP-3"}]' ;;
  EP-3) node EP-3 '[{"name":"epic"}]' '[]' ;;
  EP-2) node EP-2 '[]' '[]' ;;
  *) echo '{"code":2,"details":[{"message":"Entity not found: Issue"}],"error":true}'; exit 2 ;;
esac
EOF
chmod +x "$BIN/linear-cli"
mkdir -p "$WORK/home"
export PATH="$BIN:$PATH"
export FLEET_STAGGER_TIMEOUT=0
# A checkout's own burn rate (its settings env) reaches every session it starts; the cap arms pin the default.
unset FLEET_WEEKLY_BURN

# ---- ~/.claude fixture: a bare origin, an upstream clone that pushes, and the clone the launch checks ----
CL_ORIGIN="$WORK/claude-origin.git"
CL_UP="$WORK/claude-upstream"
export CLAUDE_FRESHNESS_DIR="$WORK/claude-local"
git init -q --bare "$CL_ORIGIN"
git -C "$CL_ORIGIN" symbolic-ref HEAD refs/heads/main
git clone -q "$CL_ORIGIN" "$CL_UP" 2>/dev/null
git -C "$CL_UP" checkout -q -b main
mkdir -p "$CL_UP/hooks"
echo base > "$CL_UP/hooks/auto-rewake.sh"; echo base > "$CL_UP/settings.json"; echo base > "$CL_UP/README.md"
git -C "$CL_UP" add -A
git -C "$CL_UP" -c user.email=t@t -c user.name=t commit -q -m init
git -C "$CL_UP" push -q origin main
claude_upstream() { # <message> <path> — one upstream commit, pushed
  echo "$1" >> "$CL_UP/$2"
  git -C "$CL_UP" -c user.email=t@t -c user.name=t commit -q -am "$1"
  git -C "$CL_UP" push -q origin main
}
claude_fresh() { rm -rf "$CLAUDE_FRESHNESS_DIR"; git clone -q "$CL_ORIGIN" "$CLAUDE_FRESHNESS_DIR"; }
claude_fresh

# ---- fixture repo ----
REPO="$WORK/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
# tmp/ is gitignored in every real project; without this the marker the script writes reads as dirt.
echo 'tmp/' >> "$REPO/.git/info/exclude"
git -C "$REPO" checkout -q -b nextjs-descope-user   # no issue ID — the 2026-08-04 branch shape
run() { ( cd "$REPO" && HOME="$WORK/home" "$SCRIPT" "$@" ) >"$WORK/out" 2>&1; echo $?; }

# ---- case 1: clean tree launches ----
: > "$WORK/dispatches"
ck "clean tree exits 0"      "0" "$(run 1)"
ck "clean tree dispatched"   "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# ---- case 2: dirty + branch with no issue ID → warn with the paths, still launch ----
# /auto picks past dirt it cannot attribute and finish-merge.sh fast-forwards around it; only a merge changing these paths
# defers. Until 2026-10-12 this refused the launch, because /auto then halted on the dirt.
printf 'x\n' > "$REPO/rules.md"
git -C "$REPO" add rules.md
: > "$WORK/dispatches"
ck "unattributable exits 0"  "0" "$(run 1)"
ck "unattributable dispatched" "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "names the branch"    "dirty on 'nextjs-descope-user'" "$WORK/out"
ck_has "says what defers"    "defers" "$WORK/out"
ck_has "lists the file"      "rules.md" "$WORK/out"
ck_lacks "does not refuse"   "Nothing was dispatched." "$WORK/out"

# ---- case 3: dirty + branch WITH an issue ID → warn, still launch ----
# /auto can attribute this to an in-progress issue and finish it, so refusing would block the
# designed resume path.
git -C "$REPO" checkout -q -b rosskevin/bf-727-email-audit
: > "$WORK/dispatches"
ck "attributable exits 0"    "0" "$(run 1)"
ck "attributable dispatched" "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "warns about dirt"    "carries an issue ID" "$WORK/out"
ck_lacks "does not refuse"   "Nothing was dispatched." "$WORK/out"

# ---- case 4: untracked-only dirt is named too ----
# git status --porcelain reports ?? rows, and an untracked file where a merge adds one defers that merge just the same.
git -C "$REPO" checkout -q nextjs-descope-user
git -C "$REPO" reset -q --hard
printf 'y\n' > "$REPO/stray.txt"
: > "$WORK/dispatches"
ck "untracked launches"      "0" "$(run 1)"
ck "untracked dispatched"    "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "lists untracked"     "stray.txt" "$WORK/out"

# ---- case 5: `stop` is never gated ----
# Winding down a fleet must work regardless of tree state — it is the remedy, not a launch.
TM="$REPO/tmp/fleet-deadline-team.json"
ck "stop exits 0 when dirty" "0" "$(run stop)"
ck "stop wrote marker"       "true" "$(jq -r '.stopped' "$TM")"
# A stop never moves a deadline later: a passed deadline is left byte-identical, a future one becomes now.
past=$(( $(date +%s) - 10800 ))
printf '{"deadline_epoch":%s,"deadline":"earlier","count":3,"launch_epoch":1}\n' "$past" > "$TM"
cp "$TM" "$WORK/marker.before"
ck "stop past deadline exits 0"       "0" "$(run stop)"
ck "stop past deadline leaves marker" "same" "$(cmp -s "$WORK/marker.before" "$TM" && echo same || echo changed)"
ck_has "stop past deadline says so"   "marker left unchanged" "$WORK/out"
printf '{"deadline_epoch":9999999999,"deadline":"later","count":3,"launch_epoch":1}\n' > "$TM"
ck "stop future deadline exits 0"     "0" "$(run stop)"
ck "stop future deadline moves to now" "true" "$(jq -r '.stopped == true and .deadline_epoch < 9999999999 and .launch_epoch == 1' "$TM")"
ck_has "stop names the fleet"         "/tmp/fleet-deadline-team.json (team)" "$WORK/out"
# The token names the fleet; without one, the single running fleet is the target and several are asked about. No marker is
# nothing to stop — until 2026-10-28 a stop wrote one, which then gated every later solo /auto in the checkout.
rm -f "$REPO"/tmp/fleet-deadline*.json
ck "stop with no marker exits 1"      "1" "$(run stop)"
ck "stop with no marker writes none"  "no" "$([ -e "$TM" ] && echo yes || echo no)"
ck_has "stop with no marker says so"  "nothing to stop" "$WORK/out"
printf '{"deadline_epoch":9999999999,"count":1,"launch_epoch":1}\n' > "$TM"
printf '{"deadline_epoch":9999999999,"count":1,"launch_epoch":1,"scope":"EP-1","fleet_sessions":[]}\n' > "$REPO/tmp/fleet-deadline-ep-1.json"
ck "stop with two running fleets exits 1" "1" "$(run stop)"
ck_has "stop lists both"              "fleet-launch.sh stop epic:EP-1" "$WORK/out"
ck_has "stop lists the team one"      "fleet-launch.sh stop team" "$WORK/out"
ck "stop with two running fleets writes nothing" "false" "$(jq -r '.stopped // false' "$TM")"
ck "stop by epic token exits 0"       "0" "$(run stop epic:ep-1)"
ck "stop by epic token stops that one" "true false" "$(jq -r '.stopped' "$REPO/tmp/fleet-deadline-ep-1.json") $(jq -r '.stopped // false' "$TM")"
ck "stop with one running fleet left exits 0" "0" "$(run stop)"
ck "stop with one running fleet left stops it" "true" "$(jq -r '.stopped' "$TM")"
ck "stop for an unknown epic exits 1" "1" "$(run stop epic:EP-9)"
ck_has "stop for an unknown epic names the marker" "no fleet marker for epic:EP-9" "$WORK/out"
ck "stop with a bad token exits 1"    "1" "$(run stop nonsense)"
rm -f "$REPO"/tmp/fleet-deadline*.json

# ---- case 6: the marker is written on EVERY launch and records the session set ----
# A fleet is a session set, not a time window (header). ab000001–ab000004 went to cases 1–4, one launch each.
git -C "$REPO" checkout -q nextjs-descope-user
git -C "$REPO" reset -q --hard
rm -f "$REPO/stray.txt" "$REPO"/tmp/fleet-deadline*.json "$REPO"/tmp/auto-state-*.json
echo '[]' > "$WORK/agents.json"
: > "$WORK/dispatches"
ck "undated launch exits 0"       "0" "$(run 2)"
ck "undated launch writes marker" "yes" "$([ -s "$TM" ] && echo yes || echo no)"
ck "marker carries no deadline"   "" "$(jq -r '.deadline_epoch // empty' "$TM")"
ck "session set recorded"         "ab000005 ab000006" "$(jq -r '.fleet_sessions | join(" ")' "$TM")"
ck "count recorded"               "2" "$(jq -r '.count' "$TM")"
ck_has "each id surfaced"         "session ab000005 recorded" "$WORK/out"
ck_has "set surfaced at the end"  "Fleet session set: ab000005 ab000006" "$WORK/out"
# The account's windows are read at launch; HOME is empty here, so the launch says there is no reading and why.
ck_has "no reading explained"        "Rate limits: no reading (" "$WORK/out"

# ---- case 7: a dated launch carries the deadline AND the set; a dead prior set is not inherited — the ended run is archived ----
: > "$WORK/dispatches"
ck "dated launch exits 0"         "0" "$(run 1 5h)"
ck "deadline present"             "true" "$(jq -r '.deadline_epoch > 0' "$TM")"
ck "prior set not inherited"      "ab000007" "$(jq -r '.fleet_sessions | join(" ")' "$TM")"
ck "prior run archived, not lost" "ab000005 ab000006" "$(cat "$REPO"/tmp/fleet-deadline-team.*.json | jq -r 'select(.fleet_sessions == ["ab000005","ab000006"]) | .fleet_sessions | join(" ")')"
rm -f "$REPO"/tmp/fleet-deadline-team.*.json

# ---- case 8: a top-up keeps every listed member, carries the ones the registry still runs, anchors only on loop ledgers ----
# Prior launch: ab000001 (registry: working) and ab000002 (registry: done — listed is not alive, but it stays a member of
# the running fleet so the retro can still measure it). Ledgers: ab000001 loop (kept, carried, pulls launch_epoch back to
# its mtime); cafe0001 single-run (registry lists it as an interactive row with no id, so it is alive: kept, but neither
# carried nor anchoring — its older mtime must NOT win); dead0001 absent from the registry and named by no marker (cleared).
jq -n '{fleet_sessions: ["ab000001", "ab000002"], count: 2, launch_epoch: 1}' > "$TM"
echo '{"status":"active","shipped":["XX-1"]}' > "$REPO/tmp/auto-state-ab000001.json"
echo '{"status":"active","mode":"single","shipped":["XX-2"]}' > "$REPO/tmp/auto-state-cafe0001.json"
echo '{"status":"active","shipped":["XX-3"]}' > "$REPO/tmp/auto-state-dead0001.json"
touch -t 202601011200 "$REPO/tmp/auto-state-ab000001.json"
touch -t 202506011200 "$REPO/tmp/auto-state-cafe0001.json"
loop_mtime=$(stat -c %Y "$REPO/tmp/auto-state-ab000001.json" 2>/dev/null || stat -f %m "$REPO/tmp/auto-state-ab000001.json")
cat > "$WORK/agents.json" <<'EOF'
[{"id":"ab000001","kind":"background","sessionId":"ab000001-0000-4000-8000-000000000000","state":"working"},
 {"kind":"interactive","sessionId":"cafe0001-0000-4000-8000-000000000000","pid":1},
 {"id":"ab000002","kind":"background","sessionId":"ab000002-0000-4000-8000-000000000000","state":"done"}]
EOF
: > "$WORK/dispatches"
ck "top-up exits 0"                      "0" "$(run 1)"
ck "members kept, live carried, new appended" "ab000001 ab000002 ab000008" "$(jq -r '.fleet_sessions | join(" ")' "$TM")"
ck "launch_epoch anchored on the loop ledger" "$loop_mtime" "$(jq -r '.launch_epoch' "$TM")"
ck "single-run ledger kept"              "yes" "$([ -f "$REPO/tmp/auto-state-cafe0001.json" ] && echo yes || echo no)"
ck "loop ledger kept"                    "yes" "$([ -f "$REPO/tmp/auto-state-ab000001.json" ] && echo yes || echo no)"
ck "unlisted ledger cleared"             "no" "$([ -f "$REPO/tmp/auto-state-dead0001.json" ] && echo yes || echo no)"
ck_has "clearing reported"               "Cleared prior-run ledger(s): dead0001" "$WORK/out"

# ---- case 8b: the row `claude stop` leaves behind is an ended session; a status-less row in a status-less schema is not ----
# Measured 2026-10-04: a stopped session stays listed with its state unchanged and the `status`/`pid` keys gone, while
# every live row carries `status`. The second launch has no `status` anywhere — the pre-2026-10 shape — so the same
# key-less row must read alive and its ledger must be kept. The stopped row's ledger is read as dead: named by no marker it
# is cleared (zz000003), named by the running fleet it is kept for that fleet's retro (ab000003).
jq -n '{fleet_sessions: ["ab000001", "ab000003"], count: 2, launch_epoch: 1}' > "$TM"
echo '{"status":"active","shipped":["XX-1"]}' > "$REPO/tmp/auto-state-ab000001.json"
echo '{"status":"drained","shipped":["XX-4"]}' > "$REPO/tmp/auto-state-ab000003.json"
echo '{"status":"drained","shipped":["XX-6"]}' > "$REPO/tmp/auto-state-zz000003.json"
cat > "$WORK/agents.json" <<'EOF'
[{"id":"ab000001","kind":"background","sessionId":"ab000001-0000-4000-8000-000000000000","state":"working","status":"idle","pid":11},
 {"id":"ab000003","kind":"background","sessionId":"ab000003-0000-4000-8000-000000000000","state":"working"},
 {"id":"zz000003","kind":"background","sessionId":"zz000003-0000-4000-8000-000000000000","state":"working"}]
EOF
: > "$WORK/dispatches"
ck "stopped-row launch exits 0"          "0" "$(run 1)"
ck "stopped-row unlisted ledger cleared" "no" "$([ -f "$REPO/tmp/auto-state-zz000003.json" ] && echo yes || echo no)"
ck "stopped-row member ledger kept"      "yes" "$([ -f "$REPO/tmp/auto-state-ab000003.json" ] && echo yes || echo no)"
ck "live-row ledger kept"                "yes" "$([ -f "$REPO/tmp/auto-state-ab000001.json" ] && echo yes || echo no)"
echo '{"status":"drained","shipped":["XX-5"]}' > "$REPO/tmp/auto-state-ab000005.json"
cat > "$WORK/agents.json" <<'EOF'
[{"id":"ab000001","kind":"background","sessionId":"ab000001-0000-4000-8000-000000000000","state":"working"},
 {"id":"ab000005","kind":"background","sessionId":"ab000005-0000-4000-8000-000000000000","state":"working"}]
EOF
: > "$WORK/dispatches"
ck "status-less schema launch exits 0"   "0" "$(run 1)"
ck "status-less row's ledger kept"       "yes" "$([ -f "$REPO/tmp/auto-state-ab000005.json" ] && echo yes || echo no)"

# ---- case 9: an unreadable --bg output warns and launches anyway ----
cat > "$BIN/claude" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "plugin" ]; then cat "$WORK/plugins.json" 2>/dev/null || echo '[{"id":"loop-boundary@alienfast-claude","enabled":true}]'; exit 0; fi
if [ "\${1:-}" = "agents" ]; then echo '[]'; exit 0; fi
echo "\$@" >> "$WORK/dispatches"
echo "started"
exit 0
EOF
rm -f "$REPO"/tmp/auto-state-*.json
: > "$WORK/dispatches"
ck "unparseable id still launches"  "0" "$(run 1)"
ck "dispatched once"                "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "warns about the missing id" "could not read the session id" "$WORK/out"
ck "set left empty, not invented"   "" "$(jq -r '.fleet_sessions | join(" ")' "$TM")"

# ---- epic scope: the token, the prepared recommendation, and the integration-branch posture ----
# The id-printing claude stub again (case 9 swapped in the unparseable variant).
cat > "$BIN/claude" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "agents" ]; then cat "$WORK/agents.json" 2>/dev/null || echo '[]'; exit 0; fi
if [ "\${1:-}" = "plugin" ]; then cat "$WORK/plugins.json" 2>/dev/null || echo '[{"id":"loop-boundary@alienfast-claude","enabled":true}]'; exit 0; fi
echo "\$@" >> "$WORK/dispatches"
n=\$(( \$(cat "$WORK/seq" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$WORK/seq"
printf 'backgrounded · \033[36mab%06d\033[39m\n' "\$n"
exit 0
EOF
git -C "$REPO" checkout -q nextjs-descope-user
git -C "$REPO" reset -q --hard
rm -f "$REPO"/tmp/auto-state-*.json "$REPO"/tmp/fleet-recommendation-*.json "$REPO"/tmp/fleet-deadline*.json
echo '[]' > "$WORK/agents.json"
M1="$REPO/tmp/fleet-deadline-ep-1.json"
M3="$REPO/tmp/fleet-deadline-ep-3.json"
R1="$REPO/tmp/fleet-recommendation-ep-1.json"

# case 10: an explicit token with no prep — prompt scoped, the epic's own marker records the scope and the LIVE
# membership, the missing integration branch is warned about, the checkout is not moved.
: > "$WORK/dispatches"
ck "token launch exits 0"             "0" "$(run 1 epic:ep-1)"
ck_has "token prompt scoped"          "/loop /auto epic:EP-1" "$WORK/dispatches"
ck "token writes the epic's marker"   "yes" "$([ -s "$M1" ] && echo yes || echo no)"
ck "token writes no team marker"      "no" "$([ -e "$TM" ] && echo yes || echo no)"
ck "token marker scope"               "EP-1" "$(jq -r '.scope' "$M1")"
ck "token members from the live graph" "EP-1 EP-3" "$(jq -r '.members | join(" ")' "$M1")"
ck "token records no branch"          "" "$(jq -r '.branch // empty' "$M1")"
ck_has "scope surfaced"               "Scope: epic EP-1 — 2 non-terminal member(s) across EP" "$WORK/out"
ck_has "missing branch warned"        "no integration branch recorded for epic EP-1" "$WORK/out"
ck "token leaves the checkout alone"  "nextjs-descope-user" "$(git -C "$REPO" branch --show-current)"

# case 11: a bare launch beside an epic recommendation never inherits its scope — the team slug reads only its own
# tmp/fleet-recommendation-team.json, so without a count it stops and with one it launches team-wide; a recommendation whose
# scope does not match its slug (moved by hand) refuses. (2026-09-29: a bare launch four days after prep inherited BF-1826
# from the then-shared file and drained it.) The marker case 10 wrote is untouched throughout.
git -C "$REPO" branch -q epic/ep-1 nextjs-descope-user
jq -n --argjson e "$(date +%s)" '{sessions: 1, team: "EP", generated_epoch: $e, scope: "EP-1", members: ["EP-1","EP-3","EP-9"], branch: "epic/ep-1", base: "nextjs-descope-user"}' > "$R1"
: > "$WORK/dispatches"
ck "bare launch without a team recommendation exits 1" "1" "$(run)"
ck_has "names the team recommendation" "fleet-recommendation-team.json — run /auto-prep first, or pass a count" "$WORK/out"
ck "bare launch dispatched nothing"   "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck "epic marker untouched"            "EP-1 EP-3" "$(jq -r '.members | join(" ")' "$M1")"
: > "$WORK/dispatches"
ck "a count launches team-wide beside the epic recommendation" "0" "$(run 1)"
ck_has "team prompt unscoped"         "/loop /auto" "$WORK/dispatches"
ck_lacks "team prompt carries no epic" "epic:" "$WORK/dispatches"
ck "team marker has no scope"         "" "$(jq -r '.scope // empty' "$TM")"
ck "epic marker still untouched"      "EP-1 EP-3" "$(jq -r '.members | join(" ")' "$M1")"
cp "$R1" "$REPO/tmp/fleet-recommendation-team.json"
: > "$WORK/dispatches"
ck "a mis-scoped recommendation refuses" "1" "$(run 1)"
ck_has "mis-scoped named"             "carries scope 'EP-1' but this launch is team-wide" "$WORK/out"
ck "mis-scoped dispatched nothing"    "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
rm -f "$REPO/tmp/fleet-recommendation-team.json" "$TM"

# case 11a: the typed token reads its own slug's recommendation — count, the membership snapshot, and the branch; the
# checkout is not moved and no checkout-wide config is written.
: > "$WORK/dispatches"
ck "prepared launch exits 0"          "0" "$(run epic:ep-1)"
ck_has "prepared prompt scoped"       "/loop /auto epic:EP-1" "$WORK/dispatches"
ck_has "prepared count announced"     "Using /epic-prep EP-1's recommendation: 1 session(s)" "$WORK/out"
ck_has "prepared scope announced"     "Using /epic-prep's recommendation for epic EP-1" "$WORK/out"
ck "members are the prep snapshot"    "EP-1 EP-3 EP-9" "$(jq -r '.members | join(" ")' "$M1")"
ck "branch recorded"                  "epic/ep-1" "$(jq -r '.branch' "$M1")"
ck "base recorded"                    "nextjs-descope-user" "$(jq -r '.base' "$M1")"
ck "no checkout-wide config written"  "" "$(git -C "$REPO" config --get start.wt-source-branch || true)"
ck "main checkout not moved"          "nextjs-descope-user" "$(git -C "$REPO" branch --show-current)"
ck_has "steering surfaced"            "Sessions fork from and merge into epic/ep-1 by ref (per-issue fork keys; the main checkout stays on nextjs-descope-user)" "$WORK/out"
ck_lacks "no detach"                  "detached" "$WORK/out"

# case 11b: a checkout sitting ON the integration branch launches with a WARN — merges would touch its tree.
git -C "$REPO" checkout -q epic/ep-1
: > "$WORK/dispatches"
ck "on-branch launch exits 0"         "0" "$(run epic:ep-1)"
ck_has "on-branch warned"             "WARN: the main checkout is ON the integration branch 'epic/ep-1'" "$WORK/out"
ck "on-branch still dispatched"       "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck "on-branch checkout not moved"     "epic/ep-1" "$(git -C "$REPO" branch --show-current)"
git -C "$REPO" checkout -q nextjs-descope-user

# case 11c: a leftover checkout-wide key naming the same branch (the retired posture) is noted, not refused.
git -C "$REPO" config start.wt-source-branch epic/ep-1
: > "$WORK/dispatches"
ck "same-branch config exits 0"       "0" "$(run epic:ep-1)"
ck_has "same-branch config noted"     "NOTE: start.wt-source-branch=epic/ep-1 is set (the retired parked-checkout posture)" "$WORK/out"
ck "same-branch config left alone"    "epic/ep-1" "$(git -C "$REPO" config --get start.wt-source-branch)"
ck "same-branch checkout not moved"   "nextjs-descope-user" "$(git -C "$REPO" branch --show-current)"
git -C "$REPO" config --unset start.wt-source-branch

# case 11d: a fractional generated_epoch (a python time.time() writer) still announces the count and the staleness WARN.
cp "$R1" "$WORK/rec.keep"
jq --argjson e "$(( $(date +%s) - 2*86400 ))" '.generated_epoch = $e + 0.412131' "$WORK/rec.keep" > "$R1"
: > "$WORK/dispatches"
ck "fractional epoch exits 0"         "0" "$(run epic:ep-1)"
ck_lacks "fractional epoch no bash error" "syntax error" "$WORK/out"
ck_has "fractional epoch count announced" "Using /epic-prep EP-1's recommendation: 1 session(s)" "$WORK/out"
ck_has "fractional epoch staleness warned" "WARN: that recommendation is 48h old" "$WORK/out"
mv "$WORK/rec.keep" "$R1"

# case 11e: `team` is no longer a token — a bare launch IS the team fleet — so it reads as an unparseable duration.
: > "$WORK/dispatches"
ck "team token refuses"               "1" "$(run 1 team)"
ck_has "team token named"             "cannot parse duration 'team'" "$WORK/out"
ck "team token dispatched nothing"    "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# case 12: another epic's token launches that epic's own fleet — live membership, no branch (no prep for it), and the
# EP-1 marker is not touched.
cp "$M1" "$WORK/m1.before"
: > "$WORK/dispatches"
ck "second epic exits 0"              "0" "$(run 1 epic:EP-3)"
ck_has "second epic prompt"           "/loop /auto epic:EP-3" "$WORK/dispatches"
ck "second epic members live"         "EP-3" "$(jq -r '.members | join(" ")' "$M3")"
ck "second epic records no branch"    "" "$(jq -r '.branch // empty' "$M3")"
ck "first epic's marker untouched"    "same" "$(cmp -s "$WORK/m1.before" "$M1" && echo same || echo changed)"

# case 13: an invalid scope refuses before any dispatch or write — the live marker survives.
printf '{"deadline_epoch":9999999999,"deadline":"later","count":3}\n' > "$REPO/tmp/fleet-deadline-ep-2.json"
: > "$WORK/dispatches"
ck "non-epic scope exits 1"           "1" "$(run 1 epic:EP-2)"
ck "non-epic scope dispatches nothing" "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "non-epic scope names the label" "does not carry the 'epic' label" "$WORK/out"
ck_has "non-epic scope says nothing ran" "nothing was dispatched" "$WORK/out"
ck "live marker survives a scope refusal" "9999999999" "$(jq -r '.deadline_epoch' "$REPO/tmp/fleet-deadline-ep-2.json")"
ck "missing scope exits 1"            "1" "$(run 1 epic:EP-404)"
ck "malformed token exits 1"          "1" "$(run 1 epic:nope)"
ck "two tokens exit 1"                "1" "$(run 1 epic:EP-1 epic:EP-3)"
rm -f "$REPO/tmp/fleet-deadline-ep-2.json"

# case 14: a prepared branch that no longer exists, or a foreign source-branch config, refuses.
jq '.branch = "epic/gone"' "$R1" > "$WORK/rec.tmp" && mv "$WORK/rec.tmp" "$R1"
: > "$WORK/dispatches"
ck "missing branch exits 1"           "1" "$(run epic:ep-1)"
ck_has "missing branch named"         "integration branch 'epic/gone' but no such local branch" "$WORK/out"
jq '.branch = "epic/ep-1"' "$R1" > "$WORK/rec.tmp" && mv "$WORK/rec.tmp" "$R1"
git -C "$REPO" config start.wt-source-branch nextjs-descope-user
ck "foreign source-branch config exits 1" "1" "$(run epic:ep-1)"
ck_has "foreign config named"         "start.wt-source-branch is 'nextjs-descope-user'" "$WORK/out"
ck "nothing dispatched across the refusals" "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck "checkout untouched by the refusals" "nextjs-descope-user" "$(git -C "$REPO" branch --show-current)"
git -C "$REPO" config --unset start.wt-source-branch

# case 15: a FLEET_PROMPT override that drops the scope launches as typed, with a WARN.
: > "$WORK/dispatches"
ck "prompt override exits 0"          "0" "$(FLEET_PROMPT='/loop /auto EP' run 1 epic:EP-3)"
ck_has "override dispatched as typed" "/loop /auto EP" "$WORK/dispatches"
ck_has "override warned"              "does not carry epic:EP-3" "$WORK/out"

# case 16: a /fleet-sequence running alongside is discrete from the fleet — the launch proceeds with a NOTE,
# and the ledger expiry leaves the sequence's child sessions alone: its runner re-reads a child's ledger
# across a poll after the child has ended (unlisted in the registry by then), and a launch landing between
# the two reads would otherwise clear it and fail the sequence. A crashed sequence (marker `running`, pid
# gone) protects nothing. The scope token keeps the launch on the checkout's own branch, as in case 15.
rm -f "$REPO"/tmp/auto-state-*.json
dead=$(sh -c 'echo $$')
printf '{"status":"done","queue":["SQ-7"],"runner_pid":%s}\n' "$$" > "$REPO/tmp/fleet-sequence-sq-7.json"
printf '{"status":"running","queue":["SQ-1","SQ-2"],"runner_pid":%s,"issues":{"SQ-1":{"session":"cafe0002"}}}\n' "$$" > "$REPO/tmp/fleet-sequence-sq-1.json"
echo '{"status":"active","mode":"single","shipped":["SQ-1"]}' > "$REPO/tmp/auto-state-cafe0002.json"
echo '{"status":"active","shipped":["XX-9"]}' > "$REPO/tmp/auto-state-dead0002.json"
echo '[]' > "$WORK/agents.json"
: > "$WORK/dispatches"
ck "running sequence does not block"     "0" "$(run 1 epic:EP-3)"
ck "launch alongside dispatched"         "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "running sequence noted"          "NOTE: a /fleet-sequence is running alongside (SQ-1 → SQ-2)" "$WORK/out"
ck "sequence child's ledger kept"        "yes" "$([ -f "$REPO/tmp/auto-state-cafe0002.json" ] && echo yes || echo no)"
ck "unrelated dead ledger still cleared" "no" "$([ -f "$REPO/tmp/auto-state-dead0002.json" ] && echo yes || echo no)"
printf '{"status":"running","queue":["SQ-1"],"runner_pid":%s,"issues":{"SQ-1":{"session":"cafe0002"}}}\n' "$dead" > "$REPO/tmp/fleet-sequence-sq-1.json"
ck "crashed sequence launches too"       "0" "$(run 1 epic:EP-3)"
ck_lacks "crashed sequence not noted"    "running alongside" "$WORK/out"
ck "crashed sequence protects no ledger" "no" "$([ -f "$REPO/tmp/auto-state-cafe0002.json" ] && echo yes || echo no)"
rm -f "$REPO/tmp/fleet-sequence-sq-1.json" "$REPO/tmp/fleet-sequence-sq-7.json" "$REPO"/tmp/auto-state-*.json
# A solo drain alongside is the collision `solo` exists to prevent: still the operator's call, but a WARN and not the
# sequence NOTE — and its child's ledger is kept the same way.
printf '{"status":"running","drain":true,"queue":["SQ-3"],"runner_pid":%s,"issues":{"SQ-3":{"session":"cafe0003"}}}\n' "$$" > "$REPO/tmp/fleet-sequence-solo.json"
echo '{"status":"active","mode":"single","shipped":["SQ-3"]}' > "$REPO/tmp/auto-state-cafe0003.json"
: > "$WORK/dispatches"
ck "running solo drain does not block"   "0" "$(run 1 epic:EP-3)"
ck "launch beside a drain dispatched"    "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "running solo drain warned"       "WARN: a solo drain (/fleet-solo) is running in this checkout" "$WORK/out"
ck_lacks "and not noted as a sequence"   "NOTE: a /fleet-sequence is running alongside" "$WORK/out"
ck "the drain child's ledger is kept"    "yes" "$([ -f "$REPO/tmp/auto-state-cafe0003.json" ] && echo yes || echo no)"
rm -f "$REPO/tmp/fleet-sequence-solo.json" "$REPO"/tmp/auto-state-*.json

# case 17: the `backlog` token (keeper ruling 2026-10-01) rides the prompt — composing with an epic scope —
# and the marker records it for the observers; a launch without it records nothing, and a FLEET_PROMPT
# override that drops it is warned about like a dropped scope. No recommendation on disk for either slug.
rm -f "$REPO"/tmp/fleet-recommendation-*.json
: > "$WORK/dispatches"
ck "backlog launch exits 0"               "0" "$(run 1 backlog)"
ck_has "backlog prompt"                   "/loop /auto backlog" "$WORK/dispatches"
ck "backlog marker"                       "true" "$(jq -r '.backlog' "$TM")"
ck_has "backlog announced"                "Backlog fallback: on" "$WORK/out"
: > "$WORK/dispatches"
ck "backlog with epic exits 0"            "0" "$(run 1 epic:EP-3 BACKLOG)"
ck_has "backlog composes with epic"       "/loop /auto epic:EP-3 backlog" "$WORK/dispatches"
ck "backlog with epic marker"             "EP-3 true" "$(jq -r '"\(.scope) \(.backlog)"' "$M3")"
: > "$WORK/dispatches"
ck "plain launch exits 0"                 "0" "$(run 1)"
ck "plain launch records no backlog"      "" "$(jq -r '.backlog // empty' "$TM")"
ck_lacks "plain prompt carries no backlog" "backlog" "$WORK/dispatches"
ck "override without backlog exits 0"     "0" "$(FLEET_PROMPT='/loop /auto EP' run 1 backlog)"
ck_has "override without backlog warned"  "does not carry backlog" "$WORK/out"
# An epic scope implies the token (keeper ruling 2026-10-23): the prompt, the marker and the announcement all carry it, and a
# FLEET_PROMPT that keeps the scope but drops the word is not warned about — next-candidates.sh --root opens the fallback itself.
: > "$WORK/dispatches"
ck "epic launch exits 0"                    "0" "$(run 1 epic:EP-3)"
ck_has "epic implies backlog in the prompt" "/loop /auto epic:EP-3 backlog" "$WORK/dispatches"
ck "epic implies backlog in the marker"     "EP-3 true" "$(jq -r '"\(.scope) \(.backlog)"' "$M3")"
ck_has "epic fallback announced as scoped"  "Backlog fallback: on (epic scope)" "$WORK/out"
ck "epic override without the word exits 0" "0" "$(FLEET_PROMPT='/loop /auto epic:EP-3' run 1 epic:EP-3)"
ck_lacks "epic override without the word not warned" "does not carry backlog" "$WORK/out"

# ---- retiring sessions: a relaunch over a wound-down marker must not hand its stragglers the new deadline ----
# 2026-10-10: two leg-1 sessions finishing their last issues were carried into a 19h marker, ran beside the three new sessions
# (5 against the cap of 3), and one kept picking Backlog under its own leg-1 token. Fixtures are snapshots of live feeds: the
# registry rows are the real working-session shape (status busy, pid) from fixtures/auto-stall-watch-agents-2026-10-10.json
# (the live registry now lists those sessions only as the stopped rows `claude stop` leaves behind); the ledgers keep the real
# key set of tmp/auto-state-b2bb1003.json (`backlog: true`) and tmp/auto-state-3b566c2a.json (no backlog key), the marker the key
# set of the live marker.
FX="$(cd "$(dirname "$SCRIPT")" && pwd)/fixtures/auto-stall-watch-agents-2026-10-10.json"
live_rows() { jq -c '[.[] | select(.id as $i | $ARGS.positional | index($i))]' --args "$@" < "$FX" > "$WORK/agents.json"; }
ledger_bl='{"pid":20493,"pidStart":"Fri Oct 9 14:47:04 2026","mode":"loop","backlog":true,"status":"active","reason":"","shipped":["XX-1"],"canceled":[],"skipped":[],"failed":[],"consecutiveFailures":0,"reviewBlocks":0}'
ledger_pl='{"pid":20493,"pidStart":"Fri Oct 9 14:47:04 2026","mode":"loop","status":"active","reason":"","shipped":["XX-2"],"canceled":[],"skipped":[],"failed":[],"consecutiveFailures":0,"reviewBlocks":0}'
old_marker() { # <deadline_epoch | none> [jq filter applied on top]
  jq -n --arg d "$1" '{count: 3, launch_epoch: 1791601120, fleet_sessions: ["1492b0e1","1cc250ad","3b566c2a","8c16860d","b2bb1003"]}
    + (if $d == "none" then {} else {deadline_epoch: ($d | tonumber), deadline: "2026-10-11 06:09 CDT"} end)' \
    | jq "${2:-.}" > "$TM"
}
retire_setup() { # ledger-for-b2bb1003 ledger-for-8c16860d
  rm -f "$REPO"/tmp/auto-state-*.json "$REPO"/tmp/fleet-recommendation-*.json "$REPO"/tmp/fleet-deadline*.json
  printf '%s\n' "$1" > "$REPO/tmp/auto-state-b2bb1003.json"
  printf '%s\n' "$2" > "$REPO/tmp/auto-state-8c16860d.json"
  live_rows b2bb1003 8c16860d
  : > "$WORK/dispatches"
}
rkeys() { jq -r '(.retiring // []) | sort | join(" ")' "$TM"; }
past=$(( $(date +%s) - 3600 )); ahead=$(( $(date +%s) + 3600 ))

# case 18: a passed deadline retires every carried session; they stay in fleet_sessions, and none of the active-session
# warnings fire for them (0 non-retiring carried + 3 new is at the cap, not over it). The wound-down run is archived under
# its launch epoch with its full session set, so /fleet-retro can still measure it.
retire_setup "$ledger_bl" "$ledger_bl"; old_marker "$past"
ck "passed deadline: launch exits 0"          "0" "$(run 3 19h)"
ck "passed deadline: both carried retire"     "8c16860d b2bb1003" "$(rkeys)"
ck "passed deadline: still in fleet_sessions" "8c16860d b2bb1003" "$(jq -r '.fleet_sessions | map(select(startswith("8c") or startswith("b2"))) | sort | join(" ")' "$TM")"
ck "passed deadline: new sessions recorded"   "3" "$(jq -r '[.fleet_sessions[] | select(startswith("ab"))] | length' "$TM")"
ck "passed deadline: new deadline in force"   "true" "$(jq -r '.deadline_epoch > now' "$TM")"
ck "passed deadline: ended run archived"      "1492b0e1 1cc250ad 3b566c2a 8c16860d b2bb1003" "$(jq -r '.fleet_sessions | join(" ")' "$REPO/tmp/fleet-deadline-team.1791601120.json")"
ck_has "passed deadline: archive reported"    "Kept un-retro'd fleet(s)" "$WORK/out"
ck_has "retiring named"                       "Retiring session(s): 8c16860d b2bb1003 — carried from a marker that was winding down; each finishes its in-flight issue, then stops picking" "$WORK/out"
ck_lacks "retiring: no concurrency line"      "Concurrency:" "$WORK/out"
ck_lacks "retiring: no cap warning"           "over the cap of" "$WORK/out"
ck_lacks "retiring: no backlog warning"       "carried session" "$WORK/out"

# case 18a: `stopped: true` retires on its own, even with the deadline still ahead.
retire_setup "$ledger_pl" "$ledger_pl"; old_marker "$ahead" '. + {stopped: true}'
ck "stopped marker: launch exits 0"           "0" "$(run 3 19h)"
ck "stopped marker: both carried retire"      "8c16860d b2bb1003" "$(rkeys)"

# case 18b: a deadline still ahead, or none at all, is a genuine mid-fleet top-up — nobody retires, everyone runs to the new deadline.
retire_setup "$ledger_pl" "$ledger_pl"; old_marker "$ahead"
ck "future deadline: launch exits 0"          "0" "$(run 1 19h)"
ck "future deadline: nobody retires"          "" "$(rkeys)"
ck "future deadline: no retiring field"       "false" "$(jq 'has("retiring")' "$TM")"
ck "future deadline: carried kept"            "8c16860d b2bb1003" "$(jq -r '.fleet_sessions | map(select(startswith("8c") or startswith("b2"))) | sort | join(" ")' "$TM")"
ck "future deadline: dead members kept too"   "1492b0e1 1cc250ad 3b566c2a" "$(jq -r '.fleet_sessions | map(select(startswith("1") or startswith("3"))) | sort | join(" ")' "$TM")"
ck "future deadline: a top-up archives nothing" "no" "$(ls "$REPO"/tmp/fleet-deadline-team.*.json >/dev/null 2>&1 && echo yes || echo no)"
ck_lacks "future deadline: nothing retiring"  "Retiring session(s)" "$WORK/out"
retire_setup "$ledger_pl" "$ledger_pl"; old_marker none
ck "no deadline: launch exits 0"              "0" "$(run 1 19h)"
ck "no deadline: nobody retires"              "" "$(rkeys)"

# case 18c: a session an earlier relaunch retired stays retired through the next top-up, whatever the marker's deadline now says.
retire_setup "$ledger_pl" "$ledger_pl"; old_marker "$ahead" '. + {retiring: ["b2bb1003"]}'
ck "prior retiring: launch exits 0"           "0" "$(run 1 19h)"
ck "prior retiring: only the listed stays"    "b2bb1003" "$(rkeys)"

# case 18d: a member with no ledger is carried only while its launch is live (still in preflight). Under a passed deadline it has
# finished — the registry listing it is a re-claimed transcript, which must not join the new set as a retiring phantom.
retire_setup "$ledger_pl" "$ledger_pl"; rm -f "$REPO"/tmp/auto-state-*.json; old_marker "$past"
ck "ledger-less, wound down: launch exits 0"  "0" "$(run 3 19h)"
ck "ledger-less, wound down: none carried"    "" "$(jq -r '.fleet_sessions | map(select(startswith("8c") or startswith("b2"))) | join(" ")' "$TM")"
ck "ledger-less, wound down: no retiring"     "false" "$(jq 'has("retiring")' "$TM")"
ck_lacks "ledger-less, wound down: silent"    "Retiring session(s)" "$WORK/out"
retire_setup "$ledger_pl" "$ledger_pl"; rm -f "$REPO"/tmp/auto-state-*.json; old_marker "$ahead"
ck "ledger-less, live: launch exits 0"        "0" "$(run 1 19h)"
ck "ledger-less, live: preflight carried"     "8c16860d b2bb1003" "$(jq -r '.fleet_sessions | map(select(startswith("8c") or startswith("b2"))) | sort | join(" ")' "$TM")"

# case 19: the cap — 2 carried + 3 new warns, 1 carried + 2 new is exactly at it, 0 carried + 3 new is silent.
retire_setup "$ledger_pl" "$ledger_pl"; old_marker "$ahead"
ck "cap: 2+3 launch exits 0"                  "0" "$(run 3 19h)"
ck_has "cap: total printed"                   "Concurrency: 2 carried session(s) + 3 new = 5 running against the cap of 3" "$WORK/out"
ck_has "cap: 2+3 warned"                      "WARN: 5 non-retiring sessions will run, over the cap of 3" "$WORK/out"
ck_has "cap: warning names the carried"       "stop the carried session(s) (8c16860d b2bb1003)" "$WORK/out"
retire_setup "$ledger_pl" "$ledger_pl"; old_marker "$ahead"; live_rows b2bb1003
ck "cap: 1+2 launch exits 0"                  "0" "$(run 2 19h)"
ck_has "cap: 1+2 printed"                     "Concurrency: 1 carried session(s) + 2 new = 3" "$WORK/out"
ck_lacks "cap: 1+2 is at the cap, silent"     "over the cap of" "$WORK/out"
retire_setup "$ledger_pl" "$ledger_pl"; echo '[]' > "$WORK/agents.json"
ck "cap: 0+3 launch exits 0"                  "0" "$(run 3 19h)"
ck_lacks "cap: 0+3 silent"                    "over the cap of" "$WORK/out"

# case 20: a carried session's backlog mode against this launch's — both mismatches warn, a match is silent.
retire_setup "$ledger_bl" "$ledger_pl"; old_marker "$ahead"
ck "backlog: plain launch exits 0"            "0" "$(run 1 19h)"
ck_has "backlog: forward mismatch warned"     "WARN: carried session b2bb1003 runs with backlog: true (its own token from an earlier launch) and keeps picking Backlog under it — this launch spends on Backlog anyway; stop that session if no Backlog spend is wanted" "$WORK/out"
ck_lacks "backlog: plain session silent"      "carried session 8c16860d" "$WORK/out"
retire_setup "$ledger_bl" "$ledger_pl"; old_marker "$ahead"
ck "backlog: backlog launch exits 0"          "0" "$(run 1 19h backlog)"
ck_has "backlog: reverse mismatch warned"     "WARN: carried session 8c16860d has no backlog token and will hold on the Planned column while this launch's sessions take Backlog" "$WORK/out"
ck_lacks "backlog: matching session silent"   "carried session b2bb1003" "$WORK/out"
retire_setup "$ledger_bl" "$ledger_pl"; old_marker "$past"
ck "backlog: retiring launch exits 0"         "0" "$(run 1 19h)"
ck_lacks "backlog: a retiring session is not warned about" "carried session" "$WORK/out"

# ---- concurrent fleets: a launch touches only its own slug's marker and counts the other fleets' live sessions ----
# A team launch beside a running epic fleet (ep-1, one live session b2bb1003 whose ledger is scoped to it, one dead member):
# the cap line adds the live session, the epic marker is byte-identical afterwards, and neither of its ledgers is this
# launch's to clear or carry.
retire_setup "$ledger_pl" "$ledger_pl"; rm -f "$REPO"/tmp/auto-state-*.json
jq -n --argjson d "$ahead" '{count: 1, launch_epoch: 1791601120, fleet_sessions: ["b2bb1003","dead0004"], scope: "EP-1", members: ["EP-1"], deadline_epoch: $d}' > "$M1"
printf '%s\n' "$ledger_pl" | jq '. + {scope: "EP-1"}' > "$REPO/tmp/auto-state-b2bb1003.json"
echo '{"status":"active","mode":"loop","scope":"EP-1","shipped":["XX-8"]}' > "$REPO/tmp/auto-state-dead0004.json"
live_rows b2bb1003
cp "$M1" "$WORK/m1.before"
ck "beside an epic fleet: team launch exits 0"   "0" "$(run 1 19h)"
ck_has "beside: other fleet counted"            "Concurrency: 0 carried session(s) + 1 in other fleet(s) (ep-1) + 1 new = 2 running against the cap of 3" "$WORK/out"
ck_lacks "beside: under the cap, silent"        "over the cap of" "$WORK/out"
ck "beside: epic marker untouched"              "same" "$(cmp -s "$WORK/m1.before" "$M1" && echo same || echo changed)"
ck "beside: team marker carries only its own"   "1" "$(jq -r '.fleet_sessions | length' "$TM")"
ck "beside: the other fleet's live ledger kept" "yes" "$([ -f "$REPO/tmp/auto-state-b2bb1003.json" ] && echo yes || echo no)"
ck "beside: the other fleet's dead member kept" "yes" "$([ -f "$REPO/tmp/auto-state-dead0004.json" ] && echo yes || echo no)"
ck_lacks "beside: nothing cleared"              "Cleared prior-run ledger" "$WORK/out"
: > "$WORK/dispatches"
ck "beside: over the cap launches"              "0" "$(run 3 19h)"
ck_has "beside: over the cap warned"            "WARN: 4 non-retiring sessions will run, over the cap of 3" "$WORK/out"
ck_has "beside: remedy names the other fleet"   "wind down another fleet (/fleet-stop epic:<ID> | team)" "$WORK/out"
# A live loop ledger scoped to the other fleet but listed by no marker (its launch predates the marker, or an interactive
# /loop /auto epic:EP-1 beside it) joins neither this launch's set nor its clearing.
rm -f "$M1"
: > "$WORK/dispatches"
ck "foreign-scope loop ledger: launch exits 0"  "0" "$(run 1 19h)"
ck "foreign-scope loop ledger: not carried"     "" "$(jq -r '.fleet_sessions | map(select(startswith("b2"))) | join(" ")' "$TM")"
ck "foreign-scope loop ledger: kept"            "yes" "$([ -f "$REPO/tmp/auto-state-b2bb1003.json" ] && echo yes || echo no)"

# ---- expiry: an ended fleet the history names is expired; one it does not name is kept; a same-slug relaunch archives ----
rm -f "$REPO"/tmp/auto-state-*.json "$REPO"/tmp/fleet-deadline*.json; echo '[]' > "$WORK/agents.json"
HIST="$REPO/tmp/fleet-metrics-history.jsonl"
jq -n '{count: 1, launch_epoch: 1700000000, fleet_sessions: ["dead0009"], scope: "EP-2", members: ["EP-2"]}' > "$REPO/tmp/fleet-deadline-ep-2.json"
jq -n '{count: 1, launch_epoch: 1700000100, fleet_sessions: ["dead0010"], scope: "EP-3", members: ["EP-3"]}' > "$M3"
jq -n '{count: 1, launch_epoch: 1700000200, fleet_sessions: ["dead0011"]}' > "$TM"
for k in dead0009 dead0010 dead0011 dead0012; do echo '{"status":"drained","mode":"loop","shipped":["XX-1"]}' > "$REPO/tmp/auto-state-$k.json"; done
# session_set is the comma-joined string fleet-metrics.py writes, never an array (lib/fleet-markers.sh reads only that shape).
echo '{"session_set":"dead0009","shipped":1}' > "$HIST"
: > "$WORK/dispatches"
ck "expiry: launch exits 0"                      "0" "$(run 1)"
ck "expiry: retro'd fleet's marker gone"         "no" "$([ -e "$REPO/tmp/fleet-deadline-ep-2.json" ] && echo yes || echo no)"
ck "expiry: retro'd fleet's ledger gone"         "no" "$([ -e "$REPO/tmp/auto-state-dead0009.json" ] && echo yes || echo no)"
ck_has "expiry: expiry reported"                 "Expired retro'd fleet(s)" "$WORK/out"
ck_has "expiry: names the expired slug"          "  ep-2 (launched" "$WORK/out"
ck "expiry: un-retro'd fleet's marker kept"      "yes" "$([ -e "$M3" ] && echo yes || echo no)"
ck "expiry: un-retro'd fleet's ledger kept"      "yes" "$([ -e "$REPO/tmp/auto-state-dead0010.json" ] && echo yes || echo no)"
ck_has "expiry: kept reported"                   "Kept un-retro'd fleet(s)" "$WORK/out"
ck_has "expiry: names the kept slug"             "  ep-3 (launched" "$WORK/out"
ck "expiry: own slug's ended run archived"       "yes" "$([ -e "$REPO/tmp/fleet-deadline-team.1700000200.json" ] && echo yes || echo no)"
ck "expiry: archive keeps its session set"       "dead0011" "$(jq -r '.fleet_sessions | join(" ")' "$REPO/tmp/fleet-deadline-team.1700000200.json")"
ck "expiry: archived fleet's ledger kept"        "yes" "$([ -e "$REPO/tmp/auto-state-dead0011.json" ] && echo yes || echo no)"
ck "expiry: new run lists only its own session"  "1" "$(jq -r '.fleet_sessions | length' "$TM")"
ck "expiry: unlisted dead ledger cleared"        "no" "$([ -e "$REPO/tmp/auto-state-dead0012.json" ] && echo yes || echo no)"
ck_has "expiry: clearing names it"               "Cleared prior-run ledger(s): dead0012" "$WORK/out"
# Once the archived run is retro'd, the next launch expires it with its ledger; the un-retro'd sibling stays.
echo '{"session_set":"dead0011","shipped":1}' >> "$HIST"
: > "$WORK/dispatches"
ck "expiry: relaunch exits 0"                    "0" "$(run 1)"
ck "expiry: retro'd archive gone"                "no" "$([ -e "$REPO/tmp/fleet-deadline-team.1700000200.json" ] && echo yes || echo no)"
ck "expiry: its ledger gone"                     "no" "$([ -e "$REPO/tmp/auto-state-dead0011.json" ] && echo yes || echo no)"
ck "expiry: the un-retro'd sibling still kept"   "yes" "$([ -e "$M3" ] && echo yes || echo no)"
rm -f "$HIST" "$REPO"/tmp/fleet-deadline*.json "$REPO"/tmp/auto-state-*.json
echo '[]' > "$WORK/agents.json"

# ---- tooling freshness: a stale ~/.claude refuses before anything is written or dispatched ----
# The prior-run ledger is the write the refusal must precede: the registry is empty, so a launch that got past the
# check would clear it.
stale_setup() {
  rm -f "$REPO"/tmp/fleet-deadline*.json "$REPO"/tmp/auto-state-*.json
  echo '{"status":"active","shipped":["XX-7"]}' > "$REPO/tmp/auto-state-dead0003.json"
  echo '[]' > "$WORK/agents.json"
  : > "$WORK/dispatches"
}
claude_fresh
claude_upstream "hooks: recover a lost wakeup" hooks/auto-rewake.sh
stale_setup
ck "stale tooling exits 4"               "4" "$(run 1)"
ck_has "stale tooling named"             "TOOLING-STALE: ~/.claude is 1 commit behind origin/main, including:" "$WORK/out"
ck_has "stale commit listed"             "hooks: recover a lost wakeup" "$WORK/out"
ck_has "stale says nothing ran"          "Nothing was dispatched or written. Run /update and re-launch, or re-run with 'stale-ok'" "$WORK/out"
ck "stale dispatched nothing"            "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck "stale wrote no marker"               "no" "$([ -e "$TM" ] && echo yes || echo no)"
ck "stale cleared no ledger"             "yes" "$([ -f "$REPO/tmp/auto-state-dead0003.json" ] && echo yes || echo no)"

stale_setup
ck "stale-ok exits 0"                    "0" "$(run 1 STALE-OK)"
ck "stale-ok dispatched"                 "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "stale-ok warned"                 "WARN: launching on the stale ~/.claude above (stale-ok)" "$WORK/out"
ck_lacks "stale-ok prompt untouched"     "stale" "$WORK/dispatches"

claude_fresh
claude_upstream "docs: readme" README.md
stale_setup
ck "docs-only behind exits 0"            "0" "$(run 1)"
ck_has "docs-only behind noted"          "NOTE: ~/.claude is 1 commit behind origin/main, none in a file sessions load — launching" "$WORK/out"
ck "docs-only behind dispatched"         "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

claude_fresh
stale_setup
ck "current tooling exits 0"             "0" "$(run 1)"
ck_lacks "current tooling silent"        "~/.claude" "$WORK/out"
ck "current tooling dispatched"          "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

git -C "$CLAUDE_FRESHNESS_DIR" remote set-url origin "$WORK/no-such-origin.git"
stale_setup
ck "unreachable origin exits 0"          "0" "$(run 1)"
ck_has "unreachable origin noted"        "NOTE: could not check ~/.claude freshness (fetch failed) — launching" "$WORK/out"
ck "unreachable origin dispatched"       "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

claude_fresh
echo '{"outputStyle":"local"}' >> "$CLAUDE_FRESHNESS_DIR/settings.json"
claude_upstream "settings: register a hook" settings.json
stale_setup
ck "settings clash exits 4"              "4" "$(run 1)"
ck_has "settings clash names the pull"   "the ~/.claude pull will refuse (settings.json modified locally) — run /keeper first" "$WORK/out"
ck "settings clash dispatched nothing"   "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# A fetch that hangs is killed at its limit and the launch proceeds; the stub hangs on `fetch` alone. The bound is the
# hang itself, not an allowance on top of the 1s limit: a launch that returns before the fetch would have was not waiting
# on it, however slowly a loaded machine counts the limit out (2026-11-11, load average near 258: a fixed 5s failed).
HANG=127
mkdir -p "$WORK/hangbin"
cat > "$WORK/hangbin/git" <<STUB_GIT
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" = "fetch" ] && exec sleep $HANG; done
exec "$(command -v git)" "\$@"
STUB_GIT
chmod +x "$WORK/hangbin/git"
claude_fresh
claude_upstream "hooks: unseen behind a hung fetch" hooks/auto-rewake.sh
stale_setup
start=$SECONDS
ck "hung fetch launch exits 0"           "0" "$(PATH="$WORK/hangbin:$PATH" CLAUDE_FRESHNESS_TIMEOUT=1 run 1)"
ck "hung fetch bounded by the watchdog"  "yes" "$([ $(( SECONDS - start )) -lt "$HANG" ] && echo yes || echo "no ($(( SECONDS - start ))s)")"
ck_has "hung fetch noted"                "NOTE: could not check ~/.claude freshness (fetch failed) — launching" "$WORK/out"
ck "hung fetch dispatched"               "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# ---- loop-boundary guard: no cap by default; refuse without the mod; an explicit cap softens the refusal to a WARN ----
claude_fresh
: > "$WORK/dispatches"
ck "no-cap launch exits 0"           "0" "$(run 1)"
ck "no-cap launch dispatched"        "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_lacks "no default autocompact"    "--autocompact" "$WORK/dispatches"
echo '[{"id":"effort-phase@alienfast-claude","enabled":true}]' > "$WORK/plugins.json"
: > "$WORK/dispatches"
ck "missing mod exits 5"             "5" "$(run 1)"
ck "missing mod dispatches nothing"  "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "missing mod names install"   "claude plugin install loop-boundary@alienfast-claude" "$WORK/out"
ck_has "missing mod says nothing ran" "Nothing was dispatched or written." "$WORK/out"
: > "$WORK/dispatches"
ck "explicit cap launches"           "0" "$(run 1 -- --autocompact 700000)"
ck_has "explicit cap warns"          "WARN: launching without the loop-boundary mod" "$WORK/out"
ck_has "explicit cap passes through" "--autocompact 700000" "$WORK/dispatches"
rm -f "$WORK/plugins.json"

# ---- the weekly readout: never silent, never blocking ----
# Read from the rate-limits mod's file under HOME. With no file and no mod (the stub registry lists loop-boundary only) the line
# says both; a reading past 70% warns when the reset falls after the deadline or the launch has none, and only notes when the
# reset falls inside a dated run; below 70% it is the reading alone. Each shape launches.
: > "$WORK/dispatches"
ck "weekly: no file launches"           "0" "$(run 1)"
ck_has "weekly: no file explained"      "Rate limits: no reading (" "$WORK/out"
ck_has "weekly: no file names the fix"  "rate-limits@alienfast-claude is not enabled on this machine" "$WORK/out"
mkdir -p "$WORK/home/.claude/local"
iso_at() { date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
reading() { # <percent> <resets-epoch>
  printf '{"measured_at":"%s","session":"s","windows":[{"kind":"five_hour","percentUsed":12.5},{"kind":"seven_day","percentUsed":%s,"resetsAt":"%s"}]}\n' \
    "$(iso_at "$(date +%s)")" "$1" "$(iso_at "$2")" > "$WORK/home/.claude/local/rate-limits.json"
}
far=$(( $(date +%s) + 3 * 86400 ))
reading 71 "$far"
ck "weekly: reading launches"           "0" "$(run 1)"
ck_has "weekly: reading printed"        "Weekly (seven_day): 71% used, resets $(iso_at "$far"), measured 0m ago" "$WORK/out"
ck_has "burst: reading printed"         "Burst (five_hour): 12.5% used, resets unknown, measured 0m ago" "$WORK/out"
ck_lacks "burst: low says nothing more" "the 5h window" "$WORK/out"
ck_has "weekly: undated past 70 warns"  "WARN: the weekly window is 71% used" "$WORK/out"
ck "weekly: dated, reset after, launches" "0" "$(run 1 5h)"
ck_has "weekly: reset after deadline warns" "WARN: the weekly window is 71% used" "$WORK/out"
reading 71 $(( $(date +%s) + 3600 ))
ck "weekly: dated, reset inside, launches" "0" "$(run 1 5h)"
ck_has "weekly: reset inside run notes"  "NOTE: the weekly window is 71% used but resets before this fleet's deadline" "$WORK/out"
ck_lacks "weekly: reset inside run no warn" "WARN: the weekly window" "$WORK/out"
reading 30 "$far"
ck "weekly: low launches"                "0" "$(run 1)"
ck_has "weekly: low printed"             "Weekly (seven_day): 30% used" "$WORK/out"
ck_lacks "weekly: low says nothing more" "the weekly window is" "$WORK/out"
printf '{"measured_at":"%s","session":"s","windows":[{"kind":"five_hour","percentUsed":1}]}\n' "$(iso_at "$(date +%s)")" > "$WORK/home/.claude/local/rate-limits.json"
ck "weekly: no seven_day launches"       "0" "$(run 1)"
ck_has "weekly: no seven_day explained"  "Weekly: no reading (the last measurement in" "$WORK/out"
# ---- the burst readout: over fleet-headroom.sh's reserve, the launch says every session parks at its first pick ----
burst() { # <percent> <resets-epoch>
  printf '{"measured_at":"%s","session":"s","windows":[{"kind":"five_hour","percentUsed":%s,"resetsAt":"%s"},{"kind":"seven_day","percentUsed":30,"resetsAt":"%s"}]}\n' \
    "$(iso_at "$(date +%s)")" "$1" "$(iso_at "$2")" "$(iso_at "$far")" > "$WORK/home/.claude/local/rate-limits.json"
}
soon=$(( $(date +%s) + 7200 ))
burst 90 "$soon"
ck "burst: over the reserve launches"    "0" "$(run 1)"
ck_has "burst: over the reserve printed" "Burst (five_hour): 90% used, resets $(iso_at "$soon"), measured 0m ago" "$WORK/out"
ck_has "burst: over the reserve warns"   "WARN: the 5h window is 90% used — over fleet-headroom.sh's reserve, so every session parks at its first pick until the reset at $(iso_at "$soon")" "$WORK/out"
burst 90 $(( $(date +%s) + 600 ))
ck "burst: reset imminent launches"      "0" "$(run 1)"
ck_has "burst: reset imminent notes"     "NOTE: the 5h window is 90% used but resets in" "$WORK/out"
ck_lacks "burst: reset imminent no warn" "WARN: the 5h window" "$WORK/out"
burst 90 $(( $(date +%s) - 60 ))
ck "burst: reset passed launches"        "0" "$(run 1)"
ck_has "burst: reset passed notes"       "NOTE: the 5h window read 90% used, but that reading predates its reset" "$WORK/out"
ck_lacks "burst: reset passed no warn"   "WARN: the 5h window" "$WORK/out"
echo 'not json' > "$WORK/home/.claude/local/rate-limits.json"
ck "weekly: unreadable launches"         "0" "$(run 1)"
ck_has "weekly: unreadable explained"    "is not readable JSON)" "$WORK/out"

# ---- the cap: 3 per account with room (fleet-cap.sh → fleet-headroom.sh's cswap verdict), printed on every launch ----
# Single-account HOME so far: every launch above printed the single-account cap. A rotating fixture — cswap's backup root, a
# live engine event, and a stub `cswap` with two accounts under the threshold — lifts it to 6, so 4 launches silently and 7
# warns; an engine idle for ten minutes drops it back to 3 with the reason on the line.
ck_has "cap: single-account line"        "Concurrency cap: 3  per_account=3  accounts_with_room=1/1  single-account machine" "$WORK/out"
cat > "$BIN/cswap" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "list --json") cat "$CSWAP_STUB_LIST" ;;
  "config get")  echo 95 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$BIN/cswap"
export CSWAP_STUB_LIST="$WORK/cswap-list.json"
acct() { printf '{"number":%s,"email":"%s","active":%s,"usageStatus":"ok","usage":{"fiveHour":{"pct":%s},"sevenDay":{"pct":%s,"resetsAt":"2026-10-22T05:00:00+00:00"}},"usageAgeSeconds":30}' "$@"; }
printf '{"schemaVersion":1,"activeAccountNumber":1,"accounts":[%s,%s]}\n' "$(acct 1 a@x true 40 20)" "$(acct 2 b@x false 0 0)" > "$CSWAP_STUB_LIST"
mkdir -p "$WORK/home/.claude-swap-backup" "$WORK/home/.claude/logs"
beat() { printf '{"schemaVersion": 1, "event": "poll", "ts": "%s", "threshold": 95.0}\n' "$(iso_at "$1")" > "$WORK/home/.claude/logs/cswap-auto.log"; }
beat "$(date +%s)"
: > "$WORK/dispatches"
ck "cap: rotating 4 launches"            "0" "$(run 4 5h)"
ck "cap: rotating 4 dispatched"          "4" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "cap: rotating line"              "Concurrency cap: 6  per_account=3  accounts_with_room=2/2  2 of 2 enrolled accounts have room (a@x, b@x)" "$WORK/out"
ck_lacks "cap: 4 under 6 is silent"      "over the cap of" "$WORK/out"
ck "cap: rotating 7 launches"            "0" "$(run 7 5h)"
ck_has "cap: 7 over 6 warns"             "WARN: 7 sessions is over the cap of 6 — more than the account pool's 5h windows refill for at any duration (3 per account with room" "$WORK/out"
# A lapsed or soon-lapsing login is named before dispatch (lib/fleet-markers.sh's fleet_login_preflight → cswap-logins.sh): one WARN
# each and the fix, read against the launch's own deadline, and nothing it finds stops the launch.
ck_lacks "logins: current logins are silent" "cswap login" "$WORK/out"
acct_login() { printf '{"number":%s,"email":"%s","active":%s,"usageStatus":"%s","usage":{"fiveHour":{"pct":0},"sevenDay":{"pct":0,"resetsAt":"2026-10-22T05:00:00+00:00"}},"usageAgeSeconds":30,"loginExpiresAt":"%s"}' "$@"; }
printf '{"schemaVersion":1,"activeAccountNumber":1,"accounts":[%s,%s,%s]}\n' "$(acct 1 a@x true 40 20)" \
  "$(acct_login 2 b@x false relogin_required "$(iso_at $(( $(date +%s) - 86400 )))")" "$(acct_login 3 c@x false ok "$(iso_at $(( $(date +%s) + 8 * 3600 )))")" > "$CSWAP_STUB_LIST"
: > "$WORK/dispatches"
ck "logins: a lapsed login still launches" "0" "$(run 2 5h)"
ck "logins: and still dispatches"        "2" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_has "logins: the lapsed one is a WARN" "WARN: cswap login lapsed: b@x (expired " "$WORK/out"
ck_has "logins: the fix is a WARN"       "WARN: cswap logins: redo each in a terminal" "$WORK/out"
ck_lacks "logins: one that outlasts the deadline is not named" "cswap login lapses in" "$WORK/out"
ck_has "logins: the cap line names it too" "Logins: 1 login lapsed (b@x) — " "$WORK/out"
ck "logins: a longer run launches"       "0" "$(run 2 10h)"
ck_has "logins: one lapsing inside the run is a WARN" "WARN: cswap login lapses in 7h: c@x (" "$WORK/out"
printf '{"schemaVersion":1,"activeAccountNumber":1,"accounts":[%s,%s]}\n' "$(acct 1 a@x true 40 20)" "$(acct 2 b@x false 0 0)" > "$CSWAP_STUB_LIST"
beat $(( $(date +%s) - 600 ))
ck "cap: idle engine launches"           "0" "$(run 4 5h)"
ck_has "cap: idle engine is one account" "Concurrency cap: 3  per_account=3  accounts_with_room=1/?  cswap is enrolled but its engine is idle (last engine event 10m ago)" "$WORK/out"
ck_has "cap: idle engine warns at 4"     "WARN: 4 sessions is over the cap of 3" "$WORK/out"
# A weekly-only pool (no five_hour window anywhere): no per-account bracket — the cap is the count range bounded by the weekly
# room for the duration, the budget line sits beside the weekly reading, and the burst line names the plan's shape.
acct_ultra() { printf '{"number":%s,"email":"%s","active":%s,"usageStatus":"ok","usage":{"fiveHour":null,"sevenDay":{"pct":%s,"resetsAt":"2026-10-22T05:00:00+00:00"}},"usageAgeSeconds":30}' "$@"; }
printf '{"schemaVersion":1,"activeAccountNumber":1,"accounts":[%s,%s]}\n' "$(acct_ultra 1 a@x true 90)" "$(acct_ultra 2 b@x false 5)" > "$CSWAP_STUB_LIST"
printf '{"measured_at":"%s","session":"s","windows":[{"kind":"seven_day","percentUsed":90,"resetsAt":"%s"}]}\n' "$(iso_at "$(date +%s)")" "$(iso_at "$far")" > "$WORK/home/.claude/local/rate-limits.json"
beat "$(date +%s)"
ck "cap: weekly-only 9 launches"          "0" "$(run 9 10h)"
ck_has "cap: weekly-only line"            "Concurrency cap: 12  per_account=machine  accounts_with_room=2/2  2 of 2 enrolled accounts have room (a@x, b@x): the engine moves the login at threshold 95, so the pool is 2 accounts' windows. Weekly-only accounts (no five_hour window): no burst window to saturate, so the machine and the backlog's lanes bound the count, not the account — the pool's weekly room of 95 points to the engine's threshold across the accounts with room covers ~172.7 session-hours at 0.55 points per session-hour; 10h at that rate fits 17 sessions, so the count range of 12 bounds the cap" "$WORK/out"
ck_lacks "cap: weekly-only 9 under 12 is silent" "over the cap of" "$WORK/out"
ck_has "cap: weekly-only burst line"      "Burst: none (the last measurement in" "$WORK/out"
ck_has "cap: weekly-only budget line"     "Weekly budget: 9 sessions × 10h × 0.55 points per session-hour ≈ 49.5 points against 95 points of room" "$WORK/out"
ck_lacks "cap: weekly-only budget fits"   "projected weekly burn" "$WORK/out"
ck "cap: weekly-only 9 for 40h launches"  "0" "$(run 9 40h)"
ck_has "cap: weekly-only 40h room bounds" "Concurrency cap: 4  per_account=machine" "$WORK/out"
ck_has "cap: weekly-only 40h warns"       "WARN: 9 sessions is over the cap of 4 — on a weekly-only account pool the cap is the launch's count range bounded by the weekly room for this duration" "$WORK/out"
ck_has "cap: weekly-only 40h budget warns" "WARN: the fleet's projected weekly burn (198 points) exceeds the pool's room (95 points)" "$WORK/out"
ck "cap: weekly-only, no duration"        "0" "$(run 2)"
ck_has "cap: weekly-only, no duration budget" "Weekly budget: 2 sessions burn ≈ 1.1 points per hour against 95 points of room (~86.3h)" "$WORK/out"
rm -f "$BIN/cswap"; rm -rf "$WORK/home/.claude-swap-backup"
rm -rf "$WORK/home/.claude"

# ---- FLEET_LAUNCH_CHECK: the argument and recommendation refusals only — nothing dispatched, nothing written ----
# What fleet-sequence.sh's then-fleet runs at ITS launch, hours before this fleet's.
rm -f "$REPO"/tmp/fleet-deadline*.json "$REPO"/tmp/fleet-recommendation-*.json
: > "$WORK/dispatches"
ck "check with a count exits 0"       "0" "$(FLEET_LAUNCH_CHECK=1 run 2 10h)"
ck_has "check prints its verdict"     "CHECK-OK: 2 session(s), a 10h budget from launch" "$WORK/out"
ck "check dispatched nothing"         "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck "check wrote no marker"            "no" "$([ -e "$TM" ] && echo yes || echo no)"
ck "check with no count and no recommendation exits 1" "1" "$(FLEET_LAUNCH_CHECK=1 run)"
ck_has "check names what is missing"  "no count given and no" "$WORK/out"
ck "check refuses a duration it cannot parse" "1" "$(FLEET_LAUNCH_CHECK=1 run 2 soon)"
ck_has "check names the duration"     "cannot parse duration 'soon'" "$WORK/out"
ck "the refusals dispatched nothing"  "0" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# ---- the project's own preflight: <checkout>/.claude/fleet-preflight.sh — its lines become WARNs, nothing it does blocks ----
# The function lives in lib/fleet-markers.sh and is pinned here, through the real launch: a line is a WARN, a failing or hung
# script is one WARN of its own, none of it refuses, and check mode and a refused launch never reach it.
echo '.claude/' >> "$REPO/.git/info/exclude"
PF="$REPO/.claude/fleet-preflight.sh"
pf_setup() { # <script body>
  rm -f "$REPO"/tmp/fleet-deadline*.json "$REPO"/tmp/auto-state-*.json
  echo '[]' > "$WORK/agents.json"
  : > "$WORK/dispatches"
  mkdir -p "$REPO/.claude"
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$PF"
  chmod +x "$PF"
}
claude_fresh
rm -rf "$REPO/.claude"
rm -f "$REPO"/tmp/fleet-deadline*.json "$REPO"/tmp/auto-state-*.json
echo '[]' > "$WORK/agents.json"
: > "$WORK/dispatches"
ck "no project preflight exits 0"        "0" "$(run 1 10h)"
ck_lacks "no project preflight is silent" "fleet-preflight" "$WORK/out"
ck "no project preflight dispatched"     "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

pf_setup 'echo "the sign-in is 20 hours old"; echo "fix: gcp-auth.sh login"'
ck "preflight lines exit 0"              "0" "$(run 1 10h)"
ck_has "preflight line one is a WARN"    "WARN: the sign-in is 20 hours old" "$WORK/out"
ck_has "preflight line two is a WARN"    "WARN: fix: gcp-auth.sh login" "$WORK/out"
ck "preflight lines still dispatch"      "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

pf_setup 'echo "cwd=$(pwd -P) deadline=[$FLEET_DEADLINE_EPOCH]"'
ck "preflight with a deadline exits 0"   "0" "$(run 1 10h)"
ck_has "preflight runs from the checkout" "cwd=$(cd "$REPO" && pwd -P) deadline=[" "$WORK/out"
ck "preflight gets the deadline epoch"   "yes" "$(grep -Eq 'deadline=\[[0-9]{10}\]' "$WORK/out" && echo yes || echo no)"
pf_setup 'echo "deadline=[$FLEET_DEADLINE_EPOCH]"'
ck "preflight without a deadline exits 0" "0" "$(run 1)"
ck_has "preflight deadline is empty"     "WARN: deadline=[]" "$WORK/out"

pf_setup 'echo "half a result"; exit 3'
ck "failing preflight exits 0"           "0" "$(run 1 10h)"
ck_has "failing preflight is one WARN"   "WARN: .claude/fleet-preflight.sh exited 3" "$WORK/out"
ck "failing preflight dispatched"        "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# The bound is the hang itself, not an allowance on top of the limit (the hung-fetch case above).
pf_setup "sleep $HANG"
start=$SECONDS
ck "hung preflight exits 0"              "0" "$(FLEET_PREFLIGHT_TIMEOUT=1 run 1 10h)"
ck "hung preflight bounded by the watchdog" "yes" "$([ $(( SECONDS - start )) -lt "$HANG" ] && echo yes || echo "no ($(( SECONDS - start ))s)")"
ck_has "hung preflight is one WARN"      "WARN: .claude/fleet-preflight.sh did not finish in 1s" "$WORK/out"
ck "hung preflight dispatched"           "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
# A preflight that execs its hung command leaves the watchdog no child to stop. The unmatched pkill then ended the launch under errexit, and
# so did the kill above whenever the script had exited by itself first, which is what made the arms above fail under load.
pf_setup "exec sleep $HANG"
ck "hung exec'd preflight exits 0"       "0" "$(FLEET_PREFLIGHT_TIMEOUT=1 run 1 10h)"
ck_has "hung exec'd preflight is one WARN" "WARN: .claude/fleet-preflight.sh did not finish in 1s" "$WORK/out"
ck "hung exec'd preflight dispatched"    "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"

# A script that leaves a file behind shows whether it ran at all.
pf_setup "touch '$WORK/preflight-ran'"
rm -f "$WORK/preflight-ran"
ck "check mode with a preflight exits 0" "0" "$(FLEET_LAUNCH_CHECK=1 run 2 10h)"
ck "check mode did not run the preflight" "no" "$([ -e "$WORK/preflight-ran" ] && echo yes || echo no)"
ck "a real launch runs the preflight"    "0" "$(run 1 10h)"
ck "a real launch ran the preflight"     "yes" "$([ -e "$WORK/preflight-ran" ] && echo yes || echo no)"

claude_upstream "hooks: preflight ordering" hooks/auto-rewake.sh
rm -f "$WORK/preflight-ran"
ck "refused launch exits 4"              "4" "$(run 1 10h)"
ck "refused launch did not run the preflight" "no" "$([ -e "$WORK/preflight-ran" ] && echo yes || echo no)"
claude_fresh
rm -rf "$REPO/.claude"
rm -f "$REPO"/tmp/fleet-deadline*.json
echo '[]' > "$WORK/agents.json"

# ---- a worktree held by a session the registry shows as `blocked` with no process ----
# 2026-11-20: three sessions died on the weekly limit and stayed listed as `blocked` with neither `status` nor `pid` (the row
# shape below is a redacted `claude agents --json` row). Their job states were non-terminal and stale, so wt-owner.sh read each
# worktree `unknown`, which no /auto session resumes, and the relaunched fleet held on them until a human ran `claude stop`.
# The launch names the worktree and the command, and stops nothing itself.
unset CLAUDE_JOB_DIR
echo '.claude/' >> "$REPO/.git/info/exclude"
STALL_OWNER=ab000071-0000-4000-8000-000000000000
STALL_WT="$REPO/.claude/worktrees/zz-1"
git -C "$REPO" worktree add -q "$STALL_WT" -b zz-1
mkdir -p "$REPO/.claude/worktree-identity" "$WORK/home/.claude/jobs/$STALL_OWNER"
BASE_SHA=$(git -C "$REPO" rev-parse HEAD)
cat > "$REPO/.claude/worktree-identity/wt-identity-zz-1.env" <<EOF
WT_IDENTITY_VERSION=1
WT_IDENTITY_ISSUE=ZZ-1
WT_IDENTITY_BRANCH=zz-1
WT_IDENTITY_SOURCE_BRANCH=main
WT_IDENTITY_BASELINE_SHA=$BASE_SHA
WT_IDENTITY_HEAD_SHA=$BASE_SHA
WT_IDENTITY_STAMPED_AT=1795000000
WT_IDENTITY_WT_DIR=$STALL_WT
WT_IDENTITY_OWNER=$STALL_OWNER
EOF
set_job_state() { echo "{\"state\":\"$1\"}" > "$WORK/home/.claude/jobs/$STALL_OWNER/state.json"; touch -t 202001010000 "$WORK/home/.claude/jobs/$STALL_OWNER/state.json"; }
set_job_state blocked
probe_of() { HOME="$WORK/home" "$(dirname "$SCRIPT")/wt-owner.sh" "$STALL_WT" 2>/dev/null | sed -n 's/^OWNER_ALIVE=//p'; }
ck "stall fixture: a stale non-terminal job state reads unknown" "unknown" "$(probe_of)"
LIVE_ROW='{"id":"ab000001","kind":"background","sessionId":"ab000001-0000-4000-8000-000000000000","state":"working","status":"busy","pid":11}'
BLOCKED_ROW='{"id":"ab000071","kind":"background","startedAt":1787098616840,"sessionId":"ab000071-0000-4000-8000-000000000000","state":"blocked"}'
: > "$WORK/dispatches"
echo "[$LIVE_ROW,$BLOCKED_ROW]" > "$WORK/agents.json"
ck "stalled owner: launch exits 0" "0" "$(run 1)"
ck_has "stalled owner: names the worktree and its owner" "WARN: worktree $(cd "$REPO" && pwd -P)/.claude/worktrees/zz-1 is owned by session ab000071, which claude agents lists as blocked" "$WORK/out"
ck_has "stalled owner: names the command" "WARN: to release them: claude stop ab000071" "$WORK/out"
ck "stalled owner: the launch still dispatched, and only dispatched" "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_lacks "stalled owner: nothing is stopped" "stop" "$WORK/dispatches"
# The same owner over a directory git no longer registers as a worktree (its admin dir is gone): wt-owner.sh exits 2 there, and under
# errexit and pipefail the probe's assignment ended the launch with nothing said, after the marker was written and before any dispatch.
cp "$STALL_WT/.git" "$WORK/stall-git.bak"
echo "gitdir: $WORK/gone" > "$STALL_WT/.git"
: > "$WORK/dispatches"
ck "stalled owner, unreadable worktree: launch exits 0" "0" "$(run 1)"
ck "stalled owner, unreadable worktree: the launch still dispatched" "1" "$(wc -l < "$WORK/dispatches" | tr -d ' ')"
ck_lacks "stalled owner, unreadable worktree: no warning for a worktree the probe could not read" "WARN: worktree" "$WORK/out"
cp "$WORK/stall-git.bak" "$STALL_WT/.git"
echo "[$LIVE_ROW,${BLOCKED_ROW%\}},\"status\":\"idle\",\"pid\":12}]" > "$WORK/agents.json"
ck "owner carrying status and pid: launch exits 0" "0" "$(run 1)"
ck_lacks "owner carrying status and pid: no warning" "WARN: worktree" "$WORK/out"
echo "[$BLOCKED_ROW]" > "$WORK/agents.json"
ck "no row carries status: launch exits 0" "0" "$(run 1)"
ck_lacks "no row carries status: no warning" "WARN: worktree" "$WORK/out"
echo 'unavailable' > "$WORK/agents.json"
ck "registry unavailable: launch exits 0" "0" "$(run 1)"
ck_lacks "registry unavailable: no warning" "WARN: worktree" "$WORK/out"
echo "[$LIVE_ROW,$BLOCKED_ROW]" > "$WORK/agents.json"
set_job_state stopped
ck "owner whose job state is terminal reads dead" "dead" "$(probe_of)"
ck "terminal job state: launch exits 0" "0" "$(run 1)"
ck_lacks "terminal job state: no warning, the worktree is resumable" "WARN: worktree" "$WORK/out"
git -C "$REPO" worktree remove --force "$STALL_WT"

# ---- a checkout with many worktrees: the main-checkout lookup reads the whole listing. git lists worktrees with work
# between rows, so a consumer that exited at the first row left it to die of SIGPIPE, and under pipefail and errexit the
# launch ended on that assignment with nothing said. ----
for i in $(seq 1 150); do git -C "$REPO" worktree add "$WORK/many/a-long-worktree-directory-name-for-width-$i" -b "many-$i" >/dev/null 2>&1; done
ck "many worktrees: the check still runs"    "0" "$(FLEET_LAUNCH_CHECK=1 run 2 10h)"
ck_has "many worktrees: and prints its verdict" "CHECK-OK: 2 session(s), a 10h budget from launch" "$WORK/out"

echo
echo "$PASS passed / $FAIL failed"
[ "$FAIL" -eq 0 ]
