#!/usr/bin/env bash
# Regression suite for fleet-metrics.py. Builds a fixture checkout + transcript tree carrying the REAL
# transcript row shapes (verified against live basefund fleet transcripts 2026-08-04: duplicated
# message ids with verbatim-identical usage, subagent .meta.json sidecars, tool_use/tool_result
# pairing) and asserts the emitted numbers. GROW THIS SUITE WITH THE SCHEMA — every column added to
# the script gets an assertion here; never quietly redefine what an existing one means.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/fleet-metrics.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0
# The rewake gauge reads $AUTO_REWAKE_LOG_DIR/auto-rewake.log. Point every case at a suite-owned
# directory that stays EMPTY, or each one inherits this machine's own fleet history and the numbers
# below move with it; case 18 overrides the variable per invocation with a log of its own.
export AUTO_REWAKE_LOG_DIR="$WORK/logs"
mkdir -p "$AUTO_REWAKE_LOG_DIR"

ck() { # ck <label> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — expected [$2] got [$3]"; fi
}
# `--` is load-bearing: a needle starting with `-` (every markdown bullet in the report) is otherwise
# parsed as a flag, and BSD grep exits 2 with a usage error — which ck_lacks reads as "absent" and
# passes vacuously, on exactly the assertions most likely to be written against report bullets.
ck_has() { # ck_has <label> <needle> <haystack-file>
  if grep -qF -- "$2" "$3"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — missing [$2]"; fi
}
ck_lacks() { # ck_lacks <label> <needle> <haystack-file>
  if grep -qF -- "$2" "$3"; then FAIL=$((FAIL+1)); echo "FAIL: $1 — unexpected [$2]"; else PASS=$((PASS+1)); fi
}
ts_ago() { python3 -c "from datetime import datetime,timezone,timedelta; print((datetime.now(timezone.utc)-timedelta(seconds=$1)).strftime('%Y-%m-%dT%H:%M:%SZ'))"; }
SKIP=0
skip() { SKIP=$((SKIP+1)); echo "SKIP: $1"; }  # counted, never fatal — a fixture the platform can't express
# session_alive needs a real process-liveness probe: an existence test plus `ps -o lstart` to defeat pid
# reuse. Windows has neither — os.kill(pid,0) would TerminateProcess and MSYS `ps` lacks -o lstart — so the
# script returns a conservative False there and the one control that asserts a LIVE session is suppressed
# cannot hold. Probe the capability the same way the script does, and skip only that control when it is absent.
LIVENESS_PROBE=no
[ "$(python3 -c 'import os;print(os.name)')" != "nt" ] && ps -p $$ -o lstart= >/dev/null 2>&1 && LIVENESS_PROBE=yes

# ---- fixture: a checkout with state + verdict files, and a projects dir with transcripts ----
CHECKOUT="$WORK/checkout"
mkdir -p "$CHECKOUT/tmp"
git -C "$CHECKOUT" init -q 2>/dev/null
git -C "$CHECKOUT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-1: fix the widget"

# TT-3 and TT-4 failed in this session: their reviews are the fleet's churn, though neither is a ship.
cat > "$CHECKOUT/tmp/auto-state-abc12345.json" <<'EOF'
{"status": "halted", "reason": "test", "shipped": ["TT-1", "TT-2"], "canceled": [], "skipped": [], "failed": ["TT-3", "TT-4"]}
EOF

# New-format verdict: origin-tagged severities (the NICE-TO-HAVE tag pins V_ORIGIN's widened
# alternation — dropped compliant tags were invisible, BF-1248), two filed issues. TT-1 is shipped
# by the session.
cat > "$CHECKOUT/tmp/quality-review-verdict-tt-1.md" <<'EOF'
Verdict: passed-after-fixes
Cycles: 3 (initial + 2 re-reviews)
Findings resolved: 4 (CRIT/impl: null deref in handler; HIGH/plan: missed absorbed criterion; MEDIUM/test: unpinned branch; MED/latent: adjacent gap; NICE-TO-HAVE/plan: cosmetic rename)
Deferred fixed in-session: 1 (comment fix)
Deferred filed as issues: TT-40, TT-41 (sub-issues of TT-9)
Deferred dropped: none
Open items: none
EOF

# Old-format verdict (pre-origin): bare severities, one filing. TT-3 failed rather than shipped, so its
# review counts in churn but its filing stays out of the filed-per-shipped numerator.
cat > "$CHECKOUT/tmp/quality-review-verdict-tt-3.md" <<'EOF'
Verdict: passed-after-fixes
Cycles: 2 (initial + 1 re-review)
Findings resolved: 2 (HIGH: race in retry loop; MED: unchecked cast)
Deferred fixed in-session: none
Deferred filed as issues: TT-50
Deferred dropped: none
Open items: none
EOF

# TT-2 is shipped but has NO verdict file — the shipped-with-no-verdict flag must fire.

# Off-schema verdict: Verdict + Cycles present, no `Findings resolved:` line — the free-form-prose
# shape the 2026-08-03 fleet produced. Must flag as malformed, not silently count 0 findings.
cat > "$CHECKOUT/tmp/quality-review-verdict-tt-4.md" <<'EOF'
# Quality Review Verdict — TT-4

Verdict: passed-after-fixes
Cycles: 2

The review resolved two findings in prose form: a null deref in the handler and a race in the retry
loop. Both fixed and confirmed.
EOF

# Foreign verdict: TT-5 is an interactive review persisted beside the fleet — no session shipped, failed
# or canceled it or dispatched a reviewer for it. It must count in nothing, its filing TT-55 included.
cat > "$CHECKOUT/tmp/quality-review-verdict-tt-5.md" <<'EOF'
Verdict: passed-after-fixes
Cycles: 2 (initial + 1 re-review)
Findings resolved: 3 (HIGH/impl: unchecked nil; MED/plan: missed criterion; MED/test: unpinned arm)
Deferred filed as issues: TT-55
Deferred dropped: none
Open items: none
EOF

# Mangle from git's resolved toplevel, not $CHECKOUT — the script resolves through git rev-parse,
# and on macOS mktemp's /var/folders is a symlink to /private/var/folders, so the two differ. Every
# non-alphanumeric character becomes a dash, as the harness does (it is what turns `C:/` into `C--`).
MANGLED="$(git -C "$CHECKOUT" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
TDIR="$WORK/projects/$MANGLED"
SUBDIR="$TDIR/abc12345-0000/subagents"
mkdir -p "$SUBDIR"

# Main transcript: loop firing, ScheduleWakeup, one bg + one sync Agent dispatch, a blind and a marker
# sleep (tool_use -> tool_result 300s/60s apart), a SHIPPED tag, and THREE usage rows across TWO
# message ids — the duplicated id must be counted once (the double-count bug this suite pins).
cat > "$TDIR/abc12345-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-04T10:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-04T10:00:10Z","message":{"role":"assistant","id":"msg_A","model":"claude-opus-5","usage":{"input_tokens":10,"cache_creation_input_tokens":2000,"cache_read_input_tokens":100000,"output_tokens":1000},"content":[{"type":"text","text":"working"},{"type":"tool_use","id":"toolu_1","name":"Agent","input":{"description":"bg dispatch","prompt":"x"}}]}}
{"type":"assistant","timestamp":"2026-08-04T10:00:11Z","message":{"role":"assistant","id":"msg_A","model":"claude-opus-5","usage":{"input_tokens":10,"cache_creation_input_tokens":2000,"cache_read_input_tokens":100000,"output_tokens":1000},"content":[{"type":"tool_use","id":"toolu_2","name":"Agent","input":{"description":"sync dispatch","prompt":"x","run_in_background":false}},{"type":"tool_use","id":"toolu_6","name":"Agent","input":{"description":"ignored dispatch","prompt":"x","run_in_background":false}},{"type":"tool_use","id":"toolu_7","name":"Agent","input":{"description":"dangling bg dispatch","prompt":"x"}}]}}
{"type":"user","timestamp":"2026-08-04T10:01:00Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"Async agent launched successfully (agentId: t1)"},{"type":"tool_result","tool_use_id":"toolu_2","content":"done"},{"type":"tool_result","tool_use_id":"toolu_6","content":"Async agent launched successfully (agentId: t9)"}]}}
{"type":"assistant","timestamp":"2026-08-04T10:02:00Z","message":{"role":"assistant","id":"msg_B","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"tool_use","id":"toolu_3","name":"Bash","input":{"command":"sleep 300"}},{"type":"tool_use","id":"toolu_4","name":"Bash","input":{"command":"until [ -f tmp/run.done ]; do sleep 10; done"}}]}}
{"type":"user","timestamp":"2026-08-04T10:07:00Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_3","content":"ok"}]}}
{"type":"user","timestamp":"2026-08-04T10:08:00Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_4","content":"ok"}]}}
{"type":"assistant","timestamp":"2026-08-04T10:09:00Z","message":{"role":"assistant","id":"msg_C","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":250},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-1 done"},{"type":"tool_use","id":"toolu_5","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"idle"}}]}}
{"type":"user","timestamp":"2026-08-04T10:09:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_5","content":"armed"}]}}
{"type":"api-request-blob","hash":"blob1","sessionId":"abc12345-0000","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_5","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"idle"}},{"type":"tool_use","id":"toolu_8","name":"Bash","input":{"command":"echo replayed"}}]}}
EOF

# Subagent transcript + meta sidecar: tokens must land under developer/claude-sonnet-5. It also carries the Linear
# RATELIMITED envelope (toolu_9) and a result merely quoting /auto's "rate limit (429)" prose (toolu_10): the count
# folds into the parent session, and a subagent's tool_use chars leave the main-loop thinking share alone.
cat > "$SUBDIR/agent-t1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:03:02Z","agentId":"t1","isSidechain":true,"message":{"role":"assistant","id":"msg_S2","model":"claude-sonnet-5","content":[{"type":"tool_use","id":"toolu_9","name":"Bash","input":{"command":"linear-cli issues get TT-9 -o json"}},{"type":"tool_use","id":"toolu_10","name":"Bash","input":{"command":"sed -n 45,50p ~/.claude/skills/auto/SKILL.md"}}]}}
{"type":"user","timestamp":"2026-08-04T10:03:03Z","agentId":"t1","isSidechain":true,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_9","content":"{\"code\":4,\"details\":{\"errors\":[{\"extensions\":{\"code\":\"RATELIMITED\",\"statusCode\":429},\"message\":\"Rate limit exceeded. Only 2500 requests are allowed per 1 hour.\"}]},\"error\":true,\"message\":\"HTTP 400 Bad Request\"}"},{"type":"tool_result","tool_use_id":"toolu_10","content":"A Claude API error — overload (529), rate limit (429), or transient 5xx — is infrastructure, not an issue failure"}]}}
{"type":"assistant","timestamp":"2026-08-04T10:03:00Z","agentId":"t1","isSidechain":true,"message":{"role":"assistant","id":"msg_S","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":700},"content":[{"type":"text","text":"fixed"}]}}
EOF
cat > "$SUBDIR/agent-t1.meta.json" <<'EOF'
{"agentType":"developer","description":"fix batch","toolUseId":"toolu_1","spawnDepth":1}
EOF

# LEDGER-LESS session: a real /loop /auto run with NO tmp/auto-state-def45678.json. This is the
# 2026-08-04 shape — /auto's Step 0 GC deleted two drained ledgers, and the fleet then measured as
# two sessions instead of four. Must be discovered from the transcript and flagged, never dropped.
# Starts AFTER abc12345 so the span-ordered session list keeps abc12345 at index 0.
cat > "$TDIR/def45678-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-04T11:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-04T11:15:00Z","message":{"role":"assistant","id":"msg_N","model":"claude-nova-2","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"noted"}]}}
{"type":"assistant","timestamp":"2026-08-04T11:30:00Z","message":{"role":"assistant","id":"msg_D","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":300},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-7 done"},{"type":"text","text":"BLOCKED-ON-REVIEW: TT-8 — delegate writes blocked by the worktree isolation guard (src/widget.ts) — registration re-confirmed; manual investigation required."},{"type":"text","text":"BLOCKED-ON-REVIEW: TT-8 — delegate writes blocked by the worktree isolation guard during /quality-review (src/widget.ts); manual investigation required."},{"type":"text","text":"planning to emit BLOCKED-ON-REVIEW: TT-9 — delegate writes blocked if the guard refuses again"}]}}
EOF

# NOT an /auto session — an ordinary interactive session in the same project dir. The discovery
# pass must ignore it, or every retro invents sessions out of unrelated work.
cat > "$TDIR/99900001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-04T12:00:00Z","message":{"role":"user","content":"fix the flaky spec in the payments suite"}}
{"type":"assistant","timestamp":"2026-08-04T12:01:00Z","message":{"role":"assistant","id":"msg_E","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":90},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-99 done"}]}}
EOF

# Effort-phase and spawn-policy ledgers for abc12345 (the mods name the file by the full session id, which
# starts with the run key). def45678 has none, so its lanes must read null, never zero.
cat > "$CHECKOUT/tmp/effort-ledger-abc12345-0000.jsonl" <<'EOF'
{"event":"skill","skill":"finish","lane":"mechanical"}
{"event":"step","index":0,"lane":"judgment","effortIn":"xhigh","effortOut":"xhigh","usage":{"output_tokens":600}}
{"event":"step","index":1,"lane":"mechanical","effortIn":"xhigh","effortOut":"high","usage":{"output_tokens":300}}
{"event":"step","index":2,"lane":"mechanical","effortIn":"xhigh","effortOut":"high","usage":{"output_tokens":100}}
{"event":"step","index":3,"lane":"polling","effortIn":"xhigh","effortOut":"low","usage":{"output_tokens":50}}
EOF
cat > "$CHECKOUT/tmp/spawn-policy-abc12345-0000.jsonl" <<'EOF'
{"type":"developer","rules":["model:developer->sonnet","sync:developer"],"enforced":true}
{"type":"developer","rules":["model:developer->sonnet"],"enforced":false}
EOF
cat > "$CHECKOUT/tmp/loop-boundary-abc12345-0000.jsonl" <<'EOF'
{"event":"boundary","accepted":true,"turnId":"t1","outcome":"SHIPPED-MERGE: TT-1","tokensBefore":480000,"tokensAfter":112000,"path":"turn-complete","nearClear":true}
{"event":"pass","reason":"no-outcome","turnId":"t2"}
{"event":"boundary","accepted":true,"turnId":"t3","outcome":"SKIPPED-BLOCKED: TT-2","tokensBefore":220000,"tokensAfter":null,"path":"turn-complete","nearClear":true}
EOF
# A ledger under a still-open worktree's tmp/ (where the mods wrote on a session resumed inside one, before 2026-10-10) is read too.
mkdir -p "$CHECKOUT/.claude/worktrees/tt-1/tmp"
cat > "$CHECKOUT/.claude/worktrees/tt-1/tmp/loop-boundary-abc12345-0000.jsonl" <<'EOF'
{"event":"pass","reason":"prefix","turnId":"t4","loopPrompt":"/loop /auto"}
EOF

# mods/rate-limits' per-session history, in the shape its historyLine writes: the fleet's peak is each window's highest
# reading, with the session that saw it. Every run in this suite reads this dir, never the machine's own. The 41/57 block
# begins at 10:00:00, the fleet's first record, so it is the fleet's own; the 88 sits in a block already running at launch.
export RATE_LIMITS_DIR="$WORK/rate-limits"
mkdir -p "$RATE_LIMITS_DIR"
cat > "$RATE_LIMITS_DIR/abc12345-0000.jsonl" <<'EOF'
{"measured_at":"2026-08-04T09:59:58.000Z","windows":[{"kind":"five_hour","percentUsed":88,"resetsAt":"2026-08-04T10:00:00.000Z"},{"kind":"seven_day","percentUsed":11,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
{"measured_at":"2026-08-04T10:05:00.000Z","windows":[{"kind":"five_hour","percentUsed":41,"resetsAt":"2026-08-04T15:00:00.000Z"},{"kind":"seven_day","percentUsed":12,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
{"measured_at":"2026-08-04T11:40:00.000Z","windows":[{"kind":"five_hour","percentUsed":57,"resetsAt":"2026-08-04T15:00:00.000Z"},{"kind":"seven_day","percentUsed":13,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
{"measured_at":"2026-08-04T15:10:00.000Z","windows":[{"kind":"five_hour","percentUsed":4,"resetsAt":"2026-08-04T20:00:00.000Z"},{"kind":"seven_day","percentUsed":14,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
EOF
# Other sessions on the same meter (2026-10-20: basefund's five-session fleet shared the account all night and the verdict
# counted this fleet's four): another project's session read the 10:00 block before the 11:40 peak — counted, named by its
# project, a worktree dir resolving to its main checkout — while one read the NEXT block and one read the same block on another
# account (the row's `account`, in the shape mods/rate-limits writes), neither counted.
cat > "$RATE_LIMITS_DIR/zz990001-0000.jsonl" <<'EOF'
{"measured_at":"2026-08-04T11:00:00.000Z","windows":[{"kind":"five_hour","percentUsed":50,"resetsAt":"2026-08-04T15:00:00.000Z"},{"kind":"seven_day","percentUsed":12,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
EOF
cat > "$RATE_LIMITS_DIR/zz990002-0000.jsonl" <<'EOF'
{"measured_at":"2026-08-04T15:30:00.000Z","windows":[{"kind":"five_hour","percentUsed":9,"resetsAt":"2026-08-04T20:00:00.000Z"},{"kind":"seven_day","percentUsed":14,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
EOF
cat > "$RATE_LIMITS_DIR/zz990003-0000.jsonl" <<'EOF'
{"measured_at":"2026-08-04T11:10:00.000Z","account":"other@example.com","windows":[{"kind":"five_hour","percentUsed":3,"resetsAt":"2026-08-04T15:00:00.000Z"},{"kind":"seven_day","percentUsed":1,"resetsAt":"2026-08-08T22:00:00.000Z"}]}
EOF
mkdir -p "$WORK/projects/-Users-x-projects-otherproj--claude-worktrees-tt-9"
printf '{"type":"user","timestamp":"2026-08-04T11:00:00Z","message":{"role":"user","content":"hi"}}\n' > "$WORK/projects/-Users-x-projects-otherproj--claude-worktrees-tt-9/zz990001-0000.jsonl"

# ---- run ----
JSON="$WORK/out.json"
MD="$WORK/out.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CHECKOUT" --all --json > "$JSON" 2>"$WORK/err" || { echo "FAIL: json run exited $?"; cat "$WORK/err"; exit 1; }
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CHECKOUT" --all > "$MD" 2>&1 || { echo "FAIL: md run exited $?"; exit 1; }

q() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$JSON"; }

# session metrics (pre-existing schema — regression guard)
ck "two sessions"       "2"        "$(q "len(d['sessions'])")"
ck "loop firing"        "1"        "$(q "d['sessions'][0]['loop_firings']")"
ck "wakeups"            "1"        "$(q "d['sessions'][0]['wakeups']")"
# The api-request-blob row replays toolu_5 and adds a resultless toolu_8: neither is a call this session made,
# so the wakeup count above stays 1 and the only dangling call is toolu_7 (live shape re-snapshotted 2026-10-16).
ck "dangling ignores blob replays" "1" "$(q "d['sessions'][0]['dangling_tool_calls']")"
# Linear's RATELIMITED envelope (subagent toolu_9) counts once on the parent session; the result quoting /auto's
# "rate limit (429)" prose (toolu_10) does not.
ck "linear ratelimited"  "1"        "$(q "d['sessions'][0]['linear_ratelimited']")"
# Ground-truth census: mode comes from the tool RESULT (async-launch line vs inline report), never
# from the typed value — toolu_1 (async result) and dangling toolu_7 (typed-intent fallback) are the
# 2 background; toolu_2's inline report is the 1 sync DESPITE also typing false; toolu_6 typed false
# and got the async line anyway — the ignored bucket, the per-dispatch parameter-less-harness signal.
ck "dispatch bg"        "2"        "$(q "d['sessions'][0]['dispatch'].get('background',0)")"
ck "dispatch sync"      "1"        "$(q "d['sessions'][0]['dispatch'].get('sync',0)")"
ck "dispatch ignored"   "1"        "$(q "d['sessions'][0]['dispatch'].get('ignored',0)")"
ck "blind sleep hours"  "0.08"     "$(q "d['sessions'][0]['sleep_blind_h']")"
ck "marker sleep hours" "0.1"      "$(q "d['sessions'][0]['sleep_marker_h']")"
ck "observed ship tag"  "['TT-1']" "$(q "d['sessions'][0]['observed_shipped']")"

# window readings: the peak five_hour is 57 (not the last reading's 4, after the reset), seven_day the latest 14
ck "5h reading peak"     "57 2026-08-04T11:40:00.000Z abc12345" "$(q "' '.join(str(d['windows']['readings']['peaks']['five_hour'][k]) for k in ('percent','at','run_key'))")"
ck "7d reading peak"     "14"       "$(q "d['windows']['readings']['peaks']['seven_day']['percent']")"
ck "readings counted"    "4 1"      "$(q "f\"{d['windows']['readings']['readings']} {d['windows']['readings']['sessions_with_history']}\"")"
ck_has "readings line"   "peak five_hour **57% used** at 2026-08-04T11:40:00.000Z (\`abc12345\`) in a 5h block the fleet ran from its start" "$MD"
# the 88 is the highest reading, but its block began at 05:00 and so carries five hours spent before the fleet: kept apart, never the peak
ck "5h inherited reading" "88 2026-08-04T09:59:58.000Z abc12345" "$(q "' '.join(str(d['windows']['readings']['five_hour_inherited'][k]) for k in ('percent','at','run_key'))")"
ck_has "inherited note"  "A higher 88% at 2026-08-04T09:59:58.000Z (\`abc12345\`) fell in a 5h block already running when the fleet started" "$MD"
# the verdict: both fixture sessions were active at the 11:40 peak and the other project's zz990001 had read the same block, so
# 57% over 3 sessions and the 1.67h the block had run is 11.4% per session-hour — a whole block fits one such session, not three
ck "headroom verdict"    "3 19.0 1 -2" "$(q "' '.join(str(d['windows']['headroom'][k]) for k in ('sessions_active','pct_per_session','fits_sessions','more_sessions'))")"
ck "headroom: the fleet's own count, the block's run, the rate" "2 1.67 11.4" "$(q "' '.join(str(d['windows']['headroom'][k]) for k in ('fleet_sessions_active','block_elapsed_h','pct_per_session_hour'))")"
ck "headroom: the other session named by its project" "[{'run_key': 'zz990001', 'project': 'otherproj'}]" "$(q "d['windows']['headroom']['other_sessions']")"
ck_has "headroom verdict line" "**Headroom verdict** — at the peak reading (57% at 2026-08-04T11:40:00.000Z) the 5h block had run 1.67h of 5 and 3 session(s) were on the meter — 2 of this fleet and 1 other(s) on the same account: \`zz990001\` (otherproj) — burning ~11.4% of the window per session-hour, so a whole block fits ~1 concurrent session(s) at this workload: **2 too many: the window would have filled**." "$MD"

# token attribution: msg_A counted ONCE (1000, not 2000) despite two rows; main = 1000+500+250.
ck "main tokens dedup"  "1750"     "$(q "d['sessions'][0]['output_tokens']['main/claude-opus-5']")"
ck "subagent tokens"    "700"      "$(q "d['sessions'][0]['output_tokens']['developer/claude-sonnet-5']")"
ck "fleet token total"  "2800"     "$(q "sum(d['output_tokens'].values())")"

# full usage + cost: input/cache fields dedup by message id exactly like output (msg_A once), cost is
# price-weighted (input + cache write at 2x input + the model's own cache-read rate + output, per MTok),
# the unknown model is named rather than silently dropped, and per-shipped normalizes over all 3 fleet ships.
# abc12345: opus 5 (30*5 + 2000*10 + 100000*0.5 + 1750*25)/1e6 + sonnet 5 (5*2 + 700*10)/1e6 = 0.1209.
ck "usage input dedup"  "30"       "$(q "d['sessions'][0]['usage']['main/claude-opus-5']['input']")"
ck "usage cache write"  "2000"     "$(q "d['sessions'][0]['usage']['main/claude-opus-5']['cache_write']")"
ck "usage cache read"   "100000"   "$(q "d['sessions'][0]['usage']['main/claude-opus-5']['cache_read']")"
ck "subagent usage"     "5"        "$(q "d['sessions'][0]['usage']['developer/claude-sonnet-5']['input']")"
ck "session est cost"   "0.1209"   "$(q "d['sessions'][0]['est_cost_usd']")"
ck "fleet est cost"     "0.1285"   "$(q "d['est_cost_usd']")"
ck "unpriced named"     "['claude-nova-2']" "$(q "d['unpriced_models']")"
ck "per-shipped tokens" "933"      "$(q "d['per_shipped']['output_tokens']")"
ck "per-shipped cost"   "0.04"     "$(q "d['per_shipped']['est_cost_usd']")"

# thinking share: the residual after visible output (text + tool_use input chars at 4 chars/token).
# abc12345 main emits 274 visible chars against 1750 output tokens -> 1 - 68.5/1750 = 0.96.
ck "thinking share"     "0.94"     "$(q "d['sessions'][0]['main_thinking_share_est']")"

# ledger-less discovery: def45678 has no state file and must still be measured and flagged; the
# non-/auto session 99900001 must not appear at all (its SHIPPED tag is not a fleet ship).
ck "ledgerless found"    "1"        "$(q "len([s for s in d['sessions'] if s['ledger_missing']])")"
ck "ledgerless key"      "def45678" "$(q "[s['run_key'] for s in d['sessions'] if s['ledger_missing']][0]")"
ck "ledgerless ships"    "['TT-7']" "$(q "[s['observed_shipped'] for s in d['sessions'] if s['ledger_missing']][0]")"

# effort lanes: the skill row is not a request; mechanical sums two steps, both rewritten; the fleet shares are
# 3 rewritten of 4 requests and 450 non-judgment of 1050 output tokens; a session without a ledger reads null.
ck "lane mechanical out"   "400"   "$(q "d['sessions'][0]['effort_lanes']['lanes']['mechanical']['output_tokens']")"
ck "lane mechanical rewr"  "2"     "$(q "d['sessions'][0]['effort_lanes']['lanes']['mechanical']['rewritten']")"
ck "lane transitions"      "2"     "$(q "d['sessions'][0]['effort_lanes']['transitions']['xhigh->high']")"
ck "fleet rewritten share" "0.75"  "$(q "d['effort_lanes']['rewritten_request_share']")"
ck "fleet non-judgment"    "0.429" "$(q "d['effort_lanes']['non_judgment_token_share']")"
ck "fleet ledgered"        "1"     "$(q "d['effort_lanes']['sessions_with_ledger']")"
ck "no ledger is null"     "None"  "$(q "d['sessions'][1]['effort_lanes']")"
ck "spawn enforced"        "1"     "$(q "d['spawn_policy']['enforced']")"
ck "spawn would-rule"      "1"     "$(q "d['spawn_policy']['rules']['would:model']")"
ck_has "md effort lanes"   "**Effort lanes** — 1 of 2 sessions carry an effort-phase ledger: judgment 1 req / 600 out · mechanical 2 req / 400 out (2 rewritten) · polling 1 req / 50 out (1 rewritten) → 75% of" "$MD"
ck_has "md spawn policy"   "**Spawn policy** — 2 decisions in 1 session(s), 1 enforced (model x1, sync x1, would:model x1)" "$MD"

# boundary compactions: two boundary rows and one pass row on abc12345; the session without a ledger reads null
ck "boundary count"        "2"      "$(q "d['sessions'][0]['boundary_compactions']['compactions']")"
ck "boundary tokens after" "112000" "$(q "d['sessions'][0]['boundary_compactions']['tokens_after']")"
ck "boundary after count"  "1"      "$(q "d['sessions'][0]['boundary_compactions']['tokens_after_n']")"
ck "boundary passes"       "1"      "$(q "d['sessions'][0]['boundary_compactions']['passes']['no-outcome']")"
ck "boundary worktree row" "1"      "$(q "d['sessions'][0]['boundary_compactions']['passes']['prefix']")"
ck "boundary no ledger"    "None"   "$(q "d['sessions'][1]['boundary_compactions']")"
ck "fleet boundary mean"   "350000" "$(q "d['boundary_compactions']['mean_before']")"
ck "fleet boundary path"   "2"      "$(q "d['boundary_compactions']['paths']['turn-complete']")"
ck_has "md boundary line"  "**Boundary compactions** — 2 in 1 of 2 session(s)" "$MD"
ck "fleet boundary after"  "112000" "$(q "d['boundary_compactions']['mean_after']")"
ck_has "md boundary mean"  "mean 350,000 → 112,000 tokens (turn-complete x2; 2 accepted); looping turns passed through: no-outcome x1" "$MD"
ck "ledgerless no rec"   "[]"       "$(q "[s['recorded_shipped'] for s in d['sessions'] if s['ledger_missing']][0]")"
ck "stateful not flagged" "False"   "$(q "[s['ledger_missing'] for s in d['sessions'] if s['run_key']=='abc12345'][0]")"
ck "non-auto ignored"    "0"        "$(q "len([s for s in d['sessions'] if s['run_key']=='99900001'])")"
ck "non-auto ship excluded" "0"     "$(q "len([s for s in d['sessions'] if 'TT-99' in s['observed_shipped']])")"

# review churn: three verdicts; TT-1 shipped and TT-3 failed by the session, TT-4 off-schema. Foreign TT-5
# is named apart and counted nowhere.
ck "churn rows"         "3"        "$(q "len(d['review_churn'])")"
ck "foreign not churn"  "False"    "$(q "any(v['issue']=='TT-5' for v in d['review_churn'])")"
ck "foreign verdicts"   "['TT-5']" "$(q "d['foreign_verdicts']")"
ck "tt1 cycles"         "3"        "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['cycles']")"
ck "tt1 findings"       "4"        "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['findings_resolved']")"
ck "tt1 severity"       "{'CRIT': 1, 'HIGH': 1, 'MED': 2}" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['severity']")"
ck "tt1 origins"        "{'impl': 1, 'plan': 2, 'test': 1, 'latent': 1}" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['origin']")"
ck "tt1 filed"          "['TT-40', 'TT-41']" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['filed']")"
ck "tt1 run matched"    "abc12345" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['run']")"
ck "tt3 old-format sev" "{'HIGH': 1, 'MED': 1}" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-3'][0]['severity']")"
ck "tt3 no origins"     "{}"       "$(q "[v for v in d['review_churn'] if v['issue']=='TT-3'][0]['origin']")"
ck "tt3 run via failed" "abc12345" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-3'][0]['run']")"
ck "tt1 well-formed"    "[]"       "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['missing_fields']")"
ck "tt4 missing fields" "['Findings resolved']" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-4'][0]['missing_fields']")"

# filed-per-shipped pairs THIS fleet's filings (TT-1's two) with its ships (TT-1, TT-2); TT-3's
# filing stays out of the numerator.
# Denominator is 3 now — TT-7 comes from the ledger-less session, which is exactly the point: a
# discovered session's ships count toward the fleet's totals like any other.
ck "filed per shipped"  "0.67"     "$(q "d['filed_per_shipped']")"
# The filing total keeps TT-3's TT-50 (a fleet review) and drops foreign TT-5's TT-55.
ck_has "filings exclude foreign" "3 deferred filings from this fleet's reviews" "$MD"
ck_has "foreign line names it"   "counted in nothing above: TT-5" "$MD"

# markdown-mode sections and flags
ck_has "churn table row"     "| TT-1 | \`abc12345\` | passed-after-fixes | 3 | 4 | 1/1/2 |" "$MD"
ck_has "origin cell"         "impl:1" "$MD"
ck_has "tokens table"        "| main | claude-opus-5 | 2,050 | 73% | \$0.12 |" "$MD"
ck_has "cost cell"           "| developer | claude-sonnet-5 | 700 | 25% | \$0.01 |" "$MD"
ck_has "unpriced cell"       "| main | claude-nova-2 | 50 | 2% | unpriced |" "$MD"
ck_has "cost footer"         "\$0.13 at list prices" "$MD"
ck_has "per-shipped footer"  "\$0.04 / 933 output tokens per shipped issue (3 shipped)" "$MD"
# Fleet-level share (all sessions' main tiers), so def45678's BLOCKED-ON-REVIEW text dilutes it;
# the per-session 0.96 assertion above still pins abc12345's math.
ck_has "thinking footer"     "thinking ≈ 90% of its output tokens" "$MD"
ck_has "unpriced footer"     "excluded from \$ (no price row): claude-nova-2" "$MD"
ck_has "no-verdict flag"     "Shipped with no persisted review verdict**: TT-2" "$MD"
ck_has "off-schema flag"     "Off-schema verdict body**: TT-4 (no Findings resolved line)" "$MD"
ck_has "off-schema ? render" "| TT-4 | \`abc12345\` | passed-after-fixes | 2 | ? |" "$MD"
ck_has "origin coverage"     "origin-tagged 5/6" "$MD"
ck_has "ledgerless flag"     "\`def45678\` ran without a surviving ledger" "$MD"
ck_has "ledgerless names it" "no \`tmp/auto-state-def45678.json\`" "$MD"
ck_has "ledgerless rec dash" "| \`def45678\`  ⚠ | 0.5h | 0% | -/1 | -/0 |" "$MD"
# "Step 4 never ran" is the wrong diagnosis for a deleted ledger — Step 4 did run. Not double-flagged.
ck_lacks "no double flag"    "\`def45678\` shipped without recording it" "$MD"

# context distribution: per-call prompt tokens (input + cache write + cache read) bucketed by size,
# message-id-deduped like every other usage field — msg_A counts once (102,010 -> 50_150k); the
# small calls (msg_B 10, msg_C 10, subagent msg_S 5) pool in lt50k.
ck "ctx buckets"        "{'lt50k': 25, '50_150k': 102010}" "$(q "d['sessions'][0]['context_volume_tokens']")"
ck "ctx ge200k share"   "0.0"      "$(q "d['sessions'][0]['ctx_share_ge200k']")"
ck "fleet ctx ge150k"   "0.0"      "$(q "d['context_distribution']['share_ge150k']")"
ck_has "ctx column"          "| run | span | ctx>=200k |" "$MD"
ck_has "linear rl column"    "| dangling | linear rl | throttled |" "$MD"
ck_has "ctx totals line"     "**Context distribution**" "$MD"

# provenance without a Linear export: every ship classes unknown, and the md names the files to write.
ck "prov all unknown"   "{'unknown': 3}" "$(q "d['shipped_provenance']['counts']")"
ck_has "prov pointer"        "no Linear export found" "$MD"

# history: --all sweeps are never recorded (an all-time pool is not a fleet).
ck "no history on --all" "0"       "$(q "len(d['history'])")"
ck_has "trend not recorded"  "not recorded for --all sweeps" "$MD"

# rewakes: no auto-rewake.log at all. A fleet the hook never watched is UNMEASURED, not a fleet the
# hook never woke, so the totals line is omitted and the JSON fields are null rather than zero.
ck "rewake: json null with no log"    "None" "$(q "d['rewakes']")"
ck "rewake: session null with no log" "None" "$(q "d['sessions'][0]['rewakes']")"
ck_lacks "rewake: no totals line with no log" "rewakes 0 stop" "$MD"
ck_lacks "rewake: no flag with no log"        "was rewoken" "$MD"

# ---- total-loss fixture: every ledger GC'd, transcripts intact ----
# Opens with /loop /auto, as a fleet session does: a bare `/auto` opening turn is a SINGLE run (targeted
# or one-shot) and is excluded from an undirected scope as a non-member — case 15.
# The worst case of the 2026-08-04 fault, taken to its limit. Before the discovery pass this exited
# 1 with "No auto-state files", i.e. a fleet that shipped real work reported as never having run.
CK2="$WORK/checkout2"
mkdir -p "$CK2/tmp"
git -C "$CK2" init -q 2>/dev/null
git -C "$CK2" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M2="$(git -C "$CK2" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M2"
cat > "$WORK/projects/$M2/aaa11111-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-04T09:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-04T09:40:00Z","message":{"role":"assistant","id":"msg_F","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":120},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-5 done"}]}}
EOF
J2="$WORK/out2.json"
if CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK2" --all --json > "$J2" 2>/dev/null; then
  PASS=$((PASS+1))
else
  FAIL=$((FAIL+1)); echo "FAIL: total-loss run exited non-zero — a ledger-less fleet must still report"
fi
q2() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J2"; }
ck "total-loss session"  "1"        "$(q2 "len(d['sessions'])")"
ck "total-loss flagged"  "True"     "$(q2 "d['sessions'][0]['ledger_missing']")"
ck "total-loss ships"    "['TT-5']" "$(q2 "d['sessions'][0]['observed_shipped']")"
ck "total-loss per-ship" "120"      "$(q2 "d['per_shipped']['output_tokens']")"

# ---- windowed-out ledger fixture: the file EXISTS, it just predates the cutoff ----
# The 2026-08-06 fault. The two discovery passes filter on different mtimes — pass 1 on the state
# file's, pass 2 on the transcript's — so a session that worked inside the window while its ledger
# last changed before the cutoff reached pass 2 with the file still on disk and was flagged "ran
# without a surviving ledger". That flag means /auto Step 4 never ran, which the retro chases as a
# real fault; it fired 6 times on that fleet, more than every genuine fault combined. The ledger must
# be adopted, not guessed at, so recorded-vs-observed still catches a genuine unrecorded ship.
CK3="$WORK/checkout3"
mkdir -p "$CK3/tmp"
git -C "$CK3" init -q 2>/dev/null
git -C "$CK3" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-6: land it"
M3="$(git -C "$CK3" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M3"

cat > "$CK3/tmp/auto-state-bbb22222.json" <<'EOF'
{"status": "drained", "reason": "deadline", "shipped": ["TT-6"], "canceled": [], "skipped": [], "failed": []}
EOF
# Activity must be genuinely IN-window (dynamic timestamps): the scenario is "the session worked
# inside the window, only its ledger file predates the cutoff" — hardcoded old row timestamps would
# turn it into the stale-session shape below and the activity gate would rightly drop it.
cat > "$WORK/projects/$M3/bbb22222-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 7200)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 5400)","message":{"role":"assistant","id":"msg_G","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":400},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-6 done"}]}}
EOF
# Ledger 10 days stale, transcript touched now: any --hours window straddles the two.
touch -t 202607250000 "$CK3/tmp/auto-state-bbb22222.json"

J3="$WORK/out3.json"
MD3="$WORK/out3.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK3" --hours 24 --json > "$J3" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK3" --hours 24 > "$MD3" 2>&1
q3() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J3"; }
ck "windowed-out found"    "1"        "$(q3 "len(d['sessions'])")"
ck "windowed-out NOT flagged" "False" "$(q3 "d['sessions'][0]['ledger_missing']")"
ck "windowed-out reads ledger" "['TT-6']" "$(q3 "d['sessions'][0]['recorded_shipped']")"
ck_lacks "no false ledger flag" "ran without a surviving ledger" "$MD3"

# A genuinely absent ledger in the same window still flags — the fix must not blanket-suppress.
cat > "$WORK/projects/$M3/ccc33333-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 3600)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 1800)","message":{"role":"assistant","id":"msg_H","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":60},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-11 done"}]}}
EOF
J4="$WORK/out4.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK3" --hours 24 --json > "$J4" 2>/dev/null
q4() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J4"; }
ck "real gap still flags"  "['ccc33333']" "$(q4 "sorted(s['run_key'] for s in d['sessions'] if s['ledger_missing'])")"
ck "both sessions present" "2"            "$(q4 "len(d['sessions'])")"

# ---- quota-stall fixture: the RECOVERED shape, from the 2026-08-06 basefund fleet ----
# Three sessions stop within 3 minutes of each other (04:44/04:45/04:47), stay dark 10.7h, resume
# within 60s of each other (15:28) and drain NORMALLY with terminal tags. The pre-2026-08-07
# detector keyed on last-activity + absence of a terminal tag and so reported no stall at all,
# while 47% of that fleet's capacity had been lost. A fourth session runs straight through and must
# stay OUT of the group.
CK5="$WORK/checkout5"
mkdir -p "$CK5/tmp"
git -C "$CK5" init -q 2>/dev/null
M5="$(git -C "$CK5" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M5"

for run in aa111111 bb222222 cc333333; do
  cat > "$CK5/tmp/auto-state-$run.json" <<EOF
{"status": "drained", "reason": "fleet deadline reached", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
done
cat > "$CK5/tmp/auto-state-dd444444.json" <<'EOF'
{"status": "drained", "reason": "fleet deadline reached", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF

mk_stalled() { # mk_stalled <run> <quiet-at> ; resumes at a common 15:28, ends tagged
  cat > "$WORK/projects/$M5/$1-0000.jsonl" <<EOF
{"type":"user","timestamp":"2026-08-07T00:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-07T02:00:00Z","message":{"role":"assistant","id":"msg_$1a","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"$2","message":{"role":"assistant","id":"msg_$1b","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"mid-issue"}]}}
{"type":"assistant","timestamp":"2026-08-07T15:28:38Z","message":{"role":"assistant","id":"msg_$1c","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"deadline passed"}]}}
{"type":"assistant","timestamp":"2026-08-07T15:30:00Z","message":{"role":"assistant","id":"msg_$1d","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF
}
mk_stalled aa111111 "2026-08-07T04:44:01Z"
mk_stalled bb222222 "2026-08-07T04:45:30Z"
mk_stalled cc333333 "2026-08-07T04:47:00Z"

# The survivor: continuous activity across the same window, ending tagged. Never in a stall group.
cat > "$WORK/projects/$M5/dd444444-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-07T00:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-07T04:44:10Z","message":{"role":"assistant","id":"msg_dda","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"still going"}]}}
{"type":"assistant","timestamp":"2026-08-07T09:00:00Z","message":{"role":"assistant","id":"msg_ddb","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"still going"}]}}
{"type":"assistant","timestamp":"2026-08-07T13:00:00Z","message":{"role":"assistant","id":"msg_ddc","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"still going"}]}}
{"type":"assistant","timestamp":"2026-08-07T15:30:00Z","message":{"role":"assistant","id":"msg_ddd","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF

J5="$WORK/out5.json"
MD5="$WORK/out5.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK5" --since 2026-08-06 --json > "$J5" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK5" --since 2026-08-06 > "$MD5" 2>&1
q5() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J5"; }
ck "recovered stall detected"  "1" "$(q5 "len(d['windows']['quota_stall_groups'])")"
ck "stall names the 3 stalled" "['aa111111', 'bb222222', 'cc333333']" \
   "$(q5 "sorted(d['windows']['quota_stall_groups'][0]['runs'])")"
ck "survivor excluded"         "False" \
   "$(q5 "'dd444444' in d['windows']['quota_stall_groups'][0]['runs']")"
ck "stall kind recovered"      "recovered" "$(q5 "d['windows']['quota_stall_groups'][0]['kind']")"
ck "stall quiet_at earliest"   "2026-08-07T04:44:01Z" "$(q5 "d['windows']['quota_stall_groups'][0]['quiet_at']")"
ck "stall resumed_at"          "2026-08-07T15:28:38Z" "$(q5 "d['windows']['quota_stall_groups'][0]['resumed_at']")"
ck "lost session-hours summed" "32.2" "$(q5 "d['windows']['quota_stall_groups'][0]['lost_session_hours']")"
ck_has "stall reported in md"  "quota-stall fingerprint" "$MD5"
ck_has "md says drained clean" "drained normally" "$MD5"

# ---- quota-stall fixture: RECOVERED with SPREAD ONSET, from the 2026-08-08 basefund fleet ----
# Same recovered shape as above, but the sessions go quiet 56.2 minutes apart (09:23:48 / 10:14:01 /
# 10:20:00 — consecutive deltas 3013s and 359s) because each kept emitting until its own last
# in-flight delegate drained. They resume 2.1 minutes apart (18:42:04 / 18:40:17 / 18:39:58 — deltas
# 19s and 107s), since the allowance frees at one wall-clock moment account-wide. Onset-only
# clustering at 120s grouped NOTHING here and the retro reported a clean run while 26.1 session-hours
# were dead — and, worse, reported the output peak as a floor when the cutoff makes it a ceiling.
CK7="$WORK/checkout7"
mkdir -p "$CK7/tmp"
git -C "$CK7" init -q 2>/dev/null
M7="$(git -C "$CK7" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M7"

mk_spread() { # mk_spread <run> <quiet-at> <resume-at> <throttled|selfended>
  cat > "$CK7/tmp/auto-state-$1.json" <<EOF
{"status": "drained", "reason": "fleet deadline reached", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
  # The quiet row is what makes the session go dark: for a THROTTLED session it carries the harness
  # limit message, for a SELF-ENDED one a terminal tag plus ScheduleWakeup(stop:true). Both then sit
  # silent for hours and resume together, so the silence alone cannot tell them apart.
  if [ "$4" = "throttled" ]; then
    QUIET_TEXT="You have hit your weekly limit - resets Aug 11 at 5pm (America/Chicago)"
    QUIET_EXTRA=""
  else
    QUIET_TEXT="AUTO-HALTED: fleet deadline 04:40 CDT reached with 18 minutes left - too little to ship an issue."
    QUIET_EXTRA=$'\n'"{\"type\":\"assistant\",\"timestamp\":\"$2\",\"message\":{\"role\":\"assistant\",\"id\":\"msg_$1s\",\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5},\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_$1\",\"name\":\"ScheduleWakeup\",\"input\":{\"stop\":true}}]}}"
  fi
  # The 06:00 row lands inside the 5h window ENDING at the earliest THROTTLED quiet (05:14-10:14); the
  # 02:00 row predates it. Both are needed to prove cutoff_trailing_5h windows rather than totals.
  cat > "$WORK/projects/$M7/$1-0000.jsonl" <<EOF
{"type":"user","timestamp":"2026-08-08T00:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-08T02:00:00Z","message":{"role":"assistant","id":"msg_$1a","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":500},"content":[{"type":"text","text":"early"}]}}
{"type":"assistant","timestamp":"2026-08-08T06:00:00Z","message":{"role":"assistant","id":"msg_$1b","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":1000},"content":[{"type":"text","text":"in cutoff window"}]}}
{"type":"assistant","timestamp":"$2","message":{"role":"assistant","id":"msg_$1c","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":700},"content":[{"type":"text","text":"$QUIET_TEXT"}]}}$QUIET_EXTRA
{"type":"assistant","timestamp":"$3","message":{"role":"assistant","id":"msg_$1d","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"resumed"}]}}
{"type":"assistant","timestamp":"2026-08-08T19:00:00Z","message":{"role":"assistant","id":"msg_$1e","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF
}
# r1111111 is ed644317: it read the deadline with 18 minutes left, judged that too little to ship, and
# wound down properly. Its 9.3h of correct silence must NOT be billed as lost capacity.
mk_spread r1111111 "2026-08-08T09:23:48Z" "2026-08-08T18:42:04Z" selfended
mk_spread r2222222 "2026-08-08T10:14:01Z" "2026-08-08T18:40:17Z" throttled
mk_spread r3333333 "2026-08-08T10:20:00Z" "2026-08-08T18:39:58Z" throttled

J7="$WORK/out7.json"
MD7="$WORK/out7.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK7" --since 2026-08-07 --json > "$J7" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK7" --since 2026-08-07 > "$MD7" 2>&1
q7() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J7"; }
ck "spread-onset stall detected" "1" "$(q7 "len(d['windows']['quota_stall_groups'])")"
# The self-ended session is excluded; only the two the harness actually refused are in the group.
ck "spread names the 2 throttled" "['r2222222', 'r3333333']" \
   "$(q7 "sorted(d['windows']['quota_stall_groups'][0]['runs'])")"
ck "self-ended loop excluded"    "False" \
   "$(q7 "'r1111111' in d['windows']['quota_stall_groups'][0]['runs']")"
ck "spread kind recovered"       "recovered" "$(q7 "d['windows']['quota_stall_groups'][0]['kind']")"
ck "spread quiet_at earliest"    "2026-08-08T10:14:01Z" "$(q7 "d['windows']['quota_stall_groups'][0]['quiet_at']")"
ck "spread resumed_at latest"    "2026-08-08T18:40:17Z" "$(q7 "d['windows']['quota_stall_groups'][0]['resumed_at']")"
ck "lost hours exclude self-end" "16.8" "$(q7 "d['windows']['quota_stall_groups'][0]['lost_session_hours']")"
# The limit is READ from the harness message, never inferred from the silence — weekly and 5-hour
# produce the same fingerprint and carry opposite levers (duration vs concurrency).
ck "limit kind read from msg"    "['weekly']" "$(q7 "d['windows']['quota_stall_groups'][0]['limit_kind']")"
ck_has "md names the limit"      "Limit named by the harness: **weekly**" "$MD7"
ck_has "md names weekly lever"   "duration / total session-hours" "$MD7"
# Cutoff meters read the 5h ENDING at the earliest THROTTLED quiet (05:14-10:14): three 06:00 rows
# (1000 output each), r1111111's 09:23:48 row (700), r2222222's own 10:14:01 boundary row (700), and
# NOT the 02:00 rows nor r3333333's 10:20:00 row, which falls after the window closes. r1111111's
# stop-call record sits at 09:23:48 too and carries 5 output / 15 billable of its own, so the totals
# are 4405 / 5000 / 9465 rather than 4400 / 5000 / 9450 — the meters count every credited message in
# the window, including a session the STALL logic excluded. That is correct: the allowance was spent
# by the whole account, so a session that wound down voluntarily still consumed part of the window.
ck "cutoff meters emitted"       "1" "$(q7 "len(d['windows']['cutoff_trailing_5h'])")"
ck "cutoff at earliest quiet"    "2026-08-08T10:14:01Z" "$(q7 "d['windows']['cutoff_trailing_5h'][0]['at']")"
ck "cutoff output windowed"      "4405" "$(q7 "d['windows']['cutoff_trailing_5h'][0]['output_tokens']")"
ck "cutoff cache-read windowed"  "5000" "$(q7 "d['windows']['cutoff_trailing_5h'][0]['cache_read_tokens']")"
ck "cutoff billable windowed"    "9465" "$(q7 "d['windows']['cutoff_trailing_5h'][0]['total_billable_tokens']")"
ck_has "md flips to CEILINGS"    "CEILINGS, not floors" "$MD7"
ck_has "md prints cutoff meters" "cutoff-window meters" "$MD7"
ck_lacks "md drops floor claim"  "Both peaks are FLOORS" "$MD7"

# A run that was NOT cut off keeps the floor framing and emits no cutoff meters.
ck_lacks "clean run has no cutoff meters" "cutoff-window meters" "$MD"
ck_has  "clean run keeps floor framing"   "Both peaks are FLOORS" "$MD"

# The UNRECOVERED shape must still fire — the fix widens the detector, it does not replace it.
CK6="$WORK/checkout6"
mkdir -p "$CK6/tmp"
git -C "$CK6" init -q 2>/dev/null
M6="$(git -C "$CK6" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M6"
for run in ee555555 ff666666; do
  cat > "$CK6/tmp/auto-state-$run.json" <<EOF
{"status": "running", "reason": "", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
done
# Activity must stay DENSE right up to the death: an unrecovered stall is trailing silence, which
# leaves no internal gap to find. A sparse fixture would fake one and misclassify as recovered.
mk_dead() { # mk_dead <run> <final-row-time>
  cat > "$WORK/projects/$M6/$1-0000.jsonl" <<EOF
{"type":"user","timestamp":"2026-08-07T04:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-07T04:15:00Z","message":{"role":"assistant","id":"msg_$1a","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"2026-08-07T04:30:00Z","message":{"role":"assistant","id":"msg_$1b","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"$2","message":{"role":"assistant","id":"msg_$1c","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":500},"content":[{"type":"text","text":"mid-issue"}]}}
EOF
}
mk_dead ee555555 "2026-08-07T04:44:00Z"
mk_dead ff666666 "2026-08-07T04:45:00Z"
J6="$WORK/out6.json"
MD6="$WORK/out6.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK6" --since 2026-08-06 --json > "$J6" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK6" --since 2026-08-06 > "$MD6" 2>&1
q6() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J6"; }
ck "unrecovered stall detected" "1" "$(q6 "len(d['windows']['quota_stall_groups'])")"
ck "unrecovered kind"           "unrecovered" "$(q6 "d['windows']['quota_stall_groups'][0]['kind']")"
ck "unrecovered no resume"      "None" "$(q6 "d['windows']['quota_stall_groups'][0]['resumed_at']")"
ck_has "md says never recovered" "never recovered" "$MD6"

# ---- LIVE-SESSION fixture (BF-1029): a retro run against a fleet that has not finished ----
# A session mid-run has no long silence and no terminal tag, so before the min_silence_s gate it fell
# through to the `unrecovered` arm marked at its last activity — which is ~now. Two live sessions are
# therefore always within cluster_s of each other and always formed a bogus group (0 lost hours, no
# limit_kind), which flipped the sizing banner to CEILINGS and pointed /fleet-launch at cutoff-window
# meters describing no cutoff. These timestamps MUST derive from the current clock: hardcoded, the
# fixture decays into a stale-session fixture the next day and silently stops testing this path.
CK8="$WORK/checkout8"
mkdir -p "$CK8/tmp"
git -C "$CK8" init -q 2>/dev/null
M8="$(git -C "$CK8" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M8"
TS_A="$(ts_ago 2400)"   # 40 min ago
TS_B="$(ts_ago 1500)"   # 25 min ago — every internal gap stays under min_silence_s (30 min)
TS_C="$(ts_ago 10)"     # seconds ago: what a LIVE session's last activity looks like
for run in aa777777 bb888888; do
  cat > "$CK8/tmp/auto-state-$run.json" <<EOF
{"status": "active", "reason": "", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
  cat > "$WORK/projects/$M8/$run-0000.jsonl" <<EOF
{"type":"user","timestamp":"$TS_A","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$TS_B","message":{"role":"assistant","id":"msg_${run}a","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":500},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"$TS_C","message":{"role":"assistant","id":"msg_${run}b","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":500},"content":[{"type":"text","text":"mid-issue"}]}}
EOF
done
J8="$WORK/out8.json"
MD8="$WORK/out8.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK8" --hours 2 --json > "$J8" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK8" --hours 2 > "$MD8" 2>&1
q8() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J8"; }
ck "live sessions form no group"  "0" "$(q8 "len(d['windows']['quota_stall_groups'])")"
ck "live run emits no cutoff meters" "0" "$(q8 "len(d['windows']['cutoff_trailing_5h'])")"
ck_has  "live run keeps floor framing" "Both peaks are FLOORS" "$MD8"
ck_lacks "live run does not flip banner" "CEILINGS, not floors" "$MD8"
ck_lacks "live run prints no meters"     "cutoff-window meters" "$MD8"

# ---- developer-lanes fixture: implementation vs fix-batch attribution, and the tier join ----
# The 2026-08-09 basefund retro read the by-model token table as "72% of developer output ran on
# sonnet" and routed its impl-heavy origin mix at developer model — but 86% of that row was
# /quality-review fix batches (pinned to sonnet by design) and 14 of 23 issues were implemented at
# the opus default. Lane membership is decided by dispatch start vs the issue's first
# quality-reviewer dispatch; the issue id comes from the meta description, else the modal id in the
# dispatch prompt; an issue shipped with dispatch records but no impl dispatch is main-loop work.
CK9="$WORK/checkout9"
mkdir -p "$CK9/tmp"
git -C "$CK9" init -q 2>/dev/null
git -C "$CK9" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M9="$(git -C "$CK9" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
SUB9="$WORK/projects/$M9/gg999999-0000/subagents"
mkdir -p "$SUB9"

cat > "$CK9/tmp/auto-state-gg999999.json" <<'EOF'
{"status": "drained", "reason": "deadline", "shipped": ["TT-20", "TT-21", "TT-23"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$CK9/tmp/quality-review-verdict-tt-20.md" <<'EOF'
Verdict: passed-after-fixes
Cycles: 2 (initial + 1 re-review)
Findings resolved: 3 (HIGH/impl: guard missing; MED/impl: stale cache path; MED/test: unpinned branch)
Deferred filed as issues: none
EOF
cat > "$CK9/tmp/quality-review-verdict-tt-21.md" <<'EOF'
Verdict: passed
Cycles: 1
Findings resolved: 1 (MED/impl: off-by-one in pager)
Deferred filed as issues: TT-60 (sub-issues of TT-21)
EOF
# Compressed tags — `HIGH/test ×3`, `MED/impl: 2 —` — carry their multiplicity (the 2026-09-16 BFP
# fleet wrote 131 tags for 183 findings), while a description that merely STARTS with a number
# (`NICE-TO-HAVE/plan: 3 callers …`) stays one, as does a number glued to a hyphenated word
# (`MED/test: 255-character …`, which once read as 255 findings). TT-23 also records two dedup-recipe appends,
# `(existing — evidence appended)` — TT-60, which TT-21's review created in this window, and TT-59, which no review
# in the window created. Neither is a filing: the rate is TT-21's one over three ships, where counting appends reads
# two (TT-59 is an append to an issue filed before the window).
cat > "$CK9/tmp/quality-review-verdict-tt-23.md" <<'EOF'
Verdict: passed-after-fixes
Cycles: 2 (initial + 1 re-review)
Findings resolved: 7 (HIGH/test ×3: cursor decode, empty page, mark regression; MED/impl: 2 — clamp to now, envelope keys optional; NICE-TO-HAVE/plan: 3 callers renamed for the new seam; MED/test: 255-character note cap untested)
Deferred filed as issues: TT-60 (existing — evidence appended), TT-59 (existing — evidence appended; MED/latent: filed before the window)
Collision edges: none owed
EOF

cat > "$WORK/projects/$M9/gg999999-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-04T10:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-04T10:30:00Z","message":{"role":"assistant","id":"msg_gga","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":80},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-20 done"}]}}
{"type":"assistant","timestamp":"2026-08-04T11:00:00Z","message":{"role":"assistant","id":"msg_ggb","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":70},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-21 done"}]}}
{"type":"assistant","timestamp":"2026-08-04T11:30:00Z","message":{"role":"assistant","id":"msg_ggc","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":60},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-23 done"}]}}
{"type":"assistant","timestamp":"2026-08-04T10:04:00Z","message":{"role":"assistant","id":"msg_ggd","model":"claude-opus-5","content":[{"type":"tool_use","id":"tu_an1","name":"Agent","input":{"subagent_type":"developer","description":"Implement TT-23 exporter","name":"tt23-dev-a","prompt":"x"}},{"type":"tool_use","id":"tu_ex1","name":"Agent","input":{"subagent_type":"Explore","description":"Map invoices pull & readers","name":"explore-invoices","prompt":"x"}},{"type":"tool_use","id":"tu_sv1","name":"Agent","input":{"description":"Survey the readers","name":"survey-readers","prompt":"x"}}]}}
{"type":"user","timestamp":"2026-08-04T10:04:30Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_an1","content":"Async agent launched successfully (agentId: an1)"},{"type":"tool_result","tool_use_id":"tu_ex1","content":"Async agent launched successfully (agentId: ex1)"},{"type":"tool_result","tool_use_id":"tu_sv1","content":"Async agent launched successfully (agentId: sv1)"}]}}
EOF

# TT-20's implementation (opus, before its review start), the review that sets the lane boundary,
# and the post-review fix batch (sonnet). Descriptions carry the issue id.
cat > "$SUB9/agent-i1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:05:00Z","agentId":"i1","isSidechain":true,"message":{"role":"assistant","id":"msg_i1","model":"claude-opus-5","usage":{"input_tokens":5,"output_tokens":100},"content":[{"type":"text","text":"built"}]}}
EOF
cat > "$SUB9/agent-i1.meta.json" <<'EOF'
{"agentType":"developer","description":"Implement TT-20 widget","toolUseId":"tu_i1","spawnDepth":1}
EOF
cat > "$SUB9/agent-r1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:10:00Z","agentId":"r1","isSidechain":true,"message":{"role":"assistant","id":"msg_r1","model":"claude-opus-5","usage":{"input_tokens":5,"output_tokens":50},"content":[{"type":"text","text":"reviewed"}]}}
EOF
cat > "$SUB9/agent-r1.meta.json" <<'EOF'
{"agentType":"quality-reviewer","description":"Adversarial review TT-20","toolUseId":"tu_r1","spawnDepth":1}
EOF
cat > "$SUB9/agent-f1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:15:00Z","agentId":"f1","isSidechain":true,"message":{"role":"assistant","id":"msg_f1","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":200},"content":[{"type":"text","text":"fixed"}]}}
EOF
cat > "$SUB9/agent-f1.meta.json" <<'EOF'
{"agentType":"developer","description":"Fix TT-20 review findings","toolUseId":"tu_f1","spawnDepth":1}
EOF
# TT-24 is in no ledger list and carries no tag — a session killed between its review and Step 4. The
# verifier dispatch alone makes its verdict the fleet's; its untagged finding keeps it out of the tier join.
cat > "$SUB9/agent-v1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T11:40:00Z","agentId":"v1","isSidechain":true,"message":{"role":"assistant","id":"msg_v1","model":"claude-opus-5","content":[{"type":"text","text":"verified"}]}}
EOF
cat > "$SUB9/agent-v1.meta.json" <<'EOF'
{"agentType":"quality-verifier","description":"Verify fix delta TT-24","toolUseId":"tu_v1","spawnDepth":1}
EOF
cat > "$CK9/tmp/quality-review-verdict-tt-24.md" <<'EOF'
Verdict: passed-after-fixes
Cycles: 2
Findings resolved: 1 (MED: stale cache key)
Deferred filed as issues: none
EOF
# NAMED developer dispatch — the meta shape a live `Agent(name: …, subagent_type: developer)` writes
# (snapshotted from the 2026-09-16 BFP fleet): agentType is the NAME, customAgentType the real type.
# Tokens must land under developer/, the lane join must read it as TT-23's sonnet implementation.
cat > "$SUB9/agent-an1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:06:00Z","agentId":"an1","isSidechain":true,"message":{"role":"assistant","id":"msg_an1","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":70},"content":[{"type":"text","text":"built the exporter"}]}}
EOF
cat > "$SUB9/agent-an1.meta.json" <<'EOF'
{"agentType":"tt23-dev-a","description":"Implement TT-23 exporter","name":"tt23-dev-a","spawnDepth":0,"requestShape":"background","requestNonInteractive":true,"model":"sonnet","taskKind":"in_process_teammate","teamName":"session-gg999999","color":"blue","customAgentType":"developer","permissionMode":"auto"}
EOF
# NAMED dispatches of BUILT-IN types: the harness writes no customAgentType for these, so the name is
# the only type on the meta and the parent's tool_use input (above) is the only record of the real one.
# Measured 2026-09-16: five `Agent(subagent_type: "Explore", name: "explore-…")` dispatches rendered as
# five one-off token rows (77k output tokens) and were first misread as general-purpose. Tokens land
# under Explore/; a named dispatch with NO subagent_type is general-purpose; a name with no matching
# tool_use (orphan-name) stays the name — the honest residual.
cat > "$SUB9/agent-ex1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:06:30Z","agentId":"ex1","isSidechain":true,"message":{"role":"assistant","id":"msg_ex1","model":"claude-opus-5","usage":{"input_tokens":5,"output_tokens":90},"content":[{"type":"text","text":"mapped"}]}}
EOF
cat > "$SUB9/agent-ex1.meta.json" <<'EOF'
{"agentType":"explore-invoices","description":"Map invoices pull & readers","name":"explore-invoices","spawnDepth":0,"requestShape":"background","requestNonInteractive":true,"model":"opus","taskKind":"in_process_teammate","teamName":"session-gg999999","color":"blue","planModeRequired":false,"permissionMode":"auto"}
EOF
cat > "$SUB9/agent-sv1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:06:40Z","agentId":"sv1","isSidechain":true,"message":{"role":"assistant","id":"msg_sv1","model":"claude-opus-5","usage":{"input_tokens":5,"output_tokens":40},"content":[{"type":"text","text":"surveyed"}]}}
EOF
cat > "$SUB9/agent-sv1.meta.json" <<'EOF'
{"agentType":"survey-readers","description":"Survey the readers","name":"survey-readers","spawnDepth":0,"requestShape":"background","model":"opus","taskKind":"in_process_teammate","teamName":"session-gg999999","permissionMode":"auto"}
EOF
cat > "$SUB9/agent-nm1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:06:50Z","agentId":"nm1","isSidechain":true,"message":{"role":"assistant","id":"msg_nm1","model":"claude-opus-5","usage":{"input_tokens":5,"output_tokens":20},"content":[{"type":"text","text":"unmatched"}]}}
EOF
cat > "$SUB9/agent-nm1.meta.json" <<'EOF'
{"agentType":"orphan-name","description":"Named with no surviving tool_use","name":"orphan-name","spawnDepth":0,"taskKind":"in_process_teammate","teamName":"session-gg999999"}
EOF
# Issue-less developer dispatch (no id in description, no user row): must land in `unattributed`,
# never guessed into a lane.
cat > "$SUB9/agent-u1.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-08-04T10:12:00Z","agentId":"u1","isSidechain":true,"message":{"role":"assistant","id":"msg_u1","model":"claude-opus-5","usage":{"input_tokens":5,"output_tokens":30},"content":[{"type":"text","text":"measured"}]}}
EOF
cat > "$SUB9/agent-u1.meta.json" <<'EOF'
{"agentType":"developer","description":"probe reachability","toolUseId":"tu_u1","spawnDepth":1}
EOF
# Description names no issue but the dispatch prompt does (modal id wins; TT-9 is a context
# mention) — the fallback path. TT-22 has no reviewer dispatch, so this is impl by definition.
cat > "$SUB9/agent-p1.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-04T10:07:00Z","agentId":"p1","isSidechain":true,"message":{"role":"user","content":"Task for developer: TT-22 needs the resolver converged. TT-22's plan is the latest comment; context in TT-9."}}
{"type":"assistant","timestamp":"2026-08-04T10:08:00Z","agentId":"p1","isSidechain":true,"message":{"role":"assistant","id":"msg_p1","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":40},"content":[{"type":"text","text":"converged"}]}}
EOF
cat > "$SUB9/agent-p1.meta.json" <<'EOF'
{"agentType":"developer","description":"Converge the resolver","toolUseId":"tu_p1","spawnDepth":1}
EOF

J9="$WORK/out9.json"
MD9="$WORK/out9.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK9" --all --json > "$J9" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK9" --all > "$MD9" 2>&1
q9() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J9"; }
ck "impl lane by model"   "{'claude-sonnet-5': 110, 'claude-opus-5': 100}" "$(q9 "d['developer_lanes']['impl']")"
ck "fix lane by model"    "{'claude-sonnet-5': 200}" "$(q9 "d['developer_lanes']['fix']")"
ck "unattributed lane"    "{'claude-opus-5': 30}"    "$(q9 "d['developer_lanes']['unattributed']")"
ck "tt20 implemented_by"  "['claude-opus-5']" "$(q9 "[v for v in d['review_churn'] if v['issue']=='TT-20'][0]['implemented_by']")"
ck "review dispatch makes it the fleet's" "['gg999999']" "$(q9 "[v['run'] for v in d['review_churn'] if v['issue']=='TT-24']")"
ck "tt21 main-loop"       "['main-loop']"     "$(q9 "[v for v in d['review_churn'] if v['issue']=='TT-21'][0]['implemented_by']")"
ck "tt23 named dispatch by custom type" "['claude-sonnet-5']" "$(q9 "[v for v in d['review_churn'] if v['issue']=='TT-23'][0]['implemented_by']")"
ck "tier join sonnet"     "{'n': 1, 'mean': 2.0, 'median': 2, 'values': [2]}" "$(q9 "d['impl_origin_by_tier']['sonnet']")"
ck "named dispatch tokens under developer" "310" "$(q9 "d['output_tokens']['developer/claude-sonnet-5']")"
ck "no one-off row for the name" "False" "$(q9 "any(k.startswith('tt23-dev-a') for k in d['output_tokens'])")"
ck "named Explore lands under its type"         "90"    "$(q9 "d['output_tokens']['Explore/claude-opus-5']")"
ck "no one-off row for the Explore name"        "False" "$(q9 "any(k.startswith('explore-') for k in d['output_tokens'])")"
ck "named typeless dispatch is general-purpose" "40"    "$(q9 "d['output_tokens']['general-purpose/claude-opus-5']")"
ck "unmatched name stays the name"              "20"    "$(q9 "d['output_tokens']['orphan-name/claude-opus-5']")"
ck "named dispatches counted"                   "3"     "$(q9 "d['sessions'][0]['named_dispatches']")"
ck_has "named dispatches in totals"             "3 named dispatches" "$MD9"
ck "tt23 severity expanded" "{'HIGH': 3, 'MED': 3}" "$(q9 "[v for v in d['review_churn'] if v['issue']=='TT-23'][0]['severity']")"
ck "tt23 origins expanded"  "{'test': 4, 'impl': 2, 'plan': 1}" "$(q9 "[v for v in d['review_churn'] if v['issue']=='TT-23'][0]['origin']")"
ck "existing citation is not a filing" "0.33" "$(q9 "d['filed_per_shipped']")"
ck "tt23 appends file nothing" "[]" "$(q9 "[v for v in d['review_churn'] if v['issue']=='TT-23'][0]['filed']")"
ck "tier join opus"       "{'n': 1, 'mean': 2.0, 'median': 2, 'values': [2]}" "$(q9 "d['impl_origin_by_tier']['opus']")"
ck "tier join main-loop"  "{'n': 1, 'mean': 1.0, 'median': 1, 'values': [1]}" "$(q9 "d['impl_origin_by_tier']['main-loop']")"
ck_has "churn impl-by header" "| filed | impl by |" "$MD9"
ck_has "tt20 row impl by"     "| TT-20 | \`gg999999\` | passed-after-fixes | 2 | 3 | 0/1/2 | impl:2 test:1 | 0 | opus |" "$MD9"
ck_has "tt21 row main-loop"   "| TT-21 | \`gg999999\` | passed | 1 | 1 | 0/0/1 | impl:1 | 1 | main-loop |" "$MD9"
ck_has "tt23 row expanded"    "| TT-23 | \`gg999999\` | passed-after-fixes | 2 | 7 | 0/3/3 | test:4 impl:2 plan:1 | 0 | sonnet |" "$MD9"
ck_has "join line groups"     "opus n=1 · mean 2.0 · median 2.0" "$MD9"
ck_has "lanes line split"     "implementation 210 (claude-sonnet-5 110, claude-opus-5 100) · post-review fix 200 (claude-sonnet-5 200) · unattributed 30" "$MD9"

# First fixture's new fields: agent-t1 ("fix batch", no issue id, no prompt row) stays unattributed;
# TT-1 shipped and TT-3 failed in a session WITH dispatch records but no impl dispatch -> main-loop. TT-3's
# old-format verdict (origin-untagged, 2 findings) and TT-4's off-schema one (no Findings resolved line, so
# a parsed 0) must both stay OUT of the tier join rather than counting as zero impl findings.
ck "t1 stays unattributed" "{'claude-sonnet-5': 700}" "$(q "d['developer_lanes']['unattributed']")"
ck "tt1 main-loop fallback" "['main-loop']" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-1'][0]['implemented_by']")"
ck "tt3 failed main-loop" "['main-loop']" "$(q "[v for v in d['review_churn'] if v['issue']=='TT-3'][0]['implemented_by']")"
# A {…,…} literal at the $(q …) call site is brace-expanded: bash's textual brace pass cannot see
# that the braces sit inside a nested quoted string, so the word splits at the comma and q runs twice
# on the halves, each a python error → empty $3. A variable passes through intact — parameter
# expansion runs after brace expansion.
TIER_JOIN_EXPR="{k: v['values'] for k, v in d['impl_origin_by_tier'].items()}"
ck "untagged verdict out of join" "{'main-loop': [1]}" "$(q "$TIER_JOIN_EXPR")"

# ---- stale-session fixture: file touched in-window, last ACTIVITY long before it ----
# The 2026-08-13 fault. Transcript trailing metadata (ai-title/agent-name rows) touched a session
# whose last real message was Aug 10 05:56 UTC, and the adoption pass's transcript-mtime filter
# pooled it into an Aug 13 retro: 25 shipped reported for a fleet that shipped 19, 49.8
# session-hours for 36.9, and a 12.9h/1.05M-token session inside every fleet total and both peak
# windows. mtime is not activity — the window gates on the measured last message timestamp and
# reports the exclusion. Fixture files are created NOW (fresh mtimes) with hardcoded old row
# timestamps, which is exactly the bug's shape and stays stale for any future clock.
CK10="$WORK/checkout10"
mkdir -p "$CK10/tmp"
git -C "$CK10" init -q 2>/dev/null
git -C "$CK10" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-30: current work"
M10="$(git -C "$CK10" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M10"

cat > "$CK10/tmp/auto-state-stale0001.json" <<'EOF'
{"status": "stopped", "reason": "an earlier fleet's deadline", "shipped": ["TT-90"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M10/stale0001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-08-01T09:00:00Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-08-01T21:00:00Z","message":{"role":"assistant","id":"msg_ST","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":5000},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-90 done"}]}}
EOF

# With ONLY the stale session matched, the run must refuse with a diagnosis naming it — an empty
# report or a zero-division would read as "no fleet ran" against a tree that plainly has one.
if CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK10" --hours 24 --json > "$WORK/out10a.json" 2>"$WORK/err10a"; then
  FAIL=$((FAIL+1)); echo "FAIL: all-stale run must exit non-zero"
else
  PASS=$((PASS+1))
fi
ck_has "all-stale names the run" "stale0001" "$WORK/err10a"

# A live session alongside it: the stale one is excluded and REPORTED; every total is live-only.
cat > "$CK10/tmp/auto-state-live0001.json" <<'EOF'
{"status": "halted", "reason": "deadline", "shipped": ["TT-30"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M10/live0001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 7000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 3000)","message":{"role":"assistant","id":"msg_LV","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":800},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-30 done"}]}}
EOF
J10="$WORK/out10.json"
MD10="$WORK/out10.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK10" --hours 24 --json > "$J10" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK10" --hours 24 > "$MD10" 2>&1
q10() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J10"; }
ck "stale session excluded"      "['live0001']" "$(q10 "sorted(s['run_key'] for s in d['sessions'])")"
ck "exclusion reported"          "stale0001"    "$(q10 "d['excluded_stale'][0]['run_key']")"
ck "exclusion carries end time"  "2026-08-01T21:00:00Z" "$(q10 "d['excluded_stale'][0]['ended']")"
ck "fleet tokens live-only"      "800"          "$(q10 "sum(d['output_tokens'].values())")"
ck "per-shipped live-only"       "800"          "$(q10 "d['per_shipped']['output_tokens']")"
ck "peak window live-only"       "800"          "$(q10 "d['windows']['peak_5h_output_tokens']")"
ck_has "md notes the exclusion"  "Excluded from the window" "$MD10"
ck_has "md names the stale run"  "\`stale0001\` (ended 2026-08-01T21:00:00Z)" "$MD10"
ck_lacks "stale row absent from table" "| \`stale0001\`" "$MD10"
# An --all run has no cutoff and must keep the stale session — the gate is the window's, not global.
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK10" --all --json > "$WORK/out10b.json" 2>/dev/null
ck "--all keeps both" "2" "$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))['sessions']))" "$WORK/out10b.json")"

# ---- trend + provenance fixture: history ledger, ctx buckets at scale, Linear join ----
# The 2026-08-14 finding this schema extension exists for: cost-per-issue climbed $90 -> $161 across
# five fleets whose reports nothing diffed, with 91% of billable volume at >200k context and a
# growing share of ships being issues the pipeline filed for itself. Three assertions pin the three
# gauges: the history row (recorded, deduped by session set, appended per disjoint set, refused per overlapping set), the >=200k
# context share, and the shipped-issue provenance classes.
CK11="$WORK/checkout11"
mkdir -p "$CK11/tmp"
git -C "$CK11" init -q 2>/dev/null
git -C "$CK11" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-70: land it"
M11="$(git -C "$CK11" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M11"

cat > "$CK11/tmp/auto-state-ee555555.json" <<'EOF'
{"status": "drained", "reason": "deadline", "shipped": ["TT-70"], "canceled": [], "skipped": [], "failed": []}
EOF
# ctx per call: 450,010 (ge400k) + 250,010 (200_400k) + 10 (lt50k) -> ge200k share ~1.0.
cat > "$WORK/projects/$M11/ee555555-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 7200)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 7000)","message":{"role":"assistant","id":"msg_P","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":450000,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-70 done"}]}}
{"type":"assistant","timestamp":"$(ts_ago 6900)","message":{"role":"assistant","id":"msg_Q","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":250000,"output_tokens":100},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"$(ts_ago 6800)","message":{"role":"assistant","id":"msg_R","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"AUTO-HALTED: deadline"}]}}
EOF
# Linear export for the provenance join: TT-70 created 3 days before the fleet started, by the
# review pipeline's own filing — the week_before class, fresh share 1.0.
cat > "$CK11/tmp/fleet-shipped-issues.json" <<EOF
{"data":{"issues":{"nodes":[{"identifier":"TT-70","createdAt":"$(ts_ago 259200)","creator":{"name":"quality-review-bot"}}]}}}
EOF

J11="$WORK/out11.json"
MD11="$WORK/out11.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --hours 24 --json > "$J11" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --hours 24 > "$MD11" 2>&1
q11() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J11"; }
ck "ctx ge400k bucket"     "450010" "$(q11 "d['sessions'][0]['context_volume_tokens']['ge400k']")"
ck "ctx 200_400k bucket"   "250010" "$(q11 "d['sessions'][0]['context_volume_tokens']['200_400k']")"
ck "fleet ge200k share"    "1.0"    "$(q11 "d['context_distribution']['share_ge200k']")"
ck "prov class"            "week_before" "$(q11 "d['shipped_provenance']['issues']['TT-70']['class']")"
ck "prov creator"          "quality-review-bot" "$(q11 "d['shipped_provenance']['issues']['TT-70']['creator']")"
ck "prov fresh share"      "1.0"    "$(q11 "d['shipped_provenance']['fresh_shipped_share']")"
ck_has "md ctx cell 100%"       "| 100% |" "$MD11"
ck_has "md prov week-before"    "1 in the 7 days before launch" "$MD11"
ck_has "md prov fresh share"    "Fresh share **100%**" "$MD11"
ck_has "md prov creator"        "quality-review-bot (1)" "$MD11"
ck_has "md trend section"       "## Cross-run trend" "$MD11"
ck_has "md trend current mark"  " ←" "$MD11"
ck_has "md tests line: a diff with no spec or story files is measured at net 0" "Tests per shipped issue: +0.0 rspec examples, +0.0 vitest tests, +0.0 story exports (net declarations across 1 of 1 landed ships" "$MD11"
# History: the json + md runs above measured the SAME session set -> one row, not two (dedupe).
ck "history dedupes rerun"  "1" "$(wc -l < "$CK11/tmp/fleet-metrics-history.jsonl" | tr -d ' ')"
ck "history in json"        "1" "$(q11 "len(d['history'])")"
# (30 input x $5 + 700,000 cache-read x $0.50 + 300 output x $25) / 1e6 = $0.36, over 1 ship.
ck "history cost/ship"      "0.36" "$(q11 "d['history'][0]['cost_per_shipped_usd']")"
ck "history ge200k share"   "1.0"  "$(q11 "d['history'][0]['ctx_share_ge200k']")"

# A second session joins the fleet: the set grows from one key to two and shares ee555555 with the row the
# first run wrote — the shape a top-up leaves — so the run is REFUSED and the ledger keeps its one row (arm 26
# has the full contract). A disjoint set appends, and the identical set still replaces its own row — the trend
# is per-fleet, not last-writer-wins.
cat > "$CK11/tmp/auto-state-ff666666.json" <<'EOF'
{"status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M11/ff666666-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 3600)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 3000)","message":{"role":"assistant","id":"msg_T","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"AUTO-HALTED: deadline"}]}}
EOF
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --hours 24 > /dev/null 2>"$WORK/err11"
ck "history refuses an overlapping set" "1" "$(wc -l < "$CK11/tmp/fleet-metrics-history.jsonl" | tr -d ' ')"
ck_has "overlap names the shared key" "this session set shares ee555555 with the trend row" "$WORK/err11"
ck_has "overlap writes nothing"       "No trend row written." "$WORK/err11"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --sessions ff666666 > /dev/null 2>&1
ck "history appends a disjoint set" "2" "$(wc -l < "$CK11/tmp/fleet-metrics-history.jsonl" | tr -d ' ')"

# ---- exact-set and --until scoping: overlapping fleets in one window ----
# The 2026-08-18 retro's gap: three fleets overlapped the window, no invocation could isolate the
# one under review, and the history append stamped a 12-session row with the PREVIOUS fleet's
# start. A fleet is a session set, not a time range — --sessions selects exactly that set, and the
# history row (keyed by session_set) then describes the selected fleet, replacing its own earlier
# row rather than minting a mislabeled one. CK11 carries two sessions with distinct starts
# (ee555555 ~2h ago, ff666666 ~1h ago), so it doubles as the overlap fixture.
J12="$WORK/out12.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --sessions ee555555 --json > "$J12" 2>/dev/null
q12() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J12"; }
ck "exact set selects one"    "['ee555555']" "$(q12 "sorted(s['run_key'] for s in d['sessions'])")"
ck "exact set replaces its history row" "2" "$(wc -l < "$CK11/tmp/fleet-metrics-history.jsonl" | tr -d ' ')"
ck "history row keyed to the set" "1" "$(python3 -c "
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
print(len([r for r in rows if r['session_set']=='ee555555']))" "$CK11/tmp/fleet-metrics-history.jsonl")"

# A requested key with nothing on disk is a hard error — a silent drop would report a smaller
# fleet than requested, the exact mislabeling --sessions exists to prevent.
if CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --sessions ee555555,nosuchkey --json > /dev/null 2>"$WORK/err12"; then
  FAIL=$((FAIL+1)); echo "FAIL: unknown --sessions key must exit non-zero"
else
  PASS=$((PASS+1))
fi
ck_has "missing key named" "nosuchkey" "$WORK/err12"

# An explicitly named key overrides the is_auto_session probe (the operator named it), and the
# verdict sweep scopes to the selected set's own activity span — CHECKOUT's three verdict files
# have fresh mtimes while 99900001's span is 2026-08-04, so none may pool in.
J13="$WORK/out13.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CHECKOUT" --sessions 99900001 --json > "$J13" 2>/dev/null
q13() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J13"; }
ck "named key skips auto probe" "['99900001']" "$(q13 "sorted(s['run_key'] for s in d['sessions'])")"
ck "verdicts scoped to set span" "0" "$(q13 "len(d['review_churn'])")"

# --until excludes the later fleet's session by its own FIRST ACTIVITY (mtimes are last-writes),
# and reports the exclusion as a late start rather than pooling it into this fleet's totals.
J14="$WORK/out14.json"
MD14="$WORK/out14.md"
UNTIL="$(python3 -c "from datetime import datetime,timezone,timedelta; print((datetime.now(timezone.utc)-timedelta(seconds=5000)).strftime('%Y-%m-%dT%H:%M:%S'))")"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --hours 24 --until "$UNTIL" --json > "$J14" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK11" --hours 24 --until "$UNTIL" > "$MD14" 2>&1
q14() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J14"; }
ck "--until keeps the earlier fleet" "['ee555555']" "$(q14 "sorted(s['run_key'] for s in d['sessions'])")"
ck "--until reports the late start"  "ff666666"     "$(q14 "d['excluded_stale'][0]['run_key']")"
ck "late exclusion says started"     "1"            "$(q14 "len([e for e in d['excluded_stale'] if 'started' in e])")"
ck_has "md reports late exclusion"   "started " "$MD14"

# ---- launch_epoch boundary: a PRIOR fleet's ledger must not ride this fleet's numbers ----
# Measured 2026-08-21: a prior session's ledger mtime tied fleet-deadline.json's launch_epoch to the
# second. Both the `-lt`/`<` comparison and the session filter alone let it through, so a finished
# 4.6h session with 2 pre-launch ships rode a whole retro as a fleet member — shipped 5 -> 7,
# session-hours 7.4 -> 12.0, churn 5 reviews -> 7, severity 0/3/19 -> 1/5/28 — and /fleet-status
# showed it ALIVE, sending the operator after a phantom idle session for four consecutive checks.
# Three arms, because the bug had three independent limbs.
CK12="$WORK/checkout12"
mkdir -p "$CK12/tmp"
git -C "$CK12" init -q 2>/dev/null
git -C "$CK12" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-41: fleet work"
M12="$(git -C "$CK12" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M12"

LAUNCH=$(python3 -c "import time; print(int(time.time()) - 7200)")
cat > "$CK12/tmp/fleet-deadline-team.json" <<EOF
{"deadline_epoch": $((LAUNCH + 43200)), "deadline": "test", "count": 1, "launch_epoch": $LAUNCH}
EOF

# Numeric ids, because churn keeps only verdicts for issues the session set worked and a verdict's id is
# its uppercased filename stem: the fleet ships TT-41, the prior run TT-42, and tt-43 is an interactive
# review persisted after launch that no session worked.
for run in prior001 fleet001; do
  id=TT-42; [ "$run" = fleet001 ] && id=TT-41
  cat > "$CK12/tmp/auto-state-$run.json" <<EOF
{"status": "drained", "reason": "deadline", "shipped": ["$id"], "canceled": [], "skipped": [], "failed": []}
EOF
  cat > "$WORK/projects/$M12/$run-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 1200)","message":{"role":"assistant","id":"msg_$run","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":400},"content":[{"type":"text","text":"SHIPPED-MERGE: $id done"}]}}
EOF
done
cat > "$CK12/tmp/quality-review-verdict-tt-42.md" <<'EOF'
# /quality-review verdict — TT-42
Verdict: passed-after-fixes
Cycles: 2
Findings resolved: 6 (HIGH/impl: prior fleet finding)
EOF
cat > "$CK12/tmp/quality-review-verdict-tt-41.md" <<'EOF'
# /quality-review verdict — TT-41
Verdict: passed-after-fixes
Cycles: 1
Findings resolved: 2 (MED/plan: this fleet finding)
EOF
cat > "$CK12/tmp/quality-review-verdict-tt-43.md" <<'EOF'
# /quality-review verdict — TT-43
Verdict: passed-after-fixes
Cycles: 3
Findings resolved: 9 (HIGH/impl: interactive review finding)
EOF

# The tie itself, carried with a SUB-SECOND remainder. launch_epoch is whole seconds while st_mtime
# is a float, so a raw `<=` compares ...573.448 against ...573 and passes the prior ledger through —
# the first fix for this bug was inert for exactly that reason and its suite went green anyway.
python3 - "$CK12" "$LAUNCH" <<'PY'
import os, sys, pathlib
ck, launch = pathlib.Path(sys.argv[1]), int(sys.argv[2])
for name, mt in (("tmp/auto-state-prior001.json", launch + 0.448),
                 ("tmp/quality-review-verdict-tt-42.md", launch + 0.9),
                 ("tmp/auto-state-fleet001.json", launch + 60),
                 ("tmp/quality-review-verdict-tt-41.md", launch + 60),
                 ("tmp/quality-review-verdict-tt-43.md", launch + 60)):
    os.utime(ck / name, (mt, mt))
PY

J12="$WORK/out12.json"; MD12="$WORK/out12.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK12" --hours 24 --json > "$J12" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK12" --hours 24 > "$MD12" 2>&1
q12() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J12"; }
ck "launch tie: prior ledger excluded"   "['fleet001']" "$(q12 "sorted(s['run_key'] for s in d['sessions'])")"
# The excluded key must also be seeded into the ledgerless pass's seen set, or that pass re-adopts
# the state file straight off disk. `ledger_missing` is the emitted key (there is no top-level
# `ledgerless` in the JSON): this arm reddens when the seed AND the adopt-the-real-ledger branch are
# both gone, which is the shape that would resurface the prior run as a phantom ledgerless session.
ck "launch tie: no phantom ledgerless session" "0" "$(q12 "len([s for s in d['sessions'] if s['ledger_missing']])")"
ck "launch tie: tokens fleet-only"       "400" "$(q12 "sum(d['output_tokens'].values())")"
# Issue attribution alone would only move TT-42 from churn to the foreign line; the launch gate is what
# keeps it out of both, so the foreign arm reddens if the gate goes.
ck "launch tie: prior verdict excluded"  "['TT-41']" "$(q12 "sorted(v['issue'] for v in d['review_churn'])")"
ck "launch tie: fleet verdict kept"      "2"   "$(q12 "d['review_churn'][0]['findings_resolved']")"
ck "launch tie: foreign is post-launch only" "['TT-43']" "$(q12 "d['foreign_verdicts']")"
ck "launch tie: history churn fleet-only" "2.0" "$(q12 "d['history'][-1]['findings_per_review']")"
ck_lacks "launch tie: prior run absent from table" "prior001" "$MD12"

# ---- landing shape + killed-mid-loop fixture ----
# Two flags that misread the shipping conventions. (1) The merge reconciliation searched only for a
# `Merge <ID>` subject, which ONLY `/finish merge` produces — a `/finish pr` ship lands as
# `Merge pull request #N from <owner>/<branch>`, carrying the id lowercased inside the branch name
# and uppercased only in the BODY (which is why --grep finds the commit at all while --oneline shows
# a subject with no uppercase id). Measured 2026-08-20: three PR-flow ships, three false flags.
# (2) A session killed mid-loop arms wakeups normally and never terminates, so the "never armed a
# ScheduleWakeup" flag (wakeups == 0) structurally cannot see it and the run reported as clean —
# but a session that is still RUNNING has the same ledger signature, so the flag is gated on the
# recorded pid/pidStart being dead. live001 below is the control for that gate.
CK13="$WORK/checkout13"
mkdir -p "$CK13/tmp"
git -C "$CK13" init -q 2>/dev/null
git -C "$CK13" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "seed"
# TT-70 ships through the PR flow: a branch commit plus a GitHub merge commit whose SUBJECT carries
# only the lowercased id (in the branch name) and whose BODY carries the uppercase one.
git -C "$CK13" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-70: fix the pr-flow widget"
git -C "$CK13" -c user.email=t@t -c user.name=t commit -q --allow-empty \
  -m "Merge pull request #7 from acme/acme/tt-70-fix-the-pr-flow-widget" -m "TT-70: fix the pr-flow widget"
# TT-71 ships through the merge flow — the original arm must keep working.
git -C "$CK13" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-71: fix the merge-flow widget"
git -C "$CK13" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "Merge TT-71"
# TT-72 genuinely landed with no merge commit of either shape — the flag must still fire.
git -C "$CK13" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-72: fast-forwarded widget"
M13="$(git -C "$CK13" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M13"

# killed001: status still `active`, wakeups armed, NO stop-wakeup, and no live pid — the
# killed-mid-loop shape.
cat > "$CK13/tmp/auto-state-killed001.json" <<'EOF'
{"status": "active", "reason": "", "shipped": ["TT-70", "TT-71", "TT-72"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M13/killed001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 5000)","message":{"role":"assistant","id":"msg_k1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-70 done"},{"type":"tool_use","id":"tu_k1","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"next"}}]}}
{"type":"assistant","timestamp":"$(ts_ago 4000)","message":{"role":"assistant","id":"msg_k2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-71 done"},{"type":"tool_use","id":"tu_k2","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"next"}}]}}
{"type":"assistant","timestamp":"$(ts_ago 3000)","message":{"role":"assistant","id":"msg_k3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-72 done"},{"type":"tool_use","id":"tu_k3","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"next"}}]}}
EOF
# live001: the SAME ledger signature as killed001 — active, wakeups armed, no stop — but its
# recorded pid/pidStart name this very test process, which is alive. Only the liveness gate can
# tell the two apart, so removing that gate reddens this arm alone.
LIVE_START="$(ps -p $$ -o lstart= | tr -s ' ' | sed 's/^ //;s/ $//')"
cat > "$CK13/tmp/auto-state-live001.json" <<EOF
{"status": "active", "reason": "", "shipped": [], "canceled": [], "skipped": [], "failed": [], "pid": $$, "pidStart": "$LIVE_START"}
EOF
cat > "$WORK/projects/$M13/live001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 2500)","message":{"role":"assistant","id":"msg_l1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"tu_l1","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"next"}}]}}
EOF
# clean001: the second control — armed wakeups AND a stop, ledger drained. Must not trip the flag.
cat > "$CK13/tmp/auto-state-clean001.json" <<'EOF'
{"status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M13/clean001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 2000)","message":{"role":"assistant","id":"msg_c1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"tu_c1","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"idle"}}]}}
{"type":"assistant","timestamp":"$(ts_ago 1000)","message":{"role":"assistant","id":"msg_c2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"tu_c2","name":"ScheduleWakeup","input":{"stop":true}}]}}
EOF

# wounddown001: the COMPLEMENT of killed001 — the loop ended as designed (a NO-CANDIDATES terminal
# tag and a stop-wakeup) and only the ledger's terminal-status write was dropped. Deliberately
# carries NO pid, so the flag must fire with no liveness evidence at all: the recorded pid is the
# shared fleet root, so a liveness gate here would suppress the flag exactly when a mid-fleet
# operator needs it. Measured 2026-08-22 on a session that had shipped all 3 of its issues.
cat > "$CK13/tmp/auto-state-wounddown001.json" <<'EOF'
{"status": "active", "reason": "", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M13/wounddown001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 2400)","message":{"role":"assistant","id":"msg_w1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"tu_w1","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"next"}}]}}
{"type":"assistant","timestamp":"$(ts_ago 1200)","message":{"role":"assistant","id":"msg_w2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"},{"type":"tool_use","id":"tu_w2","name":"ScheduleWakeup","input":{"stop":true}}]}}
EOF

# taggedonly001: the case the mutual-exclusivity clause exists for, and the ONLY arm that pins it.
# Status active, wakeups armed, NO stop-wakeup and a dead pid — killed001's exact signature — but it
# emitted a terminal tag, so the loop DID end as designed. Without `terminal_tags == 0` on the kill
# guard this session is reported as killed mid-loop, sending an operator hunting for a stranded
# Linear claim and a preserved worktree that do not exist.
cat > "$CK13/tmp/auto-state-taggedonly001.json" <<'EOF'
{"status": "active", "reason": "", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M13/taggedonly001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 2400)","message":{"role":"assistant","id":"msg_t1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"tu_t1","name":"ScheduleWakeup","input":{"delaySeconds":1200,"reason":"next"}}]}}
{"type":"assistant","timestamp":"$(ts_ago 1100)","message":{"role":"assistant","id":"msg_t2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"AUTO-HALTED: circuit breaker"}]}}
EOF

MD13="$WORK/out13b.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK13" --hours 24 > "$MD13" 2>&1
# The PR-flow and merge-flow ships must both resolve; only the genuinely-unmerged one is named.
NOMERGE="$(grep -F -e 'Landed without a merge commit of either shape' "$MD13" || true)"
ck "landing: PR-flow ship resolves"     "0" "$(printf '%s' "$NOMERGE" | grep -c 'TT-70' || true)"
ck "landing: merge-flow ship resolves"  "0" "$(printf '%s' "$NOMERGE" | grep -c 'TT-71' || true)"
ck "landing: unmerged still flagged"    "1" "$(printf '%s' "$NOMERGE" | grep -c 'TT-72' || true)"
ck_has "landing: message names both shapes" "Merge pull request #N from" "$MD13"
ck_has   "killed: mid-loop death flagged"  "\`killed001\` ended without recording an outcome" "$MD13"
if [ "$LIVENESS_PROBE" = yes ]; then
  ck_lacks "killed: live session not flagged" "\`live001\` ended without recording an outcome"  "$MD13"
else
  skip "killed: live session not flagged — no process-liveness probe on this platform (Windows)"
fi
ck_lacks "killed: drained control clean"   "\`clean001\` ended without recording an outcome"  "$MD13"
ck_lacks "killed: run not reported clean"  "- None. Every session armed its heartbeat"        "$MD13"
ck_has   "wounddown: unfinalized ledger flagged" "\`wounddown001\` wound down but never finalized" "$MD13"
ck_lacks "wounddown: not also called killed"     "\`wounddown001\` ended without recording"        "$MD13"
ck_has   "taggedonly: terminal tag alone flagged" "\`taggedonly001\` wound down but never finalized" "$MD13"
ck_lacks "taggedonly: kill guard yields to it"    "\`taggedonly001\` ended without recording"        "$MD13"
ck_lacks "killed: not called wound down"         "\`killed001\` wound down but never finalized"    "$MD13"
ck_lacks "live: not called wound down"           "\`live001\` wound down but never finalized"      "$MD13"
ck_lacks "clean: drained control not flagged"    "\`clean001\` wound down but never finalized"     "$MD13"

# ---- 14. --sessions must not silently drop a ledger-less session from its own fleet ----
# The 2026-08-25 retro reported 3 sessions/18.1h/9 shipped from a --sessions scoping. The flag is
# documented to override every window flag, so it also carries NO time bound: every ledger-less
# /auto session the project ever held reads as "excluded". Only one overlapping the measured
# fleet's OWN span can be work this report is missing — that bound is what this case pins.
stamp14() { python3 -c 'import time,sys; print(time.strftime("%Y%m%d%H%M.%S", time.localtime(int(time.time())-int(sys.argv[1]))))' "$1"; }
CK14="$WORK/ck14"; mkdir -p "$CK14/tmp"
git -C "$CK14" init -q 2>/dev/null
git -C "$CK14" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-90: ship it"
M14="$(git -C "$CK14" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T14="$WORK/projects/$M14"; mkdir -p "$T14"

echo '{"status":"drained","reason":"t","shipped":["TT-90"],"canceled":[],"skipped":[],"failed":[]}' \
  > "$CK14/tmp/auto-state-keep0001.json"

auto_txn() { # auto_txn <path> <start-secs-ago> <end-secs-ago>
  cat > "$1" <<EOF
{"type":"user","timestamp":"$(ts_ago "$2")","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago "$3")","message":{"role":"assistant","id":"m_$$_$3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-90 done"}]}}
EOF
}
auto_txn "$T14/keep0001-0000.jsonl" 3600 60
auto_txn "$T14/drop0001-0000.jsonl" 3000 1800   # ledger-less, INSIDE keep0001's span
auto_txn "$T14/old00001-0000.jsonl" 3000 1800   # ledger-less, mtime OUTSIDE the span
touch -t "$(stamp14 1800)" "$T14/drop0001-0000.jsonl"
touch -t "$(stamp14 0)"    "$T14/old00001-0000.jsonl"

hist14() { [ -f "$CK14/tmp/fleet-metrics-history.jsonl" ] && wc -l < "$CK14/tmp/fleet-metrics-history.jsonl" | tr -d ' ' || echo 0; }

E14="$WORK/err14.log"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK14" --sessions keep0001 > /dev/null 2> "$E14"
ck_has "partial: overlapping exclusion warned"      "excluded 1 ledger-less" "$E14"
ck_has "partial: names the overlapping session"     "drop0001" "$E14"
ck_lacks "partial: out-of-span exclusion not warned" "old00001" "$E14"
ck_has "partial: refusal explained"                 "No trend row written" "$E14"
ck "partial: trend row withheld"                    "0" "$(hist14)"

CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK14" --sessions keep0001 --allow-partial > /dev/null 2> "$E14"
ck_has "allow-partial: still warns"        "excluded 1 ledger-less" "$E14"
ck_lacks "allow-partial: no refusal line"  "No trend row written" "$E14"
ck "allow-partial: trend row written"      "1" "$(hist14)"

# Control: with no --sessions the ledger-less sessions are measured rather than excluded, so there
# is nothing to warn about and the row persists normally.
rm -f "$CK14/tmp/fleet-metrics-history.jsonl"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK14" --hours 24 > /dev/null 2> "$E14"
ck_lacks "control: no warning without --sessions" "ledger-less" "$E14"
ck "control: trend row written"                   "1" "$(hist14)"

# ---- 15. single-run /auto sessions are not fleet members; the launch's recorded set is the default scope ----
# A targeted `/auto <ID>` (or one-shot `/auto`) writes a ledger of the same shape as a loop session's, so
# a time window admits it: measured 2026-08-29, --since read 21, then 11, then 26 sessions against real
# fleets of 3 and 5. /auto stamps `mode` since 2026-08-29; an older ledger is classified from its
# transcript's opening turn; a ledger-less single run is classified the same way in the transcript sweep.
CK15="$WORK/ck15"; mkdir -p "$CK15/tmp"
git -C "$CK15" init -q 2>/dev/null
git -C "$CK15" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-95: ship it"
M15="$(git -C "$CK15" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T15="$WORK/projects/$M15"; mkdir -p "$T15"
loop_txn() { # loop_txn <path> <start-secs-ago> <end-secs-ago>
  cat > "$1" <<EOF
{"type":"user","timestamp":"$(ts_ago "$2")","message":{"role":"user","content":"<command-message>loop</command-message>\n<command-name>/loop</command-name>\n<command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago "$3")","message":{"role":"assistant","id":"m_$$_l$3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-95 done"}]}}
EOF
}
single_txn() { # single_txn <path> <start-secs-ago> <end-secs-ago> — a targeted /auto TT-95
  cat > "$1" <<EOF
{"type":"user","timestamp":"$(ts_ago "$2")","message":{"role":"user","content":"<command-message>auto</command-message>\n<command-name>/auto</command-name>\n<command-args>TT-95</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago "$3")","message":{"role":"assistant","id":"m_$$_s$3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-95 done"}]}}
EOF
}
echo '{"status":"drained","reason":"t","mode":"loop","shipped":["TT-95"],"canceled":[],"skipped":[],"failed":[]}' > "$CK15/tmp/auto-state-loop0001.json"
echo '{"status":"active","reason":"","mode":"single","shipped":["TT-95"],"canceled":[],"skipped":[],"failed":[]}' > "$CK15/tmp/auto-state-tgt00001.json"
echo '{"status":"active","reason":"","shipped":["TT-95"],"canceled":[],"skipped":[],"failed":[]}' > "$CK15/tmp/auto-state-tgt00002.json"
loop_txn   "$T15/loop0001-0000.jsonl" 3600 60
single_txn "$T15/tgt00001-0000.jsonl" 3000 1800
single_txn "$T15/tgt00002-0000.jsonl" 3000 1800   # legacy ledger without mode: classified by transcript
single_txn "$T15/tgt00003-0000.jsonl" 3000 1800   # ledger-less single run: the transcript sweep's route

MD15="$WORK/out15.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK15" --hours 24 > "$MD15" 2>&1
ck_has "single: only the loop session measured"        "sessions: 1  ·" "$MD15"
ck_has "single: scope named"                           "scope: --hours 24" "$MD15"
ck_has "single: stamped ledger excluded"               "\`tgt00001\`" "$MD15"
ck_has "single: legacy ledger classified by transcript" "\`tgt00002\`" "$MD15"
ck_has "single: ledger-less run excluded too"          "\`tgt00003\`" "$MD15"
ck_has "single: exclusion named as such"               "Not fleet members" "$MD15"
ck_lacks "single: no ran-without-ledger flag for it"   "\`tgt00003\` ran without a surviving ledger" "$MD15"

# Named explicitly, a single run still measures — the operator asked.
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK15" --sessions tgt00001 > "$MD15" 2>&1
ck_has "single: --sessions measures it"               "sessions: 1  ·" "$MD15"
ck_has "single: --sessions row present"               "| \`tgt00001\`" "$MD15"
ck_lacks "single: no exclusion note under --sessions" "Not fleet members" "$MD15"

# The launch's recorded set is the default scope when no flag scopes the run; an explicit window wins.
jq -n '{count: 1, launch_epoch: 1, fleet_sessions: ["loop0001"]}' > "$CK15/tmp/fleet-deadline-team.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK15" > "$MD15" 2>&1
ck_has "recorded set: scope named"                    "scope: fleet_sessions from tmp/fleet-deadline-team.json (1)" "$MD15"
ck_has "recorded set: member measured"                "| \`loop0001\`" "$MD15"
ck_lacks "recorded set: single run not swept in"      "\`tgt00003\`" "$MD15"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK15" --hours 24 > "$MD15" 2>&1
ck_has "recorded set: explicit window overrides"      "scope: --hours 24" "$MD15"

at_epoch() { python3 -c "from datetime import datetime,timezone; print(datetime.fromtimestamp($1,timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))"; }

# ---- 16. pool exhausted: the fleet idled on an EMPTY certified pool after its last ship ----
# Measured 2026-09-16: the last merge landed 3h before the deadline and all three sessions held on a
# keeper-gated Planned column until it — 10.4 session-hours (28% of the fleet), derived by hand from three
# jq passes while every analyzer row read clean and Flags said None. Landing times come from git because
# 6 of that fleet's 21 ships carried no SHIPPED tag in any transcript, and a tag-only tail read 3h long.
CK16="$WORK/ck16"; mkdir -p "$CK16/tmp"
git -C "$CK16" init -q 2>/dev/null
git -C "$CK16" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M16="$(git -C "$CK16" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T16="$WORK/projects/$M16"; mkdir -p "$T16"
NOW16=$(python3 -c "import time; print(int(time.time()))")
DL16=$((NOW16 - 3600))   # the deadline passed an hour ago
echo "{\"deadline_epoch\": $DL16, \"deadline\": \"test\", \"count\": 3, \"launch_epoch\": $((DL16 - 43200))}" > "$CK16/tmp/fleet-deadline-team.json"

# Session A recorded two ships; its transcript tags only TT-100 (5h before the deadline) while TT-101
# exists only as a commit landing 2h before it — the untagged shape. A transcript-only tail reads 5h here.
echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":["TT-100","TT-101"],"canceled":[],"skipped":[],"failed":[]}' > "$CK16/tmp/auto-state-pxa00001.json"
cat > "$T16/pxa00001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((DL16 - 36000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16 - 18000)))","message":{"role":"assistant","id":"m_px_a1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-100 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $DL16)","message":{"role":"assistant","id":"m_px_a2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}
EOF
GIT_COMMITTER_DATE="$(at_epoch $((DL16 - 18000)))" git -C "$CK16" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-100: fix it"
GIT_COMMITTER_DATE="$(at_epoch $((DL16 - 7200)))" git -C "$CK16" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-101: land it"
# Session B: one ship, tagged and merged 3h before the deadline.
echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":["TT-102"],"canceled":[],"skipped":[],"failed":[]}' > "$CK16/tmp/auto-state-pxb00001.json"
cat > "$T16/pxb00001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((DL16 - 36000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16 - 10800)))","message":{"role":"assistant","id":"m_px_b1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-102 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $DL16)","message":{"role":"assistant","id":"m_px_b2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}
EOF
GIT_COMMITTER_DATE="$(at_epoch $((DL16 - 10800)))" git -C "$CK16" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "Merge TT-102"
# Session C halted 8h before the deadline after an old ship: not a deadline drain, so it is excluded
# from the idle tail (its 2h span still counts toward the fleet's session-hours: 10 + 10 + 2 = 22).
echo '{"status":"halted","reason":"circuit breaker","mode":"loop","shipped":["TT-103"],"canceled":[],"skipped":[],"failed":[]}' > "$CK16/tmp/auto-state-pxc00001.json"
cat > "$T16/pxc00001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((DL16 - 36000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16 - 28800)))","message":{"role":"assistant","id":"m_px_c1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-103 done"}]}}
EOF

J16="$WORK/out16.json"; MD16="$WORK/out16.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16" --hours 24 --json > "$J16" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16" --hours 24 > "$MD16" 2>&1
q16() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J16"; }
ck "pool: last ship before the deadline"       "2.0"   "$(q16 "d['pool_exhausted']['hours_before_deadline']")"
ck "pool: idle tail is git-backed (tags alone read 8.0)" "5.0" "$(q16 "d['pool_exhausted']['idle_tail_session_hours']")"
ck "pool: idle tail share of the fleet"        "0.227" "$(q16 "d['pool_exhausted']['idle_tail_share']")"
ck "pool: per-session tails"                   "{'pxa00001': 2.0, 'pxb00001': 3.0}" "$(q16 "d['pool_exhausted']['sessions']")"
ck "pool: session row carries its tail"        "2.0"   "$(q16 "[s for s in d['sessions'] if s['run_key']=='pxa00001'][0]['idle_tail_h']")"
ck "pool: halted session excluded"             "None"  "$(q16 "[s for s in d['sessions'] if s['run_key']=='pxc00001'][0]['idle_tail_h']")"
ck "pool: landed_at in the reconciliation"     "True"  "$(q16 "d['merge_reconciliation']['TT-101']['landed_at'] is not None")"
ck "pool: history row carries the gauge"       "5.0"   "$(q16 "d['history'][-1]['idle_tail_session_hours']")"
ck_has "pool: totals line" "**Pool exhausted** — last ship 2.0h before the deadline; 5.0 session-hours (23% of the fleet) idle on an empty or gated pool (2 of 3 sessions deadline-drained: \`pxb00001\` 3.0h, \`pxa00001\` 2.0h)" "$MD16"
ck_lacks "pool: no held clause when every admitted session drained" "held to the end" "$MD16"
ck "pool: no held sessions, nothing forfeited" "{} None" "$(q16 "str(d['pool_exhausted']['held_sessions']) + ' ' + str(d['pool_exhausted']['forfeited_session_hours'])")"
ck_has "pool: trend column"                    "| idle% |" "$MD16"
ck_has "pool: trend cell"                      "| 23% |" "$MD16"
# A 20-minute tail after the last landing is the deadline doing its job, not an exhausted pool.
echo "{\"deadline_epoch\": $((DL16 - 7200 + 1200)), \"count\": 3, \"launch_epoch\": $((DL16 - 43200))}" > "$CK16/tmp/fleet-deadline-team.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16" --hours 24 > "$MD16" 2>&1
ck_lacks "pool: a 20-minute tail is not exhaustion" "**Pool exhausted**" "$MD16"
# No marker, no deadline to measure against: nulls in the JSON and no line in the report.
rm "$CK16/tmp/fleet-deadline-team.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16" --hours 24 --json > "$J16" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16" --hours 24 > "$MD16" 2>&1
ck "pool: no marker, no number"   "None" "$(q16 "d['pool_exhausted']['hours_before_deadline']")"
ck_lacks "pool: no marker, no line" "**Pool exhausted**" "$MD16"

# ---- 16b. held to the end: a session that died HOLDING on the pool never wrote `drained` ----
# Measured 2026-09-19: PLANNED-HOLD and BLOCKED-HOLD never write `drained`, so three sessions that held on a gated
# pool and were then retired by the daemon (an armed wakeup that never fired) all read `active` — the gauge printed
# nothing and idle% was `-`, while the fleet shipped nothing in its last 24.8 of 36 session-hours. The admission test
# is structural: the kill flag's own condition, a passed deadline, a FINAL wakeup with noop:true, and no Agent
# dispatch after the last landing. The tail is split at the last turn: before it is pool idle, after it is FORFEITED.
CK16H="$WORK/ck16h"; mkdir -p "$CK16H/tmp"
git -C "$CK16H" init -q 2>/dev/null
git -C "$CK16H" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M16H="$(git -C "$CK16H" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T16H="$WORK/projects/$M16H"; mkdir -p "$T16H"
DL16H=$(( $(python3 -c "import time; print(int(time.time()))") - 3600 ))   # the deadline passed an hour ago
echo "{\"deadline_epoch\": $DL16H, \"deadline\": \"test\", \"count\": 3, \"launch_epoch\": $((DL16H - 43200))}" > "$CK16H/tmp/fleet-deadline-team.json"
HOLD_WAKE='{"type":"tool_use","id":"tu_h","name":"ScheduleWakeup","input":{"delaySeconds":1800,"prompt":"/loop /auto","reason":"PLANNED-HOLD with only keeper-owned entries; re-checking in 30 minutes.","noop":true}}'

# pxh00001 HELD: shipped 6h before the deadline, then held on noop wakeups; its last turn is 4h before the deadline
# and no `drained` was ever written. 2.0h is pool idle, 4.0h is forfeited.
echo '{"status":"active","reason":"","mode":"loop","shipped":["TT-200"],"canceled":[],"skipped":[],"failed":[]}' > "$CK16H/tmp/auto-state-pxh00001.json"
cat > "$T16H/pxh00001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((DL16H - 36000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16H - 21600)))","message":{"role":"assistant","id":"m_h_a1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-200 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16H - 14400)))","message":{"role":"assistant","id":"m_h_a2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[$HOLD_WAKE]}}
EOF
GIT_COMMITTER_DATE="$(at_epoch $((DL16H - 21600)))" git -C "$CK16H" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-200: fix it"
# pxi00001 DELEGATE WAIT: the same ledger and the same final noop wakeup, but it dispatched an Agent AFTER its last
# landing — a noop wakeup is also what a session arms while review delegates run, and that is work in flight, not a
# hold. Excluded from the gauge; its dead hours are still forfeited.
echo '{"status":"active","reason":"","mode":"loop","shipped":["TT-201"],"canceled":[],"skipped":[],"failed":[]}' > "$CK16H/tmp/auto-state-pxi00001.json"
cat > "$T16H/pxi00001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((DL16H - 36000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16H - 21600)))","message":{"role":"assistant","id":"m_h_b1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-201 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16H - 18000)))","message":{"role":"assistant","id":"m_h_b2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"tu_h_ag","name":"Agent","input":{"description":"review","prompt":"review the delta","subagent_type":"quality-verifier"}}]}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16H - 14400)))","message":{"role":"assistant","id":"m_h_b3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[$HOLD_WAKE]}}
EOF
GIT_COMMITTER_DATE="$(at_epoch $((DL16H - 21600)))" git -C "$CK16H" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-201: fix it"
# pxj00001 DRAINED control: shipped 2h before the deadline and drained on it.
echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":["TT-202"],"canceled":[],"skipped":[],"failed":[]}' > "$CK16H/tmp/auto-state-pxj00001.json"
cat > "$T16H/pxj00001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((DL16H - 36000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((DL16H - 7200)))","message":{"role":"assistant","id":"m_h_c1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-202 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $DL16H)","message":{"role":"assistant","id":"m_h_c2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached (test) — 1/0/0/0 this run."},{"type":"tool_use","id":"tu_h_c","name":"ScheduleWakeup","input":{"stop":true}}]}}
EOF
GIT_COMMITTER_DATE="$(at_epoch $((DL16H - 7200)))" git -C "$CK16H" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-202: fix it"

J16H="$WORK/out16h.json"; MD16H="$WORK/out16h.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16H" --hours 24 --json > "$J16H" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16H" --hours 24 > "$MD16H" 2>&1
q16h() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J16H"; }
ck "held: admitted with its tail CLIPPED at the last turn" "{'pxh00001': {'held_h': 2.0, 'forfeited_h': 4.0}}" "$(q16h "d['pool_exhausted']['held_sessions']")"
ck "held: a delegate wait is not a hold"                  "False" "$(q16h "'pxi00001' in d['pool_exhausted']['held_sessions']")"
ck "held: the drained control keeps its own map"          "{'pxj00001': 2.0}" "$(q16h "d['pool_exhausted']['sessions']")"
ck "held: idle tail = drained 2.0 + held 2.0"             "4.0"   "$(q16h "d['pool_exhausted']['idle_tail_session_hours']")"
ck "held: every kill-shaped session forfeits its dead hours" "8.0" "$(q16h "d['pool_exhausted']['forfeited_session_hours']")"
ck "held: keyed on the fleet-wide last landing, not the smallest tail" "2.0" "$(q16h "d['pool_exhausted']['hours_before_deadline']")"
ck "held: share stays on the span denominator (4.0 / 22.0)" "0.182" "$(q16h "d['pool_exhausted']['idle_tail_share']")"
ck "held: the share never exceeds 100%"                   "True"  "$(q16h "d['pool_exhausted']['idle_tail_share'] <= 1")"
ck "held: session row carries the held tail"              "2.0 4.0" "$(q16h "' '.join(str(x) for s in d['sessions'] if s['run_key']=='pxh00001' for x in (s['idle_tail_h'], s['forfeited_h']))")"
ck "held: the delegate-wait row forfeits but idles nothing" "None 4.0" "$(q16h "' '.join(str(x) for s in d['sessions'] if s['run_key']=='pxi00001' for x in (s['idle_tail_h'], s['forfeited_h']))")"
ck "held: history row carries the forfeited hours"        "8.0"   "$(q16h "d['history'][-1]['forfeited_session_hours']")"
ck_has "held: totals line names both kinds" "(1 of 3 sessions deadline-drained, 1 held to the end without a terminal write: \`pxj00001\` 2.0h, \`pxh00001\` 2.0h held)" "$MD16H"
ck_has "held: totals line separates the forfeited hours" "a further 4.0 session-hours after those last turns were FORFEITED" "$MD16H"
ck_has "held: kill flag carries the forfeited hours and the held hours" "\`pxh00001\` ended without recording an outcome" "$MD16H"
ck_has "held: ... forfeited"    "Its last turn was 4.0h before the fleet deadline — FORFEITED session-hours, a session fault; the 2.0h before that it spent holding on the pool" "$MD16H"
ck_has "held: the delegate-wait flag forfeits without a held clause" "Its last turn was 4.0h before the fleet deadline — FORFEITED session-hours, a session fault. Check for" "$MD16H"
ck_has "held: the flag points at the daemon log" "\`~/.claude/daemon.log\` separates the two" "$MD16H"
# A deadline still in the FUTURE proves nothing about a dead-looking session: admit no one, forfeit nothing.
echo "{\"deadline_epoch\": $((DL16H + 7200)), \"count\": 3, \"launch_epoch\": $((DL16H - 43200))}" > "$CK16H/tmp/fleet-deadline-team.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16H" --hours 24 --json > "$J16H" 2>/dev/null
ck "held: a future deadline admits no held session" "{} None" "$(q16h "str(d['pool_exhausted']['held_sessions']) + ' ' + str(d['pool_exhausted']['forfeited_session_hours'])")"

# ---- 16c. a drained session working an issue that then parked was not idle on the pool ----
# Measured 2026-11-13 (basefund, 12 sessions): one session landed its fourth ship 1.9h before the deadline, picked the next
# issue five minutes later and worked it past the deadline to a `needs decision` park; the 1.9h from that landing to the
# deadline printed as the fleet's whole idle tail. A hold tick dispatches no Agent, so a dispatch after the last landing is
# work in flight and the tail starts there. Session D is that shape, E an attempt that ended an hour before the deadline,
# F the control: its only dispatch came before its last landing, so its tail is the landing's.
CK16C="$WORK/ck16c"; mkdir -p "$CK16C/tmp"
git -C "$CK16C" init -q 2>/dev/null
git -C "$CK16C" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M16C="$(git -C "$CK16C" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T16C="$WORK/projects/$M16C"; mkdir -p "$T16C"
echo "{\"deadline_epoch\": $DL16, \"deadline\": \"test\", \"count\": 3, \"launch_epoch\": $((DL16 - 43200))}" > "$CK16C/tmp/fleet-deadline-team.json"
px16c() { # px16c <run> <issue> <landing offset> <dispatch offset> <last offset>  (seconds relative to the deadline)
  echo "{\"status\":\"drained\",\"reason\":\"fleet deadline reached (test)\",\"mode\":\"loop\",\"shipped\":[\"$2\"],\"canceled\":[],\"skipped\":[],\"failed\":[]}" > "$CK16C/tmp/auto-state-$1.json"
  local ship dispatch
  ship="{\"type\":\"assistant\",\"timestamp\":\"$(at_epoch $((DL16 + $3)))\",\"message\":{\"role\":\"assistant\",\"id\":\"m_$1_ship\",\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":100},\"content\":[{\"type\":\"text\",\"text\":\"SHIPPED-MERGE: $2 done\"}]}}"
  dispatch="{\"type\":\"assistant\",\"timestamp\":\"$(at_epoch $((DL16 + $4)))\",\"message\":{\"role\":\"assistant\",\"id\":\"m_$1_agent\",\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":100},\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_$1\",\"name\":\"Agent\",\"input\":{\"description\":\"Cycle-2 verification\",\"subagent_type\":\"quality-verifier\",\"prompt\":\"x\",\"run_in_background\":true}}]}}
{\"type\":\"user\",\"timestamp\":\"$(at_epoch $((DL16 + $4 + 1)))\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_$1\",\"content\":\"Async agent launched successfully (agentId: a$1)\"}]}}"
  { echo "{\"type\":\"user\",\"timestamp\":\"$(at_epoch $((DL16 - 36000)))\",\"message\":{\"role\":\"user\",\"content\":\"<command-name>/loop</command-name><command-args>/auto</command-args>\"}}"
    if [ "$4" -lt "$3" ]; then printf '%s\n%s\n' "$dispatch" "$ship"; else printf '%s\n%s\n' "$ship" "$dispatch"; fi
    echo "{\"type\":\"assistant\",\"timestamp\":\"$(at_epoch $((DL16 + $5)))\",\"message\":{\"role\":\"assistant\",\"id\":\"m_$1_end\",\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":100},\"content\":[{\"type\":\"text\",\"text\":\"NO-CANDIDATES: fleet deadline reached\"}]}}"
  } > "$T16C/$1-0000.jsonl"
  GIT_COMMITTER_DATE="$(at_epoch $((DL16 + $3)))" git -C "$CK16C" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "Merge $2"
}
px16c pxf00001 TT-122 -10800 -18000 0
px16c pxe00001 TT-121 -14400 -3600 0
px16c pxd00001 TT-120 -7200 4000 4700
J16C="$WORK/out16c.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK16C" --hours 24 --json > "$J16C" 2>/dev/null
q16c() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J16C"; }
ck "worked tail: a dispatch after the last landing moves the tail" "{'pxd00001': 0.0, 'pxe00001': 1.0, 'pxf00001': 3.0}" "$(q16c "dict(sorted(d['pool_exhausted']['sessions'].items()))")"
ck "worked tail: the fleet's idle tail drops the worked hours"      "4.0" "$(q16c "d['pool_exhausted']['idle_tail_session_hours']")"
ck "worked tail: a session still working at the deadline leaves no exhausted pool" "0.0" "$(q16c "d['pool_exhausted']['hours_before_deadline']")"

# ---- 17. early drain: one session drained while its siblings kept picking ----
# Measured 2026-09-05: session 7f086212 wrote `drained` 10.4h before the deadline — the pool was
# transitively blocked behind a sibling's in-flight issue, not empty — and its two siblings shipped 12 more
# at an unchanged rate. No flag fired; the loss was found by comparing the ledger's mtime against sibling
# ship times by hand. K subtracts one per sibling: at T each sibling has at most one issue in flight and
# lands it after T even on a genuinely empty pool, so only a sibling's SECOND landing proves a pick after T.
CK17="$WORK/ck17"; mkdir -p "$CK17/tmp"
git -C "$CK17" init -q 2>/dev/null
git -C "$CK17" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M17="$(git -C "$CK17" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T17="$WORK/projects/$M17"; mkdir -p "$T17"
NOW17=$(python3 -c "import time; print(int(time.time()))")
DL17=$((NOW17 - 1800))
echo "{\"deadline_epoch\": $DL17, \"count\": 2, \"launch_epoch\": $((NOW17 - 43200))}" > "$CK17/tmp/fleet-deadline-team.json"
drained17() { # drained17 <reason> — dr000001's ledger
  echo "{\"status\":\"drained\",\"reason\":\"$1\",\"mode\":\"loop\",\"shipped\":[],\"canceled\":[],\"skipped\":[],\"failed\":[]}" > "$CK17/tmp/auto-state-dr000001.json"
}
drained17 "TT backlog drained of certified issues — 1/0/0/0 this run"
cat > "$T17/dr000001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((NOW17 - 9000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW17 - 7200)))","message":{"role":"assistant","id":"m_dr_1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"NO-CANDIDATES: backlog drained of certified issues"}]}}
EOF
# The sibling: TT-40 before the drain, TT-41 and TT-42 after it (no commits — the tag fallback), then its
# own deadline drain half an hour ago, a 0.5h tail that keeps the pool-exhausted gauge silent here.
echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":["TT-40","TT-41","TT-42"],"canceled":[],"skipped":[],"failed":[]}' > "$CK17/tmp/auto-state-sb000001.json"
cat > "$T17/sb000001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((NOW17 - 9000)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW17 - 8000)))","message":{"role":"assistant","id":"m_sb_1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-40 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW17 - 5400)))","message":{"role":"assistant","id":"m_sb_2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-41 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW17 - 3600)))","message":{"role":"assistant","id":"m_sb_3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-42 done"}]}}
{"type":"assistant","timestamp":"$(at_epoch $DL17)","message":{"role":"assistant","id":"m_sb_4","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}
EOF

J17="$WORK/out17.json"; MD17="$WORK/out17.md"
run17() {
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK17" --hours 24 --json > "$J17" 2>/dev/null
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK17" --hours 24 > "$MD17" 2>&1
}
q17() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J17"; }
run17
ck "early drain: hours before the deadline"      "1.5"  "$(q17 "[s for s in d['sessions'] if s['run_key']=='dr000001'][0]['drained_early_h']")"
ck "early drain: sibling ships minus in-flight"  "1"    "$(q17 "[s for s in d['sessions'] if s['run_key']=='dr000001'][0]['sibling_ships_after_drain']")"
ck "early drain: a deadline drain carries null"  "None" "$(q17 "[s for s in d['sessions'] if s['run_key']=='sb000001'][0]['drained_early_h']")"
ck_has "early drain: flag line" "**\`dr000001\` drained 1.5h before the deadline while siblings picked and shipped 1 more issue(s)** (reason 'TT backlog drained of certified issues — 1/0/0/0 this run')" "$MD17"
ck_has "early drain: forfeit named"              "Forfeited ≈1.5 session-hours" "$MD17"
ck "early drain: horizon recorded as deadline"   "deadline" "$(q17 "[s for s in d['sessions'] if s['run_key']=='dr000001'][0]['drain_horizon']")"
ck_lacks "early drain: 0.5h tail is not exhaustion" "**Pool exhausted**" "$MD17"
# A deadline drain is never an early drain, whatever the siblings did after it.
drained17 "fleet deadline reached (test)"
run17
ck_lacks "early drain: deadline reason never flags" "drained 1.5h before the deadline while siblings" "$MD17"
drained17 "TT backlog drained of certified issues — 1/0/0/0 this run"
# No marker: the horizon is the siblings' last activity, and the line says so.
mv "$CK17/tmp/fleet-deadline-team.json" "$CK17/tmp/fleet-deadline-team.json.off"
run17
ck_has "early drain: sibling horizon without a marker" "drained 1.5h before its siblings' last activity while siblings picked and shipped 1 more issue(s)" "$MD17"
ck "early drain: horizon recorded as siblings"   "siblings" "$(q17 "[s for s in d['sessions'] if s['run_key']=='dr000001'][0]['drain_horizon']")"
ck_has "early drain: no deadline is the siblings' own run, not a forfeit" "No deadline: these 1.5h are the siblings' own remaining run, including the 1 issue(s) they picked after this drain — not forfeited capacity" "$MD17"
ck_lacks "early drain: no deadline never says forfeited" "Forfeited ≈" "$MD17"
mv "$CK17/tmp/fleet-deadline-team.json.off" "$CK17/tmp/fleet-deadline-team.json"
# Drop TT-42: the sibling's single after-T landing is its in-flight issue, not a pick after the drain.
grep -v 'TT-42' "$T17/sb000001-0000.jsonl" > "$T17/sb.tmp" && mv "$T17/sb.tmp" "$T17/sb000001-0000.jsonl"
run17
ck "early drain: one after-T landing is in-flight, K=0" "0" "$(q17 "[s for s in d['sessions'] if s['run_key']=='dr000001'][0]['sibling_ships_after_drain']")"
ck_lacks "early drain: no flag on K=0" "drained 1.5h before the deadline while siblings" "$MD17"

# ---- 18. rewake gauge: the hook woke sessions that were already working ----
# Measured 2026-09-19/20 on a three-session fleet: hooks/auto-rewake.sh logged 74 `rewake kind=stop`
# decisions, a turn had run inside every one of them, and 48 produced an injected turn telling a
# healthy session to run another iteration. This report said nothing about it — the injection arrives
# as origin.kind "task-notification", never "human", so it folds into main-loop output everywhere
# else. Log lines, record shapes and timestamps come from that fleet so the fixtures replay the real
# history; only the message text is trimmed to what the classifier matches on.
CK18="$WORK/ck18"; mkdir -p "$CK18/tmp"
git -C "$CK18" init -q 2>/dev/null
git -C "$CK18" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M18="$(git -C "$CK18" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T18="$WORK/projects/$M18"; mkdir -p "$T18"
RW18="$WORK/rewake-logs"; mkdir -p "$RW18"
for run in e389cd26 9e5a95bb b1cd9259; do
  echo '{"status":"drained","reason":"fleet deadline reached","mode":"loop","shipped":[],"canceled":[],"skipped":[],"failed":[]}' > "$CK18/tmp/auto-state-$run.json"
done

# e389cd26 carries two spurious rewakes. The first is the ordinary shape: the armed wakeup fired at
# 21:08:00.787, a minute inside the grace, and the hook gave up at 21:09:00 anyway. The second is the
# ZERO-WAIT RACE — a 60s arm at 03:59:51 in a turn that ran past it, so the hook waited 0s, and the
# wakeup fired 458ms before the rewake's own injection was queued. Both injections were queued and
# later removed unread, so neither has a `user` record: the queue operation is the only record that
# dates them, which is why it is preferred over the user record rather than the other way round.
cat > "$T18/e389cd26-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-09-19T19:42:36.766Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"system","subtype":"scheduled_task_fire","timestamp":"2026-09-19T21:08:00.787Z","isSidechain":false,"content":"Claude resuming /loop wakeup"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-19T21:09:00.453Z","content":"auto-rewake: the ScheduleWakeup this session armed at 20:34:00Z for 1800s never fired"}
{"type":"system","subtype":"scheduled_task_fire","timestamp":"2026-09-20T04:16:14.422Z","isSidechain":false,"content":"Claude resuming /loop wakeup"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-20T04:16:14.880Z","content":"auto-rewake: the ScheduleWakeup this session armed at 03:59:51Z for 60s never fired"}
{"type":"assistant","timestamp":"2026-09-20T16:22:25.822Z","isSidechain":false,"message":{"role":"assistant","id":"msg_rw_e","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF

# 9e5a95bb crosses midnight: the arm is stamped 23:58:31Z and the decision 00:04:31Z the NEXT day.
# Pasting the line's date onto the clock time puts the arm a day in the future, which empties the
# window and reads this spurious rewake as a save — the shape that mislabelled 5 of the real 74. It
# also carries the API-error injection, whose delivered form differs only in its opening words, and
# beside it the hook's own source text, which a session that Read the hook holds as an origin-less
# user record — two of that fleet's three transcripts carry one.
cat > "$T18/9e5a95bb-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-09-19T19:43:57.556Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"system","subtype":"scheduled_task_fire","timestamp":"2026-09-19T23:59:33.844Z","isSidechain":false,"content":"Claude resuming /loop wakeup"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-20T00:04:31.406Z","content":"auto-rewake: the ScheduleWakeup this session armed at 23:58:31Z for 60s never fired"}
{"type":"user","timestamp":"2026-09-20T07:40:00.000Z","isSidechain":false,"origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification><summary>Stop hook feedback</summary></task-notification> auto-rewake: the previous turn of this /loop /auto run was killed by an API error (server_error) 15 min ago"}}
{"type":"user","timestamp":"2026-09-20T07:41:00.000Z","isSidechain":false,"message":{"role":"user","content":"auto-rewake.sh reads: the previous turn of this /loop /auto run was killed by an API error ($API_ERROR) ${WAITED_MIN} min ago"}}
{"type":"assistant","timestamp":"2026-09-20T15:56:05.207Z","isSidechain":false,"message":{"role":"assistant","id":"msg_rw_9","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF

# b1cd9259 carries the SAVE — the shape the hook exists for: nothing opened a turn between the arm and
# the rewake's injection, which is queued 300ms after the whole-second log stamp and delivered 40ms
# after that. Closing the window anywhere later in that second — at the second's end, or at the
# stamp + 1s — counts the rewake's own injected turn as proof of health and reads this save as
# spurious. Then three injected-turn decoys, all after the save's window: a task-notification
# carrying the hook's UNRENDERED source text (given the real origin, so only the rendered-form regex
# can reject it); a compaction summary quoting a rendered message verbatim, which only the
# task-notification origin can reject; and a skill-file read that merely names the hook. The last two
# are the ordinary shape — 102 user records named the hook on the real fleet against 48 injections.
cat > "$T18/b1cd9259-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-09-19T19:41:25.971Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-20T02:05:00.300Z","content":"auto-rewake: the ScheduleWakeup this session armed at 01:30:00Z for 1800s never fired"}
{"type":"user","timestamp":"2026-09-20T02:05:00.340Z","isSidechain":false,"origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification><summary>Stop hook feedback</summary></task-notification> auto-rewake: the ScheduleWakeup this session armed at 01:30:00Z for 1800s never fired"}}
{"type":"user","timestamp":"2026-09-20T03:00:00.000Z","isSidechain":false,"origin":{"kind":"task-notification"},"message":{"role":"user","content":"auto-rewake: the ScheduleWakeup this session armed at $ARMED_ISO for ${DELAY}s never fired"}}
{"type":"user","timestamp":"2026-09-20T03:01:00.000Z","isSidechain":false,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context. Summary: a rewake said the ScheduleWakeup this session armed at 00:11:00Z for 60s never fired."}}
{"type":"user","timestamp":"2026-09-20T03:02:00.000Z","isSidechain":false,"message":{"role":"user","content":"Base directory for this skill: ~/.claude/skills/auto — hooks/auto-rewake.sh wakes a silent loop."}}
{"type":"assistant","timestamp":"2026-09-20T19:11:27.857Z","isSidechain":false,"message":{"role":"assistant","id":"msg_rw_b","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF

# The log. Non-`rewake` decisions are the bulk of the real file and must not be counted; the last
# e389cd26 line is stamped a day after that session's transcript ends, so it belongs to a later run
# and is out of its span.
cat > "$RW18/auto-rewake.log" <<'EOF'
2026-09-19T20:00:00Z 9e5a95bb Stop stood-down kind=stop records_since=4
2026-09-19T21:03:00Z e389cd26 Stop wait kind=stop wait_s=360
2026-09-19T21:09:00Z e389cd26 Stop rewake kind=stop armed_at=20:34:00Z delay=1800 overdue_min=5 n=1/12
2026-09-20T00:04:31Z 9e5a95bb Stop rewake kind=stop armed_at=23:58:31Z delay=60 overdue_min=5 n=1/12
2026-09-20T02:05:00Z b1cd9259 Stop rewake kind=stop armed_at=01:30:00Z delay=1800 overdue_min=5 n=1/12
2026-09-20T04:16:14Z e389cd26 Stop rewake kind=stop armed_at=03:59:51Z delay=60 overdue_min=15 n=1/12
2026-09-20T07:32:50Z e389cd26 StopFailure rewake kind=api error=server_error n=1/24 waited_min=15
2026-09-20T17:30:21Z b1cd9259 Stop skip reason=loop-ended
2026-09-21T10:00:00Z e389cd26 Stop rewake kind=stop armed_at=09:30:00Z delay=1800 overdue_min=5 n=2/12
EOF

J18="$WORK/out18.json"; MD18="$WORK/out18.md"
AUTO_REWAKE_LOG_DIR="$RW18" CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK18" --all --json > "$J18" 2>/dev/null
AUTO_REWAKE_LOG_DIR="$RW18" CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK18" --all > "$MD18" 2>&1
q18() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J18"; }
r18() { q18 "[s for s in d['sessions'] if s['run_key']=='$1'][0]['rewakes']['$2']"; }
ck "rewake: followed-turn and zero-wait both spurious" "2" "$(r18 e389cd26 spurious)"
ck "rewake: neither of them a save"                    "0" "$(r18 e389cd26 save)"
ck "rewake: out-of-span line not counted"              "2" "$(r18 e389cd26 stop)"
ck "rewake: api counted, never classified"             "1" "$(r18 e389cd26 api)"
ck "rewake: midnight-crossing arm resolves to the previous day" "1" "$(r18 9e5a95bb spurious)"
ck "rewake: midnight crossing is not a save"           "0" "$(r18 9e5a95bb save)"
ck "rewake: same-second injection is a save"           "1" "$(r18 b1cd9259 save)"
ck "rewake: the save is not spurious"                  "0" "$(r18 b1cd9259 spurious)"
ck "rewake: only the rendered task-notification counts" "1" "$(r18 b1cd9259 injected)"
ck "rewake: the API-error injection counts too"        "1" "$(r18 9e5a95bb injected)"
ck "rewake: a queued-then-removed injection lands no turn" "0" "$(r18 e389cd26 injected)"
REWAKE_TOT_EXPR="' '.join(str(d['rewakes'][k]) for k in ('stop','save','spurious','api','injected'))"
ck "rewake: fleet totals" "4 1 3 1 2" "$(q18 "$REWAKE_TOT_EXPR")"
ck_has "rewake: totals line" "rewakes 4 stop (1 save / 3 spurious) + 1 api · 2 injected turns" "$MD18"
ck_has "rewake: flag names the session"   "**\`e389cd26\` was rewoken 2 time(s) while it was already working**" "$MD18"
ck_has "rewake: flag quotes the ordinary line" "    - \`2026-09-19T21:09:00Z e389cd26 Stop rewake kind=stop armed_at=20:34:00Z delay=1800 overdue_min=5 n=1/12\`" "$MD18"
ck_has "rewake: flag quotes the zero-wait line" "    - \`2026-09-20T04:16:14Z e389cd26 Stop rewake kind=stop armed_at=03:59:51Z delay=60 overdue_min=15 n=1/12\`" "$MD18"
ck_has "rewake: midnight session flagged too" "**\`9e5a95bb\` was rewoken 1 time(s)" "$MD18"
ck_lacks "rewake: the saved session is not flagged" "\`b1cd9259\` was rewoken" "$MD18"
# A log with no rewake for any measured session is measured-and-zero, not unmeasured: the line still
# prints. The injected-turn count survives because it is read from the TRANSCRIPT, not the log — a
# rotated or truncated log leaves the injections themselves on the record, and reporting zero there
# would hide the one half of the gauge that survived.
: >| "$RW18/auto-rewake.log"
AUTO_REWAKE_LOG_DIR="$RW18" CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK18" --all > "$MD18" 2>&1
ck_has "rewake: empty log still prints the line" "rewakes 0 stop (0 save / 0 spurious) + 0 api · 2 injected turns" "$MD18"
ck_lacks "rewake: empty log raises no flag" "was rewoken" "$MD18"

# ---- 19. streamed subagent usage rows: credit the FINAL row's count, and say when it is missing ----
# A subagent transcript writes one row per streamed content block, all sharing the message id, and
# output_tokens on each is the count SO FAR — 3 on the thinking row, 412 on the row stamped
# stop_reason. Crediting the first row read the 2026-09-21 BFP fleet's subagents at 714k output
# tokens against 6.68M on their final rows. Rows below are two real messages from that checkout's
# 2026-09-22 fleet (agent-abf1c2f081891a45c, content trimmed): EtifZVHb reached its final row,
# ep5nFLGK never did — 80% of that fleet's subagent messages never got one, so what that message
# is credited (8, its largest placeholder) is a lower bound the report has to say so about.
CK19="$WORK/ck19"; mkdir -p "$CK19/tmp"
git -C "$CK19" init -q 2>/dev/null
git -C "$CK19" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-19: streamed rows"
M19="$(git -C "$CK19" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T19="$WORK/projects/$M19"; S19="$T19/abf00001-0000/subagents"; mkdir -p "$S19"
echo '{"status":"drained","reason":"fleet deadline reached","mode":"loop","shipped":["TT-19"],"canceled":[],"skipped":[],"failed":[]}' > "$CK19/tmp/auto-state-abf00001.json"
cat > "$T19/abf00001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-09-22T04:40:00.000Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-09-22T04:40:10.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_main19","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_019QuAtcm1GYqCKU5MPWWd3f","name":"Agent","input":{"subagent_type":"developer","model":"sonnet","description":"Fix metrics review findings","prompt":"x"}}]}}
{"type":"user","timestamp":"2026-09-22T04:40:11.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_019QuAtcm1GYqCKU5MPWWd3f","content":"Async agent launched successfully (agentId: abf1c2f081891a45c)"}]}}
{"type":"assistant","timestamp":"2026-09-22T05:00:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_main19b","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-19 done"},{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF
cat > "$S19/agent-abf1c2f081891a45c.meta.json" <<'EOF'
{"agentType":"developer","description":"Fix metrics review findings","toolUseId":"toolu_019QuAtcm1GYqCKU5MPWWd3f","spawnDepth":1,"requestShape":"background","requestNonInteractive":true,"model":"sonnet"}
EOF
SUB19_STREAMED='{"type":"assistant","timestamp":"2026-09-22T04:40:20.704Z","agentId":"abf1c2f081891a45c","isSidechain":true,"message":{"role":"assistant","id":"msg_011CfHryd5N32WcGEtifZVHb","model":"claude-sonnet-5","stop_reason":null,"usage":{"input_tokens":2,"cache_creation_input_tokens":82773,"cache_read_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":82773,"ephemeral_1h_input_tokens":0},"output_tokens":3,"service_tier":"standard","inference_geo":"not_available"},"content":[{"type":"thinking","thinking":"…"}]}}
{"type":"assistant","timestamp":"2026-09-22T04:40:21.375Z","agentId":"abf1c2f081891a45c","isSidechain":true,"message":{"role":"assistant","id":"msg_011CfHryd5N32WcGEtifZVHb","model":"claude-sonnet-5","stop_reason":null,"usage":{"input_tokens":2,"cache_creation_input_tokens":82773,"cache_read_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":82773,"ephemeral_1h_input_tokens":0},"output_tokens":3,"service_tier":"standard","inference_geo":"not_available"},"content":[{"type":"tool_use","id":"toolu_01NH9guPAFziJjrQkphNwKTV","name":"Read","input":{"file_path":"a.ts"}}]}}
{"type":"assistant","timestamp":"2026-09-22T04:40:21.919Z","agentId":"abf1c2f081891a45c","isSidechain":true,"message":{"role":"assistant","id":"msg_011CfHryd5N32WcGEtifZVHb","model":"claude-sonnet-5","stop_reason":"tool_use","usage":{"input_tokens":2,"cache_creation_input_tokens":82773,"cache_read_input_tokens":0,"output_tokens":412,"output_tokens_details":{"thinking_tokens":204},"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":82773},"inference_geo":"not_available","iterations":[{"input_tokens":2,"output_tokens":412,"cache_read_input_tokens":0,"cache_creation_input_tokens":82773,"cache_creation":{"ephemeral_5m_input_tokens":82773,"ephemeral_1h_input_tokens":0},"type":"message"}],"speed":"standard"},"content":[{"type":"tool_use","id":"toolu_01TXC2J6T314ArXfGJGasUF4","name":"Read","input":{"file_path":"b.ts"}}]}}
{"type":"assistant","timestamp":"2026-09-22T04:40:44.324Z","agentId":"abf1c2f081891a45c","isSidechain":true,"message":{"role":"assistant","id":"msg_011CfHs1QVss8RuXep5nFLGK","model":"claude-sonnet-5","stop_reason":null,"usage":{"input_tokens":2,"cache_creation_input_tokens":186,"cache_read_input_tokens":195285,"cache_creation":{"ephemeral_5m_input_tokens":186,"ephemeral_1h_input_tokens":0},"output_tokens":8,"service_tier":"standard","inference_geo":"not_available"},"content":[{"type":"thinking","thinking":"…"}]}}
{"type":"assistant","timestamp":"2026-09-22T04:40:45.869Z","agentId":"abf1c2f081891a45c","isSidechain":true,"message":{"role":"assistant","id":"msg_011CfHs1QVss8RuXep5nFLGK","model":"claude-sonnet-5","stop_reason":null,"usage":{"input_tokens":2,"cache_creation_input_tokens":186,"cache_read_input_tokens":195285,"cache_creation":{"ephemeral_5m_input_tokens":186,"ephemeral_1h_input_tokens":0},"output_tokens":8,"service_tier":"standard","inference_geo":"not_available"},"content":[{"type":"tool_use","id":"toolu_01CT1gjD3uZ4vP8wCXUgRSNP","name":"Bash","input":{"command":"ls"}}]}}'
printf '%s\n' "$SUB19_STREAMED" > "$S19/agent-abf1c2f081891a45c.jsonl"

J19="$WORK/out19.json"; MD19="$WORK/out19.md"
# --sessions, not --all: the history row is the thing under test, and --all never records one.
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK19" --sessions abf00001 --json > "$J19" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK19" --sessions abf00001 > "$MD19" 2>&1
q19() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J19"; }
ck "streamed: final row's count credited, placeholder for the rest" "420" "$(q19 "d['sessions'][0]['output_tokens']['developer/claude-sonnet-5']")"
ck "streamed: prompt-side fields credited once per message"        "82959 195285" "$(q19 "' '.join(str(d['sessions'][0]['usage']['developer/claude-sonnet-5'][k]) for k in ('cache_write','cache_read'))")"
ck "streamed: usage output agrees with the token table"             "420" "$(q19 "d['sessions'][0]['usage']['developer/claude-sonnet-5']['output']")"
ck "streamed: main-loop rows unaffected"                            "200" "$(q19 "d['sessions'][0]['output_tokens']['main/claude-opus-5']")"
ck "streamed: per-dispatch output reads the final row too"          "420" "$(q19 "d['developer_lanes']['unattributed']['claude-sonnet-5']")"
ck "streamed: session coverage counts messages, not rows"           "{'messages': 2, 'with_final_row': 1}" "$(q19 "d['sessions'][0]['subagent_final_rows']")"
ck "streamed: fleet coverage share"                                 "0.5" "$(q19 "d['subagent_final_rows']['share']")"
ck "streamed: share rides the history row"                          "0.5" "$(q19 "d['history'][-1]['subagent_final_row_share']")"
ck_has "streamed: coverage line names the bound" "**Subagent usage rows** — 1 of 2 subagent messages (50%) carry a final usage row — every subagent output figure above is a LOWER BOUND" "$MD19"
ck_has "streamed: trend column"                  "| sub-final% |" "$MD19"
# $/Mtok-out: opus 5 (20*5 + 200*25) + sonnet 5 (4*2 + 82959*2*2 + 195285*0.2 + 420*10), over 620 output tokens.
ck_has "streamed: trend cell"                    "| \$613.23 | 50% | - |" "$MD19"
# Control: the same transcript once ep5nFLGK's final row lands — full coverage drops the bound
# clause and the count rises to what that row carries, replacing the fleet's history row in place.
printf '%s\n' "$SUB19_STREAMED" '{"type":"assistant","timestamp":"2026-09-22T04:40:46.500Z","agentId":"abf1c2f081891a45c","isSidechain":true,"message":{"role":"assistant","id":"msg_011CfHs1QVss8RuXep5nFLGK","model":"claude-sonnet-5","stop_reason":"tool_use","usage":{"input_tokens":2,"cache_creation_input_tokens":186,"cache_read_input_tokens":195285,"output_tokens":132,"service_tier":"standard"},"content":[{"type":"tool_use","id":"toolu_01CT1gjD3uZ4vP8wCXUgRSNP","name":"Bash","input":{"command":"ls"}}]}}' > "$S19/agent-abf1c2f081891a45c.jsonl"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK19" --sessions abf00001 --json > "$J19" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK19" --sessions abf00001 > "$MD19" 2>&1
ck "streamed control: late final row raises the count"     "544" "$(q19 "d['sessions'][0]['output_tokens']['developer/claude-sonnet-5']")"
ck "streamed control: full coverage"                       "1.0" "$(q19 "d['subagent_final_rows']['share']")"
ck "streamed control: history row replaced, not appended"  "1"   "$(wc -l < "$CK19/tmp/fleet-metrics-history.jsonl" | tr -d ' ')"
ck_has   "streamed control: coverage line without the bound" "**Subagent usage rows** — 2 of 2 subagent messages (100%) carry a final usage row." "$MD19"
ck_lacks "streamed control: no bound clause"                 "LOWER BOUND" "$MD19"

# ---- 20. classifier: denials vs the check failing, and results that merely quote either ----
# Measured 2026-09-24/25: one fleet session was reported as 4 classifier blocks with an empty command
# for each. All four were "gave no verdict … cannot determine the safety of Agent/Write" results —
# the check FAILING — after 14–18 min waits that each matched a Clamshell Sleep window in `pmset -g
# log`; service-side unavailability returns in 7–15s. Bodies below are the real harness wordings.
# Two controls must stay uncounted: a non-error Read whose text quotes both phrases, and an exit-1
# Bash whose output carries a Linear digest citing the unavailability text (is_error set, so the
# error gate alone would count it — the body-start anchor is what excludes it).
CK20="$WORK/ck20"; mkdir -p "$CK20/tmp"
git -C "$CK20" init -q 2>/dev/null
git -C "$CK20" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-20: classifier"
M20="$(git -C "$CK20" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T20="$WORK/projects/$M20"; mkdir -p "$T20"
echo '{"status":"drained","reason":"fleet deadline reached","mode":"loop","shipped":["TT-20"],"canceled":[],"skipped":[],"failed":[]}' > "$CK20/tmp/auto-state-c1a00001.json"
cat > "$T20/c1a00001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-09-24T18:00:00.000Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"2026-09-24T18:00:10.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_c20a","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_c20_deny","name":"Bash","input":{"command":"git push origin monday"}}]}}
{"type":"user","timestamp":"2026-09-24T18:00:15.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_c20_deny","is_error":true,"content":"Permission for this action was denied by the Claude Code auto mode classifier. Reason: Blocked by classifier. If you have other tasks that don't depend on this action, continue working on those."}]}}
{"type":"assistant","timestamp":"2026-09-24T18:01:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_c20b","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_c20_agent","name":"Agent","input":{"subagent_type":"developer","description":"Fix batch TT-20","prompt":"x"}}]}}
{"type":"user","timestamp":"2026-09-24T18:17:42.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_c20_agent","is_error":true,"content":"The server-side auto mode classifier gave no verdict (the response ended before its verdict arrived), so auto mode cannot determine the safety of Agent. This is a transient failure; retry the same action once."}]}}
{"type":"assistant","timestamp":"2026-09-24T18:18:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_c20c","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_c20_rl","name":"Bash","input":{"command":"pnpm check"}}]}}
{"type":"user","timestamp":"2026-09-24T18:18:08.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_c20_rl","is_error":true,"content":"claude-sonnet-5[1m] is temporarily unavailable (rate-limited), so auto mode cannot determine the safety of Bash right now. Wait a moment and then try this action again."}]}}
{"type":"assistant","timestamp":"2026-09-24T18:19:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_c20d","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_c20_read","name":"Read","input":{"file_path":"notes/classifier-quotes.md"}},{"type":"tool_use","id":"toolu_c20_digest","name":"Bash","input":{"command":"linear-context.sh TT-99"}}]}}
{"type":"user","timestamp":"2026-09-24T18:19:05.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_c20_read","content":"1\tPermission for this action was denied by the Claude Code auto mode classifier. Reason: Blocked by classifier.\n2\tso auto mode cannot determine the safety of Agent"},{"type":"tool_result","tool_use_id":"toolu_c20_digest","is_error":true,"content":"Exit code 1\n# TT-99 — the analyzer reports a sleeping Mac as classifier denials\n\nAll four were `… classifier gave no verdict …, so auto mode cannot determine the safety of Agent/Write` results."}]}}
{"type":"assistant","timestamp":"2026-09-24T18:30:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_c20e","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-20 done"},{"type":"text","text":"AUTO-HALTED: fleet deadline"}]}}
EOF
J20="$WORK/out20.json"; MD20="$WORK/out20.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK20" --all --json > "$J20" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK20" --all > "$MD20" 2>&1
q20() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J20"; }
ck "classifier: one denial"                       "1" "$(q20 "d['sessions'][0]['classifier_blocks']")"
ck "classifier: two unavailable"                  "2" "$(q20 "d['sessions'][0]['classifier_unavailable']")"
ck_has "classifier: table cell splits the two"    "| 1/2 |" "$MD20"
ck_has "classifier: totals split the two"         "1 classifier denials / 2 unavailable" "$MD20"
ck_has "classifier: denial keeps its command"     "    - \`git push origin monday\`" "$MD20"
ck_has "classifier: unavailable flag line"        "got 2 classifier-unavailable result(s)" "$MD20"
ck_has "classifier: Agent labelled, wait in min"  "    - \`Agent Fix batch TT-20\` after 16.7 min" "$MD20"
ck_has "classifier: fast one in seconds"          "    - \`pnpm check\` after 8s" "$MD20"
ck_lacks "classifier: quoting Read not counted"   "classifier-quotes.md" "$MD20"
ck_lacks "classifier: errored digest not counted" "linear-context.sh TT-99" "$MD20"

# ---- 21. the second ship witness, and the headroom-throttle gauge ----
# Measured 2026-10-04/05 (3 sessions, 27 ships): only 8 ships ended on the bare `SHIPPED-MERGE: <ID>` line
# /finish prescribes — two sessions' obs columns read 0 and 2 against ledgers of 9 and 8 — while the
# `mark-ready-for-release.sh <ID>` call the merge path makes matched all 27 and every ledger exactly. The
# same run parked 6.2 session-hours (16%) on fleet-headroom.sh THROTTLE answers against the token-sum probe's
# 1,500,000 DEFAULT ceiling (its calibration file had vanished a week earlier) with 146 issues pickable, and
# no table or flag said so; the 2.5h of it after the last ships rode the idle-tail gauge as an empty pool.
# Rows carry the live shapes: the call as a Bash tool_use ending `; echo "EXIT=$?"` whose result is just
# `EXIT=0`, and the probe's two-line stdout — the reading-based line since 2026-10-13 (copied from a live
# run), and the token-sum line transcripts before it carry. Two controls: a grep QUOTING a call (TT-299) and
# a Read whose text quotes a THROTTLE line — neither is a ship or a probe.
CK21="$WORK/ck21"; mkdir -p "$CK21/tmp"
git -C "$CK21" init -q 2>/dev/null
git -C "$CK21" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M21="$(git -C "$CK21" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T21="$WORK/projects/$M21"; mkdir -p "$T21"
NOW21=$(python3 -c "import time; print(int(time.time()))")
DL21=$((NOW21 - 3600))
echo "{\"deadline_epoch\": $DL21, \"deadline\": \"test\", \"count\": 1, \"launch_epoch\": $((DL21 - 43200))}" > "$CK21/tmp/fleet-deadline-team.json"
echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":["TT-200"],"canceled":[],"skipped":[],"failed":[]}' > "$CK21/tmp/auto-state-thr00001.json"
probe21() { # probe21 <epoch> <n> <THROTTLE|PICK-OK> <session|snapshot|none|unmetered|none-no5h> — the probe's tool_use and its result
  local body rc=0
  case "$3:$4" in
    PICK-OK:none) body="PICK-OK  five_hour=? (no reading: no mods/rate-limits reading (no history for session thr00001, and /h/.claude/local/rate-limits.json is missing or unreadable))  source=none" ;;
    # The account reports no five_hour window (Claude Ultra): the gate's answer since 2026-11-02 (the weekly gated against its own
    # reserve), and the fail-open line the 2026-10-30 fleet's transcripts carry for the same reading — both are a reading,
    # bucketed `unmetered`, never blind.
    PICK-OK:unmetered) body="PICK-OK  five_hour=none  seven_day=86% used  headroom=14 >= weekly_reserve=3  resets=2026-11-03T07:00:00.000Z  resets_in=150000s  source=session(thr00001)  measured=2026-11-01T09:38:38.882Z  cswap=target(claude@drinkto.me at 0% < threshold 95, figure 6m old — the engine's landing when kevin@drinkto.me fills)" ;;
    PICK-OK:none-no5h) body="PICK-OK  five_hour=? (no reading: the session reading carries no five_hour window)  source=none  cswap=target(claude@drinkto.me at 0% < threshold 95, figure 8m old — the engine's landing when kevin@drinkto.me fills)" ;;
    PICK-OK:*)    body="PICK-OK  five_hour=19% used  headroom=81 >= reserve=20  resets=2026-10-13T19:10:00.000Z  resets_in=12754s  source=$4(thr00001)  measured=2026-10-13T14:55:09.760Z (42m ago)" ;;
    THROTTLE:*)   body="THROTTLE five_hour=85% used  headroom=15 < reserve=20  resets=2026-10-13T19:10:00.000Z  resets_in=7200s  source=$4(thr00001)  measured=2026-10-13T14:55:09.760Z (2m ago) — park with a wakeup until the reset instead of picking"; rc=2 ;;
  esac
  printf '{"type":"assistant","timestamp":"%s","isSidechain":false,"message":{"role":"assistant","id":"msg_p%s","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_p%s","name":"Bash","input":{"command":"~/.claude/scripts/fleet-headroom.sh --session \\"$RUN_KEY\\"; echo \\"EXIT=$?\\"","description":"Probe fleet usage headroom before picking"}}]}}\n' "$(at_epoch "$1")" "$2" "$2"
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_p%s","is_error":false,"content":"%s\\nEXIT=%s"}]}}\n' "$(at_epoch $(($1 + 4)))" "$2" "$body" "$rc"
}
legacy21() { # legacy21 <epoch> <n> — the token-sum probe's PICK-OK, as every transcript before 2026-10-13 carries it
  printf '{"type":"assistant","timestamp":"%s","isSidechain":false,"message":{"role":"assistant","id":"msg_p%s","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_p%s","name":"Bash","input":{"command":"~/.claude/scripts/fleet-headroom.sh; echo \\"EXIT=$?\\"","description":"Probe fleet usage headroom before picking"}}]}}\n' "$(at_epoch "$1")" "$2" "$2"
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_p%s","is_error":false,"content":"PICK-OK  trailing-5h=1319530  ceiling=100000000(calibration)  headroom=1161762  reserve=250000\\nEXIT=0"}]}}\n' "$(at_epoch $(($1 + 4)))" "$2"
}
{
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}\n' "$(at_epoch $((DL21 - 36000)))"
  legacy21 $((DL21 - 20000)) 1
  printf '{"type":"assistant","timestamp":"%s","isSidechain":false,"message":{"role":"assistant","id":"msg_rfr","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_rfr","name":"Bash","input":{"command":"~/.claude/scripts/mark-ready-for-release.sh TT-200; echo \\"EXIT=$?\\"","description":"Move TT-200 to Ready For Release"}}]}}\n' "$(at_epoch $((DL21 - 18000)))"
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_rfr","is_error":false,"content":"EXIT=0"}]}}\n' "$(at_epoch $((DL21 - 17997)))"
  printf '{"type":"assistant","timestamp":"%s","isSidechain":false,"message":{"role":"assistant","id":"msg_grep","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_grep","name":"Bash","input":{"command":"grep -n '"'"'mark-ready-for-release.sh TT-299'"'"' tmp/x.jsonl | head -3"}},{"type":"tool_use","id":"toolu_read","name":"Read","input":{"file_path":"notes/throttle-quotes.md"}}]}}\n' "$(at_epoch $((DL21 - 17000)))"
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_grep","is_error":false,"content":""},{"type":"tool_result","tool_use_id":"toolu_read","is_error":false,"content":"1\tTHROTTLE five_hour=99% used  headroom=1 < reserve=20  resets=2026-10-13T19:10:00.000Z  resets_in=60s  source=session(quoted00)"}]}}\n' "$(at_epoch $((DL21 - 16990)))"
  probe21 $((DL21 - 14400)) 2 THROTTLE session
  probe21 $((DL21 - 12600)) 3 THROTTLE session
  probe21 $((DL21 - 10800)) 4 PICK-OK snapshot
  probe21 $((DL21 - 7200))  6 PICK-OK unmetered
  probe21 $((DL21 - 5400))  7 PICK-OK none-no5h
  probe21 $((DL21 - 3600))  5 THROTTLE session
  printf '{"type":"assistant","timestamp":"%s","isSidechain":false,"message":{"role":"assistant","id":"msg_end","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}\n' "$(at_epoch "$DL21")"
} > "$T21/thr00001-0000.jsonl"
GIT_COMMITTER_DATE="$(at_epoch $((DL21 - 18000)))" git -C "$CK21" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "Merge TT-200"
J21="$WORK/out21.json"; MD21="$WORK/out21.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK21" --hours 24 --json > "$J21" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK21" --hours 24 > "$MD21" 2>&1
q21() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J21"; }
ck "ship call: observed without a tag"      "['TT-200']" "$(q21 "d['sessions'][0]['observed_shipped']")"
ck "ship call: witness split"               "{'tags': [], 'calls': ['TT-200'], 'outcomes': []}" "$(q21 "d['sessions'][0]['observed_by']")"
ck "ship call: quoted mention is not a ship" "False" "$(q21 "'TT-299' in d['sessions'][0]['observed_shipped']")"
ck_has "ship call: obs agrees with the ledger" "| 1/1 |" "$MD21"
ck_lacks "ship call: no unrecorded-ship flag" "shipped without recording it" "$MD21"
ck "throttle: per-session gauge"            "{'probes': 7, 'throttled': 3, 'parked_h': 2.0, 'parked_in_idle_tail_h': 2.0, 'sources': {'calibration': 1, 'session': 3, 'snapshot': 1, 'unmetered': 2}}" "$(q21 "d['sessions'][0]['throttle']")"
ck_lacks "throttle: a reading is not blind"  "Headroom gate ran blind" "$MD21"
ck_has "throttle: unmetered probes get their own note" "- Headroom gate unmetered — \`thr00001\` (2/7): on these probes the account reported no five_hour window" "$MD21"
ck "throttle: fleet total and share"        "2.0 0.2" "$(q21 "str(d['throttle']['parked_session_hours']) + ' ' + str(d['throttle']['share'])")"
ck "throttle: overlap with the idle tail"   "2.0" "$(q21 "d['pool_exhausted']['throttled_within_tail_session_hours']")"
ck "throttle: idle tail itself unchanged"   "5.0" "$(q21 "d['pool_exhausted']['idle_tail_session_hours']")"
ck "throttle: history row carries it"       "2.0 0.2" "$(q21 "str(d['history'][-1]['throttle_session_hours']) + ' ' + str(d['history'][-1]['throttle_share'])")"
ck_has "throttle: table column"             "| throttled |" "$MD21"
ck_has "throttle: table cell"               "| 2.0h (3/7) |" "$MD21"
ck_has "throttle: totals clause"            "headroom-parked 2.0h (20% of fleet; 3/7 probes THROTTLE; source session x3, unmetered x2, calibration x1, snapshot x1)" "$MD21"
ck_has "throttle: pool line names the overlap" "\`thr00001\` 5.0h), of which 2.0 session-hours were headroom-parked — a throttle, not an empty pool" "$MD21"
ck_has "throttle: trend column"             "| thr% |" "$MD21"
ck_has "throttle: trend cell beside idle%"  "| 50% | 20% |" "$MD21"

# A session whose every probe answered `source=none` ran ungated: the mod was not loaded, or nothing had measured. Its own
# checkout, so the blind flag is pinned without disturbing the gauge arithmetic above.
CK22="$WORK/ck22"; mkdir -p "$CK22/tmp"
git -C "$CK22" init -q 2>/dev/null
git -C "$CK22" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M22="$(git -C "$CK22" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T22="$WORK/projects/$M22"; mkdir -p "$T22"
echo "{\"deadline_epoch\": $DL21, \"deadline\": \"test\", \"count\": 1, \"launch_epoch\": $((DL21 - 43200))}" > "$CK22/tmp/fleet-deadline-team.json"
echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":[],"canceled":[],"skipped":[],"failed":[]}' > "$CK22/tmp/auto-state-bli00001.json"
{
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}\n' "$(at_epoch $((DL21 - 36000)))"
  probe21 $((DL21 - 20000)) 1 PICK-OK none
  probe21 $((DL21 - 10000)) 2 PICK-OK none
  printf '{"type":"assistant","timestamp":"%s","isSidechain":false,"message":{"role":"assistant","id":"msg_end","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}\n' "$(at_epoch "$DL21")"
} > "$T22/bli00001-0000.jsonl"
MD22="$WORK/out22.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK22" --hours 24 > "$MD22" 2>&1
ck_has "throttle: blind gate flagged"       "- **Headroom gate ran blind** — \`bli00001\` (2 probes): every fleet-headroom.sh probe answered \`source=none\`" "$MD22"
ck_has "throttle: blind probes counted"     "headroom-parked 0.0h (0% of fleet; 0/2 probes THROTTLE; source none x2)" "$MD22"

# ---- 22. price rows: per-model cache-read rates, exact ids after normalization, an unlisted release unpriced ----
# Each message: 100k input, 100k cache write, 1M cache read, 100k output. Opus 5.5 at 4/20 with a 0.20 cache read is
# (400000 + 800000 + 200000 + 2000000)/1e6 = $3.40 — a 0.1x-of-input cache read would read $3.60 and Opus 5's row
# $4.50. Sonnet 5.5 at 2/10 with a 0.10 cache read (0.05x, per the pricing page — the claude-api skill's prose says
# 0.20, which would read $1.80) is $1.70. Haiku 4.5 (1/5/0.10) is $0.90. A made-up point release must not inherit
# its base model's price.
CK22="$WORK/ck22"; mkdir -p "$CK22/tmp"
git -C "$CK22" init -q 2>/dev/null
git -C "$CK22" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-22: prices"
M22="$(git -C "$CK22" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T22="$WORK/projects/$M22"; mkdir -p "$T22"
echo '{"status":"drained","reason":"fleet deadline reached","mode":"loop","shipped":["TT-22"],"canceled":[],"skipped":[],"failed":[]}' > "$CK22/tmp/auto-state-pri00001.json"
{
  printf '{"type":"user","timestamp":"2026-10-01T04:00:00.000Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}\n'
  n=0
  for model in claude-opus-5-5 'claude-opus-5-5[1m]' claude-sonnet-5-5 claude-haiku-4-5-20251001 claude-opus-5-9; do
    n=$((n+1))
    printf '{"type":"assistant","timestamp":"2026-10-01T04:0%s:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_pri%s","model":"%s","usage":{"input_tokens":100000,"cache_creation_input_tokens":100000,"cache_read_input_tokens":1000000,"output_tokens":100000},"content":[{"type":"text","text":"working"}]}}\n' "$n" "$n" "$model"
  done
  printf '{"type":"assistant","timestamp":"2026-10-01T04:09:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_pri9","model":"claude-opus-5-5","content":[{"type":"text","text":"SHIPPED-MERGE: TT-22 done"}]}}\n'
} > "$T22/pri00001-0000.jsonl"
J22="$WORK/out22.json"; MD22="$WORK/out22.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK22" --sessions pri00001 --json > "$J22" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK22" --sessions pri00001 > "$MD22" 2>&1
q22() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J22"; }
ck_has "price: opus 5.5 at 4/20/0.20"              "| main | claude-opus-5-5 | 100,000 | 20% | \$3.40 |" "$MD22"
ck_has "price: [1m] suffix priced the same"        "| main | claude-opus-5-5[1m] | 100,000 | 20% | \$3.40 |" "$MD22"
ck_has "price: sonnet 5.5 at 2/10/0.10"            "| main | claude-sonnet-5-5 | 100,000 | 20% | \$1.70 |" "$MD22"
ck_has "price: dated haiku id priced"              "| main | claude-haiku-4-5-20251001 | 100,000 | 20% | \$0.90 |" "$MD22"
ck_has "price: unlisted point release unpriced"    "| main | claude-opus-5-9 | 100,000 | 20% | unpriced |" "$MD22"
ck_has "price: footer names the unpriced release"  "excluded from \$ (no price row): claude-opus-5-9" "$MD22"
ck "price: unpriced list"                          "['claude-opus-5-9']" "$(q22 "d['unpriced_models']")"
ck "price: fleet total"                            "9.4" "$(q22 "d['est_cost_usd']")"

# ---- 23. resolved findings with no tag in the block: named with their path, and whether tags sit elsewhere ----
# TT-61's tags were written under a `## Findings by cycle` section below the block, TT-62 carries none at all; TT-60
# tags inline (the control) and stays unnamed. The block stays block-scoped, so the severity mix counts TT-60 alone.
CK23="$WORK/ck23"; mkdir -p "$CK23/tmp"
git -C "$CK23" init -q 2>/dev/null
git -C "$CK23" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-60: tags"
M23="$(git -C "$CK23" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T23="$WORK/projects/$M23"; mkdir -p "$T23"
echo '{"status":"drained","reason":"fleet deadline reached","mode":"loop","shipped":["TT-60","TT-61","TT-62"],"canceled":[],"skipped":[],"failed":[]}' > "$CK23/tmp/auto-state-tag00001.json"
{
  printf '{"type":"assistant","timestamp":"2026-10-02T04:00:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_tag0","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"working"}]}}\n'
  printf '{"type":"assistant","timestamp":"2026-10-02T05:00:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_tag1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-60 done"}]}}\n'
} > "$T23/tag00001-0000.jsonl"
cat > "$CK23/tmp/quality-review-verdict-tt-60.md" <<'VERDICT_EOF'
Verdict: passed-after-fixes
Cycles: 2
Findings resolved: 1 (HIGH/impl: unchecked nil)
Open items: none
VERDICT_EOF
cat > "$CK23/tmp/quality-review-verdict-tt-61.md" <<'VERDICT_EOF'
Verdict: passed-after-fixes
Cycles: 3
Findings resolved: 3
Open items: none

## Findings by cycle
- HIGH/impl: race in retry loop
- MED/test: unpinned arm
- MED/plan: missed criterion
VERDICT_EOF
cat > "$CK23/tmp/quality-review-verdict-tt-62.md" <<'VERDICT_EOF'
Verdict: passed-after-fixes
Cycles: 2
Findings resolved: 2 (a race and a cast)
Open items: none
VERDICT_EOF
# Inside the session's activity span, which is the verdict window an explicit session set gets.
python3 -c "import os,sys,datetime; t=datetime.datetime(2026,10,2,4,30,tzinfo=datetime.timezone.utc).timestamp(); [os.utime(f,(t,t)) for f in sys.argv[1:]]" "$CK23"/tmp/quality-review-verdict-tt-6*.md
MD23="$WORK/out23.md"; J23="$WORK/out23.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK23" --sessions tag00001 > "$MD23" 2>&1
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK23" --sessions tag00001 --json > "$J23" 2>/dev/null
V23="$(git -C "$CK23" rev-parse --show-toplevel)/tmp"
ck_has "untagged: flag names both"        "**Resolved findings with no severity tag in the \`Findings resolved:\` block**: TT-61 (\`$V23/quality-review-verdict-tt-61.md\` — 3 severity tag(s) elsewhere in the file); TT-62 (\`$V23/quality-review-verdict-tt-62.md\` — no severity tags anywhere in the file)" "$MD23"
ck_lacks "untagged: inline control unnamed" "TT-60 (\`" "$MD23"
ck "untagged: block stays block-scoped"   "1" "$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(sum(sum(v['severity'].values()) for v in d['review_churn']))" "$J23")"

# ---- quota-stall fixture: ONE weekly outage the rewake hook kept re-waking, from the 2026-10-10 fleet ----
# fixtures/fleet-metrics-weekly-rewake/ holds trimmed REAL records from sessions 8c16860d, b2bb1003 and
# cbc11f9e: the first refused turn, a StopFailure rewake injection and its refused turn, a refused
# /loop scheduled fire, then the operator's account switch ("finish your issue") and real work. Every
# re-woken turn was refused again with `isApiErrorMessage` + `error: rate_limit`; counting those rows
# as activity printed one 6.25h outage as 27 ~0.5h recoveries with lags near -88h.
CKW="$WORK/checkoutw"
mkdir -p "$CKW/tmp"
git -C "$CKW" init -q 2>/dev/null
MW="$(git -C "$CKW" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$MW"
FIXW="$(cd "$(dirname "$0")" && pwd)/fixtures/fleet-metrics-weekly-rewake"
for run in 8c16860d b2bb1003 cbc11f9e; do
  cp "$FIXW/$run-0000.jsonl" "$WORK/projects/$MW/$run-0000.jsonl"
  cat > "$CKW/tmp/auto-state-$run.json" <<'EOF'
{"status": "drained", "reason": "fleet deadline reached", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
done
echo '{"deadline_epoch": 1791628818}' > "$CKW/tmp/fleet-deadline-team.json"
JW="$WORK/outw.json"; MDW="$WORK/outw.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKW" --sessions 8c16860d,b2bb1003,cbc11f9e --json > "$JW" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKW" --sessions 8c16860d,b2bb1003,cbc11f9e > "$MDW" 2>&1
qw() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$JW"; }
ck "rewake outage is one group"   "1" "$(qw "len(d['windows']['quota_stall_groups'])")"
ck "rewake group names all 3"     "['8c16860d', 'b2bb1003', 'cbc11f9e']" \
   "$(qw "sorted(d['windows']['quota_stall_groups'][0]['runs'])")"
ck "rewake resumed at real work"  "2026-10-10T14:22:05Z" "$(qw "d['windows']['quota_stall_groups'][0]['resumed_at']")"
ck "rewake lost hours to deadline" "18.7" "$(qw "d['windows']['quota_stall_groups'][0]['lost_session_hours']")"
ck "rewake limit kind"            "['weekly']" "$(qw "d['windows']['quota_stall_groups'][0]['limit_kind']")"
ck "rewake reset parsed (date form)" "2026-10-13T22:00:00Z" "$(qw "d['windows']['quota_stall_groups'][0]['reset_at']")"
ck "rewake resumed before reset"  "True" "$(qw "d['windows']['quota_stall_groups'][0]['resumed_before_reset']")"
ck "rewake no avoidable lag"      "0.0" "$(qw "d['windows']['quota_stall_groups'][0]['avoidable_recovery_lag_hours']")"
ck "rewake one fingerprint in md" "1" "$(grep -c 'quota-stall fingerprint' "$MDW")"
ck_has "md reports resumed-before-reset" "Resumed before the named reset" "$MDW"
ck_lacks "md prints no negative lag" "worst single session -" "$MDW"

# A genuine 5h cutoff (clock-form reset) that recovers AFTER its reset keeps its measured lag. Built from
# the fixture's own real refusal and work records with only the text and timestamps replaced, so the
# record shape is never hand-written.
CKS="$WORK/checkouts"
mkdir -p "$CKS/tmp"
git -C "$CKS" init -q 2>/dev/null
MS="$(git -C "$CKS" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$MS"
python3 - "$FIXW/8c16860d-0000.jsonl" "$WORK/projects/$MS" "$CKS/tmp" <<'MK_SHORT_CUTOFF'
import json, sys
src, dest, tmp = sys.argv[1:4]
rows = [json.loads(l) for l in open(src)]
work = next(r for r in rows if r["type"] == "assistant" and not r.get("isApiErrorMessage"))
refusal = next(r for r in rows if r.get("isApiErrorMessage"))
for run, cut, resume in (("s1111111", "04:48:00", "10:15:00"), ("s2222222", "04:48:30", "10:15:30")):
    out = []
    for i, (kind, at) in enumerate((("work", "04:30:00"), ("refusal", cut), ("work", resume))):
        r = json.loads(json.dumps(work if kind == "work" else refusal))
        r["timestamp"] = f"2026-10-11T{at}.000Z"
        if kind == "refusal":
            r["message"]["content"][0]["text"] = "You've hit your session limit · resets 5:10am (America/Chicago)"
        else:
            r["message"]["id"] = f"msg_{run}_{i}"
        out.append(json.dumps(r))
    open(f"{dest}/{run}-0000.jsonl", "w").write("\n".join(out) + "\n")
    open(f"{tmp}/auto-state-{run}.json", "w").write(json.dumps(
        {"status": "drained", "reason": "t", "shipped": [], "canceled": [], "skipped": [], "failed": []}))
MK_SHORT_CUTOFF
MDS="$WORK/outs.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKS" --sessions s1111111,s2222222 > "$MDS" 2>&1
ck_has "5h cutoff keeps its lag"  "Recovery lag: 0.17 session-hours idle AFTER the allowance had already reset** (worst single session 0.09h)" "$MDS"
ck_lacks "5h cutoff not early"    "Resumed before the named reset" "$MDS"

# ---- loop-boundary loaded but never firing: the flag the 2026-10-10 retro lacked ----
# One shipped issue and a ledger of only `pass` rows (the re-armed `/loop /auto backlog` never matched the `/auto` prefix,
# so nothing compacted): the Flags list must say so and name the dominant pass reason. The main fixture (2 accepted
# compactions) and the rewake fixture (no ledger at all, as an explicit --autocompact launch has none) stay unflagged.
CKB="$WORK/checkoutb"
mkdir -p "$CKB/tmp"
git -C "$CKB" init -q 2>/dev/null
MB="$(git -C "$CKB" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$MB"
cat > "$WORK/projects/$MB/bbbb1111-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-10-10T01:00:00Z","message":{"role":"user","content":"/loop /auto backlog"}}
{"type":"assistant","timestamp":"2026-10-10T01:05:00Z","message":{"role":"assistant","id":"msg_B1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":90},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-50 done"},{"type":"tool_use","id":"toolu_b1","name":"ScheduleWakeup","input":{"delaySeconds":60,"prompt":"/loop /auto backlog","noop":false,"reason":"next"}}]}}
EOF
cat > "$CKB/tmp/auto-state-bbbb1111.json" <<'EOF'
{"status": "drained", "reason": "t", "shipped": ["TT-50"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$CKB/tmp/loop-boundary-bbbb1111-0000.jsonl" <<'EOF'
{"event":"pass","reason":"prefix","turnId":"t1","loopPrompt":"/loop /auto backlog"}
{"event":"pass","reason":"prefix","turnId":"t2","loopPrompt":"/loop /auto backlog"}
{"event":"pass","reason":"error","turnId":"t3","loopPrompt":"/loop /auto backlog"}
EOF
MDB="$WORK/outb.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKB" --sessions bbbb1111 > "$MDB" 2>&1
ck_has "short fixture: no peak rate"  "**n/a output tokens per session-hour**" "$MDB"
ck_has "never-fired flag"           '**`loop-boundary` compacted nothing across 1 shipped issue(s)**' "$MDB"
ck_has "never-fired names prefix"   '`prefix` x2' "$MDB"
ck_lacks "main fixture unflagged"   "compacted nothing" "$MD"
ck_lacks "no-ledger run unflagged"  "compacted nothing" "$MDW"

# ---- 24. mid-run holds and an off-schema ledger, from the 2026-10-10/11 basefund fleet ----
# fixtures/fleet-metrics-holds/ holds trimmed REAL records: session 1cc250ad's last ship (BF-2131), its first /loop firing after
# it, four of its 55 PLANNED-HOLD ticks (one with the outcome line after a prose paragraph), the loop-boundary mod's injected user
# record, and the deadline firing with its NO-CANDIDATES turn; three SHIPPED-MERGE turns of the `backlog` sibling b2bb1003, whose
# real ledger ends `shipped` on an OBJECT entry (the shape that crashed the analyzer with `cannot use 'dict' as a set element`).
# Both held sessions ran from ~01:01Z to the 11:09:08Z deadline with no gauge firing: idle% keys on the fleet's last ship, which
# was b2bb1003's at 12:57Z. Variants below are derived from those same records with only text and timestamps replaced.
FIXH="$(cd "$(dirname "$0")" && pwd)/fixtures/fleet-metrics-holds"
CKH="$WORK/checkouth"
mkdir -p "$CKH/tmp"
git -C "$CKH" init -q 2>/dev/null
git -C "$CKH" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
MH="$(git -C "$CKH" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$MH"
cp "$FIXH"/auto-state-*.json "$CKH/tmp/"
echo '{"deadline_epoch": 1791716948, "deadline": "2026-10-11 06:09 CDT"}' > "$CKH/tmp/fleet-deadline-team.json"
JH="$WORK/outh.json"; MDH="$WORK/outh.md"
qh() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$JH"; }
runh() {
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKH" --sessions 1cc250ad,b2bb1003 --json > "$JH" 2>"$WORK/errh.log"; RCH=$?
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKH" --sessions 1cc250ad,b2bb1003 > "$MDH" 2>&1
}
cp "$FIXH/1cc250ad-0000.jsonl" "$FIXH/b2bb1003-0000.jsonl" "$WORK/projects/$MH/"
runh
ck "holds: the analyzer completes on an object ledger entry" "0" "$RCH"
ck "ledger: b2bb1003 reads normalized"       "['BF-2277', 'BF-1601', 'BF-2531']" "$(qh "[s for s in d['sessions'] if s['run_key']=='b2bb1003'][0]['recorded_shipped']")"
ck "ledger: the object entry counts as a recorded ship" "True" "$(qh "'BF-2531' in [s for s in d['sessions'] if s['run_key']=='b2bb1003'][0]['observed_shipped']")"
ck "ledger: off-schema count on the session"  "{'normalized': 1, 'dropped': 0}" "$(qh "[s for s in d['sessions'] if s['run_key']=='b2bb1003'][0]['ledger_offschema']")"
ck "ledger: a schema-clean ledger carries none" "{'normalized': 0, 'dropped': 0}" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['ledger_offschema']")"
ck_has "ledger: flag" '**`b2bb1003` ledger carries 1 off-schema entry (objects where /auto writes bare ids)** — 1 normalized to `.issue`; every shipped/canceled count in this report reads the normalized ledger.' "$MDH"
ck_lacks "ledger: normalized id is not an unrecorded ship" "shipped without recording it" "$MDH"
ck_lacks "ledger: clean ledger unflagged" '`1cc250ad` ledger carries' "$MDH"
ck "holds: hours run to the DEADLINE, not the 11:13 firing or the 11:02 boundary record" "10.1 4" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']))")"
ck "holds: interval opens at the first tick's /loop firing" "[{'start': '2026-10-11T01:03:00Z', 'end': '2026-10-11T11:09:08Z'}]" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['intervals']")"
ck "holds: kind counted"                      "{'PLANNED-HOLD': 4}" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['kinds']")"
ck "holds: the shipping sibling holds nothing" "0.0 0" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='b2bb1003'][0]['held']))")"
ck "holds: fleet roll-up"                     "10.1 4 1" "$(qh "' '.join(str(d['holds'][k]) for k in ('session_hours','ticks','sessions_holding'))")"
ck "holds: history row carries hours and share" "10.1 0.229" "$(qh "' '.join(str(d['history'][-1][k]) for k in ('hold_session_hours','hold_share'))")"
# idle% keeps its meaning: the held session's tail is the same 10.1h it always was, and the hold gauge is reported beside it.
ck "holds: idle tail unchanged by the new gauge" "10.1" "$(qh "d['pool_exhausted']['idle_tail_session_hours']")"
ck "holds: hold hours inside the idle tail"   "10.1" "$(qh "d['holds']['within_idle_tail_session_hours']")"
ck_has "holds: per-session cell"              "| 10.1h (4) |" "$MDH"
ck_has "holds: totals clause"                 "held 10.1h (23% of fleet; 4 no-pick ticks in 1 of 2 sessions)" "$MDH"
ck_has "holds: trend column and cell"         "| thr% | hold% |" "$MDH"
ck_has "holds: trend cell"                    "| 23% | 0% | 23% |" "$MDH"
ck_has "holds: sibling ship inside the interval flags" '**`1cc250ad` held 10.1h while siblings landed 1 ship(s)** — 4 no-pick tick(s) (PLANNED-HOLD x4); landings inside the hold: `b2bb1003` x1 (carries `backlog`).' "$MDH"
ck_has "holds: mixed-backlog launch named"    "Its ledger lacks \`backlog\` while a sibling that landed ships carries it" "$MDH"
ck_lacks "holds: PLANNED-HOLD carries no BLOCKED-HOLD caveat" "waits on a sibling's in-flight issue by design" "$MDH"
# The sibling's only in-window ship removed: BF-2277 lands before the hold and BF-2531 after the deadline, so no flag.
grep -v 'BF-1601' "$FIXH/b2bb1003-0000.jsonl" > "$WORK/projects/$MH/b2bb1003-0000.jsonl"
runh
ck "holds: the hold itself is unchanged without the sibling ship" "10.1" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['hours']")"
ck_lacks "holds: ships outside the interval do not flag" "held 10.1h while siblings landed" "$MDH"
# Its real ticks still state 125 Backlog candidates waiting, which proves it ran without `backlog`: flagged under its own head.
ck "holds: the largest stated waiting count"   "125" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['backlog_waiting_max']")"
ck_has "holds: waiting candidates flag without a landing" '**`1cc250ad` held 10.1h with Backlog candidates waiting behind the gate** — 4 no-pick tick(s) (PLANNED-HOLD x4). Its PLANNED-HOLD ticks named up to 125 Backlog candidate(s) waiting behind the gate, withheld because it ran without `backlog`: a `backlog` launch would have worked them.' "$MDH"
cp "$FIXH/b2bb1003-0000.jsonl" "$WORK/projects/$MH/"
# A hold whose every tick says Backlog had nothing pickable either is the pool running out, not a gate, and the sibling's
# landing inside it is in-flight work finishing (2026-10-20: four such sessions, three false flags). The clause is printed only
# under the `backlog` fallback, so the ticks prove the token on their own — the ledger, which the next launch clears, is not
# consulted: the same ticks carrying the clause, the ledger untouched (it lacks the token) — the hours stand, the flag does not.
sed 's/waiting for the Planned\/Todo column to drain\./0 Backlog candidate(s) wait behind the gate; backlog fallback is on but Backlog has nothing pickable either - wait._ waiting for the Planned\/Todo column to drain./' \
  "$FIXH/1cc250ad-0000.jsonl" > "$WORK/projects/$MH/1cc250ad-0000.jsonl"
runh
ck "holds: empty-Backlog ticks counted"         "4 4"  "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('ticks','backlog_empty_ticks'))")"
ck "holds: the hours stand when the pool ran out" "10.1" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['hours']")"
ck_lacks "holds: no mixed-launch flag when every tick said Backlog was empty" "held 10.1h while siblings landed" "$MDH"
# The clause on only some ticks is a pool that ran out mid-hold and a gate before it: still flagged.
python3 - "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" <<'MK_PARTIAL'
import sys
clause = "backlog fallback is on but Backlog has nothing pickable either - "
src, dest = sys.argv[1:3]
out, done = [], False
for line in open(src):
    if "AUTO-CONTINUE: no pick" in line and not done:
        line = line.replace("waiting for the Planned/Todo column to drain.", clause + "waiting for the Planned/Todo column to drain.", 1)
        done = True
    out.append(line)
open(dest, "w").write("".join(out))
MK_PARTIAL
runh
ck "holds: a partial clause count"              "4 1"  "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('ticks','backlog_empty_ticks'))")"
ck_has "holds: the flag stays when only some ticks said Backlog was empty" "held 10.1h while siblings landed 1 ship(s)" "$MDH"
cp "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/"
# One BLOCKED-HOLD tick among clause-carrying PLANNED-HOLD ticks: the empty-pool proof stands. The tick is the line session
# ac66b3fb emitted on 2026-10-26 (snapshotted verbatim), a by-design wait on a sibling's in-flight issue that never prints
# the clause; counting it against the proof fired the mixed-launch flag on two sessions of a fleet whose pool had run out.
sed 's/waiting for the Planned\/Todo column to drain\./0 Backlog candidate(s) wait behind the gate; backlog fallback is on but Backlog has nothing pickable either - wait._ waiting for the Planned\/Todo column to drain./' \
  "$FIXH/1cc250ad-0000.jsonl" > "$WORK/holds-empty.jsonl"
python3 - "$WORK/holds-empty.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" <<'MK_BLOCKED_AMONG_EMPTY'
import json, sys
blocked = ("AUTO-CONTINUE: no pick — BLOCKED-HOLD: 1 issue(s) hidden behind unresolved blockers — 1 will release on their own "
           "(BF-2887 behind BF-2886 [In Progress]). 6/0/0/0 this run; waiting for a sibling to ship.")
src, dest = sys.argv[1:3]
lines = open(src).readlines()
# The analyzer counts a tick only on the assistant's own record; the loop-boundary user record quotes the same line.
def is_tick(line):
    rec = json.loads(line) if "AUTO-CONTINUE: no pick" in line else {}
    return rec.get("type") == "assistant" and isinstance(rec.get("message", {}).get("content"), list)
last = max(i for i, line in enumerate(lines) if is_tick(line))
rec = json.loads(lines[last])
for block in rec["message"]["content"]:
    if block.get("type") == "text":
        block["text"] = "\n".join(blocked if l.startswith("AUTO-CONTINUE: no pick") else l for l in block["text"].split("\n"))
lines[last] = json.dumps(rec, ensure_ascii=False) + "\n"
open(dest, "w").write("".join(lines))
MK_BLOCKED_AMONG_EMPTY
runh
ck "holds: a BLOCKED-HOLD tick among empty-Backlog PLANNED-HOLD ticks" "{'PLANNED-HOLD': 3, 'BLOCKED-HOLD': 1}" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['kinds']")"
ck "holds: the clause count excludes the BLOCKED-HOLD tick" "4 3" "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('ticks','backlog_empty_ticks'))")"
ck "holds: the pool still read as run out"      "True" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['pool_ran_out']")"
ck "holds: the hours stand with the BLOCKED-HOLD tick" "10.1" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['hours']")"
ck_lacks "holds: no mixed-launch flag for a BLOCKED-HOLD tick on an empty pool" "held 10.1h while siblings landed" "$MDH"
# One tick that paraphrases the note instead of quoting it: the line session 1dbd3b0c emitted on 2026-11-22 (snapshotted
# verbatim) among 18 clause-carrying ticks. It keeps the clause's core, and requiring the full clause fired the mixed-launch flag
# on a `backlog` session whose pool had run out.
python3 - "$WORK/holds-empty.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" <<'MK_PARAPHRASED_AMONG_EMPTY'
import json, sys
paraphrased = ("AUTO-CONTINUE: no pick — PLANNED-HOLD (11 keeper-gated: BF-3378, BF-3269, BF-3134, BF-3131, BF-3090, BF-3060, "
               "BF-3036, BF-3035, BF-3022, BF-2636, BF-2128; Backlog has nothing pickable either). 10/0/0/0 this run; waiting for the "
               "Planned/Todo column to drain.")
src, dest = sys.argv[1:3]
lines = open(src).readlines()
def is_tick(line):
    rec = json.loads(line) if "AUTO-CONTINUE: no pick" in line else {}
    return rec.get("type") == "assistant" and isinstance(rec.get("message", {}).get("content"), list)
first = min(i for i, line in enumerate(lines) if is_tick(line))
rec = json.loads(lines[first])
for block in rec["message"]["content"]:
    if block.get("type") == "text":
        block["text"] = "\n".join(paraphrased if l.startswith("AUTO-CONTINUE: no pick") else l for l in block["text"].split("\n"))
lines[first] = json.dumps(rec, ensure_ascii=False) + "\n"
open(dest, "w").write("".join(lines))
MK_PARAPHRASED_AMONG_EMPTY
runh
ck "holds: a paraphrased tick still proves Backlog empty" "4 4" "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('ticks','backlog_empty_ticks'))")"
ck "holds: the pool read as run out with a paraphrased tick" "True" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['pool_ran_out']")"
ck_lacks "holds: no mixed-launch flag for a paraphrased tick on an empty pool" "held 10.1h while siblings landed" "$MDH"
# A tick that drops both the clause and the count: the whole text block session 04fc2b62 emitted at 2026-11-26T03:27:48Z
# (tick-abbreviated-04fc2b62.json, snapshotted verbatim), whose prose says "nothing startable" and whose outcome line stops at
# "36 need the keeper)". It states nothing about Backlog, so it is left out of the proof rather than counted against it: four
# such ticks among 58 stating ones fired the mixed-launch flag on two `backlog` sessions whose pool had run out.
reblock() { # reblock <src> <first|all>: replace the first tick's text block, or every tick's, with the abbreviated one
  python3 - "$1" "$WORK/projects/$MH/1cc250ad-0000.jsonl" "$FIXH/tick-abbreviated-04fc2b62.json" "$2" <<'MK_ABBREVIATED'
import json, sys
src, dest, block_file, which = sys.argv[1:5]
text = json.load(open(block_file))
lines = open(src).readlines()
def is_tick(line):
    rec = json.loads(line) if "AUTO-CONTINUE: no pick" in line else {}
    return rec.get("type") == "assistant" and isinstance(rec.get("message", {}).get("content"), list)
ticks = [i for i, line in enumerate(lines) if is_tick(line)]
for i in ticks[:1] if which == "first" else ticks:
    rec = json.loads(lines[i])
    for block in rec["message"]["content"]:
        if block.get("type") == "text" and "AUTO-CONTINUE: no pick" in block["text"]:
            block["text"] = text
    lines[i] = json.dumps(rec, ensure_ascii=False) + "\n"
open(dest, "w").write("".join(lines))
MK_ABBREVIATED
}
reblock "$WORK/holds-empty.jsonl" first
runh
ck "holds: an abbreviated tick among empty-Backlog ticks" "4 3" "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('ticks','backlog_empty_ticks'))")"
ck "holds: the pool read as run out with an abbreviated tick" "True" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['pool_ran_out']")"
ck_lacks "holds: no mixed-launch flag for an abbreviated tick on an empty pool" "held 10.1h while siblings landed" "$MDH"
# Every tick abbreviated proves nothing either way: no stating tick, no proof, and the landing inside the hold still flags.
reblock "$WORK/holds-empty.jsonl" all
runh
ck "holds: every tick abbreviated counts no clause" "4 0" "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('ticks','backlog_empty_ticks'))")"
ck "holds: no stating tick is no proof" "False" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['pool_ran_out']")"
ck_has "holds: the flag stands when no tick stated Backlog's state" "held 10.1h while siblings landed 1 ship(s)" "$MDH"
cp "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/"
# A launch with no `backlog` anywhere (2026-10-28, BFP): every tick replaced by a line session a4bff3f6 emitted, snapshotted
# verbatim, and the sibling's ledger stripped of the token. Its sessions held behind 2 candidates their own fleet had filed,
# and the flag read them as mixed launches; the stated count names what the held session could not reach instead.
TICK_UNIFORM='AUTO-CONTINUE: no pick — PLANNED-HOLD: Backlog withheld — the Planned/Todo column is not drained (9 issue(s) hold the gate: 0 pickable now; 9 need the keeper — BFP-376 [needs decision], BFP-373 [human], BFP-340 [blocked by BFP-339 [human]], BFP-325 [solo], BFP-289 [epic — certify per child; it closes itself when they release], BFP-244 [human], BFP-235 [epic — certify per child; it closes itself when they release], BFP-105 [human], BFP-32 [epic — certify per child; it closes itself when they release]). 2 Backlog candidate(s) wait behind the gate; it opens when the column drains — pass --no-stage-gate to list them. 5/0/0/0 this run; waiting for the Planned/Todo column to drain.'
retick() {
  python3 - "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" "$1" <<'MK_RETICK'
import json, sys
src, dest, tick = sys.argv[1:4]
out = []
for line in open(src):
    rec = json.loads(line)
    content = rec.get("message", {}).get("content") if rec.get("type") == "assistant" else None
    if isinstance(content, list):
        for block in content:
            if block.get("type") == "text":
                block["text"] = "\n".join(tick if l.startswith("AUTO-CONTINUE: no pick") else l for l in block["text"].split("\n"))
        line = json.dumps(rec, ensure_ascii=False) + "\n"
    out.append(line)
open(dest, "w").write("".join(out))
MK_RETICK
}
python3 -c "import json,sys; d=json.load(open(sys.argv[1])); d.pop('backlog'); json.dump(d, open(sys.argv[2], 'w'))" \
  "$FIXH/auto-state-b2bb1003.json" "$CKH/tmp/auto-state-b2bb1003.json"
retick "$TICK_UNIFORM"
runh
ck "holds: the stated count on every tick"      "2 4" "$(qh "' '.join(str([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held'][k]) for k in ('backlog_waiting_max','ticks'))")"
ck "holds: a nonzero count is no drain"         "False" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['pool_ran_out']")"
ck_has "holds: a uniform launch names the withheld candidates" '**`1cc250ad` held 10.1h while siblings landed 1 ship(s)** — 4 no-pick tick(s) (PLANNED-HOLD x4); landings inside the hold: `b2bb1003` x1. Its PLANNED-HOLD ticks named up to 2 Backlog candidate(s) waiting behind the gate, withheld because it ran without `backlog`: a `backlog` launch would have worked them.' "$MDH"
ck_lacks "holds: a uniform launch is not read as mixed" "while a sibling that landed ships carries it" "$MDH"
# The same ticks stating zero: a launch without `backlog` on an empty pool. The landing inside it is in-flight work finishing.
retick "${TICK_UNIFORM/2 Backlog candidate/0 Backlog candidate}"
runh
ck "holds: a stated zero proves the drain"      "True" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['pool_ran_out']")"
ck "holds: the hours stand on a stated-zero drain" "10.1" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['hours']")"
ck_lacks "holds: no flag when every tick stated zero waiting" "**\`1cc250ad\` held" "$MDH"
cp "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/"
cp "$FIXH/auto-state-b2bb1003.json" "$CKH/tmp/"
# BLOCKED-HOLD: the same real ticks with the kind and the waiting clause swapped for the BLOCKED-HOLD contract's.
sed -e 's/PLANNED-HOLD/BLOCKED-HOLD/g' -e 's/waiting for the Planned\/Todo column to drain\./waiting for a sibling to ship./g' \
  "$FIXH/1cc250ad-0000.jsonl" > "$WORK/projects/$MH/1cc250ad-0000.jsonl"
runh
ck "holds: BLOCKED-HOLD counted"              "{'BLOCKED-HOLD': 4}" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['kinds']")"
ck_has "holds: BLOCKED-HOLD named in the flag, with its by-design caveat" "(BLOCKED-HOLD x4); landings inside the hold: \`b2bb1003\` x1 (carries \`backlog\`). Its ledger lacks \`backlog\`" "$MDH"
ck_has "holds: BLOCKED-HOLD caveat"           "\`BLOCKED-HOLD\` waits on a sibling's in-flight issue by design" "$MDH"
# A hold ended by a later pick: ticks to 01:25:54, then a real /loop firing and a real SHIPPED-MERGE turn re-timed to 04:00 and 04:40.
python3 - "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" <<'MK_PICK'
import json, sys
src, dest = sys.argv[1:3]
rows = [json.loads(l) for l in open(src)]
def at(r, stamp, mid=None):
    r = json.loads(json.dumps(r))
    r["timestamp"] = f"2026-10-11T{stamp}Z"
    if mid:
        r["message"]["id"] = mid
    return r
fire, loop, ship = rows[2], rows[3], rows[0]
out = rows[:6] + [at(fire, "04:00:00.856"), at(loop, "04:00:00.903"), at(ship, "04:40:00.000", "msg_pick_after_hold")]
open(dest, "w").write("".join(json.dumps(r) + "\n" for r in out))
MK_PICK
runh
ck "holds: a later pick closes the interval at its firing" "2.95 2" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']))")"
ck "holds: interval bounds"                   "[{'start': '2026-10-11T01:03:00Z', 'end': '2026-10-11T04:00:00Z'}]" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['intervals']")"
# A second hold run after a pick opens at its own first tick when no /loop firing sits between the pick's outcome and it, and a run
# nothing closes ends at the session's last activity (a prose turn at 03:30 here, with no outcome line).
python3 - "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH" <<'MK_RUNS'
import json, sys
src, dest = sys.argv[1:3]
rows = [json.loads(l) for l in open(src)]
def at(r, stamp, mid=None):
    r = json.loads(json.dumps(r))
    r["timestamp"] = f"2026-10-11T{stamp}Z"
    if mid:
        r["message"]["id"] = mid
    return r
pick = [at(rows[2], "04:00:00.856"), at(rows[3], "04:00:00.903"), at(rows[0], "04:40:00.000", "msg_pick_after_hold")]
second = pick + [at(rows[4], "05:00:00.000", "msg_second_run"), at(rows[2], "05:30:00.856"), at(rows[3], "05:30:00.903"), rows[-1]]
open(f"{dest}/1cc250ad-0000.jsonl", "w").write("".join(json.dumps(r) + "\n" for r in rows[:6] + second))
open(f"{dest}/open-0000.jsonl", "w").write("".join(json.dumps(r) + "\n" for r in rows[:6] + [at(rows[1], "03:30:00.000", "msg_prose")]))
MK_RUNS
mv "$WORK/projects/$MH/open-0000.jsonl" "$WORK/open-0000.jsonl"
runh
ck "holds: a second run opens at its first tick, not at the pre-pick firing" "3.45 3" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']))")"
cp "$WORK/open-0000.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl"
runh
ck "holds: a run nothing closes ends at the session's last activity" "2.45 2" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']))")"
# A deadline at 10:00Z (earlier than the last two ticks): ticks past it are neither hours nor counted.
echo '{"deadline_epoch": 1791712800, "deadline": "2026-10-11 05:00 CDT"}' > "$CKH/tmp/fleet-deadline-team.json"
cp "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/"
runh
ck "holds: the deadline clips the hours and the tick count" "8.95 2" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']))")"
echo '{"deadline_epoch": 1791716948, "deadline": "2026-10-11 06:09 CDT"}' > "$CKH/tmp/fleet-deadline-team.json"
# Every iteration-ending tag closes a hold the same way: the pick record's SHIPPED-MERGE prefix swapped for each of the others.
for tag in AUTO-CONTINUE AUTO-HALTED NO-CANDIDATES SHIPPED-PR RELEASED DEFERRED-MERGE CANCELED SKIPPED-BLOCKED BLOCKED-ON-REVIEW BLOCKED-ON-RECOVERY ABANDONED; do
  python3 - "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" "$tag" <<'MK_TAGS'
import json, sys
src, dest, tag = sys.argv[1:4]
rows = [json.loads(l) for l in open(src)]
def at(r, stamp, mid=None):
    r = json.loads(json.dumps(r))
    r["timestamp"] = f"2026-10-11T{stamp}Z"
    if mid:
        r["message"]["id"] = mid
    return r
ship = at(rows[0], "04:40:00.000", "msg_pick_after_hold")
ship["message"]["content"][0]["text"] = ship["message"]["content"][0]["text"].replace("SHIPPED-MERGE:", tag + ":", 1)
out = rows[:6] + [at(rows[2], "04:00:00.856"), at(rows[3], "04:00:00.903"), ship]
open(dest, "w").write("".join(json.dumps(r) + "\n" for r in out))
MK_TAGS
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKH" --sessions 1cc250ad,b2bb1003 --json > "$JH" 2>/dev/null
  ck "holds: $tag closes the interval" "2.95" "$(qh "[s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']['hours']")"
done
# A hold line quoted in a USER record (a pasted outcome, an injected prompt) is not a tick: a real tick re-typed as `user`.
python3 - "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/1cc250ad-0000.jsonl" <<'MK_USER'
import json, sys
src, dest = sys.argv[1:3]
rows = [json.loads(l) for l in open(src)]
quoted = json.loads(json.dumps(rows[4]))
quoted["type"], quoted["message"]["role"] = "user", "user"
quoted["timestamp"] = "2026-10-11T02:00:00.000Z"
rows.insert(5, quoted)
open(dest, "w").write("".join(json.dumps(r) + "\n" for r in rows))
MK_USER
runh
ck "holds: a tick quoted in a user record is not counted" "10.1 4" "$(qh "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks']))([s for s in d['sessions'] if s['run_key']=='1cc250ad'][0]['held']))")"
# The Pool exhausted line prints the overlap with the hold gauge: with the sibling's 12:58 ship removed its idle tail is 8.1h, so the
# line prints, and 1cc250ad's whole 10.1h hold sits inside its idle tail.
cp "$FIXH/1cc250ad-0000.jsonl" "$WORK/projects/$MH/"
grep -v 'BF-2531' "$FIXH/b2bb1003-0000.jsonl" > "$WORK/projects/$MH/b2bb1003-0000.jsonl"
jq '.shipped |= map(select(type == "string"))' "$FIXH/auto-state-b2bb1003.json" > "$CKH/tmp/auto-state-b2bb1003.json"
runh
ck_has "holds: Pool exhausted names the overlap" "of which 10.1 session-hours were also PLANNED-HOLD/BLOCKED-HOLD ticks (Totals, \`held\`)" "$MDH"
cp "$FIXH/b2bb1003-0000.jsonl" "$WORK/projects/$MH/"
# Malformed entries (derived from the real ledger): dropped and counted, never a crash.
python3 - "$FIXH/auto-state-b2bb1003.json" "$CKH/tmp/auto-state-b2bb1003.json" <<'MK_BAD'
import json, sys
src, dest = sys.argv[1:3]
l = json.load(open(src))
l["shipped"] += [{"tag": "SHIPPED-MERGE"}, 42, None]
json.dump(l, open(dest, "w"))
MK_BAD
runh
ck "ledger: malformed entries do not crash the analyzer" "0" "$RCH"
ck "ledger: malformed entries dropped, the object normalized" "['BF-2277', 'BF-1601', 'BF-2531']" "$(qh "[s for s in d['sessions'] if s['run_key']=='b2bb1003'][0]['recorded_shipped']")"
ck "ledger: dropped entries counted"          "{'normalized': 1, 'dropped': 3}" "$(qh "[s for s in d['sessions'] if s['run_key']=='b2bb1003'][0]['ledger_offschema']")"
ck_has "ledger: flag counts both"             '**`b2bb1003` ledger carries 4 off-schema entries (objects where /auto writes bare ids)** — 1 normalized to `.issue`, 3 dropped (no string id);' "$MDH"

# ---- 25. the third ship witness: /auto's AUTO-CONTINUE line, the only trace a queued merge leaves ----
# The 2026-10-11 basefund fleet halted on a dirty main checkout after each session's last ship had deferred to the merge queue, and the
# operator then deleted two ledgers as the halt text instructed. The queued ships made no mark-ready call (the drainer makes it) and no
# session printed the bare `DEFERRED-MERGE: <ID>` tag, so BF-1542 and BF-1599 vanished from the report: 11 shipped against a real 13.
# TT-401's row is that fleet's BF-1599 text block, trimmed. Controls: a mid-line mention, the line quoted in a user record, and two
# non-ship outcomes on the same line shape.
CK25="$WORK/ck25"; mkdir -p "$CK25/tmp"
git -C "$CK25" init -q 2>/dev/null
git -C "$CK25" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M25="$(git -C "$CK25" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M25"
cat > "$WORK/projects/$M25/def25000-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-10-11T18:37:30.450Z","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"type":"assistant","timestamp":"2026-10-11T19:50:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25a","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_25a","name":"Bash","input":{"command":"~/.claude/scripts/mark-ready-for-release.sh TT-400; echo \"EXIT=$?\"","description":"Move TT-400 to Ready For Release"}}]}}
{"type":"user","timestamp":"2026-10-11T19:50:03.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_25a","is_error":false,"content":"EXIT=0"}]}}
{"type":"assistant","timestamp":"2026-10-11T19:51:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25b","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":60},"content":[{"type":"text","text":"TT-400 merged into `monday`.\n\nAUTO-CONTINUE: TT-400 shipped (SHIPPED-MERGE). 1/0/0/0 this run; next /loop iteration proceeds."}]}}
{"type":"assistant","timestamp":"2026-10-11T20:30:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25c","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":60},"content":[{"type":"text","text":"Skipping it.\n\nAUTO-CONTINUE: TT-497 skipped (SKIPPED-BLOCKED). 1/0/1/0 this run; next /loop iteration proceeds."}]}}
{"type":"assistant","timestamp":"2026-10-11T21:00:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25d","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":60},"content":[{"type":"text","text":"AUTO-CONTINUE: TT-496 paused mid-issue (Claude API 529); retrying in ~15m."}]}}
{"type":"assistant","timestamp":"2026-10-11T22:59:51.585Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25e","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":80},"content":[{"type":"text","text":"TT-401 is committed and passed review, but its merge into `monday` is queued and hasn't landed. Your main checkout is on `monday` with uncommitted changes, so the merge can't advance it yet.\n\nThis run has shipped 2 issues with no failures. The loop picks the next issue in about a minute.\n\nAUTO-CONTINUE: TT-401 shipped (DEFERRED-MERGE). 2/0/1/0 this run; next /loop iteration proceeds."}]}}
{"type":"assistant","timestamp":"2026-10-11T23:01:00.000Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25f","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"Step 4 would print AUTO-CONTINUE: TT-498 shipped (DEFERRED-MERGE) for a queued ship."}]}}
{"type":"user","timestamp":"2026-10-11T23:01:30.000Z","isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"Earlier outcome, pasted:\nAUTO-CONTINUE: TT-499 shipped (SHIPPED-MERGE). 9/0/0/0 this run; next /loop iteration proceeds."}]}}
{"type":"assistant","timestamp":"2026-10-11T23:02:03.058Z","isSidechain":false,"message":{"role":"assistant","id":"msg_25g","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":40},"content":[{"type":"text","text":"AUTO-HALTED: dirty working tree on monday not attributable to an in-progress Linear issue"}]}}
EOF
J25="$WORK/out25.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK25" --all --json > "$J25" 2>/dev/null
ck "outcome witness: run succeeds"                 "0" "$?"
q25() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J25"; }
ck "outcome witness: the session is ledger-less"   "True" "$(q25 "d['sessions'][0]['ledger_missing']")"
ck "outcome witness: the queued ship is observed"  "['TT-400', 'TT-401']" "$(q25 "d['sessions'][0]['observed_shipped']")"
ck "outcome witness: split by witness"             "{'tags': [], 'calls': ['TT-400'], 'outcomes': ['TT-400', 'TT-401']}" "$(q25 "d['sessions'][0]['observed_by']")"

# ---- 26. the trend ledger refuses a session set that shares a session with a row of a different set ----
# A top-up carries every session the registry still lists into the new marker's fleet_sessions, and a session is
# measured from its first turn, so a session an earlier retro already recorded counts its earlier hours and ships
# twice. 2026-10-11: 8c16860d and b2bb1003 sat in the 2026-10-09T22:40:20Z row (8 shipped, 48.8 session-hours) AND
# in the relaunched five-session set, whose 96.6h/37-ship totals re-counted their hours and 5 of their ships;
# record_history replaced only an identical set and appended any other. The seed is that real row, verbatim.
CK26="$WORK/ck26"; mkdir -p "$CK26/tmp"
git -C "$CK26" init -q 2>/dev/null
git -C "$CK26" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M26="$(git -C "$CK26" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M26"
H26="$CK26/tmp/fleet-metrics-history.jsonl"
cat > "$H26" <<'EOF'
{"avg_cycles":2.22,"cost_per_shipped_usd":87.83,"crit_high_per_review":1.56,"ctx_share_ge150k":0.97,"ctx_share_ge200k":0.915,"est_cost_usd":702.66,"filed_per_shipped":0.88,"findings_per_review":11.2,"fleet_start":"2026-10-09T22:40:20Z","forfeited_session_hours":null,"fresh_shipped_share":0.875,"idle_tail_session_hours":null,"idle_tail_share":null,"non_judgment_token_share":0.117,"output_tokens_per_session_hour_at_peak":86550,"output_tokens_per_shipped":191106,"peak_5h_output_tokens":1298244,"plan_origin_share":0.257,"pool_exhausted_h":null,"recorded_at":"2026-10-10T14:57:09Z","rewritten_request_share":0.145,"session_hours":48.8,"session_set":"8c16860d,b2bb1003,cbc11f9e","sessions":3,"shipped":8,"subagent_final_row_share":0.063,"throttle_session_hours":0.0,"throttle_share":0.0,"usd_per_mtok_output":459.6}
EOF
n=0
for k in 8c16860d b2bb1003 ab260001 dd260001; do
  n=$((n+1))
  cat > "$CK26/tmp/auto-state-$k.json" <<EOF
{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": ["TT-26$n"], "canceled": [], "skipped": [], "failed": []}
EOF
  cat > "$WORK/projects/$M26/$k-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 7200)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 3600)","message":{"role":"assistant","id":"msg_26$n","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-26$n done"}]}}
EOF
done
J26="$WORK/out26.json"; E26="$WORK/err26"
run26() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK26" "$@" --json > "$J26" 2>"$E26"; }
rows26() { wc -l < "$H26" | tr -d ' '; }
q26() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J26"; }
run26 --sessions 8c16860d,b2bb1003,ab260001
ck "overlap: refused, the ledger keeps its one row"   "1" "$(rows26)"
ck "overlap: the returned history is the stored row"  "['8c16860d,b2bb1003,cbc11f9e']" "$(q26 "[r['session_set'] for r in d['history']]")"
ck_has "overlap: WARNING names the shared keys and the earlier fleet" "WARNING: this session set shares 8c16860d,b2bb1003 with the trend row for the fleet started 2026-10-09T22:40:20Z (8c16860d,b2bb1003,cbc11f9e, 8 shipped, 48.8 session-hours). No trend row written." "$E26"
ck_has "overlap: the top-up remedy"                   "report the post-relaunch leg instead (fleet-retro Step 1)" "$E26"
ck_has "overlap: the junk-row remedy"                 "delete it from tmp/fleet-metrics-history.jsonl and re-run. --allow-overlap persists this row anyway." "$E26"
# A ledger-less /auto session inside the span trips the partial-scope gate first (the 2026-10-11 shape: a third session
# of the earlier fleet died before the relaunch). Its own remedy, --allow-partial, reaches the overlap gate and still
# writes nothing.
cat > "$WORK/projects/$M26/cc260001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 6000)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 5000)","message":{"role":"assistant","id":"msg_26x","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"text","text":"AUTO-HALTED: deadline"}]}}
EOF
python3 -c "import os,sys,time; t=time.time()-5000; os.utime(sys.argv[1], (t, t))" "$WORK/projects/$M26/cc260001-0000.jsonl"
run26 --sessions 8c16860d,b2bb1003,ab260001
ck_has "overlap: the partial-scope gate fires first"   "excluded 1 ledger-less /auto session(s) active inside this fleet's own span: cc260001" "$E26"
ck_lacks "overlap: not reached behind the partial refusal" "this session set shares" "$E26"
ck "overlap: partial refusal, still one row"           "1" "$(rows26)"
run26 --sessions 8c16860d,b2bb1003,ab260001 --allow-partial
ck_has "overlap: --allow-partial reaches the overlap gate" "this session set shares 8c16860d,b2bb1003 with" "$E26"
ck "overlap: --allow-partial alone writes nothing"     "1" "$(rows26)"
rm -f "$WORK/projects/$M26/cc260001-0000.jsonl"
run26 --sessions 8c16860d,b2bb1003,ab260001 --allow-overlap
ck "overlap: --allow-overlap appends"                  "2" "$(rows26)"
ck_has "overlap: --allow-overlap says so"              "with the trend row for the fleet started 2026-10-09T22:40:20Z (8c16860d,b2bb1003,cbc11f9e, 8 shipped, 48.8 session-hours). Trend row written anyway (--allow-overlap)." "$E26"
ck_lacks "overlap: no remedies on a row written"       "No trend row written" "$E26"
ck "overlap: the forced row carries the full set"      "['8c16860d,ab260001,b2bb1003', '8c16860d,b2bb1003,cbc11f9e']" "$(q26 "sorted(r['session_set'] for r in d['history'])")"
run26 --sessions dd260001
ck "overlap: a disjoint set appends"                   "3" "$(rows26)"
ck_lacks "overlap: a disjoint set warns of nothing"    "this session set shares" "$E26"
run26 --sessions 8c16860d,b2bb1003,ab260001
ck "overlap: the identical set still replaces"         "3" "$(rows26)"
ck "overlap: one row per set after the replace"        "1" "$(python3 -c "
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
print(len([r for r in rows if r['session_set']=='8c16860d,ab260001,b2bb1003']))" "$H26")"
ck_lacks "overlap: a replace needs no flag and warns of nothing" "this session set shares" "$E26"

# ---- 27. the 5h peak and the headroom verdict read only blocks the fleet ran from their start ----
# The 2026-10-13 basefund epic fleet launched at 22:52:20Z into a 5h block that had begun at 18:20 and stood at 90%; it reset at
# 23:20. The verdict took that 90% as the fleet's peak, found one session active at it, and reported "fits ~1 session, exactly at
# capacity", while the fleet's first whole block (23:20-04:20, all three sessions working throughout) peaked at 72%: ~24% each, room
# for a fourth. The reading rows are that fleet's own, verbatim. The second scope is a short fleet that never outlived the block
# it launched into: it has no reading of its own, so no verdict.
CK27="$WORK/ck27"; mkdir -p "$CK27/tmp"
git -C "$CK27" init -q 2>/dev/null
git -C "$CK27" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M27="$(git -C "$CK27" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M27"
for spec in "af270001 2026-10-13T22:52:20.000Z 2026-10-14T04:48:00.000Z" "a6270002 2026-10-13T22:55:22.000Z 2026-10-14T04:50:00.000Z" \
            "e6270003 2026-10-13T22:58:24.000Z 2026-10-14T04:52:00.000Z" "b7270004 2026-10-13T22:52:20.000Z 2026-10-13T23:10:00.000Z"; do
  set -- $spec
  cat > "$CK27/tmp/auto-state-$1.json" <<EOF
{"mode": "loop", "scope": "TT-2700", "status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}
EOF
  cat > "$WORK/projects/$M27/$1-0000.jsonl" <<EOF
{"type":"user","timestamp":"$2","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto epic:TT-2700</command-args>"}}
{"type":"assistant","timestamp":"$3","message":{"role":"assistant","id":"msg_$1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"working"}]}}
EOF
done
cat > "$RATE_LIMITS_DIR/af270001-d2d8-4039-a5d8-d617711099d0.jsonl" <<'EOF'
{"measured_at":"2026-10-13T22:52:21.501Z","windows":[{"kind":"five_hour","percentUsed":90,"resetsAt":"2026-10-13T23:20:00.000Z"},{"kind":"seven_day","percentUsed":24,"resetsAt":"2026-10-15T05:00:00.000Z"}]}
{"measured_at":"2026-10-13T22:52:31.974Z","windows":[{"kind":"five_hour","percentUsed":90,"resetsAt":"2026-10-13T23:20:00.000Z"},{"kind":"seven_day","percentUsed":24,"resetsAt":"2026-10-15T05:00:00.000Z"}]}
{"measured_at":"2026-10-13T23:22:05.262Z","windows":[{"kind":"five_hour","percentUsed":0,"resetsAt":"2026-10-14T04:20:00.000Z"},{"kind":"seven_day","percentUsed":24,"resetsAt":"2026-10-15T05:00:00.000Z"}]}
{"measured_at":"2026-10-14T04:15:05.136Z","windows":[{"kind":"five_hour","percentUsed":72,"resetsAt":"2026-10-14T04:20:00.000Z"},{"kind":"seven_day","percentUsed":43,"resetsAt":"2026-10-15T05:00:00.000Z"}]}
EOF
cat > "$RATE_LIMITS_DIR/b7270004-0000.jsonl" <<'EOF'
{"measured_at":"2026-10-13T22:52:21.501Z","windows":[{"kind":"five_hour","percentUsed":90,"resetsAt":"2026-10-13T23:20:00.000Z"},{"kind":"seven_day","percentUsed":24,"resetsAt":"2026-10-15T05:00:00.000Z"}]}
EOF
J27="$WORK/out27.json"; MD27="$WORK/out27.md"
run27() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK27" --sessions "$1" --json > "$J27" 2>/dev/null
          CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK27" --sessions "$1" > "$MD27" 2>&1; }
q27() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J27"; }
run27 af270001,a6270002,e6270003
ck "owned block: the peak is the fleet's own 72"        "72 2026-10-14T04:15:05.136Z" "$(q27 "' '.join(str(d['windows']['readings']['peaks']['five_hour'][k]) for k in ('percent','at'))")"
ck "owned block: the launch-time 90 is inherited"       "90 2026-10-13T22:52:21.501Z" "$(q27 "' '.join(str(d['windows']['readings']['five_hour_inherited'][k]) for k in ('percent','at'))")"
ck "owned block: verdict at the 72"                     "3 24.0 4 1" "$(q27 "' '.join(str(d['windows']['headroom'][k]) for k in ('sessions_active','pct_per_session','fits_sessions','more_sessions'))")"
ck "owned block: the trend's 5h% is the 72"             "72" "$(q27 "[r for r in d['history'] if r['session_set']=='a6270002,af270001,e6270003'][0]['peak_five_hour_pct']")"
ck_has "owned block: verdict line"                      "at the peak reading (72% at 2026-10-14T04:15:05.136Z) the 5h block had run 4.92h of 5 and 3 session(s) were on the meter — all this fleet's — burning ~4.88% of the window per session-hour, so a whole block fits ~4 concurrent session(s) at this workload: **1 more session would have fit**" "$MD27"
run27 b7270004
ck "inherited only: no five_hour peak"                  "None" "$(q27 "d['windows']['readings']['peaks'].get('five_hour')")"
ck "inherited only: no verdict"                         "None" "$(q27 "d['windows']['headroom']")"
ck "inherited only: the trend's 5h% is empty"           "None" "$(q27 "[r for r in d['history'] if r['session_set']=='b7270004'][0]['peak_five_hour_pct']")"
ck_has "inherited only: the readings line names it"     "The highest reading, 90% at 2026-10-13T22:52:21.501Z (\`b7270004\`) fell in a 5h block already running when the fleet started" "$MD27"
ck_has "inherited only: says why there is no verdict"   "**Headroom verdict** — none: no 5h block began inside the fleet's span" "$MD27"

# ---- 28. peak rate under a session set: members shorter than the window are not outsiders ----
# Measured 2026-10-17 on a 3-session fleet (5.1h, 2.1h, 2.3h): the at-peak divisor counted 15 session-hours
# against 9.35 inside the window, the rate read 39,832 against an all-sessions mean of 63,837, and the
# inversion banner blamed post-fleet interactive sessions — which a recorded session set cannot admit.
CK28="$WORK/ck28"; mkdir -p "$CK28/tmp"
git -C "$CK28" init -q 2>/dev/null
git -C "$CK28" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M28="$(git -C "$CK28" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T28="$WORK/projects/$M28"; mkdir -p "$T28"
NOW28=$(python3 -c "import time; print(int(time.time()))")
for k in aa280001 bb280002; do
  echo '{"status":"drained","reason":"fleet deadline reached (test)","mode":"loop","shipped":[],"canceled":[],"skipped":[],"failed":[]}' > "$CK28/tmp/auto-state-$k.json"
done
# aa280001 spans the whole 5h window; bb280002 runs one hour of it. 4,000 output tokens land inside the window.
cat > "$T28/aa280001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((NOW28 - 21600)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW28 - 21600)))","message":{"role":"assistant","id":"m_aa_1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":1000},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW28 - 3600)))","message":{"role":"assistant","id":"m_aa_2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":1000},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}
EOF
cat > "$T28/bb280002-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(at_epoch $((NOW28 - 21600)))","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW28 - 21600)))","message":{"role":"assistant","id":"m_bb_1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":1000},"content":[{"type":"text","text":"working"}]}}
{"type":"assistant","timestamp":"$(at_epoch $((NOW28 - 18000)))","message":{"role":"assistant","id":"m_bb_2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":1000},"content":[{"type":"text","text":"NO-CANDIDATES: fleet deadline reached"}]}}
EOF
J28="$WORK/out28.json"; MD28="$WORK/out28.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK28" --sessions aa280001,bb280002 --json > "$J28" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK28" --sessions aa280001,bb280002 > "$MD28" 2>&1
q28() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J28"; }
ck "in-window rate: at-peak still divides by 2x5"       "400" "$(q28 "d['windows']['output_tokens_per_session_hour_at_peak']")"
ck "in-window rate: divides by the 6.0 in-window hours" "6.0 667" "$(q28 "' '.join(str(d['windows'][k]) for k in ('peak_5h_in_window_session_hours','output_tokens_per_in_window_session_hour'))")"
ck "in-window rate: the history row carries it"         "667" "$(q28 "d['history'][-1]['output_tokens_per_in_window_session_hour']")"
ck_has "in-window rate: reported beside the at-peak line" "Per in-window session-hour: **667** (6.00 session-hours of the 2 sessions fell inside the window, against the 10 the at-peak divisor assumes)" "$MD28"
ck_has "in-window rate: the set-scope banner names the short member" "**The at-peak rate understates burn here — size on the in-window rate (667), not on 400.** 1 of 2 sessions ran only part of the 5h window (6.00 in-window session-hours against 2x5=10)" "$MD28"
ck_lacks "in-window rate: no outsider blame under a session set" "probably falls OUTSIDE the run" "$MD28"

# ---- 29. tests per shipped issue: net test declarations over each ship's landed diff ----
# The 2026-10-19 basefund suite review: ~25.6k rspec examples growing ~2.8k a week, about one request-spec example in five
# re-asserting a cell the policy spec already pins — invisible to a retro that priced a ship in dollars only. BF-901 lands as a
# merge commit (diffed against its FIRST parent, the integration branch), BF-902 as a fast-forward commit, BF-903 has no commit.
mk29() { git -C "$1" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g'; }
CK29="$WORK/ck29"; mkdir -p "$CK29/tmp" "$CK29/spec" "$CK29/app"
G29() { git -C "$CK29" -c user.email=t@t -c user.name=t "$@"; }
git -C "$CK29" init -q 2>/dev/null
printf 'RSpec.describe Foo do\n  it "old one" do\n  end\n  it "to remove" do\n  end\nend\n' > "$CK29/spec/foo_spec.rb"
printf "export default { title: 'Foo' };\nexport const Base = {};\n" > "$CK29/Foo.stories.tsx"
printf "import { it } from 'vitest'\nit('old', () => {})\n" > "$CK29/app/foo.test.ts"
G29 add -A && G29 commit -q -m "init"
G29 branch -M main
G29 checkout -q -b bf-901
printf 'RSpec.describe Foo do\n  it "old one" do\n  end\n  it "new a" do\n  end\n  it "new b" do\n  end\n  it "new c" do\n  end\n  it_behaves_like "shared"\nend\n' > "$CK29/spec/foo_spec.rb"
printf "export default { title: 'Foo/Renamed' };\nexport const Base = {};\nexport const A = {};\nexport const B = {};\n" > "$CK29/Foo.stories.tsx"
printf 'class Foo\n  it "is not a spec"\nend\n' > "$CK29/app/foo.rb"
printf "export default { title: 'Baz' };\n" > "$CK29/Baz.stories.ts"
# vitest, in the shapes BFP's suite declares: six tests (plain, modifier, `.each(rows)(`, chained) replace the init file's one;
# skip, todo, describe and a look-alike identifier never count. 2026-10-20: 16 BFP ships added 1,079 of these while the gauge read +0.0.
printf "import { describe, it, test } from 'vitest'\ndescribe('foo', () => {\n  it('a', () => {})\n  test('b', () => {})\n  it.each([[1], [2]])('c %%i', () => {})\n  test.concurrent('d', () => {})\n  it.concurrent.each([[1]])('e', () => {})\n  it.only('f', () => {})\n  it.skip('g', () => {})\n  it.todo('h')\n  it_is_not('i')\n})\n" > "$CK29/app/foo.test.ts"
G29 add -A && G29 commit -q -m "BF-901: widen the policy"
G29 checkout -q main
G29 merge --no-ff -q -m "Merge BF-901" bf-901
printf 'RSpec.describe Bar do\n  it "x" do\n  end\nend\n' > "$CK29/spec/bar_spec.rb"
G29 add -A && G29 commit -q -m "BF-902: add the bar spec"
M29="$(mk29 "$CK29")"; mkdir -p "$WORK/projects/$M29"
cat > "$CK29/tmp/auto-state-29000001.json" <<'EOF'
{"status": "drained", "reason": "deadline", "shipped": ["BF-901", "BF-902", "BF-903"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M29/29000001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 7200)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 7100)","message":{"role":"assistant","id":"msg_t29m","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_t29m","name":"Bash","input":{"command":"cd /repo && ~/.claude/scripts/finish-merge.sh '.claude/worktrees/bf-903' main bf-903 tmp/msg.md"}}]}}
{"type":"user","timestamp":"$(ts_ago 7090)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_t29m","is_error":false,"content":"NO-CODE: BF-903 — bf-903 carries no commits beyond main; nothing to merge (the issue changed no file, or its work already landed on main).\nNothing to merge. Worktree and branch removed."}]}}
{"type":"assistant","timestamp":"$(ts_ago 7000)","message":{"role":"assistant","id":"msg_t29","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"AUTO-HALTED: deadline"}]}}
EOF
H29="$CK29/tmp/fleet-metrics-history.jsonl"
run29() { # run29 <tag> — json and markdown for the same set
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK29" --sessions 29000001 --json > "$WORK/out29$1.json" 2>/dev/null
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK29" --sessions 29000001 > "$WORK/out29$1.md" 2>&1
}
q29() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$WORK/out29a.json"; }
# Seed the ledger: a pre-gauge row (no fields) and an earlier fleet that added fewer tests per ship.
cat > "$H29" <<'EOF'
{"fleet_start": "2026-01-01T00:00:00Z", "session_set": "old00001", "shipped": 5, "sessions": 1}
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 1.0, "story_exports_per_shipped": 0.5, "rspec_examples_net": 4, "story_exports_net": 2, "measured_ships": 4, "inserted_lines_per_shipped": 900, "tests_per_kloc": 100.0}
EOF
run29 a
# BF-901: +3 `it` -1 `it` = +2 (it_behaves_like, the app/ file and `export default` are not declarations); BF-902: +1. BF-903 is unmeasured.
ck "tests: rspec net"              "3"   "$(q29 "d['tests_per_shipped']['rspec_examples_net']")"
ck "tests: story net"              "2"   "$(q29 "d['tests_per_shipped']['story_exports_net']")"
# BF-901 vitest: six added, the init file's one removed = +5; BF-902 touches no test file.
ck "tests: vitest net"             "5"   "$(q29 "d['tests_per_shipped']['vitest_tests_net']")"
ck "tests: measured/unmeasured"    "2 1" "$(q29 "' '.join(str(d['tests_per_shipped'][k]) for k in ('measured_ships','unmeasured_ships'))")"
# Inserted lines are the gross `+` lines of the same two diffs: BF-901's merge against its first parent, BF-902's commit alone.
MERGE29="$(G29 log --merges -1 --format=%H)"
INS29="$(( $(G29 diff --numstat "$MERGE29^1" "$MERGE29" | awk '{s+=$1} END {print s}') + $(G29 show --format= --numstat HEAD | awk '{s+=$1} END {print s}') ))"
ck "tests: inserted lines match git's own numstat over the landed diffs" "$INS29" "$(q29 "d['tests_per_shipped']['inserted_lines_gross']")"
ck "tests: inserted lines gross" "29" "$(q29 "d['tests_per_shipped']['inserted_lines_gross']")"
ck "tests: inserted lines per ship and tests per kloc" "14 344.8" "$(q29 "' '.join(str(d['tests_per_shipped'][k]) for k in ('inserted_lines_per_shipped','tests_per_kloc'))")"
ck "tests: per-shipped values"     "1.5 2.5 1.0" "$(q29 "' '.join(str(d['tests_per_shipped'][k]) for k in ('rspec_examples_per_shipped','vitest_tests_per_shipped','story_exports_per_shipped'))")"
ck "tests: headline row carries the fields" "1.5 2.5 1.0 3 5 2 2 14 344.8" "$(python3 -c "
import json,sys
r=[json.loads(l) for l in open(sys.argv[1])][-1]
print(' '.join(str(r[k]) for k in ('rspec_examples_per_shipped','vitest_tests_per_shipped','story_exports_per_shipped','rspec_examples_net','vitest_tests_net','story_exports_net','measured_ships','inserted_lines_per_shipped','tests_per_kloc')))" "$H29")"
ck_has "tests: report line"        "Tests per shipped issue: +1.5 rspec examples, +2.5 vitest tests, +1.0 story exports (net declarations across 2 of 3 landed ships; previous fleet +1.0 / - / +0.5) · 14 inserted lines per ship · 344.8 tests per kloc" "$WORK/out29a.md"
ck_has "tests: rising flag fires against the lower row" "- **Tests per shipped issue rose**: rspec +1.5 vs +1.0, vitest +2.5 vs -, stories +1.0 vs +0.5 (summed over the gauges both fleets measured: +2.5 vs +1.5); tests/kloc 344.8 vs 100.0, ins/ship 14 vs 900 — ships are adding tests where the issue sits rather than where the mechanism lives; read the project's layer contract and route the duplicate arms to /test-sweep" "$WORK/out29a.md"
ck_has "tests: trend header columns" "| filed/ship | ex/ship | vt/ship | st/ship | fresh% |" "$WORK/out29a.md"
ck_has "tests: trend header appends the size columns" "| rewr% | 5h% | ins/ship | t/kloc |" "$WORK/out29a.md"
# BF-903's finish-merge.sh run printed NO-CODE: (2026-10-31: BF-2697, a deploy-gated measurement, was flagged as a lost merge).
ck_has   "no-commit flag: a NO-CODE witness lists the ship as code-free" "- Code-free ships — BF-903: finish-merge.sh printed NO-CODE:" "$WORK/out29a.md"
ck_lacks "no-commit flag: the witnessed ship is not flagged" "Shipped but no commit found" "$WORK/out29a.md"
ck "no-commit flag: the witness is in the session json" "['BF-903']" "$(q29 "d['sessions'][0]['code_free']")"
# ex/ship, vt/ship, st/ship, ins/ship and t/kloc cells by header position, per trend row: this fleet, the earlier gauge fleet, and the pre-gauge row.
ck "tests: trend cells by row" "+1.5,+2.5,+1.0,14,344.8 +1.0,-,+0.5,900,100.0 -,-,-,-,-" "$(python3 -c "
import sys
cells = lambda l: [c.strip() for c in l.strip().strip('|').split('|')]
lines = open(sys.argv[1], encoding='utf-8').read().splitlines()
hdr = cells(next(l for l in lines if l.startswith('| fleet start')))
ex, vt, st, ins, kloc = (hdr.index(h) for h in ('ex/ship', 'vt/ship', 'st/ship', 'ins/ship', 't/kloc'))
row = lambda start: cells(next(l for l in lines if l.startswith('| ' + start)))
print(' '.join(','.join((r[ex], r[vt], r[st], r[ins], r[kloc])) for r in (row(t) for t in (sys.argv[2], '2026-02-01', '2026-01-01'))))
" "$WORK/out29a.md" "$(python3 -c "import json; print(json.load(open('$WORK/out29a.json'))['history'][-1]['fleet_start'][:10])")")"
ck_has "tests: trend paragraph names the columns" "ex/ship, vt/ship and st/ship are the tests-per-shipped gauges" "$WORK/out29a.md"
ck_has "tests: trend paragraph names the size columns" "ins/ship and t/kloc, appended after 5h%" "$WORK/out29a.md"

# A previous fleet that added MORE tests per ship: no flag, and the line still names it.
cat > "$H29" <<'EOF'
{"fleet_start": "2026-01-01T00:00:00Z", "session_set": "old00001", "shipped": 5, "sessions": 1}
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 9.0, "story_exports_per_shipped": 9.0, "inserted_lines_per_shipped": 100, "tests_per_kloc": 900.0}
EOF
run29 b
ck_lacks "tests: no flag when the previous fleet was higher" "Tests per shipped issue rose" "$WORK/out29b.md"
ck_has   "tests: previous fleet shown on the line" "previous fleet +9.0 / - / +9.0)" "$WORK/out29b.md"
# The flag needs both figures to rise, since either moves alone with issue size: larger ships raise the per-ship count while
# tests per 1,000 lines fall (the 2026-11-03 fleets landed ~1,620 inserted lines per ship against 658 before), and smaller ships
# raise the density while the per-ship count falls (run i below, the 2026-11-13 shape).
cat > "$H29" <<'EOF'
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 2.0, "vitest_tests_per_shipped": 1.0, "inserted_lines_per_shipped": 900, "tests_per_kloc": 100.0}
EOF
run29 c
ck_has   "tests: kloc rising flags with the summed per-ship figures and both size figures" "rspec +1.5 vs +2.0, vitest +2.5 vs +1.0, stories +1.0 vs - (summed over the gauges both fleets measured: +4.0 vs +3.0); tests/kloc 344.8 vs 100.0, ins/ship 14 vs 900" "$WORK/out29c.md"
cat > "$H29" <<'EOF'
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 0.5, "vitest_tests_per_shipped": 0.5, "story_exports_per_shipped": 0.5, "inserted_lines_per_shipped": 5, "tests_per_kloc": 900.0}
EOF
run29 e
ck_has   "tests: per-ship rising while per-kloc falls is a size effect" "previous fleet +0.5 / +0.5 / +0.5) · 14 inserted lines per ship · 344.8 tests per kloc" "$WORK/out29e.md"
ck_lacks "tests: per-ship rising while per-kloc falls prints no flag" "Tests per shipped issue rose" "$WORK/out29e.md"
# The mirror, measured on the 2026-11-13 basefund fleet: ships 35% smaller than the fleet before (351 inserted lines against 536)
# carried fewer tests each (+11.6 summed against +13.1) at a higher density (33.2 per kloc against 24.4), and the flag fired.
cat > "$H29" <<'EOF'
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 3.0, "vitest_tests_per_shipped": 3.0, "story_exports_per_shipped": 3.0, "inserted_lines_per_shipped": 900, "tests_per_kloc": 10.0}
EOF
run29 i
ck_has   "tests: per-kloc rising while per-ship falls is a size effect" "previous fleet +3.0 / +3.0 / +3.0) · 14 inserted lines per ship · 344.8 tests per kloc" "$WORK/out29i.md"
ck_lacks "tests: per-kloc rising while per-ship falls prints no flag" "Tests per shipped issue rose" "$WORK/out29i.md"
cat > "$H29" <<'EOF'
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 0.5, "inserted_lines_per_shipped": 14, "tests_per_kloc": 344.8}
EOF
run29 f
ck_lacks "tests: per-kloc held prints no flag" "Tests per shipped issue rose" "$WORK/out29f.md"
cat > "$H29" <<'EOF'
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "rspec_examples_per_shipped": 0.5, "vitest_tests_per_shipped": 0.5, "story_exports_per_shipped": 0.5}
EOF
run29 h
ck_lacks "tests: a previous row without tests_per_kloc prints no flag" "Tests per shipped issue rose" "$WORK/out29h.md"
# A previous row carrying only the vitest field is still the previous fleet, and a higher value there is no flag.
cat > "$H29" <<'EOF'
{"fleet_start": "2026-02-01T00:00:00Z", "session_set": "old00002", "shipped": 4, "sessions": 1, "vitest_tests_per_shipped": 9.0}
EOF
run29 g
ck_lacks "tests: a vitest-only previous row does not flag" "Tests per shipped issue rose" "$WORK/out29g.md"
ck_has   "tests: a vitest-only previous row prints on the line" "previous fleet - / +9.0 / -)" "$WORK/out29g.md"
# Only pre-gauge rows: nothing to compare against.
cat > "$H29" <<'EOF'
{"fleet_start": "2026-01-01T00:00:00Z", "session_set": "old00001", "shipped": 5, "sessions": 1}
EOF
run29 d
ck_lacks "tests: no flag without a previous row carrying the field" "Tests per shipped issue rose" "$WORK/out29d.md"
ck_has   "tests: unavailable previous prints dashes" "previous fleet - / - / -)" "$WORK/out29d.md"

# Nothing measurable: a ship with no commit anywhere.
CK29N="$WORK/ck29n"; mkdir -p "$CK29N/tmp"
git -C "$CK29N" init -q 2>/dev/null
git -C "$CK29N" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M29N="$(mk29 "$CK29N")"; mkdir -p "$WORK/projects/$M29N"
echo '{"status": "drained", "reason": "deadline", "shipped": ["BF-950"], "canceled": [], "skipped": [], "failed": []}' > "$CK29N/tmp/auto-state-29000002.json"
sed 's/msg_t29/msg_t29n/' "$WORK/projects/$M29/29000001-0000.jsonl" > "$WORK/projects/$M29N/29000002-0000.jsonl"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK29N" --sessions 29000002 > "$WORK/out29n.md" 2>&1
ck_has "tests: nothing measurable says why" "Tests per shipped issue: nothing could be measured — none of the 1 shipped issue(s) has a landing commit" "$WORK/out29n.md"
# The copied transcript's NO-CODE: names BF-903, which this ledger never shipped: the witness binds to its own issue only.
ck_has   "no-commit flag: fires without a witness for the shipped issue" "- **Shipped but no commit found**: BF-950" "$WORK/out29n.md"
ck_lacks "no-commit flag: a witness for an unshipped issue lists nothing" "Code-free ships" "$WORK/out29n.md"

# A net removal prints with its sign: a fast-forward commit dropping two examples.
CK29M="$WORK/ck29m"; mkdir -p "$CK29M/tmp" "$CK29M/spec"
git -C "$CK29M" init -q 2>/dev/null
printf 'RSpec.describe Foo do\n  it "a" do\n  end\n  it "b" do\n  end\nend\n' > "$CK29M/spec/foo_spec.rb"
git -C "$CK29M" add -A && git -C "$CK29M" -c user.email=t@t -c user.name=t commit -q -m "init"
printf 'RSpec.describe Foo do\nend\n' > "$CK29M/spec/foo_spec.rb"
git -C "$CK29M" -c user.email=t@t -c user.name=t commit -q -am "BF-960: retire the duplicate arms"
M29M="$(mk29 "$CK29M")"; mkdir -p "$WORK/projects/$M29M"
echo '{"status": "drained", "reason": "deadline", "shipped": ["BF-960"], "canceled": [], "skipped": [], "failed": []}' > "$CK29M/tmp/auto-state-29000003.json"
sed 's/msg_t29/msg_t29m/' "$WORK/projects/$M29/29000001-0000.jsonl" > "$WORK/projects/$M29M/29000003-0000.jsonl"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK29M" --sessions 29000003 > "$WORK/out29m.md" 2>&1
ck_has "tests: a net removal keeps its sign" "Tests per shipped issue: -2.0 rspec examples, +0.0 vitest tests, +0.0 story exports (net declarations across 1 of 1 landed ships" "$WORK/out29m.md"

# ---- 30. a re-run never rebuilds an older fleet's trend row from what survives ----
# fleet-retro Step 1 re-runs an older fleet's set to compare a column its row does not carry. parse_verdicts drops every
# verdict older than the CURRENT launch and /reap-tmp ages verdict files out, so the identical-set replace rebuilt the row
# without its reviews: 2026-10-28, re-running the 2026-10-19 BFP fleet nulled avg_cycles, findings_per_review,
# crit_high_per_review and plan_origin_share and zeroed filed_per_shipped. The seed is section 26's real row, re-keyed.
CK30="$WORK/ck30"; mkdir -p "$CK30/tmp"
git -C "$CK30" init -q 2>/dev/null
git -C "$CK30" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M30="$(git -C "$CK30" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M30"
H30="$CK30/tmp/fleet-metrics-history.jsonl"
echo "{\"launch_epoch\": $(( $(date +%s) - 1800 )), \"deadline_epoch\": $(( $(date +%s) + 3600 ))}" > "$CK30/tmp/fleet-deadline-team.json"
cat > "$CK30/tmp/auto-state-ee300001.json" <<'EOF'
{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": ["TT-300"], "canceled": [], "skipped": [], "failed": []}
EOF
cat > "$WORK/projects/$M30/ee300001-0000.jsonl" <<EOF
{"type":"user","timestamp":"$(ts_ago 1200)","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}
{"type":"assistant","timestamp":"$(ts_ago 600)","message":{"role":"assistant","id":"msg_300","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-300 done"}]}}
EOF
seed30() { # seed30 <recorded_at> [reviews] — section 26's real row, re-keyed to this set
  python3 - "$H30" "$@" <<'MK_ROW30'
import json, sys
path, recorded_at = sys.argv[1:3]
row = {"avg_cycles":2.22,"cost_per_shipped_usd":87.83,"crit_high_per_review":1.56,"ctx_share_ge150k":0.97,"ctx_share_ge200k":0.915,"est_cost_usd":702.66,"filed_per_shipped":0.88,"findings_per_review":11.2,"fleet_start":"2026-10-09T22:40:20Z","forfeited_session_hours":None,"fresh_shipped_share":0.875,"idle_tail_session_hours":None,"idle_tail_share":None,"non_judgment_token_share":0.117,"output_tokens_per_session_hour_at_peak":86550,"output_tokens_per_shipped":191106,"peak_5h_output_tokens":1298244,"plan_origin_share":0.257,"pool_exhausted_h":None,"recorded_at":"2026-10-10T14:57:09Z","rewritten_request_share":0.145,"session_hours":48.8,"session_set":"8c16860d,b2bb1003,cbc11f9e","sessions":3,"shipped":8,"subagent_final_row_share":0.063,"throttle_session_hours":0.0,"throttle_share":0.0,"usd_per_mtok_output":459.6}
row.update(session_set="ee300001", recorded_at=recorded_at)
if len(sys.argv) > 3:
    row["reviews"] = int(sys.argv[3])
open(path, "w").write(json.dumps(row, sort_keys=True) + "\n")
MK_ROW30
}
J30="$WORK/out30.json"; E30="$WORK/err30"
run30() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK30" --sessions ee300001 "$@" --json > "$J30" 2>"$E30"; }
row30() { python3 -c "import json,sys; r=[json.loads(l) for l in open(sys.argv[1])]; print(len(r), $1)" "$H30"; }
# A row recorded before the current launch: kept, and the run says why.
seed30 "2026-10-10T14:57:09Z"
run30
ck "rerun: a row from before the launch is kept"       "1 11.2 2026-10-10T14:57:09Z" "$(row30 "r[0]['findings_per_review'], r[0]['recorded_at']")"
ck_has "rerun: the kept row is named, with its reason" "NOTE: kept the stored trend row for ee300001 (recorded 2026-10-10T14:57:09Z): it was recorded before the current launch" "$E30"
ck_has "rerun: the remedies are named"                 "--rerecord overwrites it; --no-record skips the write." "$E30"
ck "rerun: the trend renders the stored row"           "11.2" "$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print([r for r in d['history'] if r['session_set']=='ee300001'][0]['findings_per_review'])" "$J30")"
# --rerecord forces the replace, and the rebuilt row carries this run's review count.
run30 --rerecord
ck "rerun: --rerecord replaces"                        "1 None 0" "$(row30 "r[0]['findings_per_review'], r[0]['reviews']")"
ck_lacks "rerun: a forced replace notes nothing"       "kept the stored trend row" "$E30"
# That row now postdates the launch and matches this run's count: the current fleet's own re-run still replaces.
run30
ck_lacks "rerun: the current fleet's re-run replaces"  "kept the stored trend row" "$E30"
ck "rerun: still one row"                              "1 0" "$(row30 "r[0]['reviews']")"
# Recorded after the launch but holding more reviews than this run finds (/reap-tmp aged the verdicts out): kept.
seed30 "$(ts_ago 300)" 3
run30
ck "rerun: a row with more reviews is kept"            "1 3" "$(row30 "r[0]['reviews']")"
ck_has "rerun: the review shortfall is the reason"     "this run found 0 review verdict(s) where the stored row measured 3" "$E30"
# A row written before the count existed: its review figures stand for at least one review.
seed30 "$(ts_ago 300)"
run30
ck "rerun: a count-less row with review figures is kept" "1 11.2" "$(row30 "r[0]['findings_per_review']")"
ck_has "rerun: inferred as one review"                 "where the stored row measured 1" "$E30"
# --no-record measures and writes nothing.
rm -f "$H30"
run30 --no-record
ck "rerun: --no-record writes no ledger"               "absent" "$([ -f "$H30" ] && echo present || echo absent)"
ck "rerun: --no-record still renders"                  "1" "$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))['sessions']))" "$J30")"

# ---- which fleet: one marker per fleet (lib/fleet-markers.sh) — a bare run over several un-retro'd fleets asks, --fleet names one ----
CK31="$WORK/ck31"; mkdir -p "$CK31/tmp"; git -C "$CK31" init -q; git -C "$CK31" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M31="$(git -C "$CK31" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"; mkdir -p "$WORK/projects/$M31"
NOW31=$(python3 -c "import time; print(int(time.time()))")
echo "{\"launch_epoch\": $((NOW31 - 7200)), \"deadline_epoch\": $((NOW31 + 3600)), \"fleet_sessions\": [\"fa310001\"]}" > "$CK31/tmp/fleet-deadline-team.json"
echo "{\"launch_epoch\": $((NOW31 - 3600)), \"fleet_sessions\": [\"fb310001\"], \"scope\": \"TT-9\"}" > "$CK31/tmp/fleet-deadline-tt-9.json"
echo "{\"launch_epoch\": 1700000000, \"deadline_epoch\": 1700003600, \"fleet_sessions\": [\"fc310001\"]}" > "$CK31/tmp/fleet-deadline-team.1700000000.json"
for k in fa310001 fb310001 fc310001; do
  echo '{"mode":"loop","status":"drained","reason":"test","shipped":["TT-1"],"canceled":[],"skipped":[],"failed":[]}' > "$CK31/tmp/auto-state-$k.json"
  printf '{"type":"user","timestamp":"%s","isSidechain":false,"message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto</command-args>"}}\n' "$(at_epoch $((NOW31 - 1800)))" > "$WORK/projects/$M31/$k-0000.jsonl"
done
E31="$WORK/err31"; O31="$WORK/out31"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --list-fleets > "$O31" 2>&1
ck "list-fleets: exits 0"                      "0" "$?"
ck_has "list-fleets: live team marker"         "team           launched" "$O31"
ck_has "list-fleets: live epic marker"         "tt-9           launched" "$O31"
ck_has "list-fleets: archived run named for --fleet" "--fleet team@1700000000" "$O31"
ck_has "list-fleets: nothing retro'd yet"      "NOT retro-d" "$O31"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --no-record > "$O31" 2> "$E31"
ck "bare run over several un-retro'd fleets exits 2" "2" "$?"
ck_has "ambiguity: asks for --fleet"           "Several un-retro'd fleets here — name one with --fleet <slug>[@<launch_epoch>]" "$E31"
ck_has "ambiguity: lists the candidates"       "[fleet-deadline-tt-9.json]" "$E31"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --fleet TT-9 --no-record > "$O31" 2> "$E31"
ck "--fleet by slug exits 0"                   "0" "$?"
ck_has "--fleet: scope names that marker"      "scope: fleet_sessions from tmp/fleet-deadline-tt-9.json (1)" "$O31"
ck_has "--fleet: its session measured"         "| \`fb310001\`" "$O31"
ck_lacks "--fleet: the other fleet's session not swept in" "\`fa310001\`" "$O31"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --fleet team@1700000000 --no-record > "$O31" 2> "$E31"
ck "--fleet by slug@epoch exits 0"             "0" "$?"
ck_has "--fleet archived: scope names the archive" "scope: fleet_sessions from tmp/fleet-deadline-team.1700000000.json (1)" "$O31"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --fleet nope --no-record > "$O31" 2> "$E31"
ck "--fleet unknown exits 2"                   "2" "$?"
ck_has "--fleet unknown: lists what exists"    "Recorded fleets:" "$E31"
# Once the history names every fleet but one, the bare run measures that one.
printf '{"session_set":"fa310001"}\n{"session_set":"fc310001"}\n' > "$CK31/tmp/fleet-metrics-history.jsonl"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --no-record > "$O31" 2> "$E31"
ck "bare run with one un-retro'd fleet exits 0" "0" "$?"
ck_has "bare run picks the un-retro'd fleet"   "scope: fleet_sessions from tmp/fleet-deadline-tt-9.json (1)" "$O31"
printf '{"session_set":"fb310001"}\n' >> "$CK31/tmp/fleet-metrics-history.jsonl"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --no-record > "$O31" 2> "$E31"
ck "bare run with every fleet retro'd exits 2" "2" "$?"
ck_has "all retro'd: says so"                  "Every recorded fleet here is already in tmp/fleet-metrics-history.jsonl" "$E31"
# The history keeps `session_set` as one comma-joined string. Iterating it unsplit matched single hex digits, so a marker
# whose id merely shared a leading digit with a recorded one read as retro'd (every fleet did, 2026-11-01).
printf '{"session_set":"fa310001,fa76477c"}\n' > "$CK31/tmp/fleet-metrics-history.jsonl"
echo "{\"launch_epoch\": $((NOW31 - 3600)), \"fleet_sessions\": [\"ffcb43bc\"], \"scope\": \"TT-9\"}" > "$CK31/tmp/fleet-deadline-tt-9.json"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31" --list-fleets > "$O31" 2>&1
ck "retro'd: a shared leading digit is not a recorded session" "1" "$(grep -c -E '^  tt-9 .* NOT retro-d ' "$O31")"
ck "retro'd: the exact id in a comma-joined set still is"      "1" "$(grep -c -E '^  team .*  retro-d ' "$O31")"

# ---- 31b. --sessions naming a set the lone marker does not record takes no launch filter from it ----
# A targeted run's ledger that outlives a later fleet launch predates the checkout's only marker (a launch clears one only once
# the registry lists its session as ended, and clears nothing without a registry). The lone-marker fallback applied that marker's
# launch_epoch to the named set and dropped the ledger as a prior fleet's: `No auto-state files … matching the window`
# (reproduced 2026-11-12 and again 2026-11-18 with this fixture's shape).
CK31D="$WORK/ck31d"; mkdir -p "$CK31D/tmp"; git -C "$CK31D" init -q; git -C "$CK31D" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "TT-95: ship it"
M31D="$(git -C "$CK31D" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"; mkdir -p "$WORK/projects/$M31D"
NOW31D=$(python3 -c "import time; print(int(time.time()))")
echo '{"status":"active","reason":"","mode":"single","shipped":["TT-95"],"canceled":[],"skipped":[],"failed":[]}' > "$CK31D/tmp/auto-state-dr310001.json"
single_txn "$WORK/projects/$M31D/dr310001-0000.jsonl" 10800 7500
# The ledger's last write is two hours old, an hour before the marker's launch.
python3 -c "import os,sys; t=int(sys.argv[2])-7200; os.utime(sys.argv[1], (t, t))" "$CK31D/tmp/auto-state-dr310001.json" "$NOW31D"
run31d() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK31D" --sessions dr310001 --no-record > "$O31" 2> "$E31"; }
echo "{\"count\": 1, \"launch_epoch\": $((NOW31D - 3600)), \"fleet_sessions\": [\"ff310001\"]}" > "$CK31D/tmp/fleet-deadline-team.json"
run31d
ck "disjoint lone marker: the named set measures"        "0" "$?"
ck_has "disjoint lone marker: one session"               "sessions: 1  ·" "$O31"
ck_has "disjoint lone marker: its row"                   "| \`dr310001\`" "$O31"
# A marker that names the session is that session's fleet: its launch filter still drops the older ledger.
echo "{\"count\": 1, \"launch_epoch\": $((NOW31D - 3600)), \"fleet_sessions\": [\"dr310001\"]}" > "$CK31D/tmp/fleet-deadline-team.json"
run31d
ck "matching marker: its launch filter applies"          "1" "$?"
ck_has "matching marker: nothing left in the window"     "matching the window" "$E31"
# A lone marker that records no set (it predates fleet_sessions) still serves a hand-typed one.
echo "{\"count\": 1, \"launch_epoch\": $((NOW31D - 3600))}" > "$CK31D/tmp/fleet-deadline-team.json"
run31d
ck "set-less lone marker: still serves a typed set"      "1" "$?"
ck_has "set-less lone marker: its launch filter applies" "matching the window" "$E31"

# ---- 32. untagged no-pick ticks, and a `backlog` session held by an unpickable candidate, from the 2026-11-09 basefund fleet ----
# fixtures/fleet-metrics-nopick/ holds trimmed REAL records of two sessions — every /loop firing, loop-boundary record and
# outcome turn across the stall — and their real ledgers, both carrying `backlog`. A deleted session's worktree stamp read
# alive, so BF-3092 ranked pickable and every session dropped it. 0d9dc25d: two untagged no-pick ticks, then eight that name
# PLANNED-HOLD (up to 156 Backlog candidates waiting), then a skip and a ship. 48410b87: eight no-pick ticks, none tagged,
# between a review park and a skip — `held` reads nothing for it.
FIXN="$(cd "$(dirname "$0")" && pwd)/fixtures/fleet-metrics-nopick"
CKN="$WORK/checkoutn"
mkdir -p "$CKN/tmp"
git -C "$CKN" init -q 2>/dev/null
git -C "$CKN" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
MN="$(git -C "$CKN" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$MN"
cp "$FIXN"/auto-state-*.json "$CKN/tmp/"
cp "$FIXN"/*-0000.jsonl "$WORK/projects/$MN/"
echo '{"deadline_epoch": 1794316250, "deadline": "2026-11-10 07:10 CST"}' > "$CKN/tmp/fleet-deadline-team.json"
JN="$WORK/outn.json"; MDN="$WORK/outn.md"
qn() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); S={s['run_key']: s for s in d['sessions']}; print($1)" "$JN"; }
runn() {
  rm -f "$CKN/tmp/fleet-metrics-history.jsonl"
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKN" --sessions 0d9dc25d,48410b87 --json > "$JN" 2>"$WORK/errn.log"; RCN=$?
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CKN" --sessions 0d9dc25d,48410b87 --no-record > "$MDN" 2>&1
}
runn
ck "nopick: the analyzer completes" "0" "$RCN"
# `held` keeps its meaning: the tagged run opens at the 17:05 firing, after the untagged ticks that close nothing it holds.
ck "nopick: held is the tagged run alone, unchanged" "2.65 8 [{'start': '2026-11-09T17:05:00Z', 'end': '2026-11-09T19:44:00Z'}]" \
  "$(qn "' '.join(str(x) for x in (lambda h: (h['hours'], h['ticks'], h['intervals']))(S['0d9dc25d']['held']))")"
ck "nopick: every tick, one interval from the 16:21 firing to the 19:44 firing" \
  "3.38 10 2 [{'start': '2026-11-09T16:21:00Z', 'end': '2026-11-09T19:44:00Z'}]" \
  "$(qn "' '.join(str(x) for x in (lambda g: (g['hours'], g['ticks'], g['untagged_ticks'], g['intervals']))(S['0d9dc25d']['no_pick']))")"
ck "nopick: kinds" "[('PLANNED-HOLD', 8), ('UNTAGGED', 2)]" "$(qn "sorted(S['0d9dc25d']['no_pick']['kinds'].items())")"
ck "nopick: an all-untagged stall holds nothing" "0.0 0" "$(qn "' '.join(str(S['48410b87']['held'][k]) for k in ('hours','ticks'))")"
ck "nopick: and the gauge sees it, from the 16:33 firing to the 20:11 firing" \
  "3.63 8 8 [{'start': '2026-11-09T16:33:00Z', 'end': '2026-11-09T20:11:01Z'}]" \
  "$(qn "' '.join(str(x) for x in (lambda g: (g['hours'], g['ticks'], g['untagged_ticks'], g['intervals']))(S['48410b87']['no_pick']))")"
ck "nopick: fleet roll-up" "7.0 18 10" "$(qn "' '.join(str(d['no_pick'][k]) for k in ('session_hours','ticks','untagged_ticks'))")"
ck "nopick: history row carries hours and share" "7.0 0.78" "$(qn "' '.join(str(d['history'][-1][k]) for k in ('nopick_session_hours','nopick_share'))")"
ck_has "nopick: per-session cells, tagged" "| 2.6h (8) | 3.4h (10, 2 untagged) |" "$MDN"
ck_has "nopick: per-session cells, untagged only" "| - | 3.6h (8, 8 untagged) |" "$MDN"
ck_has "nopick: totals clause" "no-pick 7.0h (78% of fleet; 18 ticks, 10 untagged — held plus the no-pick time no hold tag names)" "$MDN"
ck_has "nopick: trend column appended last" "| ins/ship | t/kloc | np% |" "$MDN"
ck_has "nopick: untagged flag" '**`48410b87` sat 3.6h on no-pick ticks no hold tag names** — 8 untagged of 8 no-pick tick(s), outside `held`.' "$MDN"
ck_lacks "nopick: under an hour untagged does not flag" '`0d9dc25d` sat' "$MDN"
ck_has "backlog: a ledger carrying the token is not called a launch without it" "although its ledger carries \`backlog\`: the fallback opens only once nothing in Planned/Todo is pickable now" "$MDN"
ck_lacks "backlog: no ran-without claim against the ledger" "withheld because it ran without \`backlog\`" "$MDN"
# The token is the quantity that moves the wording: the same ticks under a ledger without it read as a launch without it.
python3 -c "import json,sys; d=json.load(open(sys.argv[1])); d.pop('backlog'); json.dump(d, open(sys.argv[1], 'w'))" "$CKN/tmp/auto-state-0d9dc25d.json"
runn
ck_has "backlog: a ledger without the token keeps the ran-without wording" "withheld because it ran without \`backlog\`: a \`backlog\` launch would have worked them." "$MDN"
ck "nopick: the gauge does not read the ledger" "3.38" "$(qn "S['0d9dc25d']['no_pick']['hours']")"

# ---- 33. refused API requests, from the 2026-11-13 basefund fleet ----
# For 34 minutes 10 of that fleet's 12 sessions had requests answered by a Cloudflare challenge page (37 rows: 18 in main loops,
# 19 in subagents) and every per-session column read clean; the outage was found by reading transcripts. The two error rows are
# that fleet's own, a main-loop one and a subagent one, with ids, cwd and branch rewritten. The second session is the control: an
# Agent result that merely quotes the error text is not a refused request.
CK33="$WORK/ck33"; mkdir -p "$CK33/tmp"
git -C "$CK33" init -q 2>/dev/null
git -C "$CK33" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M33="$(git -C "$CK33" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T33="$WORK/projects/$M33"; mkdir -p "$T33/ae330001-0000/subagents"
for k in ae330001 ae330002; do
  echo '{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}' > "$CK33/tmp/auto-state-$k.json"
done
cat > "$T33/ae330001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-13T09:40:00.000Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"parentUuid":"a3c70e6f-0000-0000-0000-000000000033","isSidechain":false,"type":"assistant","uuid":"4050c768-0000-0000-0000-000000000033","timestamp":"2026-11-13T09:47:00.406Z","message":{"diagnostics":null,"id":"784cfaae-0000-0000-0000-000000000033","container":null,"model":"<synthetic>","role":"assistant","stop_details":null,"stop_reason":"stop_sequence","stop_sequence":"","type":"message","usage":{"output_tokens_details":null,"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":null,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0},"inference_geo":null,"iterations":null,"speed":null,"fallback_credit":null},"content":[{"type":"text","text":"Please run /login · API Error: 403 Attention Required! | Cloudflare"}],"context_management":null},"error":"authentication_failed","isApiErrorMessage":true,"apiErrorStatus":403,"perTurnEffort":"xhigh","failedResponseHadNoToolCall":true,"session_id":"ae330001-0000","sessionKind":"bg","userType":"external","entrypoint":"cli","cwd":"/w/.claude/worktrees/tt-33","sessionId":"ae330001-0000","version":"2.1.323","gitBranch":"t/tt-33"}
{"type":"assistant","timestamp":"2026-11-13T10:30:00.000Z","message":{"role":"assistant","id":"msg_ae1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"working"}]}}
EOF
cat > "$T33/ae330001-0000/subagents/agent-a33.jsonl" <<'EOF'
{"parentUuid":"6aed0235-0000-0000-0000-000000000033","isSidechain":true,"agentId":"a33","type":"assistant","uuid":"c3f592aa-0000-0000-0000-000000000033","timestamp":"2026-11-13T09:48:59.584Z","message":{"diagnostics":null,"id":"e3b54b46-0000-0000-0000-000000000033","container":null,"model":"<synthetic>","role":"assistant","stop_details":null,"stop_reason":"stop_sequence","stop_sequence":"","type":"message","usage":{"output_tokens_details":null,"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":null,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0},"inference_geo":null,"iterations":null,"speed":null,"fallback_credit":null},"content":[{"type":"text","text":"Please run /login · API Error: 403 Attention Required! | Cloudflare"}],"context_management":null},"error":"authentication_failed","isApiErrorMessage":true,"apiErrorStatus":403,"perTurnEffort":"xhigh","failedResponseHadNoToolCall":true,"sessionKind":"bg","userType":"external","entrypoint":"cli","cwd":"/w/.claude/worktrees/tt-33","sessionId":"ae330001-0000","version":"2.1.323","gitBranch":"t/tt-33"}
EOF
echo '{"agentType":"Explore","description":"map the code","toolUseId":"toolu_ae1","spawnDepth":1}' > "$T33/ae330001-0000/subagents/agent-a33.meta.json"
cat > "$T33/ae330002-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-13T09:40:00.000Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"type":"assistant","timestamp":"2026-11-13T09:50:00.000Z","message":{"role":"assistant","id":"msg_ae2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_ae2","name":"Agent","input":{"description":"map the code","subagent_type":"Explore","prompt":"x","run_in_background":false}}]}}
{"type":"user","timestamp":"2026-11-13T09:50:30.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_ae2","content":"Please run /login · API Error: 403 Attention Required! | Cloudflare"}]}}
{"type":"assistant","timestamp":"2026-11-13T10:30:00.000Z","message":{"role":"assistant","id":"msg_ae3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"working"}]}}
EOF
J33="$WORK/out33.json"; MD33="$WORK/out33.md"
run33() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK33" --sessions "$1" --json > "$J33" 2>/dev/null
          CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK33" --sessions "$1" > "$MD33" 2>&1; }
q33() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J33"; }
run33 ae330001,ae330002
ck "api errors: per session, a subagent's folds into its parent" "ae330001=2 ae330002=0" "$(q33 "' '.join(s['run_key'] + '=' + str(s['api_errors']) for s in sorted(d['sessions'], key=lambda s: s['run_key']))")"
ck "api errors: the fleet summary" "2 ['ae330001'] {'403 authentication_failed': 2} 1 1 2026-11-13T09:47:00Z 2026-11-13T09:48:59Z" "$(q33 "' '.join(str(d['api_errors'][k]) for k in ('count','sessions','by_kind','main','subagent','first','last'))")"
ck_has "api errors: the column follows no-pick" "| held | no-pick | api err |" "$MD33"
ck "api errors: the session rows' last cell" "2 0" "$(python3 -c "
import sys
cells = lambda l: [c.strip() for c in l.strip().strip('|').split('|')]
lines = open(sys.argv[1], encoding='utf-8').read().splitlines()
col = cells(next(l for l in lines if l.startswith('| run |'))).index('api err')
rows = dict((l.split('\`')[1], cells(l)[col]) for l in lines if l.startswith('| \`ae33'))
print(rows['ae330001'], rows['ae330002'])" "$MD33")"
ck_has "api errors: totals clause" "· 2 API error(s) in 1 of 2 sessions" "$MD33"
ck_has "api errors: flag" "- **API errors** — 2 refused request(s) in 1 of 2 session(s) (1 main loop, 1 subagent) between 2026-11-13T09:47:00Z and 2026-11-13T09:48:59Z: \`403 authentication_failed\` x2." "$MD33"
run33 ae330002
ck "api errors: none seen, no summary"        "None" "$(q33 "d['api_errors']")"
ck_lacks "api errors: none seen, no flag"     "**API errors**" "$MD33"
ck_lacks "api errors: none seen, no totals clause" "API error(s) in" "$MD33"

# ---- 34. a five_hour window most of its block's readings lack is a transient, not the account's meter ----
# The 2026-11-13 basefund fleet ran on an account that reports only seven_day (Claude Ultra). Four of its 695 readings, all at
# 1% and all inside two minutes, carried a five_hour window as well; the verdict took one as the fleet's peak and printed "a
# whole block fits ~483 concurrent session(s): 471 more sessions would have fit", and the trend row would have recorded 5h% 1%.
# The reading rows are two of that fleet's sessions' own, with the account rewritten. The control strips the seven_day-only
# rows from the block, which makes the window the account's shape there, and the same two readings then count.
CK34="$WORK/ck34"; mkdir -p "$CK34/tmp"
git -C "$CK34" init -q 2>/dev/null
git -C "$CK34" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M34="$(git -C "$CK34" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M34"
for spec in "uf340001 2026-11-12T23:51:11.000Z 2026-11-13T14:02:48.000Z" "uf340002 2026-11-12T23:55:58.000Z 2026-11-13T13:06:37.000Z"; do
  set -- $spec
  echo '{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}' > "$CK34/tmp/auto-state-$1.json"
  cat > "$WORK/projects/$M34/$1-0000.jsonl" <<EOF
{"type":"user","timestamp":"$2","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"type":"assistant","timestamp":"$3","message":{"role":"assistant","id":"msg_$1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"working"}]}}
EOF
done
cat > "$RATE_LIMITS_DIR/uf340001-0000.jsonl" <<'EOF'
{"measured_at":"2026-11-12T23:54:00.475Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":30,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-12T23:54:10.529Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":31,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:02:25.019Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":75,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:02:40.669Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":75,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:08:28.571Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":76,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:13:16.952Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":77,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:20:53.286Z","account":"ultra@example.com","windows":[{"kind":"five_hour","percentUsed":1,"resetsAt":"2026-11-13T13:20:00.000Z"},{"kind":"seven_day","percentUsed":77,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:21:10.514Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":77,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:36:03.047Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":78,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:41:58.577Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":79,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T13:03:56.760Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":91,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T13:20:25.456Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":92,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
EOF
cat > "$RATE_LIMITS_DIR/uf340002-0000.jsonl" <<'EOF'
{"measured_at":"2026-11-12T23:58:33.722Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":32,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T09:55:10.036Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":75,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:04:00.754Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":75,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:08:33.981Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":76,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:13:13.554Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":77,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:19:07.429Z","account":"ultra@example.com","windows":[{"kind":"five_hour","percentUsed":1,"resetsAt":"2026-11-13T13:20:00.000Z"},{"kind":"seven_day","percentUsed":77,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:42:31.233Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":78,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T10:42:33.823Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":79,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
{"measured_at":"2026-11-13T13:02:32.923Z","account":"ultra@example.com","windows":[{"kind":"seven_day","percentUsed":91,"resetsAt":"2026-11-14T01:00:00.000Z"}]}
EOF
J34="$WORK/out34.json"; MD34="$WORK/out34.md"
run34() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK34" --sessions uf340001,uf340002 --json > "$J34" 2>/dev/null
          CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK34" --sessions uf340001,uf340002 > "$MD34" 2>&1; }
q34() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J34"; }
run34
ck "transient 5h: not the fleet's peak"            "None" "$(q34 "d['windows']['readings']['peaks'].get('five_hour')")"
ck "transient 5h: kept apart with its coverage"    "1 2 17" "$(q34 "' '.join(str(d['windows']['readings']['five_hour_transient'][k]) for k in ('percent','readings','of'))")"
ck "transient 5h: no verdict"                      "None" "$(q34 "d['windows']['headroom']")"
ck "transient 5h: the trend's 5h% stays empty"     "None None" "$(q34 "' '.join(str(d['history'][-1][k]) for k in ('peak_five_hour_pct','five_hour_fits_sessions'))")"
ck "transient 5h: the weekly peak is untouched"    "92" "$(q34 "d['windows']['readings']['peaks']['seven_day']['percent']")"
ck_has "transient 5h: the readings line names it"  "A five_hour window showed on 2 of the 17 reading(s) the fleet took in one 5h block (1% at" "$MD34"
ck_has "transient 5h: says why there is no verdict" "**Headroom verdict** — none: the account reports no five_hour window" "$MD34"
ck_lacks "transient 5h: no fit is printed"         "would have fit" "$MD34"
for k in uf340001 uf340002; do
  python3 -c "
import json,sys
p = sys.argv[1]
keep = lambda r: any(w['kind'] == 'five_hour' for w in r['windows']) or not ('2026-11-13T08:20' <= r['measured_at'] < '2026-11-13T13:20')
rows = [l for l in open(p) if keep(json.loads(l))]
open(p, 'w').write(''.join(rows))" "$RATE_LIMITS_DIR/$k-0000.jsonl"
done
run34
ck "metered block: the same readings count"        "1" "$(q34 "d['windows']['readings']['peaks']['five_hour']['percent']")"
ck "metered block: nothing kept apart"             "None" "$(q34 "d['windows']['readings']['five_hour_transient']")"
ck "metered block: a verdict prints"               "True" "$(q34 "d['windows']['headroom'] is not None")"

# ---- 35. the filing census, attributed to the session whose create call's own result names the issue ----
# Every agent files under the operator's Linear login, so the census (retro Step 3's created-in-window export) cannot say which
# rows are the fleet's, and five retros in a row hand-wrote the attribution. Measured on the 2026-11-12 basefund fleet: 20 of 22
# rows were the fleet's and 2 an interactive session's; a sibling's pool read named another session's filing 74s after its
# createdAt; and matching the raw transcript line missed 19 of 22 create results, whose text is `EXIT=0\nBF-3248` with the
# escaped newline against the id. The create call and its result are that fleet's own, ids rewritten.
CK35="$WORK/ck35"; mkdir -p "$CK35/tmp"
git -C "$CK35" init -q 2>/dev/null
git -C "$CK35" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M35="$(git -C "$CK35" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T35="$WORK/projects/$M35"; mkdir -p "$T35/fc350001-0000/subagents"
echo '{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": ["TT-800"], "canceled": [], "skipped": [], "failed": []}' > "$CK35/tmp/auto-state-fc350001.json"
echo '{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}' > "$CK35/tmp/auto-state-fc350002.json"
# TT-901: created by fc350001's main loop. TT-902: by its subagent. TT-903: an interactive filing a fleet pool read names 60s
# later. TT-904: an interactive filing the fleet names only hours later. TT-905: a teammate's. TT-700 predates the fleet.
cat > "$CK35/tmp/fleet-linear-window.json" <<'EOF'
{"data":{"issues":{"nodes":[
{"identifier":"TT-700","title":"older","createdAt":"2026-11-12T20:00:00.000Z","creator":{"name":"op@example.com","displayName":"op"},"state":{"name":"Backlog"},"labels":{"nodes":[]}},
{"identifier":"TT-901","title":"a","createdAt":"2026-11-13T01:39:04.764Z","creator":{"name":"op@example.com","displayName":"op"},"state":{"name":"Backlog"},"labels":{"nodes":[{"name":"specified"}]}},
{"identifier":"TT-902","title":"b","createdAt":"2026-11-13T02:00:00.000Z","creator":{"name":"op@example.com","displayName":"op"},"state":{"name":"Backlog"},"labels":{"nodes":[]}},
{"identifier":"TT-903","title":"c","createdAt":"2026-11-13T03:00:00.000Z","creator":{"name":"op@example.com","displayName":"op"},"state":{"name":"Backlog"},"labels":{"nodes":[]}},
{"identifier":"TT-904","title":"d","createdAt":"2026-11-13T03:10:00.000Z","creator":{"name":"op@example.com","displayName":"op"},"state":{"name":"Backlog"},"labels":{"nodes":[]}},
{"identifier":"TT-905","title":"e","createdAt":"2026-11-13T03:20:00.000Z","creator":{"name":"mate@example.com","displayName":"mate"},"state":{"name":"Triage"},"labels":{"nodes":[]}}
]}}}
EOF
cat > "$T35/fc350001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-13T00:00:00.000Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"type":"assistant","timestamp":"2026-11-13T01:39:03.077Z","message":{"role":"assistant","id":"msg_fc1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_fc1","name":"Bash","input":{"command":"~/.claude/scripts/linear-create-child.sh --allow-unrouted TT-800 TT Backlog \"A count-limited list under an amount order returns an unspecified subset\" /w/.claude/worktrees/tt-800/tmp/linear-filing-sort.md bug,simple 3 >| tmp/linear-filing-sort.id; echo \"EXIT=$?\"; cat tmp/linear-filing-sort.id","description":"File the tiebreak issue under TT-800"}}]}}
{"type":"user","timestamp":"2026-11-13T01:39:10.141Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_fc1","content":"EXIT=0\nTT-901"}]}}
{"type":"assistant","timestamp":"2026-11-13T05:00:00.000Z","message":{"role":"assistant","id":"msg_fc2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"text","text":"SHIPPED-MERGE: TT-800 done"}]}}
EOF
cat > "$T35/fc350001-0000/subagents/agent-f35.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-11-13T01:59:58.000Z","agentId":"f35","isSidechain":true,"message":{"role":"assistant","id":"msg_fs1","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_fs1","name":"Bash","input":{"command":"~/.claude/scripts/linear-create-child.sh TT-800 TT Backlog \"b\" tmp/b.md specified 3"}}]}}
{"type":"user","timestamp":"2026-11-13T02:00:04.000Z","agentId":"f35","isSidechain":true,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_fs1","content":"TT-902"}]}}
EOF
echo '{"agentType":"quality-reviewer","description":"review","toolUseId":"toolu_x","spawnDepth":1}' > "$T35/fc350001-0000/subagents/agent-f35.meta.json"
cat > "$T35/fc350002-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-13T00:00:00.000Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"type":"assistant","timestamp":"2026-11-13T01:40:17.000Z","message":{"role":"assistant","id":"msg_fd1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_fd1","name":"Bash","input":{"command":"~/.claude/scripts/next-candidates.sh --team TT --label specified"}}]}}
{"type":"user","timestamp":"2026-11-13T01:40:18.764Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_fd1","content":"## Suggested next\n\n1. **TT-12** — \"x\"\n\n_PLANNED-HOLD: Backlog withheld (TT-901 behind TT-800 [In Progress]); 9 need the keeper_"}]}}
{"type":"assistant","timestamp":"2026-11-13T03:00:59.000Z","message":{"role":"assistant","id":"msg_fd2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_fd2","name":"Bash","input":{"command":"~/.claude/scripts/next-candidates.sh --team TT --label specified"}}]}}
{"type":"user","timestamp":"2026-11-13T03:01:00.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_fd2","content":"## Suggested next\n\n1. **TT-903** — \"c\""}]}}
{"type":"assistant","timestamp":"2026-11-13T06:00:00.000Z","message":{"role":"assistant","id":"msg_fd3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_fd3","name":"Bash","input":{"command":"linear-cli issues get TT-904 -o json"}}]}}
{"type":"user","timestamp":"2026-11-13T06:00:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_fd3","content":"{\"identifier\":\"TT-904\"}"}]}}
EOF
J35="$WORK/out35.json"; MD35="$WORK/out35.md"
run35() { CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK35" --sessions fc350001,fc350002 --json > "$J35" 2>/dev/null
          CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK35" --sessions fc350001,fc350002 > "$MD35" 2>&1; }
q35() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J35"; }
run35
ck "census: a create result and a subagent's are the parent session's" "TT-901=fc350001@5.4 TT-902=fc350001@4.0" "$(q35 "' '.join(a['id'] + '=' + a['filed_by'] + '@' + str(a['delta_s']) for a in d['filings']['attributed'])")"
ck "census: a pool read inside the window is named, not counted" "TT-903=fc350002@60.0" "$(q35 "' '.join(a['id'] + '=' + a['named_by'] + '@' + str(a['delta_s']) for a in d['filings']['named_only'])")"
ck "census: a mention hours later and a teammate's row are excluded" "TT-904=operator-login TT-905=other-creator" "$(q35 "' '.join(a['id'] + '=' + a['kind'] for a in d['filings']['excluded'])")"
ck "census: a row created before the fleet is no census row" "False" "$(q35 "'TT-700' in json.dumps(d['filings'])")"
ck "census: R over the shipped set" "2.0 2.0" "$(q35 "str(d['filings']['census_filed_per_shipped']) + ' ' + str(d['history'][-1]['census_filed_per_shipped'])")"
ck_has "census: report line" "**Filed (census)** — 2 of the 5 issue(s) in \`fleet-linear-window.json\` created since the fleet started were created by its sessions (\`fc350001\` x2)" "$MD35"
ck_has "census: the uncounted rows are split and named" "Not counted: 1 under another creator (TT-905), 2 under the operator's login with no fleet create record (TT-904, TT-903); of these a fleet session named 1 inside the window with no create call behind it" "$MD35"
ck_has "census: R on the line" "Census R = 2 / 1 shipped = **2.0**." "$MD35"
ck_has "census: trend header appends R and ceil%" "| t/kloc | np% | R | ceil% |" "$MD35"
# An export written before the fleet's last record is an earlier retro's: unmeasured, never a zero.
touch -t 202611120000 "$CK35/tmp/fleet-linear-window.json"
run35
ck "census: a stale export is unmeasured" "False None" "$(q35 "str(d['filings']['measured']) + ' ' + str(d['history'][-1]['census_filed_per_shipped'])")"
ck_has "census: and says why" "**Filed (census)** — not measured: \`fleet-linear-window.json\` was written 2026-11-12 " "$MD35"
rm "$CK35/tmp/fleet-linear-window.json"
run35
ck "census: no export is unmeasured" "False" "$(q35 "d['filings']['measured']")"
ck_has "census: no export says what writes it" "**Filed (census)** — not measured: no created-in-window census export" "$MD35"

# ---- 36. foreground Bash calls that ran to the tool's timeout ceiling ----
# Measured by hand across three basefund fleets (2026-11-09, -10, -12; 7, 8 and 12 sessions): 20 of 459, 35 of 300 and 46 of 302
# main-loop foreground Bash calls of 60s or more came back at the 600s ceiling, while Slowest calls printed "10m Bash" for the
# ceiling and for a call that really took ten minutes alike. The first result row is that fleet's own (paths rewritten); the
# second carries stdout ahead of the line, as 8 of the 46 did; a caller-chosen 170s timeout emits the same sentence and is no
# ceiling; a fast result quoting the line is no timeout; and a subagent's call is cut at 180s with other wording.
CK36="$WORK/ck36"; mkdir -p "$CK36/tmp"
git -C "$CK36" init -q 2>/dev/null
git -C "$CK36" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M36="$(git -C "$CK36" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
T36="$WORK/projects/$M36"; mkdir -p "$T36/bc360001-0000/subagents"
echo '{"mode": "loop", "status": "drained", "reason": "deadline", "shipped": [], "canceled": [], "skipped": [], "failed": []}' > "$CK36/tmp/auto-state-bc360001.json"
cat > "$T36/bc360001-0000.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-13T00:00:00.000Z","message":{"role":"user","content":"<command-name>/loop</command-name><command-args>/auto backlog</command-args>"}}
{"type":"assistant","timestamp":"2026-11-13T00:46:38.050Z","message":{"role":"assistant","id":"msg_bc1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_bc1","name":"Bash","input":{"command":"pnpm check >| tmp/qr-check-tt-1.log 2>&1; echo \"EXIT=$?\"; tail -5 tmp/qr-check-tt-1.log","timeout":600000,"description":"Run the review's pnpm check gate"}}]}}
{"type":"user","timestamp":"2026-11-13T00:56:39.707Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bc1","is_error":false,"content":"Command did not complete within its 600s timeout and was moved to the background (ID: b543q2s8a). Output is being written to: /private/tmp/claude-501/-w/bc360001-0000/tasks/b543q2s8a.output. You will be notified when it completes. It is running now: do not start a second copy while it runs. If it is no longer needed, stop it with TaskStop. No output had been read from it when it was moved. A program that buffers its output, or a pipe into one such as tail, can keep the output file empty until the command finishes. To check interim output, use Read on that file path."}]}}
{"type":"assistant","timestamp":"2026-11-13T07:53:20.958Z","message":{"role":"assistant","id":"msg_bc2","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_bc2","name":"Bash","input":{"command":"grep -n '.\\{161,\\}' apps/api/x.rb | cut -c1-80; echo long-lines-check-done; pnpm check >| tmp/c.out 2>&1; echo \"EXIT=$?\"","timeout":600000}}]}}
{"type":"user","timestamp":"2026-11-13T08:03:21.764Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bc2","is_error":false,"content":"apps/api/x.rb:40:    UPDATE_UNADDRESSABLE_DENIAL = \nlong-lines-check-done\nCommand did not complete within its 600s timeout and was moved to the background (ID: bl1o3itlx). Output is being written to: /private/tmp/claude-501/-w/bc360001-0000/tasks/bl1o3itlx.output. You will be notified when it completes. It is running now: do not start a second copy while it runs. If it is no longer needed, stop it with TaskStop. To check interim output, use Read on that file path."}]}}
{"type":"assistant","timestamp":"2026-11-13T09:00:00.000Z","message":{"role":"assistant","id":"msg_bc3","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_bc3","name":"Bash","input":{"command":"zsh tmp/wait-rspec.sh","timeout":170000}}]}}
{"type":"user","timestamp":"2026-11-13T09:02:51.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bc3","is_error":false,"content":"Command did not complete within its 170s timeout and was moved to the background (ID: bq7). Output is being written to: /private/tmp/claude-501/-w/bc360001-0000/tasks/bq7.output."}]}}
{"type":"assistant","timestamp":"2026-11-13T09:10:00.000Z","message":{"role":"assistant","id":"msg_bc4","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_bc4","name":"Bash","input":{"command":"sed -n 1,3p tmp/notes.md"}}]}}
{"type":"user","timestamp":"2026-11-13T09:10:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bc4","is_error":false,"content":"Command did not complete within its 600s timeout and was moved to the background (ID: b543q2s8a)."}]}}
{"type":"assistant","timestamp":"2026-11-13T09:20:00.000Z","message":{"role":"assistant","id":"msg_bc5","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":100},"content":[{"type":"tool_use","id":"toolu_bc5","name":"Bash","input":{"command":"pnpm check >| tmp/c2.out 2>&1; echo \"EXIT=$?\"","timeout":600000}}]}}
{"type":"user","timestamp":"2026-11-13T09:22:06.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bc5","is_error":false,"content":"EXIT=0\n Test Files  19 passed (19)"}]}}
EOF
cat > "$T36/bc360001-0000/subagents/agent-b36.jsonl" <<'EOF'
{"type":"assistant","timestamp":"2026-11-13T04:29:07.000Z","agentId":"b36","isSidechain":true,"message":{"role":"assistant","id":"msg_bs1","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":50},"content":[{"type":"tool_use","id":"toolu_bs1","name":"Bash","input":{"command":"pnpm check >| tmp/s.out 2>&1; echo \"EXIT=$?\"","timeout":600000}}]}}
{"type":"user","timestamp":"2026-11-13T04:32:07.296Z","agentId":"b36","isSidechain":true,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bs1","is_error":false,"content":"Command was moved to the background (ID: bg82mxmen) after running for 180s. Output is being written to: /private/tmp/claude-501/-w/bc360001-0000/tasks/bg82mxmen.output. You will be notified when it completes. It is running now: do not start a second copy while it runs. If it is no longer needed, stop it with TaskStop."}]}}
EOF
echo '{"agentType":"developer","description":"fix batch","toolUseId":"toolu_y","spawnDepth":1}' > "$T36/bc360001-0000/subagents/agent-b36.meta.json"
J36="$WORK/out36.json"; MD36="$WORK/out36.md"
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK36" --sessions bc360001 --json > "$J36" 2>/dev/null
CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK36" --sessions bc360001 > "$MD36" 2>&1
q36() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J36"; }
ck "ceiling: two hits of four long main-loop calls" "2 4 0.5" "$(q36 "' '.join(str(d['bash_ceiling'][k]) for k in ('hits','long_calls','share'))")"
ck "ceiling: on the session row" "{'hits': 2, 'long_calls': 4}" "$(q36 "d['sessions'][0]['bash_ceiling']")"
ck "ceiling: on the history row" "0.5" "$(q36 "d['history'][-1]['bash_ceiling_share']")"
ck_has "ceiling: totals clause" "· 2 of 4 main-loop foreground Bash calls of 60s or more ran to the 600s ceiling (50%)" "$MD36"
ck "ceiling: the session's cell under its header" "2/4" "$(python3 -c "
import sys
cells = lambda l: [c.strip() for c in l.strip().strip('|').split('|')]
lines = open(sys.argv[1], encoding='utf-8').read().splitlines()
col = cells(next(l for l in lines if l.startswith('| run |'))).index('ceiling')
print(cells(next(l for l in lines if l.startswith('| \`bc36')))[col])" "$MD36")"
ck "ceiling: trend cell under its header" "50%" "$(python3 -c "
import sys
cells = lambda l: [c.strip() for c in l.strip().strip('|').split('|')]
lines = open(sys.argv[1], encoding='utf-8').read().splitlines()
col = cells(next(l for l in lines if l.startswith('| fleet start'))).index('ceil%')
print(cells(next(l for l in lines if l.startswith('| 2026-11-13 00:00')))[col])" "$MD36")"

# ---- 37. a held session's own wakeup, fired on time, is not a quota stall, from the 2026-11-25 basefund fleet ----
# fixtures/fleet-metrics-hold-wakeups/ holds REAL records of two `backlog` sessions from their 07:33Z hold iteration to their
# deadline stop: harness bookkeeping rows dropped, long tool results and injected skill bodies trimmed, addresses replaced. Each
# tick ends ScheduleWakeup(1800) — armed 07:34:01 and 07:35:01, fired 08:05:00 and 08:06:00 — and the two ~31-minute gaps, just
# over the 1800s silence floor, clustered as a recovered stall that printed "size nothing on this run".
FIX37="$(cd "$(dirname "$0")" && pwd)/fixtures/fleet-metrics-hold-wakeups"
CK37="$WORK/checkout37"
mkdir -p "$CK37/tmp"
git -C "$CK37" init -q 2>/dev/null
git -C "$CK37" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
M37="$(git -C "$CK37" rev-parse --show-toplevel | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$WORK/projects/$M37"
cp "$FIX37"/auto-state-*.json "$CK37/tmp/"
echo '{"deadline_epoch": 1795681643, "deadline": "2026-11-26 02:27 CST"}' > "$CK37/tmp/fleet-deadline-team.json"
J37="$WORK/out37.json"; MD37="$WORK/out37.md"
q37() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$J37"; }
run37() {
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK37" --sessions 8aab5772,c5181d08 --no-record --json > "$J37" 2>/dev/null
  CLAUDE_PROJECTS_DIR="$WORK/projects" "$SCRIPT" --checkout "$CK37" --sessions 8aab5772,c5181d08 --no-record > "$MD37" 2>&1
}
cp "$FIX37"/8aab5772-0000.jsonl "$FIX37"/c5181d08-0000.jsonl "$WORK/projects/$M37/"
run37
ck "wakeup wait: both held sessions measured" "2" "$(q37 "len(d['sessions'])")"
ck "wakeup wait: on-time wakeups form no stall group" "0" "$(q37 "len(d['windows']['quota_stall_groups'])")"
ck_lacks "wakeup wait: no stall fingerprint in the report" "quota-stall fingerprint" "$MD37"
# The same records with every row from 08:00Z on moved two hours later: the wakeups armed at 07:34/07:35 now come back 2.5h
# after the arm, far past their 1800s, which is a session failing to return — still a stall candidate, still clustered.
for run in 8aab5772 c5181d08; do
  python3 - "$FIX37/$run-0000.jsonl" "$WORK/projects/$M37/$run-0000.jsonl" <<'MK_LATE_FIRE'
import json, sys
from datetime import datetime, timedelta
src, dest = sys.argv[1:3]
out = []
for line in open(src):
    rec = json.loads(line)
    t = rec.get("timestamp")
    if t and t >= "2026-11-26T08:00:00":
        moved = datetime.strptime(t, "%Y-%m-%dT%H:%M:%S.%fZ") + timedelta(hours=2)
        rec["timestamp"] = moved.strftime("%Y-%m-%dT%H:%M:%S.") + f"{moved.microsecond // 1000:03d}Z"
    out.append(json.dumps(rec, ensure_ascii=False) + "\n")
open(dest, "w").write("".join(out))
MK_LATE_FIRE
done
run37
ck "wakeup wait: a wakeup that fires hours late still clusters" "1" "$(q37 "len(d['windows']['quota_stall_groups'])")"
ck "wakeup wait: the late group names both sessions" "['8aab5772', 'c5181d08']" "$(q37 "sorted(d['windows']['quota_stall_groups'][0]['runs'])")"
ck "wakeup wait: the late group opens at the first arm's silence" "2026-11-26T07:34:14Z" "$(q37 "d['windows']['quota_stall_groups'][0]['quiet_at']")"

echo
echo "$PASS passed / $FAIL failed / $SKIP skipped"
[ "$FAIL" -eq 0 ]
