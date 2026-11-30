#!/bin/sh
''''exec "$(command -v python3 || command -v python)" "$0" "$@" # '''
# sh + Python polyglot — see with-repo-lock.py for why. `#!/usr/bin/env python3` fails where the interpreter
# is installed as `python` only (Git Bash on Windows).
"""Per-session metrics for a finished fleet of `/loop /auto` runs, so a retro measures instead of
recalling.

WHY THIS IS A SCRIPT AND NOT SKILL PROSE: the findings that mattered in the 2026-08-01 BF retro were
all quantities — blind-sleep hours, a run_in_background census, ScheduleWakeup compliance, a
517-vs-6 classifier split. Each was hand-rolled throwaway Python. Re-deriving them ad hoc every retro
means each run measures something slightly different and the numbers are not comparable across
fleets, which is where the real value is: drift. This emits a FIXED schema so two retros can be
diffed. Add columns; do not quietly change what an existing one means. (`classifier_blocks` was
narrowed once, 2026-09-25: it counts `is_error` denials only, and the check FAILING — `… cannot
determine the safety of …` — is its own `classifier_unavailable`; before then every result quoting
either phrase counted, denials, unavailability and prose alike, so older `cls` cells read high.
`observed_shipped` gained a second witness 2026-10-05 — the `mark-ready-for-release.sh <ID>` call
the merge path makes, beside the `SHIPPED-*: <ID>` tag — so older rows' obs counts read low: on the
2026-10-04/05 fleet the tag caught 8 of 27 ships and the call all 27. A third, 2026-10-12: /auto's
`AUTO-CONTINUE: <ID> shipped (…)` line, the only witness a queued merge leaves (`observed_by.outcomes`). The `throttle` gauge — session-
hours parked by fleet-headroom.sh's THROTTLE between picks, with the reading source each probe named —
was added the same day; rows before it carry no `throttle_*` fields. `filed_per_shipped`, the churn
table's `filed` column and `review_churn[].filed` stopped counting the dedup recipe's `<ID> (existing
— evidence appended)` citations 2026-10-08: no issue was created, and an append to an issue that
predates the window inflated the rate — that fleet read 15 filings, 0.79 per ship, against a Linear
census of 14, 0.74 — so older rows read high wherever a review appended instead of filing. Review
churn and `avg_cycles` / `findings_per_review` / `crit_high_per_review` / `plan_origin_share` were
narrowed the same day to verdicts for issues the session set worked; older rows can include an
interactive review persisted inside the window. `linear_ratelimited` and the table's `linear rl` column — Linear's own
RATELIMITED answers in tool results — were added 2026-10-16; older rows carry no such field. The tests-per-shipped gauge
(`rspec_examples_per_shipped`, `story_exports_per_shipped` and their nets) was added 2026-10-19; older rows carry none.
`inserted_lines_per_shipped` and `tests_per_kloc`, the size-normalized companions, were added 2026-11-04; older rows carry
neither, and the tests-rose flag stays silent against one. `census_filed_per_shipped` (the trend's `R`) and
`bash_ceiling_share` (`ceil%`), with the per-session `api err` and `ceiling` columns, were added 2026-11-13; older rows carry
none.)

WHAT IT READS
  <checkout>/tmp/auto-state-<runKey>.json   run bookkeeping written by /auto Step 4
  <checkout>/tmp/quality-review-verdict-*.md  per-issue review outcomes written by /quality-review —
                                            cycles, findings with SEVERITY/origin tags, deferred filings
  ~/.claude/projects/<mangled-cwd>/*.jsonl  session transcripts, main + worktree dirs
  ~/.claude/projects/.../subagents/*.jsonl  delegated work — where classifier blocks actually land,
                                            invisible to the parent except as a slow Agent call
  .../subagents/agent-<id>.meta.json        the dispatch's agentType + description, for exact token
                                            and lane (implementation vs fix-batch) attribution
  <checkout>/tmp/fleet-shipped-issues.json  optional Linear export of the SHIPPED issues (identifier,
                                            createdAt, creator) for the provenance join; see
                                            --linear-issues
  <checkout>/tmp/fleet-linear-window.json   retro Step 3's created-in-window census — provenance
                                            fallback: a shipped issue found HERE was filed by the
                                            run it shipped in; and the filing census itself, each row
                                            attributed to the session whose create call's result names it

WHAT IT WRITES
  <checkout>/tmp/fleet-metrics-history.jsonl  one headline row per measured fleet, keyed by session
                                            set (re-runs replace, never duplicate; --all sweeps are
                                            not recorded) — the cross-run trend the report's tail
                                            renders. THIS is where the fixed schema pays off: the
                                            2026-08-14 cost-per-issue regression ($90 → $161 over
                                            five fleets) sat fully measured in per-run reports that
                                            nothing ever diffed.

Sessions are discovered from state files, then matched to transcripts by runKey (a state file's key
is the leading segment of its session UUID). A session whose state file says nothing shipped may
still have shipped — that mismatch is itself a finding (BF-695), so both are reported. A SECOND pass
then sweeps the same transcript dirs for /auto sessions with no state file at all and reports them
flagged: /auto's Step 0 GC can delete a finished run's ledger, and a fleet measured only from the
survivors reads as smaller and healthier than it was (2026-08-04: 2 of 4 sessions, 7 of 12 ships).

Usage:
  fleet-metrics.py [--checkout DIR] [--since YYYY-MM-DD | --hours N | --all] [--json]

  --hours N   consider state files touched in the last N hours (default 36)
  --since D   consider state files touched on/after date D
  --all       every state file present
  --json      machine-readable; default is a markdown report
  --linear-issues P [P ...]   Linear export(s) for the shipped-issue provenance join; default
                              tmp/fleet-shipped-issues.json + tmp/fleet-linear-window.json
"""
import argparse
import json
import os
import re
import subprocess
import sys
from bisect import bisect_left, bisect_right
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
from statistics import median

# Windows Python writes stdio in the console code page with CRLF — the report's dashes and middots need UTF-8, and
# `read` consumers need LF.
for _stream in (sys.stdout, sys.stderr):
    _stream.reconfigure(encoding="utf-8", newline="\n")

# Overridable so the regression suite can point at a fixture tree instead of the live transcripts.
PROJ = Path(os.environ.get("CLAUDE_PROJECTS_DIR", str(Path.home() / ".claude" / "projects")))


def transcript_dir_glob(checkout):
    """Glob for the harness's transcript dirs of a checkout (its worktrees share the prefix). The harness names the dir
    by replacing every non-alphanumeric character of the session cwd with a dash — C:\\Users\\x\\.claude lives under
    c--Users-x--claude — and spells the drive letter however the session's cwd did, so match either case."""
    s = re.sub(r"[^A-Za-z0-9]", "-", str(checkout))
    if re.match(r"^[A-Za-z]:", str(checkout)):
        s = f"[{s[0].lower()}{s[0].upper()}]{s[1:]}"
    return s + "*"

# A wait that cannot end early. Mirrors hooks/no-blind-sleep.sh: any of these means the loop exits
# when the work does, so its duration is legitimate rather than burned. Kept deliberately generous —
# over-counting blind time would overstate the headline number this retro reports.
EARLY_EXIT = re.compile(
    r"until\s|\bbreak\b|\bif\s|\[\s*-[efsdrz]\s|\btest\s+-[efsdrz]\b"
    r"|grep\s+(-[A-Za-z]*\s+)*-[A-Za-z]*q|\bpgrep\b|(^|[;&|\n]|\bdo\s|\bthen\s)\s*wait\b"
    r"|\bcurl\b|\bnc\s|\bgh\s+run\s+watch\b"
)
SLEEP_RE = re.compile(r"(?:^|[^A-Za-z0-9_-])sleep\s+[0-9]")
QUOTED = re.compile(r"\x27[^\x27]*\x27|\"[^\"]*\"")
EXECUTOR = re.compile(r"\b(?:ba|z|k)?sh\s+-[A-Za-z]*c\b|\beval\b|\bxargs\b")
# Both harness messages ARE the tool result, so they open its body; a result that merely quotes one — a
# Read of this file, or an errored Bash whose output cites a retro — does not (measured 2026-09-25: an
# exit-1 Bash result carrying a Linear digest of the unavailability text, `is_error` set). The check
# FAILING is not a denial: every "unavailable" wording (`… gave no verdict …`; `<model> is temporarily
# unavailable (rate-limited|timed out)`) says "cannot determine the safety of" on its first line, and no
# denial does. A wait of minutes behind one has so far always been the host asleep, not the service.
CLASSIFIER = re.compile(r"\A(?:<tool_use_error>)?\s*(?:Permission for this action was denied by the Claude Code auto mode classifier|Blocked by classifier)")
CLASSIFIER_UNAVAILABLE = re.compile(r"\A(?:<tool_use_error>)?[^\n]*?cannot determine the safety of")
# Linear's own rate-limit answer as linear-cli relays it: the JSON envelope's `"code":"RATELIMITED"` (-o json, on
# stderr) or table mode's `Rate limit exceeded. Only N requests are allowed per 1 hour`. Quoted prose about rate
# limits — skill text, a CI config, Ruby's RateLimitException — matches neither, which a 2026-10-16 census needed:
# 233 results mentioned "rate limit" across three days of basefund transcripts and one of them was Linear.
LINEAR_RATELIMITED = re.compile(r'"RATELIMITED"|Rate limit exceeded\. Only \d+ requests are allowed')
# The merge path's Ready-For-Release call, at a command position (start, or after ; & | ( ) — a quoted mention
# inside a grep or a comment body does not count. The path prefix is optional and whatever the session typed.
SHIP_CALL = re.compile(r"(?:^|[;&|(])\s*(?:[\w~./-]*/)?mark-ready-for-release\.sh\s+([A-Z]+-\d+)", re.M)
# finish-merge.sh's stdout line for a branch with no commits beyond source (2026-11-02): the ship has no landing commit by
# design (a `deploy-gated` measurement, a `keeper` issue), so the no-commit flag must not read it as a lost merge.
NO_CODE_LINE = re.compile(r"^NO-CODE:\s*([A-Z]+-\d+)", re.M)
# fleet-headroom.sh's text and --json answers; the source of its reading (session|snapshot|none) rides along. Transcripts before
# 2026-10-13 carry the token-sum form, whose source names the ceiling it parked against (calibration|default|flag).
# A foreground Bash call still running at its timeout comes back as a result carrying this line, after any stdout the command
# had printed. 600s is the largest timeout the tool accepts, so only that figure is the ceiling: a shorter one is a timeout the
# caller chose. A subagent's foreground call is cut at 180s with other wording and never reaches this text.
BASH_TIMEOUT_MOVED = re.compile(r"^Command did not complete within its (\d+)s timeout and was moved to the background", re.M)
BASH_TIMEOUT_CEILING_S = 600
LONG_FOREGROUND_S = 60
# The filing paths an agent takes (standards/linear-filing.md); a create wrapped in a script the session wrote matches none.
CREATE_CALL = re.compile(r"linear-create-child\.sh|linear-file-improvement\.sh|linear-cli\s+issues\s+create")
# Exported issues as (created epoch, identifier, whole-word pattern), sorted, with the epochs alone beside them for bisect. Set
# once by set_census() before any transcript is scanned: a tool result is a filing witness only inside this window around the
# issue's createdAt, so the scan checks the few issues created near each result instead of every id in every result.
CENSUS, CENSUS_KEYS = [], []
CENSUS_BEFORE_S, CENSUS_AFTER_S = 5, 120
HEADROOM_PROBE = re.compile(r"^(THROTTLE|PICK-OK)\s+five_hour=[^\n]*?\bsource=(\w+)", re.M)
HEADROOM_PROBE_JSON = re.compile(r"\"pick_ok\":\s*(true|false).*?\"source\":\s*\"(\w+)\"", re.S)
HEADROOM_PROBE_LEGACY = re.compile(r"^(THROTTLE|PICK-OK)\s+trailing-5h=\d+\s+ceiling=\d+\((\w+)\)", re.M)
SHIPPED_TAG = re.compile(r"\b(SHIPPED-MERGE|SHIPPED-PR|RELEASED|DEFERRED-MERGE):\s*([A-Z]+-\d+)")
# /auto Step 4's iteration line, `AUTO-CONTINUE: <ID> shipped (<inherited tag>). …` — the only witness a queued ship is sure to leave:
# the drainer, not the session, makes its mark-ready call, and the bare tag drifts. On the 2026-10-11 basefund fleet BF-1484, BF-1542
# and BF-1599 left nothing else. Line-anchored for TERMINAL_TAG's reason.
AUTO_CONTINUE_SHIP = re.compile(
    r"^[ \t]*AUTO-CONTINUE:\s*([A-Z]+-\d+) shipped \((?:SHIPPED-MERGE|SHIPPED-PR|RELEASED|DEFERRED-MERGE)\)", re.M)
# Canceled is its own ledger, never a shipped variant: recording cancellations in shipped[] is what
# overstated the 2026-08-02 fleet's tally 29 vs 25 (skills/auto Step 4 now keeps a canceled[] list).
CANCELED_TAG = re.compile(r"\bCANCELED:\s*([A-Z]+-\d+)")
# Anchored to line start: these tags are also NAMED in prose all over skills/auto/SKILL.md and in the
# model's own reasoning about what it should emit. An unanchored match counts those discussions as
# emissions and reports a silently-dead loop as having ended cleanly.
TERMINAL_TAG = re.compile(r"^\s*(NO-CANDIDATES|AUTO-HALTED):", re.M)
# The two Step 2 holds end an iteration on `AUTO-CONTINUE: no pick — _<KIND>: …_` (skills/auto/SKILL.md, iteration tags), and a
# hold writes no ledger status, so this line is the only trace of one. Line-anchored for the reason TERMINAL_TAG is; the kind
# rides after the dash on the same line (an epic-scoped run prefixes `epic <ID>: `).
HOLD_TICK = re.compile(r"^[ \t]*AUTO-CONTINUE: no pick\b[^\n]*?(PLANNED-HOLD|BLOCKED-HOLD)", re.M)
# Every no-pick tick, tagged or not. /auto ends an iteration untagged when a sibling's live-reading worktree drops every candidate,
# which HOLD_TICK cannot see: 2026-11-09, a deleted session's stamp held a whole fleet that way. Counted as the `no-pick` gauge
# beside `held`, never folded into it.
NOPICK_TICK = re.compile(r"^[ \t]*AUTO-CONTINUE: no pick\b", re.M)
# next-candidates.sh's clause under --backlog-fallback when Backlog is as empty as the gated column: the pool ran out. Matched on
# its core, not the whole clause, so a paraphrase that keeps this phrase still proves the drain (2026-11-22, 1 of 56 ticks); one
# that drops it proves nothing and hold_gauge leaves it out of the proof. "nothing further pickable" is a different state.
BACKLOG_EMPTY_TICK = re.compile(r"Backlog has nothing pickable either")
# The count every PLANNED-HOLD note states (since the 2026-08-28 stage gate), zero included. /auto sometimes abbreviates the note
# and drops it, so an absent count proves nothing; a stated one does, either way.
BACKLOG_WAITING = re.compile(r"(\d+) Backlog candidate\(s\) wait behind the gate")
# Every other way an iteration ends: a pick or ship (`AUTO-CONTINUE: <ID> …`, or the bare tag line — a session can end on its
# closing prose with no AUTO-CONTINUE line, as 1cc250ad did after BF-2131), a halt, a drain. These close a hold interval.
OUTCOME_LINE = re.compile(
    r"^[ \t]*(?:AUTO-CONTINUE|AUTO-HALTED|NO-CANDIDATES|SHIPPED-MERGE|SHIPPED-PR|RELEASED|DEFERRED-MERGE|CANCELED"
    r"|SKIPPED-BLOCKED|BLOCKED-ON-REVIEW|BLOCKED-ON-RECOVERY|ABANDONED):", re.M)
# WHICH allowance actually cut a run off, read from the harness message rather than inferred from the
# stall's shape. There are three distinct limits and they carry different sizing levers, so guessing
# routes the whole retro at the wrong one: `weekly` caps total session-hours (lever: duration), while
# the 5h burst caps concurrency (lever: n). Measured on the 2026-08-08 basefund fleet, whose sessions
# all printed "You have hit your weekly limit - resets Aug 11 at 5pm": a retro that assumed the 5h burst
# compared that cutoff against 2026-08-07's *session*-limit event and found their trailing-5h
# total-billable volumes agreed to 0.08% — a coincidence between two different limits that read exactly
# like the meter had been identified.
#
# `session` is NOT per-session, whatever the word suggests — measured 2026-08-14. Both that fleet's
# cutoffs reported `session`, and both were account-level 5h windows: the named resets fell on exact 5h
# boundaries (12:10am, 5:10am, 10:10am CDT) and every session then making a request was refused within
# 9s and 32s respectively. The one session that missed both was idle at those instants, so it made no
# request to be refused — absence from a cutoff measures activity, not scope. Route `session` as `5-hour`.
LIMIT_HIT = re.compile(r"hit your (weekly|session|5-hour|usage) limit", re.I)
# The reset the harness names alongside the refusal — the only source for how long the allowance itself
# was going to bind, which is what separates unavoidable wait from avoidable recovery lag. Two forms:
# 5h/session cutoffs name a clock time ("resets 5:10am (America/Chicago)"); weekly cutoffs name a DATE
# with an often minute-less time ("resets Aug 18 at 2am (America/Chicago)") — the 2026-08-16 weekly
# stall had a computable recovery lag that went unmeasured because only the first form parsed (BF-1206).
LIMIT_RESET = re.compile(r"resets\s+(\d{1,2}):(\d{2})\s*([ap])m\s*\(([^)]+)\)", re.I)
LIMIT_RESET_DATE = re.compile(
    r"resets\s+([A-Z][a-z]{2})\s+(\d{1,2})\s+at\s+(\d{1,2})(?::(\d{2}))?\s*([ap])m\s*\(([^)]+)\)", re.I)
MONTHS = {m: i + 1 for i, m in enumerate(
    ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"])}
LOOP_CMD = re.compile(r"<command-name>/loop</command-name>")
LOOP_AUTO_ARGS = re.compile(r"<command-args>[^<]*/auto")
GAP_MIN = 240  # seconds; a tool call slower than this is worth naming, not necessarily a fault

# hooks/auto-rewake.sh's decision log, overridable through the hook's OWN variable so one export
# points the hook and this gauge at the same place (as CLAUDE_PROJECTS_DIR does for transcripts).
REWAKE_LOG = Path(os.environ.get("AUTO_REWAKE_LOG_DIR",
                                 str(Path.home() / ".claude" / "logs"))) / "auto-rewake.log"
# mods/rate-limits keeps one history file per session id: every reading in which a rate-limit window moved. The token peaks
# below bound the allowance from one side only; these readings are the account's own meter of how full the window got.
RATE_LIMITS_DIR = Path(os.environ.get("RATE_LIMITS_DIR", str(Path.home() / ".claude" / "local" / "rate-limits")))
# `<iso> <run key> <event> rewake kind=<stop|api> …` — field 2 is the session id's leading 8
# characters, which is the run key everything else here is keyed on.
REWAKE_LINE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) (\S+) \S+ rewake kind=(stop|api)\b(.*)$")
REWAKE_ARMED = re.compile(r"\barmed_at=(\d\d:\d\d:\d\d)Z")
REWAKE_DELAY = re.compile(r"\bdelay=(\d+)")
# The hook's RENDERED stderr, never the bare opening it shares with its own source: auto-rewake.sh's
# heredoc reads `armed at $ARMED_ISO for ${DELAY}s never fired`, and a session that Read the hook
# carries that text verbatim. Matching the hook's NAME instead matched 102 user records against 48
# real injections on the 2026-09-19 fleet — skill files and compaction summaries name it too.
INJECTED_STOP = re.compile(r"armed at \d\d:\d\d:\d\dZ for \d+s never fired")
INJECTED_API = "killed by an API error ("

# $/MTok (input, output, cache_read) at Claude API list prices. The cache-read rate is per model — not a
# fixed fraction of input — so it is listed rather than derived. Current 1M-context models carry no
# long-context premium, so no per-request tier logic. Cache writes bill at 2x input on every model —
# Claude Code sessions write 1h-TTL cache entries (a 5m-TTL write would be 1.25x). price_of strips a
# bracketed suffix ([1m]) and a trailing -YYYYMMDD date, then requires an exact key: an unlisted model
# — a new point release included — is reported unpriced, never billed at its base model's price.
PRICES = {
    "claude-fable-5-1": (10.00, 50.00, 0.25),
    "claude-fable-5": (10.00, 50.00, 1.00),
    "claude-opus-5-5": (4.00, 20.00, 0.20),
    "claude-opus-5": (5.00, 25.00, 0.50),
    "claude-opus-4-8": (5.00, 25.00, 0.50),
    "claude-opus-4-7": (5.00, 25.00, 0.50),
    "claude-opus-4-6": (5.00, 25.00, 0.50),
    "claude-sonnet-5-5": (2.00, 10.00, 0.10),
    "claude-sonnet-5": (2.00, 10.00, 0.20),
    "claude-sonnet-4-6": (3.00, 15.00, 0.30),
    "claude-haiku-4-5": (1.00, 5.00, 0.10),
}
CACHE_WRITE_X = 2.0
# Transcripts never carry thinking text (display defaults to omitted — verified on live fleet
# transcripts 2026-08-05, every thinking block empty), so thinking spend is estimated as the
# residual: output_tokens minus visible output (text + tool_use inputs) at ~4 chars/token. Good for
# "bulk or sliver", not for billing.
VISIBLE_CHARS_PER_TOKEN = 4

# Verdict-file fields (skills/quality-review Output block). Severity tags may carry a /origin class
# (SEVERITY/origin, added 2026-08-04); files written before that render bare severities, so origin
# coverage is reported as tagged/total rather than assumed complete.
V_VERDICT = re.compile(r"^Verdict:\s*(\S+)", re.M)
V_CYCLES = re.compile(r"^Cycles:\s*(\d+)", re.M)
V_RESOLVED = re.compile(r"^Findings resolved:\s*(\d+|none)", re.M)
V_RESOLVED_BLOCK = re.compile(r"^Findings resolved:.*?(?=^\S|\Z)", re.M | re.S)
V_FILED_LINE = re.compile(r"^Deferred filed as issues:\s*(.+?)$", re.M)
# Paired with quality-review-write-verdict.sh's WARN: a verdict that filed issues owes a record of the
# sibling collision edges it wired (or `none owed`) — a never-attempted wiring was indistinguishable
# from none-owed, and unwired same-mechanism siblings recurred on two consecutive fleets (BF-1226).
V_EDGES_LINE = re.compile(r"^Collision edges:\s*(.+?)$", re.M)
V_SEVERITY = re.compile(r"\b(CRIT(?:ICAL)?|HIGH|MED(?:IUM)?)\b")
# NICE-TO-HAVE is in the origin alternation but deliberately not in V_SEVERITY: the C/H/M columns and
# crit_high_per_review count the substantive tiers only, while the origin mandate covers "wherever a
# severity tag renders" — the 2026-08-17 fleet's BF-837 authored 9 compliant tags of which 3
# NICE-TO-HAVE/plan were silently dropped from the aggregate (BF-1248). Keep in sync with
# quality-review-write-verdict.sh's origin_re, which warns at write time on the same pattern.
V_ORIGIN = re.compile(r"\b(?:CRIT(?:ICAL)?|HIGH|MED(?:IUM)?|NICE-TO-HAVE)/(plan|impl|spec|test|latent)\b")
V_ISSUE_ID = re.compile(r"\b[A-Z][A-Z0-9]*-\d+\b")
# quality-review's dedup recipe records a finding appended to an issue that already existed as
# `<ID> (existing — evidence appended)`, often with more text before the close paren.
V_EXISTING_ID = re.compile(r"\b[A-Z][A-Z0-9]*-\d+\s*\(existing\b[^)]*\)")
SEV_SHORT = {"CRITICAL": "CRIT", "MEDIUM": "MED"}
# A verdict author compresses a run of same-tag findings as `MED/impl: 9` or `HIGH/test ×6`, and the
# headline `Findings resolved: N` counts every one, so a tag carries its multiplicity here too — read
# as one each, every churn column in the trend ledger deflates whenever an author compresses
# (2026-09-16 BFP fleet: 131 tags for 183 findings; HIGH 28 → 33, MED 98 → 119). The colon form
# needs a separator or line end after the count so `MED/impl: 2 callers miss the guard` stays one. An ASCII
# hyphen separates only when whitespace precedes it: glued to the digits it is a compound word, so
# `MEDIUM/test: 255-character cap untested` stays one finding rather than 255.
V_ORIGIN_SUFFIX = re.compile(r"/(?:plan|impl|spec|test|latent)\b")
V_MULTIPLICITY = re.compile(r"\s*(?:×\s*(\d+)\b|x(\d+)\b|:\s*(\d+)(?=\s*(?:[—–;,)]|$)|\s+-(?:\s|$)))", re.M)


def tag_counts(pattern, blob, key):
    """Counter of key(match) over pattern's matches in blob, each weighted by its multiplicity suffix."""
    counts = Counter()
    for m in pattern.finditer(blob):
        end = m.end()
        suffix = V_ORIGIN_SUFFIX.match(blob, end)
        if suffix:
            end = suffix.end()
        mult = V_MULTIPLICITY.match(blob, end)
        counts[key(m)] += int(next(g for g in mult.groups() if g)) if mult else 1
    return counts


def ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (ValueError, TypeError):
        return None


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    return ""


def result_text(block):
    c = block.get("content")
    return c if isinstance(c, str) else json.dumps(c)


def _census_dispatch_typed(agg, bg):
    """Typed-intent fallback for dispatches whose result cannot testify (errored or dangling)."""
    if bg is False:
        agg["dispatch"]["sync"] += 1
    elif bg is None or bg is True:
        agg["dispatch"]["background"] += 1
    else:
        agg["dispatch"]["ignored"] += 1


def is_blind_sleep(cmd):
    """True when the command sleeps but nothing in it can cut the wait short."""
    if not SLEEP_RE.search(cmd):
        return False
    scan = cmd if EXECUTOR.search(cmd) else QUOTED.sub(" ", cmd)
    return bool(SLEEP_RE.search(scan)) and not EARLY_EXIT.search(scan)


def load(path):
    rows = []
    with path.open(encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                continue  # a half-flushed final line is normal on a live session
    return rows


def auto_session_mode(path, probe_lines=60):
    """The transcript's opening prompt: "loop" for /loop /auto, "single" for a direct /auto (a
    targeted `/auto <ID>` or a one-shot pick), None when the first human turn is anything else.

    A single run is not a fleet member. It writes a ledger of exactly a loop session's shape (/auto
    Step 4 stamps `mode` since 2026-08-29; older ledgers are classified through this probe), and
    admitting it is how a 3-session fleet retro'd as 21 sessions, then 11, and a 5-session fleet
    as 26 (2026-08-29). Session discovery cannot rest on state files alone: /auto's Step 0 GC deletes sibling state
    files, so a finished run's ledger can be gone before the retro reads it — and then the whole
    session, transcripts included, is invisible here. Reported as a smaller, healthier fleet, which
    is the worst possible failure for a tool whose one job is to measure. Observed 2026-08-04: two
    of four sessions (10.2h, 7 of 12 ships) vanished exactly this way. Streams the head of the file
    rather than load()ing it — this runs over every transcript in every matching project dir."""
    try:
        with path.open(encoding="utf-8", errors="replace") as fh:
            for _ in range(probe_lines):
                line = fh.readline()
                if not line:
                    break
                try:
                    row = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if row.get("type") != "user":
                    continue
                text = text_of((row.get("message") or {}).get("content"))
                if not text:
                    continue
                if "<command-name>/auto</command-name>" in text:
                    return "single"
                if "<command-name>/loop</command-name>" in text and "/auto" in text:
                    return "loop"
                return None  # first human turn was something else — not an /auto run
    except OSError:
        return None
    return None


def subagent_meta(path, named_types):
    """agent-<id>.jsonl sits next to agent-<id>.meta.json, which records the Agent dispatch's
    agentType and description — exact attribution, vs. guessing the type from prompt text.
    `named_types` maps a dispatch `name` to the `subagent_type` its parent's tool_use carried."""
    try:
        meta = json.loads(path.with_name(path.stem + ".meta.json").read_text(encoding="utf-8"))
        # A dispatch given a `name` records that name as agentType. A custom type (developer) also
        # writes customAgentType; a BUILT-IN type (Explore, Plan, general-purpose) writes nothing
        # else, so the parent's tool_use input is the only record of it. Read as the name it lands
        # in a one-off token row and, for a developer, drops the lane join to "main-loop" — the
        # 2026-09-16 BFP fleet had six named developers and five named Explores, the latter first
        # misread as general-purpose dispatches (77k output tokens across five one-off rows).
        return (meta.get("customAgentType") or named_types.get(meta.get("name"))
                or meta.get("agentType") or "unknown",
                meta.get("description") or "")
    except (OSError, json.JSONDecodeError):
        return "unknown", ""


def is_limit_refusal(r, content):
    """The synthetic assistant record the harness writes when an allowance refuses a turn — marked
    `isApiErrorMessage` with `error: rate_limit`, its text the limit message. A refusal is not work."""
    return (r.get("type") == "assistant" and bool(r.get("isApiErrorMessage"))
            and (r.get("error") == "rate_limit" or bool(LIMIT_HIT.search(text_of(content)))))


class ActivityTimes:
    """Collects the times a transcript did real work into `out`, for all_silences().

    hooks/auto-rewake.sh re-wakes a refused session every ~15 minutes and each woken turn is refused
    again with the same limit message, so counting every row as activity ends the silence at the first
    rewake: the 2026-10-10 fleet's one 6.25h weekly outage printed as 27 ~0.5h "recoveries" with
    recovery lags of -80h. The first refusal after real work stays (it is where the silence begins);
    later refused turns — their opener rows and the refusal — are dropped until work resumes.
    """

    def __init__(self, out):
        self.out, self.buf, self.turn_at, self.limited, self.skip_tail = out, [], None, False, False

    def _flush(self, upto=None):
        self.out.extend(t for t in self.buf[:upto] if t)
        self.buf, self.turn_at = [], None

    def feed(self, r, t, content):
        kind = r.get("type")
        if is_limit_refusal(r, content):
            if self.limited:
                self._flush(self.turn_at)
                self.skip_tail = True
            else:
                self._flush()
                self.buf.append(t)
                self.limited = True
            return
        is_result = kind == "user" and isinstance(content, list) \
            and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content)
        if (kind == "assistant" and not r.get("isApiErrorMessage")) or is_result:
            self._flush()
            self.buf.append(t)
            self.limited = self.skip_tail = False
        elif kind == "queue-operation" or kind == "user" or r.get("subtype") == "scheduled_task_fire":
            self.skip_tail = False
            if self.turn_at is None:
                self.turn_at = len(self.buf)
            self.buf.append(t)
        elif not self.skip_tail:
            self.buf.append(t)

    def finish(self):
        self._flush()


def scan_transcript(path, agg, agent_type="main", description=""):
    """Fold one transcript (session or subagent) into agg. Subagents share the parent's totals on
    purpose: a classifier block inside a delegated reviewer is the parent's lost time."""
    rows = load(path)
    pending, times = {}, []
    d_model, d_out, d_first_user = None, 0, None
    activity = ActivityTimes(agg["activity_times"])
    for r in rows:
        # The harness now writes untimestamped `api-request-blob` rows that replay a request's messages,
        # tool_use blocks included — copies with no result of their own and no usage. Counted, they read
        # as live calls: on the 2026-10-15/16 fleet every session showed ~2,000 dangling calls (true count
        # 0) and wakeups ran up to five high. Tokens were never affected.
        if r.get("type") == "api-request-blob":
            continue
        t = ts(r.get("timestamp"))
        if t:
            times.append(t)
        msg = r.get("message")
        content = msg.get("content") if isinstance(msg, dict) else None
        activity.feed(r, t, content)

        # The harness writes a refused request as a synthetic assistant row (`isApiErrorMessage`), in the main loop and in a
        # subagent alike. Keyed by status and error, so an outage every session saw reads as one kind in one window.
        if r.get("isApiErrorMessage") is True:
            agg["api_errors"][f"{r.get('apiErrorStatus') or '?'} {r.get('error') or 'unknown'}"] += 1
            agg["api_error_lanes"]["main" if agent_type == "main" else "subagent"] += 1
            if t:
                agg["api_error_times"].append(t)

        # A message's rows share one id, so a row-wise sum double-counts — credit each id once. The
        # prompt-side fields repeat verbatim across those rows, but output_tokens does NOT in a subagent
        # transcript: each streamed row carries the count so far (2–8 tokens on the thinking row), and
        # only the row stamped `stop_reason` carries the whole message. Crediting the first row read the
        # 2026-09-21 fleet's subagents at 714k output tokens against 6.68M on their final rows, which
        # is why the count credits the LARGEST value seen and tracks how many subagent messages have a
        # final row at all — 80% of this checkout's 2026-09-22 subagent messages never got one written,
        # so their totals are a lower bound (reported as such). `<synthetic>` rows carry no API usage.
        if isinstance(msg, dict):
            usage = msg.get("usage") or {}
            mid = msg.get("id")
            model = msg.get("model") or "?"
            credited = usage.get("output_tokens") is not None and mid and not model.startswith("<")
            if credited and agent_type != "main":
                agg["sub_msgs"][mid] = agg["sub_msgs"].get(mid, False) or bool(msg.get("stop_reason"))
            if credited and mid in agg["seen_msg_ids"] and usage["output_tokens"] > agg["seen_msg_ids"][mid]:
                delta = usage["output_tokens"] - agg["seen_msg_ids"][mid]
                agg["seen_msg_ids"][mid] = usage["output_tokens"]
                agg["tokens"][(agent_type, model)] += delta
                if t:
                    agg["token_events"].append((t.timestamp(), delta))
                    agg["cache_events"].append((t.timestamp(), 0, delta))
                agg["usage"].setdefault((agent_type, model), Counter())["output"] += delta
                if agent_type != "main":
                    d_out += delta
            elif credited and mid not in agg["seen_msg_ids"]:
                agg["seen_msg_ids"][mid] = usage["output_tokens"]
                agg["tokens"][(agent_type, model)] += usage["output_tokens"]
                if t:
                    agg["token_events"].append((t.timestamp(), usage["output_tokens"]))
                    agg["cache_events"].append((
                        t.timestamp(),
                        usage.get("cache_read_input_tokens") or 0,
                        (usage.get("input_tokens") or 0)
                        + (usage.get("cache_creation_input_tokens") or 0)
                        + (usage.get("cache_read_input_tokens") or 0)
                        + usage["output_tokens"],
                    ))
                u = agg["usage"].setdefault((agent_type, model), Counter())
                u["input"] += usage.get("input_tokens") or 0
                u["cache_write"] += usage.get("cache_creation_input_tokens") or 0
                u["cache_read"] += usage.get("cache_read_input_tokens") or 0
                u["output"] += usage["output_tokens"]
                # Prompt context per call (input + cache write + cache read), bucketed by size — the
                # autocompact-tuning gauge. Cache reads scale linearly with context, so the share of
                # volume in the top buckets is what fleet-launch's --autocompact default moves; it is
                # also the usage screen's "N% of your usage was at >150k context" number, measured
                # from our own transcripts instead of read off a UI.
                ctx = ((usage.get("input_tokens") or 0)
                       + (usage.get("cache_creation_input_tokens") or 0)
                       + (usage.get("cache_read_input_tokens") or 0))
                if ctx:
                    agg["ctx_volume"][
                        "ge400k" if ctx >= 400_000 else
                        "200_400k" if ctx >= 200_000 else
                        "150_200k" if ctx >= 150_000 else
                        "50_150k" if ctx >= 50_000 else "lt50k"] += ctx
                if agent_type != "main":
                    d_out += usage["output_tokens"]
                    if d_model is None:
                        d_model = model

        if agent_type != "main" and d_first_user is None and r.get("type") == "user":
            body = text_of(content)
            if body:
                d_first_user = body

        if r.get("type") == "user" and not r.get("isSidechain"):
            body = text_of(content)
            if LOOP_CMD.search(body) and LOOP_AUTO_ARGS.search(body):
                agg["loop_firings"] += 1
                if t and agent_type == "main":
                    agg["loop_starts"].append(t)
            if r.get("origin", {}).get("kind") == "human":
                agg["human_prompts"] += 1

        # The rewake gauge's transcript side (rewake_gauge): a turn OPENER as hooks/auto-rewake.sh's
        # turn_wakeup() defines one, and every record carrying a rendered rewake message — the
        # injection a rewake caused, which dates that rewake's window by identity rather than by
        # clock. A rewake's own injection arrives as origin.kind "task-notification", never "human",
        # so it folds into main-loop output everywhere else in this report and is counted only here.
        if agent_type == "main" and t and not r.get("isSidechain"):
            kind = r.get("type")
            if kind == "user":
                body = text_of(content)
            elif kind == "queue-operation":
                body = r.get("content") or ""
            else:
                body = ""
            if kind == "system" and r.get("subtype") == "scheduled_task_fire":
                agg["turn_openers"].append(t)
            elif kind == "user" and body:
                agg["turn_openers"].append(t)
                if r.get("origin", {}).get("kind") == "task-notification" \
                        and (INJECTED_STOP.search(body) or INJECTED_API in body):
                    agg["injected_turns"] += 1
            if body and "never fired" in body:
                agg["rewake_marks"].append((t, kind, r.get("operation"), body))

        if not isinstance(content, list):
            continue
        # visible_chars backs the thinking-share estimate: assistant-emitted text + tool inputs are
        # the visible part of output_tokens; the residual is thinking, whose text is never recorded.
        # Rows sharing a message id each carry DISTINCT blocks of it (verified on live transcripts),
        # so blocks are counted per row with no message-id dedup.
        emitted = r.get("type") == "assistant"
        for b in content:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "text":
                body = b.get("text", "")
                if emitted:
                    agg["visible_chars"][agent_type] += len(body)
                for _tag, issue in SHIPPED_TAG.findall(body):
                    agg["ship_tags"].add(issue)
                    # Earliest tag per issue — the RELEASED / DEFERRED-MERGE re-renders of one ship
                    # match the same pattern later. The fallback landing time for an id git has no
                    # commit for; git's committer date is the primary (git_merged), since 6 of the
                    # 2026-09-16 BFP fleet's 21 ships carried no tag in any transcript.
                    if t and (issue not in agg["ship_times"] or t < agg["ship_times"][issue]):
                        agg["ship_times"][issue] = t
                for issue in (AUTO_CONTINUE_SHIP.findall(body) if emitted else ()):
                    agg["ship_outcomes"].add(issue)
                    if t and (issue not in agg["ship_times"] or t < agg["ship_times"][issue]):
                        agg["ship_times"][issue] = t
                for issue in CANCELED_TAG.findall(body):
                    agg["cancel_tags"].add(issue)
                    if t:
                        agg["cancel_times"].append(t)
                if TERMINAL_TAG.search(body):
                    agg["terminal_tags"] += 1
                # A message that carries a hold line is a hold tick whatever else its prose mentions.
                if t and emitted and agent_type == "main" and not r.get("isSidechain"):
                    holds = HOLD_TICK.findall(body)
                    if holds:
                        waiting = BACKLOG_WAITING.findall(body)
                        agg["hold_ticks"].append((t, holds[-1], (bool(BACKLOG_EMPTY_TICK.search(body)),
                                                                 int(waiting[-1]) if waiting else None)))
                    elif OUTCOME_LINE.search(body):
                        agg["outcome_times"].append(t)
                        if NOPICK_TICK.search(body):
                            agg["nopick_ticks"].append(t)
                for kind in LIMIT_HIT.findall(body):
                    agg["limit_hits"][kind.lower()] += 1
                    if t and (agg["first_limit_hit"] is None or t < agg["first_limit_hit"][0]):
                        agg["first_limit_hit"] = (t, kind.lower())
                    if t:
                        agg["limit_hit_times"].append(t)
                if t:
                    for hh, mm, ampm, tzname in LIMIT_RESET.findall(body):
                        hour = int(hh) % 12 + (12 if ampm.lower() == "p" else 0)
                        agg["limit_resets"].append((t, tzname.strip(), hour, int(mm), None, None))
                    for mon, day, hh, mm, ampm, tzname in LIMIT_RESET_DATE.findall(body):
                        hour = int(hh) % 12 + (12 if ampm.lower() == "p" else 0)
                        agg["limit_resets"].append((t, tzname.strip(), hour, int(mm or 0),
                                                    MONTHS.get(mon.lower()), int(day)))
            elif b.get("type") == "tool_use":
                name = b.get("name", "")
                inp = b.get("input") or {}
                if emitted:
                    agg["visible_chars"][agent_type] += len(json.dumps(inp))
                pending[b.get("id")] = (t, name, inp)
                agg["tool_calls"] += 1
                # The second ship witness (see observed_ships). Main loop only: /finish runs inline there.
                if name == "Bash" and agent_type == "main" and not r.get("isSidechain"):
                    for issue in SHIP_CALL.findall(str(inp.get("command", ""))):
                        agg["ship_calls"].add(issue)
                        if t and (issue not in agg["ship_times"] or t < agg["ship_times"][issue]):
                            agg["ship_times"][issue] = t
                # A named dispatch is the slip /start Step 8 forbids ("never pass `name`"), and
                # folding names back into types (subagent_meta) erases its only trace from the token
                # table — so count it here, where the input is in hand. The name→type map is what
                # lets a named BUILT-IN type be attributed at all: the harness writes no
                # customAgentType for those. No second parse of the parent per subagent: measure()
                # folds parents first, so the map is complete before any subagent reads it.
                if name == "Agent" and inp.get("name"):
                    agg["named_dispatches"] += 1
                    agg["named_types"][inp["name"]] = inp.get("subagent_type") or "general-purpose"
                # Agent dispatches are censused at RESULT time, not here: the typed run_in_background
                # value records intent, and the parameter is feature-flagged — on a harness without it
                # a typed False is silently accepted and the dispatch backgrounds anyway. Only the tool
                # result discriminates what actually happened (an "Async agent launched successfully"
                # line vs the agent's report inline). Dispatches whose result never arrives fall back
                # to the typed value at end-of-transcript, below.
                # The pool-exhausted gauge's "held to the end" test reads both (main loop only — a
                # subagent arms no wakeups, and its dispatches are not this session's delegate waits).
                if name == "Agent" and agent_type == "main" and t \
                        and (agg["last_agent_dispatch"] is None or t > agg["last_agent_dispatch"]):
                    agg["last_agent_dispatch"] = t
                if name == "ScheduleWakeup":
                    agg["wakeups"] += 1
                    if t and agent_type == "main" and (agg["last_wakeup"] is None or t >= agg["last_wakeup"][0]):
                        agg["last_wakeup"] = (t, inp.get("noop") is True)
                    if inp.get("stop") is True:
                        agg["wakeup_stops"] += 1
                        if t:
                            agg["stop_times"].append(t)
                    elif t and agent_type == "main":
                        try:
                            agg["wakeup_arms"].append((t, float(inp.get("delaySeconds"))))
                        except (TypeError, ValueError):
                            pass
            elif b.get("type") == "tool_result":
                use = pending.pop(b.get("tool_use_id"), None)
                if not use:
                    continue
                t0, name, inp = use
                body = result_text(b)
                if name == "Agent":
                    bg = inp.get("run_in_background")
                    if b.get("is_error"):
                        _census_dispatch_typed(agg, bg)   # an errored dispatch never ran either way
                    elif "Async agent launched successfully" in body:
                        # Backgrounded in fact. A typed boolean False here means the harness ignored
                        # the parameter — the "ignored" bucket is the per-dispatch signal that this
                        # session ran on a harness without run_in_background.
                        agg["dispatch"]["ignored" if bg is False else "background"] += 1
                    else:
                        # The report came back inline: the dispatch genuinely blocked.
                        agg["dispatch"]["sync"] += 1
                if b.get("is_error") and (CLASSIFIER_UNAVAILABLE.search(body) or CLASSIFIER.search(body)):
                    # Only Bash carries a command; the other tools are named by their own key so the flag reads.
                    label = str(inp.get("command") or f"{name} {inp.get('file_path') or inp.get('description') or inp.get('subagent_type') or ''}".strip())[:160]
                    if CLASSIFIER_UNAVAILABLE.search(body):
                        agg["classifier_unavailable"].append((label, (t - t0).total_seconds() if t and t0 else None))
                    else:
                        agg["classifier_blocks"].append(label)
                if LINEAR_RATELIMITED.search(body):
                    agg["linear_ratelimited"] += 1
                if name == "Bash" and agent_type == "main" and not r.get("isSidechain") and t and t0 \
                        and inp.get("run_in_background") is not True:
                    took = (t - t0).total_seconds()
                    if took >= LONG_FOREGROUND_S:
                        agg["bash_long"] += 1
                        moved = BASH_TIMEOUT_MOVED.search(body)
                        # The duration guard keeps out a fast result that merely quotes the line (a Read of a transcript).
                        if moved and int(moved.group(1)) == BASH_TIMEOUT_CEILING_S and took >= BASH_TIMEOUT_CEILING_S - 5:
                            agg["bash_ceiling"] += 1
                if CENSUS and t:
                    at = t.timestamp()
                    i = bisect_left(CENSUS_KEYS, at - CENSUS_AFTER_S)
                    while i < len(CENSUS) and CENSUS[i][0] <= at + CENSUS_BEFORE_S:
                        if CENSUS[i][2].search(body):
                            agg["filing_witnesses"].append(
                                (CENSUS[i][1], t, name == "Bash" and bool(CREATE_CALL.search(str(inp.get("command", ""))))))
                        i += 1
                if name == "Bash" and agent_type == "main" and not r.get("isSidechain") \
                        and "finish-merge" in str(inp.get("command", "")):
                    for issue in NO_CODE_LINE.findall(body):
                        agg["no_code"].add(issue)
                if name == "Bash" and t and agent_type == "main" and not r.get("isSidechain") \
                        and "fleet-headroom" in str(inp.get("command", "")):
                    for m in HEADROOM_PROBE.finditer(body):
                        # fleet-headroom.sh answers `five_hour=none` with the reading's own source when the account reports
                        # no five_hour window (Claude Ultra, 2026-10-31): a reading, not a blind probe, so its own bucket.
                        # Before 2026-11-01 the same reading failed open as `source=none` with this phrase in its note.
                        span = m.group(0)
                        src = "unmetered" if "five_hour=none" in span or "carries no five_hour window" in span else m.group(2)
                        agg["headroom_probes"].append((t, m.group(1), src))
                    for kind, src in HEADROOM_PROBE_LEGACY.findall(body):
                        agg["headroom_probes"].append((t, kind, src))
                    for ok, src in HEADROOM_PROBE_JSON.findall(body):
                        agg["headroom_probes"].append((t, "PICK-OK" if ok == "true" else "THROTTLE", src))
                if t and t0:
                    secs = (t - t0).total_seconds()
                    if name == "Bash":
                        cmd = str(inp.get("command", ""))
                        if SLEEP_RE.search(cmd):
                            key = "blind" if is_blind_sleep(cmd) else "marker"
                            agg[f"sleep_{key}_s"] += secs
                            agg[f"sleep_{key}_n"] += 1
                    if secs >= GAP_MIN:
                        agg["gaps"].append((secs, name, str(inp.get("description") or inp.get("command") or "")[:90]))
    # Dispatches with no surviving result (session died, transcript truncated) census by typed
    # intent — the only evidence left.
    for (_t0, p_name, p_inp) in pending.values():
        if p_name == "Agent":
            _census_dispatch_typed(agg, p_inp.get("run_in_background"))
    agg["dangling"] += len(pending)
    activity.finish()
    if times:
        agg["first"] = min([agg["first"], min(times)]) if agg["first"] else min(times)
        agg["last"] = max([agg["last"], max(times)]) if agg["last"] else max(times)
    if agent_type != "main":
        # The issue id comes from the meta description when it names one, else the modal id in the
        # dispatch prompt (Counter ties keep the first-mentioned, which is the task's own issue in
        # every observed prompt shape — context sections cite other issues, but later and less often).
        m = V_ISSUE_ID.search(description)
        ids = [m.group(0)] if m else V_ISSUE_ID.findall(d_first_user or "")
        agg["dispatches"].append({
            "agent_type": agent_type, "description": description,
            "issue": Counter(ids).most_common(1)[0][0] if ids else None,
            "first": min(times) if times else None,
            "model": d_model, "output_tokens": d_out,
        })


def observed_ships(agg):
    """Ships the transcript testifies to, by any of three witnesses: the bare `SHIPPED-*: <ID>` line /finish Step 9
    prescribes, the `mark-ready-for-release.sh <ID>` call its merge path makes, or /auto's `AUTO-CONTINUE: <ID> shipped (…)`
    iteration line. The tag is prose and drifts (2026-10-04/05: 8 of 27 ships ended on it; the call matched all 27 and every
    ledger exactly), so the call is the primary witness — but a queued merge makes no call in the session (the drainer does),
    and on 2026-10-11 none of the three queued ships carried the bare tag either, so the outcome line is what covers them."""
    return agg["ship_tags"] | agg["ship_calls"] | agg["ship_outcomes"]


LEDGER_LISTS = ("shipped", "canceled", "skipped", "failed")


def normalize_ledger(state):
    """(state, normalized, dropped): the ledger with its four id lists reduced to bare id strings.

    skills/auto/SKILL.md documents `shipped`/`canceled`/`skipped`/`failed` as bare issue ids, but a session wrote its last ship
    as `{"issue": "BF-2531", "tag": "SHIPPED-MERGE", "at": …}` (b2bb1003, 2026-10-11) and every reader that put the entries in a
    set died with `TypeError: cannot use 'dict' as a set element`. An object entry becomes its `.issue`; an entry that is neither
    a string nor carries a string `.issue` is dropped. Both are counted so the Flags list can say the ledger was off-schema."""
    if not isinstance(state, dict):
        return state, 0, 0
    out, normalized, dropped = dict(state), 0, 0
    for key in LEDGER_LISTS:
        entries = state.get(key)
        if not isinstance(entries, list):
            continue
        ids = []
        for e in entries:
            if isinstance(e, str):
                ids.append(e)
            elif isinstance(e, dict) and isinstance(e.get("issue"), str) and e["issue"]:
                ids.append(e["issue"])
                normalized += 1
            else:
                dropped += 1
        out[key] = ids
    return out, normalized, dropped


def hold_gauge(agg, deadline):
    """Hours a session sat in PLANNED-HOLD / BLOCKED-HOLD, from the `AUTO-CONTINUE: no pick` ticks it emitted.

    A hold writes no ledger status, so neither the Pool exhausted gauge (keyed on the fleet's last ship) nor the drained-early
    flag (keyed on `drained`) can see one: two sessions held 10.1h and 10.9h of a 66-session-hour leg while a `backlog` sibling
    landed nine issues, and no gauge fired. An interval opens at the iteration that emitted the first tick of a run of ticks
    and closes where the next iteration begins after the run's last tick, once any other iteration-ending outcome line
    follows; an interval nothing closes runs to the session's last activity. Every interval is clipped at the fleet deadline,
    past which a quiet session is wound down rather than holding. Returns hours, tick count, ticks per kind, how many ticks said
    Backlog had nothing pickable either (the `backlog` fallback's own clause), whether the pool ran out, the most Backlog
    candidates any PLANNED-HOLD tick said were waiting behind the gate, and the intervals. The pool ran out when every PLANNED-HOLD
    tick that stated Backlog's state proved it dry — that clause, or a stated count of zero, which a session launched without
    `backlog` prints in its place — and at least one did. A tick whose note was abbreviated or paraphrased states neither, so it
    neither proves nor contradicts the drain: counting it against the proof fired the mixed-launch flag on two `backlog` sessions
    whose every stating tick said Backlog was dry (2026-11-25: 4 of 62 ticks, each in different words). A BLOCKED-HOLD tick is
    a by-design wait on a sibling's in-flight issue and prints neither, so it too neither proves nor contradicts the drain
    (2026-10-26: one such tick per session on an empty pool read as a mixed launch twice)."""
    ticks = sorted(agg["hold_ticks"], key=lambda tick: tick[0])
    events = sorted([(t, 0, None) for t in agg["outcome_times"]]
                    + [(t, 1, (kind, empty, waiting)) for t, kind, (empty, waiting) in ticks], key=lambda e: e[:2])
    # The firing, not `turn_openers`: mods/loop-boundary injects a user record right after every iteration ends, which would close
    # an interval seconds after its last tick instead of where the next iteration begins.
    openers = sorted(agg["loop_starts"])
    spans = []   # [start, end, [(tick time, kind)]]
    cur, prev_outcome = None, None
    for t, is_tick, kind in events:
        if is_tick:
            if cur is None:
                i = bisect_right(openers, t)
                start = openers[i - 1] if i and (prev_outcome is None or openers[i - 1] > prev_outcome) else t
                cur = [start, None, []]
            cur[2].append((t, *kind))
        else:
            prev_outcome = t
            if cur is not None:
                j = bisect_right(openers, cur[2][-1][0])
                cur[1] = openers[j] if j < len(openers) and openers[j] <= t else t
                spans.append(cur)
                cur = None
    if cur is not None:
        cur[1] = max(agg["last"] or cur[2][-1][0], cur[2][-1][0])
        spans.append(cur)
    intervals, kinds, n_ticks, n_empty, seconds = [], Counter(), 0, 0, 0.0
    planned_dry, planned_stating, waiting_max = 0, 0, None
    for start, end, span_ticks in spans:
        if deadline is not None:
            end = min(end, deadline)
        if end <= start:
            continue
        intervals.append((start, end))
        seconds += (end - start).total_seconds()
        for tick_t, kind, empty, waiting in span_ticks:
            if tick_t <= end:
                n_ticks += 1
                n_empty += empty
                kinds[kind] += 1
                if kind == "PLANNED-HOLD" and (empty or waiting is not None):
                    planned_stating += 1
                    planned_dry += empty or waiting == 0
                    if waiting is not None:
                        waiting_max = max(waiting_max or 0, waiting)
    return {"hours": seconds / 3600, "ticks": n_ticks, "backlog_empty_ticks": n_empty, "kinds": dict(kinds),
            "pool_ran_out": planned_stating > 0 and planned_dry == planned_stating, "backlog_waiting_max": waiting_max,
            "intervals": intervals}


def new_agg():
    return {
        "first": None, "last": None, "tool_calls": 0, "wakeups": 0, "wakeup_stops": 0,
        # (time, delaySeconds) per main-loop ScheduleWakeup that armed a wakeup rather than stopping the loop.
        "wakeup_arms": [],
        "loop_firings": 0, "human_prompts": 0, "terminal_tags": 0, "dangling": 0, "linear_ratelimited": 0,
        "api_errors": Counter(), "api_error_lanes": Counter(), "api_error_times": [],
        # Main-loop foreground Bash calls of LONG_FOREGROUND_S or more, and how many of them ran to the tool's timeout ceiling.
        "bash_long": 0, "bash_ceiling": 0,
        # (identifier, time, the result's own call was a create) per tool result naming an exported issue near its createdAt.
        "filing_witnesses": [],
        "dispatch": Counter(), "classifier_blocks": [], "classifier_unavailable": [], "gaps": [], "activity_times": [],
        "sleep_blind_s": 0.0, "sleep_blind_n": 0, "sleep_marker_s": 0.0, "sleep_marker_n": 0,
        "ship_tags": set(), "ship_outcomes": set(), "cancel_tags": set(), "subagents": 0,
        # Issues named by a main-loop `mark-ready-for-release.sh <ID>` call, and every fleet-headroom.sh
        # answer as (time, THROTTLE|PICK-OK, source) — main loop only for both.
        "ship_calls": set(), "headroom_probes": [],
        # Issues whose finish-merge.sh run printed NO-CODE: — shipped with no commit to find, by design.
        "no_code": set(),
        # issue -> earliest SHIPPED-tag time, and every CANCELED-tag time: the transcript side of
        # "when was this session last productive" (git's committer dates are the primary, see
        # git_merged). SKIPPED/FAILED carry no timestamped tag, so a post-ship skip reads as idle.
        "ship_times": {}, "cancel_times": [],
        # The main loop's last ScheduleWakeup as (time, noop) and its last Agent dispatch time: a
        # final `noop: true` wakeup with no dispatch after the last landing is a HOLD, which is how
        # the pool-exhausted gauge admits a session that died before it could write `drained`.
        "last_wakeup": None, "last_agent_dispatch": None,
        # Main-loop `AUTO-CONTINUE: no pick` hold ticks as (time, PLANNED-HOLD|BLOCKED-HOLD, Backlog empty too), the time of every other
        # iteration-ending outcome line, and each `/loop /auto` firing — the inputs to hold_gauge.
        "hold_ticks": [], "outcome_times": [], "loop_starts": [],
        # Untagged `AUTO-CONTINUE: no pick` tick times — outcome lines to hold_gauge, ticks to the no-pick gauge.
        "nopick_ticks": [],
        # name -> subagent_type from this session's own Agent tool_use inputs, and how many
        # dispatches carried a name at all.
        "named_types": {}, "named_dispatches": 0,
        # Turn-opening record times, records carrying a rendered rewake message as
        # (time, type, operation, text), and how many injected turns actually landed — see
        # rewake_gauge. Main-loop transcripts only: a subagent is never rewoken.
        "turn_openers": [], "rewake_marks": [], "injected_turns": 0,
        "limit_hits": Counter(), "first_limit_hit": None, "limit_resets": [],
        "limit_hit_times": [], "stop_times": [],
        # message id -> largest output_tokens credited so far (scan_transcript), and for subagent
        # messages only, whether any row carried stop_reason — the final-row coverage gauge.
        "tokens": Counter(), "seen_msg_ids": {}, "sub_msgs": {},
        # (epoch_seconds, output_tokens) per credited message — the time dimension the
        # (agent, model) Counter above throws away. Rolling-window burn needs it: the
        # account's rate limits meter a moving window, so a total tells you nothing about
        # whether a run ever approached one. See rolling_peak().
        "token_events": [],
        # (epoch, cache_read, total_billable) alongside token_events. Output tokens are what a fleet
        # gets SIZED on, and the 2026-08-06 run showed they are not what the 5h limit meters: it cut
        # the fleet off at 1.58M output, below the 2.12M a prior run had survived, while moving ~950x
        # that volume in cache reads. Recording both in the same window is what lets two runs settle
        # which quantity the limit actually tracks — reasoning about it settles nothing.
        "cache_events": [],
        "usage": {}, "visible_chars": Counter(), "ctx_volume": Counter(),
        # One record per subagent transcript (agentType, issue, start, model, output) — the
        # per-dispatch dimension the (agent, model) Counter throws away. The developer-lanes split
        # needs it: WHICH dispatches were implementation is invisible in aggregate.
        "dispatches": [],
    }


def rolling_peak(events, window_h):
    """Max output tokens credited inside any `window_h`-long sliding window, fleet-wide.

    Rate limits meter a MOVING window, so a run total says nothing about whether the fleet ever
    approached one — only this does. Events are pooled across sessions on purpose: the limit is
    account-level, so two concurrent sessions burn one budget.

    Returns (peak_tokens, window_start) — and that peak is a FLOOR on the real ceiling, never the
    ceiling itself. It reports what was survived, and every observation to date comes from runs
    that were never throttled hard enough to notice. Read it as "at least this much fits".
    """
    if not events:
        return 0, None
    ev = sorted(events)
    span = window_h * 3600.0
    total, lo, best = 0, 0, (0, None)
    for t, n in ev:
        total += n
        while ev[lo][0] < t - span:
            total -= ev[lo][1]
            lo += 1
        if total > best[0]:
            best = (total, datetime.fromtimestamp(ev[lo][0], timezone.utc))
    return best


def all_silences(agg, min_s=1800):
    """EVERY stretch this session spent emitting nothing at all, as [(start, end, seconds), ...].

    Distinct from agg["gaps"], which times a single tool_use against its tool_result and so only
    ever sees a SLOW CALL. A quota cutoff produces no call to be slow — the session stops emitting
    rows entirely — so it is invisible there and visible only as wall-clock silence. Measured over
    the union of the session's own rows and its subagents': a delegate working for 40 minutes while
    the parent waits is not an idle fleet.

    ALL of them, not the longest: an allowance that refills on a fixed period cuts a long fleet off
    once per period, and reporting only the worst hides every other cutoff — including the ones whose
    recovery WORKED, which are precisely the control that says whether the bad one was avoidable.
    Measured on the 2026-08-14 basefund fleet: cutoffs at 04:48 and 10:05 UTC (5h-spaced resets), and
    a longest-only detector saw only the second. The first was the informative one — all three sessions
    had a wakeup pending and resumed 1-8 min after reset, against 2h29m for the two that did not.
    """
    times = sorted(agg["activity_times"])
    out = []
    for a, b in zip(times, times[1:]):
        secs = (b - a).total_seconds()
        if secs >= min_s:
            out.append((a, b, secs))
    return out


def longest_silence(agg, min_s=1800):
    """The single longest silence, or None. Retained for callers wanting one representative stall."""
    sils = all_silences(agg, min_s)
    return max(sils, key=lambda s: s[2]) if sils else None


def reset_named_at(agg, when, grace_s=900):
    """The wall-clock reset the harness NAMED in the limit message nearest `when`, as a datetime.

    The limit text carries its own reset ("resets 5:10am (America/Chicago)"), which is the only way to
    separate the two costs a stall bundles together: the allowance's own duration, which nothing can
    avoid, and the RECOVERY LAG after it frees up, which is the avoidable part and the whole finding.
    Without it a 2h29m stall against a 4-minute wait reads the same as one against a 2h25m wait.

    Resolved against the limit hit's own date, taking the next occurrence of that clock time — resets
    are always ahead of the refusal that reports them, and the harness states no date.
    """
    hits = [h for h in agg.get("limit_resets", [])
            if abs((h[0] - when).total_seconds()) <= grace_s]
    if not hits:
        return None
    t, tzname, hh, mm, month, day = min(hits, key=lambda h: abs((h[0] - when).total_seconds()))
    try:
        from zoneinfo import ZoneInfo
        local = t.astimezone(ZoneInfo(tzname)) if tzname else t
    except Exception:
        local = t
    if month is not None:
        # Date-form reset (weekly limits): the date is explicit, only the year is inferred — the hit's
        # own year, rolled forward when that lands in the past (the Dec 31 -> Jan 1 wrap).
        cand = local.replace(month=month, day=day, hour=hh, minute=mm, second=0, microsecond=0)
        if cand < local - timedelta(hours=1):
            cand = cand.replace(year=cand.year + 1)
    else:
        cand = local.replace(hour=hh, minute=mm, second=0, microsecond=0)
        if cand <= local:
            cand += timedelta(days=1)
    return cand.astimezone(timezone.utc)


def trailing_at(token_events, cache_events, at, window_h=5):
    """Output / cache-read / total-billable credited in the `window_h` hours ENDING at `at` (datetime).

    The peak window and the CUTOFF window are different windows, and only the second bounds the
    allowance. Measured on the 2026-08-08 basefund fleet: the output peak sat in 03:20-08:20 UTC while
    the cutoff landed at 09:23, so the peak reported a burn the limit had already tolerated an hour
    earlier.

    COMPARE ONLY CUTOFFS OF THE SAME `limit_kind`, and check that field before reading anything into
    these numbers. A 5h window is the wrong instrument for a weekly cutoff, and the resulting
    coincidences are convincing: this function was first written after observing that trailing-5h
    total-billable agreed to 0.08% across the 2026-08-06 and 2026-08-08 basefund cutoffs (1,548,673,552
    against 1,547,413,211) where output differed 23% (1,597,508 against 1,301,178) — which looked like
    the meter had finally been identified. It was not. The transcripts name two DIFFERENT limits:
    2026-08-08 was `weekly`, and the 2026-08-07 04:47 UTC event compared against it was a per-`session`
    limit. Two unrelated ceilings agreeing to 0.08% is noise that survived three consistency checks.
    The 5h columns stay here because they are the right instrument once a genuine 5h-burst cutoff is
    observed; until then they are recorded, not interpreted.
    """
    lo = at.timestamp() - window_h * 3600
    hi = at.timestamp()
    return {
        "output_tokens": sum(n for t, n in token_events if lo <= t <= hi),
        "cache_read_tokens": sum(e[1] for e in cache_events if lo <= e[0] <= hi),
        "total_billable_tokens": sum(e[2] for e in cache_events if lo <= e[0] <= hi),
    }


def _ended_loop_by(agg, when, grace_s=120):
    """Did this session deliberately end its loop at or just before `when`?

    The grace window absorbs the tail a clean wind-down emits after its stop call — the final summary
    message lands a few seconds later, so the silence starts slightly after the stop rather than on it.
    """
    return any((when - st).total_seconds() >= -grace_s for st in agg["stop_times"])


def _scheduled_wait(agg, silence, lead_s=300, grace_s=180):
    """Is this silence a wakeup the session armed itself, ending on time?

    A held /auto session arms ScheduleWakeup(1800) at the end of each no-pick tick and goes dark until it fires, so its tick
    gaps sit just over the 1800s silence floor, and two held sessions on that cadence cluster as a stall group (2026-11-25:
    armed 07:34:01 and 07:35:01, fired 08:05:00 and 08:06:00, read as a recovered cutoff and a "size nothing" banner). The
    silence must open within `lead_s` of the arm — the turn's closing text and loop-boundary rows trail the call — and end by
    the armed delay plus `grace_s`: the scheduler fires on the minute, measured 59s past the delay on both sessions. A wait
    that ends later than that is the session failing to come back, which stays a stall candidate.
    """
    start, end, _ = silence
    return any(0 <= (start - armed).total_seconds() <= lead_s and (end - armed).total_seconds() <= delay + grace_s
               for armed, delay in agg["wakeup_arms"])


def _hit_limit_by(agg, when):
    """Had the harness already refused this session on an allowance by `when`?

    A limit hit outranks a stop call: a session can be throttled mid-turn and then wind down, and that
    is a stall with a tidy ending, not a voluntary exit.
    """
    fl = agg["first_limit_hit"]
    return bool(fl) and fl[0] <= when


def quota_stalls(sessions, cluster_s=120, min_silence_s=1800):
    """Sessions that stopped together — the allowance-exhaustion fingerprint, recovered or not.

    A fleet winding down on its deadline ends one session at a time, each emitting a terminal tag as
    its loop closes. An account-level cutoff stops every live session at once, mid-issue. Two shapes,
    and the earlier version of this function saw only the first:

      unrecovered — the sessions never come back, so the stall is their LAST activity and no terminal
        tag is ever written. Clustering last-activity times finds it.
      recovered — the allowance frees up hours later, the sessions wake, find the deadline passed and
        drain NORMALLY. They now carry terminal tags and their last activity is the tidy drain, so
        the unrecovered test rejects them and the stall vanishes from the report.

    The recovered shape is the common one, because a retro runs after the fleet has wound down — by
    which point a stall has usually resolved itself. Measured on the 2026-08-06 basefund fleet: three
    of four sessions stopped within 3 minutes of each other, resumed within 60 seconds of each other
    10.7h later, and drained cleanly; the unrecovered-only detector reported no stall at all while
    47% of the fleet's capacity had been lost.

    Cluster on BOTH timestamps a stall exposes, because which one is tight varies by run and the
    loose one alone finds nothing. Going quiet is not synchronized: a session keeps emitting rows
    until its own last in-flight delegate drains, so onset records when that session ran out of work
    to finish, not when the allowance bound. Resuming IS synchronized — the allowance frees at one
    wall-clock moment for the whole account. Measured on the 2026-08-08 basefund fleet, where all
    three sessions stalled: onset spread 56.2 min (consecutive deltas 3013s and 359s, so a
    120s onset-only rule grouped nothing and the run reported no stall while 26.1 session-hours were
    dead), against a resume spread of 2.1 min (deltas 19s and 107s, which groups cleanly). The
    2026-08-06 fleet was the reverse — tight on both — which is why onset-only survived that run.
    Single-linkage over the union of the two dimensions catches either shape and can only ever add
    to what onset-only found.
    """
    # An `unrecovered` mark means "stopped and never came back", which cannot be asserted about a
    # session whose last activity is minutes old — that is what a LIVE session looks like, and two of
    # them are always within cluster_s of each other, so they always form a group. The group is
    # visibly empty (0 lost hours, no limit_kind, no resume) but nothing keys on that, so it still
    # fires the CEILINGS banner that /fleet-launch sizes the next fleet against. Require the silence
    # to have lasted at least min_silence_s before calling it a stall, exactly as the recovered arm
    # already does via longest_silence().
    now = datetime.now(timezone.utc)
    marks = []
    for s in sessions:
        if not s["agg"]["last"]:
            continue
        # A silence that is the session's own armed wakeup, fired on time, is a hold tick's wait: dropped before the longest is
        # chosen, so a real stall elsewhere in a held session's run is still found.
        sils = [x for x in all_silences(s["agg"], min_silence_s) if not _scheduled_wait(s["agg"], x)]
        # Anchored stalls are found by the limit message, not by duration, so they need the unfiltered
        # gap list — 60s keeps out the ordinary tick without imposing a duration judgement.
        sils_any = all_silences(s["agg"], 60)
        # A silence that STARTS at a deliberate loop end is not a stall — an ended loop has no wakeup
        # pending, so going quiet is the contract, not a fault. Without this, such a session joins the
        # group on its resume time and its whole quiet stretch is billed as lost capacity. Measured on
        # the 2026-08-08 basefund fleet: ed644317 read the deadline with 18 minutes left, judged it too
        # little to ship an issue averaging 1.5-2.5h, emitted AUTO-HALTED and called
        # ScheduleWakeup(stop: true) — textbook wind-down — and its 9.3h of correct silence inflated the
        # group's lost total from 16.8 to 26.1 session-hours, making exemplary judgement look like a
        # 9.3h fault. The two genuinely-stalled siblings printed a harness limit message instead.
        sil = max(sils, key=lambda x: x[2]) if sils else None
        if sil and not _hit_limit_by(s["agg"], sil[0]) and _ended_loop_by(s["agg"], sil[0]):
            sil = None
        # Limit-ANCHORED stalls, in addition to the longest-silence one above. A duration threshold is
        # the wrong instrument for a cutoff whose allowance resets soon: on 2026-08-14 the 04:48 cutoff
        # produced 27-30 min silences — under the 30-min floor, and shorter than the same sessions'
        # ordinary delegate waits — so no duration rule could separate it from normal work. The limit
        # message can: a session that printed one and then went quiet is stalled by definition, however
        # briefly. Keeping that cutoff is what makes the expensive one interpretable, since it is the
        # control showing recovery worked when a wakeup happened to be pending.
        # Match the gap that STARTS at the refusal, never the one that ends there. An inclusive match on
        # both ends picks up the preceding gap too, which credits the stall to whatever the session was
        # last doing before it was refused — off by one whole gap, and in a sparse transcript that can be
        # hours. The grace absorbs the couple of rows a session emits after the message (a second
        # refusal, a turn_duration) before it truly goes dark.
        anchored = []
        for hit_t in s["agg"]["limit_hit_times"]:
            nxt = next((x for x in sils_any
                        if 0 <= (x[0] - hit_t).total_seconds() <= 300), None)
            if nxt and (sil is None or nxt[0] != sil[0]) and nxt not in anchored:
                anchored.append(nxt)
        for x in ([sil] if sil else []) + anchored:
            # The reset the harness named is what the wait SHOULD have been; anything past it is
            # recovery lag, and recovery lag is the only part a fix can reach.
            reset = reset_named_at(s["agg"], x[0])
            vs_reset = (x[1] - reset).total_seconds() if reset else None
            # Recovery lag is time idle AFTER the allowance freed, so it cannot be negative: a session
            # that resumed before the named reset (an operator switching accounts) had none, and the raw
            # signed gap rides along as resume_vs_reset_s.
            marks.append((x[0], s, {"kind": "recovered", "resumed": x[1], "seconds": x[2],
                                    "reset_at": reset, "resume_vs_reset_s": vs_reset,
                                    "recovery_lag_s": None if vs_reset is None else max(0.0, vs_reset),
                                    "resumed_before_reset": vs_reset is not None and vs_reset < 0}))
        if not sil and not anchored and (not s["agg"]["terminal_tags"]
                                         and (now - s["agg"]["last"]).total_seconds() >= min_silence_s):
            marks.append((s["agg"]["last"], s, {"kind": "unrecovered", "resumed": None, "seconds": None}))
    if len(marks) < 2:
        return []
    marks.sort(key=lambda m: m[0])
    parent = list(range(len(marks)))

    def find(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    def union(i, j):
        ri, rj = find(i), find(j)
        if ri != rj:
            parent[max(ri, rj)] = min(ri, rj)

    for key in (lambda m: m[0], lambda m: m[2]["resumed"]):
        pts = sorted((key(m), i) for i, m in enumerate(marks) if key(m) is not None)
        for (t0, i0), (t1, i1) in zip(pts, pts[1:]):
            if (t1 - t0).total_seconds() <= cluster_s:
                union(i0, i1)
    groups = {}
    for i, m in enumerate(marks):
        groups.setdefault(find(i), []).append(m)
    # Count DISTINCT SESSIONS, not marks. Now that every qualifying silence is marked, one session can
    # contribute several to a cluster; the fingerprint this function exists to find is "sessions stopped
    # TOGETHER", which one session's own two gaps do not evidence.
    return sorted((sorted(g, key=lambda m: m[0]) for g in groups.values()
                   if len({id(m[1]) for m in g}) >= 2),
                  key=lambda g: g[0][0])


def resolve_armed_at(line_at, clock):
    """The latest instant with clock time `clock` (HH:MM:SS) that is not after `line_at`.

    The hook logs `armed_at` with no date, and its registered timeout caps a wait at 4200s, so the
    arm is never more than one day back. Pasting the LINE's date on instead is wrong for every wait
    that crossed 00:00Z: on the 2026-09-19 fleet the shortcut placed 5 of 74 arms a day in the
    future, which empties the classification window and reads a spurious rewake as a save."""
    h, m, s = (int(x) for x in clock.split(":"))
    at = line_at.replace(hour=h, minute=m, second=s, microsecond=0)
    return at - timedelta(days=1) if at > line_at else at


def read_rewake_log():
    """Every `rewake` decision in hooks/auto-rewake.sh's log as (at, run_key, kind, line), or None
    when the log is absent — a fleet the hook never watched must read as unmeasured, not as a fleet
    it never woke."""
    try:
        raw = REWAKE_LOG.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    rows = []
    for line in raw.splitlines():
        m = REWAKE_LINE.match(line.strip())
        if m and ts(m.group(1)):
            rows.append((ts(m.group(1)), m.group(2), m.group(3), line.strip()))
    return rows


def rewake_gauge(agg, run_key, rows):
    """Split one session's `rewake kind=stop` decisions into the ones that revived a dead session
    and the ones that told a working session to run another iteration.

    A rewake is SPURIOUS when a turn opened between the arm the hook waited on and the injection the
    rewake itself produced. The opener definition is turn_wakeup()'s, not turns_since()'s any-record
    one: the hook only ever waits on an arm no opener follows at launch, so an opener after that arm
    can only have been written while it waited, and the arming turn's own trailing records — which a
    fixed slack after the arm would have to absorb — are not openers at all.

    The window CLOSES at the rewake's own injection, found by its rendered text rather than by a
    clock offset. The log line is stamped in whole seconds and the injection lands inside that same
    second (0.01-1.06s later across the 2026-09-19 fleet's 74 rewakes), so any whole-second bound
    counts the rewake's own turn as proof of health and reads every genuine save as spurious. The
    queue operation is preferred over the user record because a rewake whose injection was removed
    unread has no user record at all — 26 of those 74.

    `kind=api` rewakes are counted but not classified: the line carries no arm to anchor a window on.

    No token cost is reported here, deliberately. The figure is set by where an injected turn is said
    to END, and on that fleet the per-rewake reading ranged from 61k to 1.14M output tokens — a
    single number would be invented rather than measured."""
    out = {"stop": 0, "api": 0, "save": 0, "spurious": 0,
           "injected": agg["injected_turns"], "spurious_lines": []}
    first, last = agg["first"], agg["last"]
    if first is None or last is None:
        return out
    openers = sorted(agg["turn_openers"])
    marks = sorted(agg["rewake_marks"], key=lambda m: m[0])
    for at, key, kind, line in rows:
        if key != run_key or not first <= at <= last:
            continue
        if kind == "api":
            out["api"] += 1
            continue
        out["stop"] += 1
        armed_m, delay_m = REWAKE_ARMED.search(line), REWAKE_DELAY.search(line)
        # A stop line the hook always writes both fields on; one missing them is a damaged log line,
        # counted but classified as neither, so save + spurious falls visibly short of stop rather
        # than a guess landing in one of the two columns.
        if not (armed_m and delay_m):
            continue
        armed = resolve_armed_at(at, armed_m.group(1))
        needle = f"armed at {armed_m.group(1)}Z for {delay_m.group(1)}s never fired"
        cand = [m for m in marks if m[0] >= at - timedelta(seconds=1) and needle in m[3]]
        close = next((m[0] for m in cand if m[1] == "queue-operation" and m[2] == "enqueue"), None) \
            or next((m[0] for m in cand if m[1] == "user"), None) \
            or at + timedelta(seconds=1)
        if any(armed + timedelta(seconds=1) < t < close for t in openers):
            out["spurious"] += 1
            out["spurious_lines"].append(line)
        else:
            out["save"] += 1
    return out


def price_of(model):
    return PRICES.get(re.sub(r"-\d{8}$", "", re.sub(r"\[[^\]]*\]$", "", model or "")))


def est_cost(usage_by_key):
    """Dollar estimate for {(agent_type, model): usage Counter}; unmatched models come back named."""
    total, unpriced = 0.0, set()
    for (_typ, model), u in usage_by_key.items():
        p = price_of(model)
        if not p:
            unpriced.add(model)
            continue
        inp, out, cr = p
        total += (u["input"] * inp + u["cache_write"] * inp * CACHE_WRITE_X
                  + u["cache_read"] * cr + u["output"] * out) / 1e6
    return total, unpriced


def thinking_share(aggs, agent_type="main"):
    """Estimated fraction of the tier's output tokens spent thinking (see VISIBLE_CHARS_PER_TOKEN)."""
    out = sum(n for a in aggs for (typ, _m), n in a["tokens"].items() if typ == agent_type)
    if not out:
        return None
    visible = sum(a["visible_chars"][agent_type] for a in aggs) / VISIBLE_CHARS_PER_TOKEN
    return max(0.0, round(1 - visible / out, 2))


def ledger_rows(checkout, pattern):
    """Rows of the JSONL ledgers under tmp/ whose name matches `pattern`, oldest file first; [] when none.

    A linked worktree's tmp/ is read too: before 2026-10-10 the mods wrote under the session root, which is
    the worktree on a session resumed inside one, and /finish deletes it with the worktree — so this reaches
    only the ledgers of worktrees still open."""
    rows = []
    paths = sorted((checkout / "tmp").glob(pattern)) + sorted((checkout / ".claude" / "worktrees").glob(f"*/tmp/{pattern}"))
    for path in paths:
        try:
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    rows.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
        except OSError:
            continue
    return rows


LANES = ("judgment", "mechanical", "polling")


def _lane_cell():
    return {"requests": 0, "output_tokens": 0, "rewritten": 0}


def effort_lanes(checkout, run_key):
    """What mods/effort-phase recorded for a session: per lane, the main loop's requests, their output
    tokens, and how many were sent at an effort other than the one the engine had set; None without a
    ledger. The mod names the file by the full session id, which starts with the run key."""
    rows = [r for r in ledger_rows(checkout, f"effort-ledger-{run_key}*.jsonl") if r.get("event") == "step"]
    if not rows:
        return None
    lanes = {lane: _lane_cell() for lane in LANES}
    transitions = Counter()
    for r in rows:
        cell = lanes.setdefault(r.get("lane") or "judgment", _lane_cell())
        cell["requests"] += 1
        cell["output_tokens"] += int((r.get("usage") or {}).get("output_tokens") or 0)
        if r.get("effortOut") != r.get("effortIn"):
            cell["rewritten"] += 1
        transitions[f"{r.get('effortIn')}->{r.get('effortOut')}"] += 1
    return {"lanes": lanes, "transitions": dict(transitions.most_common())}


def spawn_policy_summary(checkout, run_key):
    """What mods/spawn-policy recorded for a session: decisions, how many it enforced, and the rules by
    kind (`model`, `sync`; `would:` prefixed when the mod only logged); None without a ledger."""
    rows = ledger_rows(checkout, f"spawn-policy-{run_key}*.jsonl")
    if not rows:
        return None
    rules = Counter()
    for r in rows:
        for rule in r.get("rules") or []:
            kind = rule.split(":")[0]
            rules[kind if r.get("enforced") else f"would:{kind}"] += 1
    return {"decisions": len(rows), "enforced": sum(1 for r in rows if r.get("enforced")),
            "rules": dict(rules.most_common())}


def fleet_effort_lanes(sessions):
    """The sessions' effort-lane ledgers summed, with the two headline shares; None when no session has one."""
    have = [s["effort_lanes"] for s in sessions if s.get("effort_lanes")]
    if not have:
        return None
    lanes = {lane: _lane_cell() for lane in LANES}
    transitions = Counter()
    for el in have:
        for lane, v in el["lanes"].items():
            cell = lanes.setdefault(lane, _lane_cell())
            for k in cell:
                cell[k] += v.get(k, 0)
        transitions.update(el["transitions"])
    requests = sum(v["requests"] for v in lanes.values())
    out = sum(v["output_tokens"] for v in lanes.values())
    return {
        "sessions_with_ledger": len(have),
        "lanes": lanes,
        "transitions": dict(transitions.most_common()),
        "rewritten_request_share": round(sum(v["rewritten"] for v in lanes.values()) / requests, 3) if requests else None,
        "non_judgment_token_share": round((out - lanes["judgment"]["output_tokens"]) / out, 3) if out else None,
    }


def fleet_spawn_policy(sessions):
    have = [s["spawn_policy"] for s in sessions if s.get("spawn_policy")]
    if not have:
        return None
    rules = Counter()
    for sp in have:
        rules.update(sp["rules"])
    return {"sessions_with_ledger": len(have), "decisions": sum(sp["decisions"] for sp in have),
            "enforced": sum(sp["enforced"] for sp in have), "rules": dict(rules.most_common())}


def boundary_compactions(checkout, run_key):
    """What mods/loop-boundary recorded for a session: the iteration-boundary compactions (count, tokens before
    and after, the path each took) and the loop wakeups it passed through by reason; None without a ledger."""
    rows = ledger_rows(checkout, f"loop-boundary-{run_key}*.jsonl")
    if not rows:
        return None
    boundaries = [r for r in rows if r.get("event") == "boundary"]
    passes = Counter(r.get("reason") or "unknown" for r in rows if r.get("event") == "pass")
    paths = Counter(r.get("path") or "unknown" for r in boundaries)
    before = [int(r["tokensBefore"]) for r in boundaries if isinstance(r.get("tokensBefore"), (int, float))]
    after = [int(r["tokensAfter"]) for r in boundaries if isinstance(r.get("tokensAfter"), (int, float))]
    return {"compactions": len(boundaries), "accepted": sum(1 for r in boundaries if r.get("accepted")),
            "tokens_before": sum(before), "tokens_before_n": len(before),
            "tokens_after": sum(after), "tokens_after_n": len(after),
            "paths": dict(paths.most_common()), "passes": dict(passes.most_common())}


def rate_limit_peaks(run_key):
    """The highest reading of each window in a session's mods/rate-limits history, with when it was taken and the account it
    metered (the row's `account`, absent before the mod recorded one), plus every five_hour reading with its resetsAt and the
    start of the 5h block it fell in (that resetsAt less five hours), and every reading as (time, account, carried a five_hour
    window); None without one."""
    peaks, five_hour, rows, n = {}, [], [], 0
    for p in sorted(RATE_LIMITS_DIR.glob(f"{run_key}*.jsonl")):
        try:
            lines = p.read_text(encoding="utf-8").splitlines()
        except OSError:
            continue
        for line in lines:
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                continue
            n += 1
            carried = False
            for w in row.get("windows") or []:
                kind, pct = w.get("kind"), w.get("percentUsed")
                if not isinstance(kind, str) or not isinstance(pct, (int, float)):
                    continue
                carried = carried or kind == "five_hour"
                if kind not in peaks or pct > peaks[kind]["percent"]:
                    peaks[kind] = {"percent": pct, "at": row.get("measured_at"), "account": row.get("account")}
                if kind == "five_hour":
                    reset = ts(w.get("resetsAt"))
                    five_hour.append({"percent": pct, "at": row.get("measured_at"), "account": row.get("account"),
                                      "resets_at": w.get("resetsAt"),
                                      "block_start": reset - timedelta(hours=5) if reset else None})
            rows.append((ts(row.get("measured_at")), row.get("account"), carried))
    return {"readings": n, "peaks": peaks, "five_hour": five_hour, "rows": rows} if n else None


def fleet_rate_limit_peaks(sessions, fleet_first):
    """Each window's highest reading across the sessions, with the session that saw it; None when no session kept a history.

    The five_hour peak counts only blocks that began at or after the fleet's first activity. The meter's 5h blocks are fixed, so
    a block already running at launch carries whatever was spent in it before: on 2026-10-13 a 90% reading taken at launch, in a
    block that reset 28 minutes later, read as the fleet's own and sized the window at one session, where the fleet's first whole
    block peaked at 72% with three. A higher reading from such a block is kept apart as `five_hour_inherited`.

    A five_hour reading counts only when the window is what its account reported through that block: the fleet's readings on
    the account inside the block must mostly carry it. An account with no 5-hour window (Claude Ultra) still shows one for a
    moment now and then — on 2026-11-13 four readings of 695, all 1% and all within two minutes, in a block whose other
    readings carried only seven_day — and one such reading read as the fleet's peak sized the window at 483 sessions. Those
    are kept apart as `five_hour_transient`."""
    have = [(s["run_key"], s["rate_limit_peaks"]) for s in sessions if s.get("rate_limit_peaks")]
    if not have:
        return None
    peaks = {}
    for key, rp in have:
        for kind, pk in rp["peaks"].items():
            if kind != "five_hour" and (kind not in peaks or pk["percent"] > peaks[kind]["percent"]):
                peaks[kind] = {**pk, "run_key": key}
    coverage = {}

    def block_coverage(block_start, account):
        if (block_start, account) not in coverage:
            end = block_start + timedelta(hours=5)
            in_block = [carried for _, rp in have for at, acct, carried in rp.get("rows") or ()
                        if at and acct == account and block_start <= at < end]
            coverage[(block_start, account)] = (sum(in_block), len(in_block))
        return coverage[(block_start, account)]

    owned = inherited = transient = None
    for key, rp in have:
        for r in rp.get("five_hour") or []:
            if r["block_start"]:
                with_window, in_block = block_coverage(r["block_start"], r.get("account"))
                if with_window * 2 < in_block:
                    if transient is None or r["percent"] > transient["percent"]:
                        transient = {"percent": r["percent"], "at": r["at"], "run_key": key, "account": r.get("account"),
                                     "readings": with_window, "of": in_block}
                    continue
            own = bool(fleet_first and r["block_start"] and r["block_start"] >= fleet_first)
            best = owned if own else inherited
            if best is None or r["percent"] > best["percent"]:
                rec = {"percent": r["percent"], "at": r["at"], "run_key": key, "account": r.get("account"),
                       "resets_at": r.get("resets_at")}
                if own:
                    owned = rec
                else:
                    inherited = rec
    if owned:
        peaks["five_hour"] = owned
    if inherited and owned and inherited["percent"] <= owned["percent"]:
        inherited = None
    return {"sessions_with_history": len(have), "readings": sum(rp["readings"] for _, rp in have), "peaks": peaks,
            "five_hour_inherited": inherited, "five_hour_transient": transient}


def project_label(run_key):
    """The project a session's transcript lives under: the encoded project dir's last path segment, a worktree's shown as its
    main checkout; None when no transcript is found."""
    for p in PROJ.glob(f"*/{run_key}*.jsonl"):
        name = p.parent.name.split("--claude-worktrees-")[0]
        return name.rsplit("-projects-", 1)[1] if "-projects-" in name else name.lstrip("-")
    return None


def meter_sessions_in_block(block_start, account, until, exclude):
    """Sessions outside `exclude` whose mods/rate-limits history read `account`'s five_hour meter inside the 5h block beginning
    at `block_start`, at or before `until`: the other sessions on the same meter when a reading was taken. The machine's other
    fleets and interactive sessions are here, and a fleet's own scope never admits them."""
    found = []
    for p in sorted(RATE_LIMITS_DIR.glob("*.jsonl")):
        key = p.stem[:8]
        if key in exclude or key in found:
            continue
        try:
            lines = p.read_text(encoding="utf-8").splitlines()
        except OSError:
            continue
        for line in lines:
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                continue
            at = ts(row.get("measured_at"))
            if not at or at > until or row.get("account") != account:
                continue
            resets = [ts(w.get("resetsAt")) for w in row.get("windows") or [] if w.get("kind") == "five_hour"]
            if any(r and r - timedelta(hours=5) == block_start for r in resets):
                found.append(key)
                break
    return found


def headroom_verdict(sessions, fleet_rl):
    """How many sessions a whole 5h block fits at this workload, from the peak five_hour reading. The block had run only part
    of its five hours when the reading was taken, and every session on that account's meter in the block spent into it — this
    fleet's active at the instant, plus any other session (another project's fleet, an interactive one) whose history read the
    same account in the same block before it — so the reading over those session-hours is the burn per session-hour, and a
    whole block fits 100 / (5 x that). Measured 2026-10-20: a 95% reading 2.4h into a block, with a 5-session basefund fleet
    on the same account, read as "4 sessions, exactly at capacity" when 9 were spending and the block was half run.
    None without a non-zero reading."""
    pk = (fleet_rl or {}).get("peaks", {}).get("five_hour")
    if not pk or not pk.get("percent"):
        return None
    at, reset = ts(pk.get("at")), ts(pk.get("resets_at"))
    block_start = reset - timedelta(hours=5) if reset else None
    elapsed_h = (at - block_start).total_seconds() / 3600 if at and block_start else None
    if not elapsed_h or elapsed_h <= 0:
        return None
    fleet_active = sum(1 for s in sessions if s["agg"]["first"] and s["agg"]["last"]
                       and s["agg"]["first"] <= at <= s["agg"]["last"]) or len(sessions)
    others = meter_sessions_in_block(block_start, pk.get("account"), at, {s["run_key"] for s in sessions})
    n = fleet_active + len(others)
    per_session_hour = pk["percent"] / (n * elapsed_h)
    fits = int(100 // (per_session_hour * 5))
    return {"at": pk.get("at"), "five_hour_pct": pk["percent"], "account": pk.get("account"),
            "block_elapsed_h": round(elapsed_h, 2), "sessions_active": n, "fleet_sessions_active": fleet_active,
            "other_sessions": [{"run_key": k, "project": project_label(k)} for k in others],
            "pct_per_session": round(pk["percent"] / n, 1), "pct_per_session_hour": round(per_session_hour, 2),
            "fits_sessions": fits, "more_sessions": fits - n}


def fleet_api_errors(sessions):
    """The fleet's refused API requests: count, the sessions that saw one, the kinds, the main-loop/subagent split and the
    window they fell in; None when no session saw one. One kind across most sessions inside one window is the API edge or the
    machine's network, never a session fault (2026-11-13: 37 `403 authentication_failed` Cloudflare challenge pages across
    10 of 12 sessions in 34 minutes, which every per-session column read clean on)."""
    kinds, lanes, times, saw = Counter(), Counter(), [], []
    for s in sessions:
        a = s["agg"]
        if a["api_errors"]:
            saw.append(s["run_key"])
            kinds.update(a["api_errors"])
            lanes.update(a["api_error_lanes"])
            times.extend(a["api_error_times"])
    if not kinds:
        return None
    return {"count": sum(kinds.values()), "sessions": saw, "by_kind": dict(kinds.most_common()),
            "main": lanes["main"], "subagent": lanes["subagent"],
            "first": min(times).strftime("%Y-%m-%dT%H:%M:%SZ") if times else None,
            "last": max(times).strftime("%Y-%m-%dT%H:%M:%SZ") if times else None}


def fleet_boundary_compactions(sessions, shipped_count):
    """The sessions' loop-boundary ledgers summed, with compactions per shipped issue; None when no session has one."""
    have = [s["boundary_compactions"] for s in sessions if s.get("boundary_compactions")]
    if not have:
        return None
    n = sum(b["compactions"] for b in have)
    paths, passes = Counter(), Counter()
    for b in have:
        paths.update(b["paths"])
        passes.update(b["passes"])
    before, before_n = sum(b["tokens_before"] for b in have), sum(b["tokens_before_n"] for b in have)
    after, after_n = sum(b["tokens_after"] for b in have), sum(b["tokens_after_n"] for b in have)
    return {"sessions_with_ledger": len(have), "compactions": n, "accepted": sum(b["accepted"] for b in have),
            "tokens_before": before, "tokens_after": after,
            "mean_before": round(before / before_n) if before_n else None,
            "mean_after": round(after / after_n) if after_n else None,
            "per_shipped": round(n / shipped_count, 2) if shipped_count else None,
            "paths": dict(paths.most_common()), "passes": dict(passes.most_common())}


def developer_lanes(sessions):
    """Split developer output by lane — pre-review implementation vs post-review fix batches — and
    name the tier that implemented each issue.

    The by-model token table cannot answer "what tier implements": /quality-review pins fix batches
    to sonnet-tier developer agents, so developer/sonnet dominates that table no matter what wrote
    the initial implementation. Measured on the 2026-08-09 basefund fleet, whose retro read that
    table as "72% of developer output ran on sonnet": 86% of the developer/sonnet row was fix
    batches, and 14 of 23 issues were implemented at the opus agent default — the impl-heavy origin
    mix sat on issues already implemented at the top tier, and the flag table routed it at developer
    model anyway. A dispatch lands in `impl` when it starts before the issue's first
    quality-reviewer dispatch anywhere in the fleet, in `fix` at or after.

    Returns (lanes, impl_models, runs_with_records): {lane: Counter(model -> output tokens)},
    {issue: sorted models that ran its implementation dispatches}, and the run keys with surviving
    subagent transcripts. An issue shipped by a run in that last set with no impl dispatch was
    implemented by the main loop directly; without surviving records that claim would be a guess, so
    callers report unknown instead.
    """
    review_start = {}
    for s in sessions:
        for d in s["agg"]["dispatches"]:
            if d["agent_type"] == "quality-reviewer" and d["issue"] and d["first"]:
                cur = review_start.get(d["issue"])
                review_start[d["issue"]] = min(cur, d["first"]) if cur else d["first"]
    lanes = {"impl": Counter(), "fix": Counter(), "unattributed": Counter()}
    impl_models = {}
    runs_with_records = set()
    for s in sessions:
        if s["agg"]["dispatches"]:
            runs_with_records.add(s["run_key"])
        for d in s["agg"]["dispatches"]:
            if d["agent_type"] != "developer":
                continue
            model = d["model"] or "?"
            if not d["issue"]:
                lanes["unattributed"][model] += d["output_tokens"]
                continue
            rs = review_start.get(d["issue"])
            lane = "impl" if not rs or (d["first"] and d["first"] < rs) else "fix"
            lanes[lane][model] += d["output_tokens"]
            if lane == "impl":
                impl_models.setdefault(d["issue"], set()).add(model)
    return lanes, {k: sorted(v) for k, v in impl_models.items()}, runs_with_records


def tier_short(model):
    for t in ("opus", "sonnet", "haiku", "fable"):
        if t in model:
            return t
    return model


CTX_BUCKETS = ("lt50k", "50_150k", "150_200k", "200_400k", "ge400k")
CTX_LABELS = {"lt50k": "<50k", "50_150k": "50-150k", "150_200k": "150-200k",
              "200_400k": "200-400k", "ge400k": ">=400k"}


def ctx_shares(vol):
    """(share of prompt volume at >=150k context, at >=200k, total volume) for one ctx_volume Counter."""
    total = sum(vol.values())
    if not total:
        return None, None, 0
    ge150 = sum(vol[b] for b in ("150_200k", "200_400k", "ge400k"))
    return ge150 / total, (vol["200_400k"] + vol["ge400k"]) / total, total


def linear_issue_index(paths):
    """({identifier: {created_at, creator}}, files actually read) from Linear issue exports.

    Accepts a raw GraphQL response ({data:{issues:{nodes:[...]}}}) or a bare node list — the shapes
    retro Step 3's queries produce. Earlier files win on conflicts, so the precise per-issue export
    (fleet-shipped-issues.json) is passed ahead of the created-in-window census."""
    idx, read = {}, []
    for p in paths:
        p = Path(p)
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        nodes = data if isinstance(data, list) else \
            ((((data.get("data") or {}).get("issues") or {}).get("nodes"))
             or data.get("nodes") or [])
        if not isinstance(nodes, list):
            continue
        read.append(str(p))
        for n in nodes:
            if isinstance(n, dict) and n.get("identifier"):
                creator = n.get("creator") or {}
                idx.setdefault(n["identifier"], {
                    "created_at": ts(n.get("createdAt")),
                    "creator": creator.get("displayName") or creator.get("name"),
                })
    return idx, read


def set_census(linear_idx):
    """Arm the transcript scan with the exported issues that carry a createdAt (scan_transcript's CENSUS)."""
    global CENSUS, CENSUS_KEYS
    CENSUS = sorted((rec["created_at"].timestamp(), ident, re.compile(r"\b" + re.escape(ident) + r"\b"))
                    for ident, rec in linear_idx.items() if rec.get("created_at"))
    CENSUS_KEYS = [c[0] for c in CENSUS]


def census_filings(sessions, linear_idx, census_path, shipped_count):
    """Which exported issues the fleet's sessions created: the retro's filing census attributed, and its reproduction ratio.

    The witness is the create call's own result: a tool result in one of the session's transcripts (a subagent's counts for its
    parent) naming the identifier as a whole word within CENSUS_BEFORE_S/CENSUS_AFTER_S of the issue's createdAt, whose paired
    call ran a create. The earliest one wins. A mention inside the window is not a filing: on the 2026-11-12 fleet a sibling's
    pool read named an issue 74s after another session created it, and the retro's own census query named two interactive
    filings within a minute, so a result with no create call behind it is listed as `named_only` and never counted. Every agent
    files under the operator's Linear login, so no Linear field separates these rows.

    Unmeasured, never zero, without a census export or with one written before the fleet's last record: the export outlives
    the retro that wrote it, so the first analyzer run of the next retro would otherwise read the previous fleet's census."""
    firsts = [s["agg"]["first"] for s in sessions if s["agg"]["first"]]
    lasts = [s["agg"]["last"] for s in sessions if s["agg"]["last"]]
    if census_path is None:
        return {"measured": False, "reason": "no created-in-window census export (retro Step 3 writes "
                                             "`tmp/fleet-linear-window.json`)"}
    if not firsts or not lasts:
        return {"measured": False, "reason": "no timestamped transcript to bound the fleet"}
    try:
        written = datetime.fromtimestamp(census_path.stat().st_mtime, timezone.utc)
    except OSError:
        return {"measured": False, "reason": f"`{census_path.name}` could not be read"}
    if written < max(lasts):
        return {"measured": False,
                "reason": f"`{census_path.name}` was written {written:%Y-%m-%d %H:%MZ}, before the fleet's last record "
                          f"({max(lasts):%Y-%m-%d %H:%MZ}) — an earlier retro's census; re-run once Step 3 has rewritten it"}
    witnesses = {}
    for s in sessions:
        for ident, t, by_create in s["agg"]["filing_witnesses"]:
            witnesses.setdefault(ident, []).append((t, s["run_key"], by_create))
    attributed, named_only, excluded = [], [], []
    for ident, rec in sorted(linear_idx.items(), key=lambda kv: (kv[1]["created_at"] or min(firsts), kv[0])):
        created = rec.get("created_at")
        if not created or created < min(firsts):
            continue
        seen = sorted(witnesses.get(ident, []))
        creates = [w for w in seen if w[2]]
        row = {"id": ident, "created_at": created.strftime("%Y-%m-%dT%H:%M:%SZ"), "creator": rec.get("creator")}
        if creates:
            attributed.append({**row, "filed_by": creates[0][1], "delta_s": round((creates[0][0] - created).total_seconds(), 1)})
        elif seen:
            named_only.append({**row, "named_by": seen[0][1], "delta_s": round((seen[0][0] - created).total_seconds(), 1)})
        else:
            excluded.append(row)
    operators = {a["creator"] for a in attributed if a["creator"]}
    for row in excluded + named_only:
        row["kind"] = "operator-login" if row["creator"] in operators else "other-creator"
    return {"measured": True, "reason": None, "source": census_path.name,
            "attributed": attributed, "named_only": named_only, "excluded": excluded,
            "by_session": dict(Counter(a["filed_by"] for a in attributed).most_common()),
            "census_filed_per_shipped": round(len(attributed) / shipped_count, 2) if shipped_count else None}


def kept_row_reason(stored, headline, launch_epoch):
    """Why a re-run must not replace `stored`, its own set's trend row, or None. A row written before the `reviews` count
    existed carries review figures but no count, so a non-null findings_per_review stands for at least one review."""
    try:
        at = datetime.strptime(stored.get("recorded_at") or "", "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        at = None
    if isinstance(launch_epoch, (int, float)) and at is not None and at.timestamp() < launch_epoch:
        return ("it was recorded before the current launch, and this run read that fleet through the newer launch's "
                "verdict filter and deadline")
    held = stored.get("reviews")
    if held is None:
        held = 1 if stored.get("findings_per_review") is not None else 0
    found = headline.get("reviews") or 0
    if found < held:
        return f"this run found {found} review verdict(s) where the stored row measured {held}"
    return None


def record_history(checkout, headline, record, allow_overlap=False, launch_epoch=None, rerecord=False):
    """Record `headline` in tmp/fleet-metrics-history.jsonl; return (rows, overlaps, kept) — the full history, the
    rows of a DIFFERENT session set that share a session with this one, and (stored row, reason) when a replace of
    this set's own row was refused.

    The whole point of this script's fixed schema is that runs can be diffed — and until this ledger
    existed the diff step was manual, so it never happened: the 2026-08-14 cost-per-issue regression
    climbed monotonically across five fleets' saved reports with nothing comparing them. Rows are
    keyed by the sorted session set, so re-running a retro over the same fleet (different flags,
    --json vs markdown) replaces its row instead of duplicating it. Only an IDENTICAL set replaces, and it
    replaces whatever else it overlaps — a row written under allow_overlap must not need the flag on every
    re-run. A set sharing no session with any row APPENDS, so a mis-scoped first run still leaves a junk row,
    and the corrected --sessions re-run is refused until that row is deleted by hand. A set sharing a session
    with a row of a DIFFERENT set is not written (allow_overlap forces it): a top-up launch carries running
    sessions into the next fleet's set, so their earlier hours and ships are already in the earlier fleet's row.
    2026-10-11: two carried sessions (5 ships, recorded in a 48.8h/8-ship row) were re-counted inside a
    96.6h/37-ship set. `record=False` (the --all sweep: an all-time pool is not a fleet, and one row of it
    would dwarf the trend; --no-record) still returns the stored history so the trend renders, and reports no overlap.
    The identical-set replace is refused, keeping the stored row, when kept_row_reason names a reason (`rerecord`
    forces it): parse_verdicts drops every verdict older than the CURRENT launch and /reap-tmp ages verdict files
    out, so re-running an older fleet rebuilds its row without its reviews. 2026-10-28: re-running the 2026-10-19
    fleet nulled four review columns and zeroed filed_per_shipped."""
    path = checkout / "tmp" / "fleet-metrics-history.jsonl"
    rows = []
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    except OSError:
        pass
    mine = headline["session_set"]
    overlaps, kept = [], None
    stored = next((r for r in rows if r.get("session_set") == mine), None)
    if record and stored is not None and not rerecord:
        reason = kept_row_reason(stored, headline, launch_epoch)
        if reason:
            kept, record = (stored, reason), False
    if record and stored is None:
        keys = {k for k in mine.split(",") if k}
        overlaps = [r for r in rows if keys & set((r.get("session_set") or "").split(","))]
        if overlaps and not allow_overlap:
            record = False
    if record:
        rows = [r for r in rows if r.get("session_set") != mine]
        rows.append(headline)
    rows.sort(key=lambda r: r.get("fleet_start") or "")
    if record:
        try:
            path.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in rows), encoding="utf-8")
        except OSError as e:
            print(f"WARN: could not write {path}: {e}", file=sys.stderr)
    return rows, overlaps, kept


def parse_verdicts(checkout, cutoff, launch_epoch=None, until=None):
    """One row per quality-review verdict file in the window: the review-churn half of the retro.
    Counts are self-reported by the review pipeline — the audit record, not independent ground truth.

    launch_epoch drops verdicts written by a PRIOR fleet. The caller's issue attribution does not make it
    redundant: without the gate a prior run's verdict either lands on the not-this-fleet line or, for an
    issue this fleet canceled or re-picked, counts in this fleet's churn as its own."""
    rows = []
    for p in sorted((checkout / "tmp").glob("quality-review-verdict-*.md")):
        mtime = datetime.fromtimestamp(p.stat().st_mtime, timezone.utc)
        if cutoff and mtime < cutoff:
            continue
        if isinstance(launch_epoch, (int, float)) and int(p.stat().st_mtime) <= launch_epoch:
            continue
        if until and mtime > until:
            continue
        try:
            text = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        m = V_RESOLVED.search(text)
        resolved = int(m.group(1)) if m and m.group(1).isdigit() else 0
        block = V_RESOLVED_BLOCK.search(text)
        blob = block.group(0) if block else ""
        sev = tag_counts(V_SEVERITY, blob, lambda m: SEV_SHORT.get(m.group(1), m.group(1)))
        m = V_FILED_LINE.search(text)
        # An `(existing …)` id was appended to, not created, so it leaves with its annotation. Every other
        # parenthetical names OTHER issues — `(sub-issues of TT-9)`, `(collision edge to TT-8 not
        # wired)` — so ids are extracted only from the unparenthesized remainder.
        filed = [] if not m or m.group(1).strip().lower().startswith("none") \
            else V_ISSUE_ID.findall(re.sub(r"\([^)]*\)", " ", V_EXISTING_ID.sub(" ", m.group(1))))
        # A free-form body (Verdict: present, schema lines absent) parses as 0 findings, which is
        # indistinguishable from a quiet review — 4 of the 2026-08-03 fleet's verdicts were composed
        # off-schema and silently deflated the totals. Name the missing fields so the flag can fire.
        missing = [name for name, rx in (("Findings resolved", V_RESOLVED), ("Cycles", V_CYCLES))
                   if not rx.search(text)]
        rows.append({
            "issue": p.stem.replace("quality-review-verdict-", "").upper(),
            "path": str(p),
            "mtime": mtime,
            "verdict": (V_VERDICT.search(text) or [None, "?"])[1],
            "cycles": int(V_CYCLES.search(text).group(1)) if V_CYCLES.search(text) else None,
            "resolved": resolved,
            "sev": sev,
            "sev_tags_in_file": len(V_SEVERITY.findall(text)),
            "origin": tag_counts(V_ORIGIN, blob, lambda m: m.group(1)),
            "filed": filed,
            "missing_fields": missing,
            "edges_recorded": bool(V_EDGES_LINE.search(text)),
        })
    return rows


def git_merged(checkout, issues):
    """Which shipped issues have a commit in history, which have a merge commit, and when each landed.
    A shipped issue with no commit is the loud case; merge-commit-absent alone is usually just a
    fast-forward. `landed_at` is the latest committer date over the commits the grep finds — a
    `Merge <ID>` commit, or a fast-forward whose only commit is `<ID>: …` — and is the primary source
    for when a session was last productive: transcript SHIPPED tags covered 15 of the 2026-09-16 BFP
    fleet's 21 ships, and the tag-only idle tail read 13.6h where git read 10.4h. `landing` carries the SHAs
    tests_per_shipped diffs: the merge commit(s), else the fast-forward commit(s) whose subject names the ID."""
    out = {}
    for issue in sorted(issues):
        landed_at = None
        try:
            lines = subprocess.run(
                ["git", "-C", str(checkout), "log", "--format=%H%x09%cI%x09%s", "--all", f"--grep={issue}"],
                capture_output=True, text=True, encoding="utf-8", timeout=30,
            ).stdout.splitlines()
        except (subprocess.SubprocessError, OSError):
            lines = []
        subjects = []
        merge_shas, ff_shas = [], []
        for line in lines:
            sha, _, rest = line.partition("\t")
            when, _, subject = rest.partition("\t")
            subjects.append(subject)
            stamp = ts(when)
            if stamp and (landed_at is None or stamp > landed_at):
                landed_at = stamp
            if is_merge_subject(issue, subject):
                merge_shas.append(sha)
            elif re.search(rf"\b{issue}\b", subject):
                ff_shas.append(sha)
        commits = "\n".join(subjects)
        out[issue] = {
            "landed_at": landed_at,
            "commit": bool(re.search(rf"\b{issue}\b", commits)),
            # Two landing shapes, and the flag must accept both or it fires on every ship of the
            # other one: `/finish merge` writes `Merge <ID>`, while `/finish pr` lands through
            # GitHub as `Merge pull request #N from <owner>/<branch>` — where the issue id appears
            # only inside the branch name, lowercased. Measured 2026-08-20: three PR-flow ships,
            # three false flags, each cleared by a hand `gh pr view`.
            "merge": bool(merge_shas),
            "landing": ("merge", merge_shas) if merge_shas else ("ff", ff_shas) if ff_shas else None,
        }
    return out


def is_merge_subject(issue, subject):
    return bool(re.search(rf"Merge {issue}\b", subject)
                or re.search(rf"Merge pull request #\d+ from \S*{issue.lower()}\b", subject))


SPEC_FILE = re.compile(r"(?:^|/)spec/(?:.+/)?[^/]+_spec\.rb$")
VITEST_FILE = re.compile(r"\.test\.[cm]?[jt]sx?$")
STORY_FILE = re.compile(r"\.stories\.tsx?$")
# `\b` after the keyword is what keeps `it_behaves_like` out: a declaration count, so shared-example expansion is not counted.
SPEC_DECL = re.compile(r"[+-]\s*(?:it|specify|example|scenario)\b")
# `it(`/`test(` with any modifier chain (`it.each(rows)(`, `test.concurrent(`); a chain naming skip or todo declares no test.
VITEST_DECL = re.compile(r"[+-]\s*(?:it|test)(?P<mods>(?:\.\w+(?:\([^()]*\))?)*)\(")
STORY_DECL = re.compile(r"[+-]export const \w+")
DIFF_FLAGS = ["--no-color", "--no-ext-diff", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", "-U0"]


def count_declarations(diff_text):
    """(rspec examples, vitest tests, story exports) net of removals over a unified diff, from files that can declare them,
    plus the gross `+` lines of every hunk in every file."""
    rspec = vitest = story = inserted = 0
    kind, in_hunk = None, False
    for line in diff_text.splitlines():
        if line.startswith("diff --git "):
            m = re.match(r"diff --git a/(.+) b/\1$", line)
            path = m.group(1) if m else ""
            kind = ("rspec" if SPEC_FILE.search(path) else "vitest" if VITEST_FILE.search(path)
                    else "story" if STORY_FILE.search(path) else None)
            in_hunk = False
        elif line.startswith("@@"):
            in_hunk = True
        elif in_hunk and line.startswith("+"):
            inserted += 1
        if in_hunk and kind and line.startswith(("+", "-")):
            sign = 1 if line[0] == "+" else -1
            if kind == "rspec" and SPEC_DECL.match(line):
                rspec += sign
            elif kind == "vitest":
                m = VITEST_DECL.match(line)
                if m and not re.search(r"\.(?:skip|todo)\b", m.group("mods")):
                    vitest += sign
            elif kind == "story" and STORY_DECL.match(line):
                story += sign
    return rspec, vitest, story, inserted


def landed_declarations(checkout, landing):
    """Net (rspec examples, vitest tests, story exports) and gross inserted lines one landing added, or None when it cannot be measured. A merge
    commit's change is its diff against the first parent (the branch merged INTO); fast-forward commits each stand alone."""
    if not landing or not landing[1]:
        return None
    kind, shas = landing
    rspec = vitest = story = inserted = 0
    for sha in shas:
        cmd = ["diff", *DIFF_FLAGS, f"{sha}^1", sha] if kind == "merge" else ["show", "--format=", *DIFF_FLAGS, sha]
        try:
            proc = subprocess.run(["git", "-C", str(checkout), "-c", "core.quotepath=off", *cmd],
                                  capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60)
        except (subprocess.SubprocessError, OSError):
            return None
        if proc.returncode != 0:
            return None
        r, vt, st, ins = count_declarations(proc.stdout)
        rspec += r
        vitest += vt
        story += st
        inserted += ins
    return rspec, vitest, story, inserted


def tests_per_shipped(checkout, merged, shipped):
    """Net test declarations the fleet's landed ships added, per measured ship, and per thousand gross inserted lines of the
    same diffs. A static count over each ship's landed diff because the baseline cache holds only trees a session measured,
    while every ship leaves a diff. The per-ship figures move with issue size; `tests_per_kloc` is the size-normalized one."""
    rspec = vitest = story = inserted = measured = 0
    for issue in sorted(shipped):
        counts = landed_declarations(checkout, (merged.get(issue) or {}).get("landing"))
        if counts is None:
            continue
        measured += 1
        rspec += counts[0]
        vitest += counts[1]
        story += counts[2]
        inserted += counts[3]
    return {
        "rspec_examples_net": rspec,
        "vitest_tests_net": vitest,
        "story_exports_net": story,
        "measured_ships": measured,
        "unmeasured_ships": len(shipped) - measured,
        "rspec_examples_per_shipped": round(rspec / measured, 1) if measured else None,
        "vitest_tests_per_shipped": round(vitest / measured, 1) if measured else None,
        "story_exports_per_shipped": round(story / measured, 1) if measured else None,
        "inserted_lines_gross": inserted,
        "inserted_lines_per_shipped": round(inserted / measured) if measured else None,
        "tests_per_kloc": round((rspec + vitest + story) / (inserted / 1000), 1) if measured and inserted else None,
    }


def signed_one(v):
    """One decimal with an explicit sign; `-` for an unavailable value. The `+ 0.0` turns -0.0 into 0.0."""
    return f"{v + 0.0:+.1f}" if v is not None else "-"


def session_alive(pid, recorded_start):
    """Whether a ledger's recorded pid still names the process that wrote it.

    A live pid alone is not evidence — pid reuse reads a dead session as running — so the process
    start time must match what the ledger recorded. Mirrors fleet-status.sh's session_alive, including
    the whitespace normalization (`ps` pads single-digit days). In a fleet this pid is the fleet ROOT,
    shared by every session, so a True here means "the fleet is still up", not "this session is": that
    is exactly the suppression the killed-mid-loop flag wants — a retro run after the fleet exits gets
    False and flags normally, while one run mid-fleet stays quiet instead of calling every running
    session dead."""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if os.name == "nt":
        # No usable liveness probe on Windows: CPython maps os.kill(pid, non-CTRL-signal) to
        # TerminateProcess, so os.kill(pid, 0) would try to KILL the pid rather than test it, and the
        # ledger's pid (an MSYS pid written by the bash /auto flow) is not in the Windows pid namespace
        # tasklist reads, nor does MSYS `ps` offer `-o lstart`. Liveness is therefore unknowable here, so
        # return the conservative False the killed-mid-loop flag already wants for a post-fleet retro. A
        # session measured mid-fleet is over-reported as "ended without an outcome" — an accepted Windows
        # limitation, cosmetic in a read-only retro, mirroring wt-owner.sh's OWNER_ALIVE=unknown (PR #9).
        return False
    try:
        os.kill(pid, 0)
    except PermissionError:
        pass  # exists, owned by another user
    except (OSError, OverflowError):
        return False
    try:
        out = subprocess.run(["ps", "-p", str(pid), "-o", "lstart="],
                             capture_output=True, text=True, encoding="utf-8", timeout=10).stdout
    except (subprocess.SubprocessError, OSError):
        return False
    actual = " ".join(out.split())
    return bool(actual) and actual == " ".join(str(recorded_start or "").split())


MARKER_NAME_RE = re.compile(r"^fleet-deadline-(.+?)(?:\.(\d+))?\.json$")


def fleet_markers(checkout):
    """Every marker — tmp/fleet-deadline-<slug>.json, or tmp/fleet-deadline-<slug>.<launch_epoch>.json — as (path, slug,
    archived_epoch, data): one per fleet (lib/fleet-markers.sh), a live marker carrying no epoch suffix and an archived
    one being an ended run a later launch of the same slug displaced. Newest launch first; an unreadable marker reads
    as {}."""
    out = []
    for p in sorted((checkout / "tmp").glob("fleet-deadline-*.json")):
        m = MARKER_NAME_RE.match(p.name)
        if not m:
            continue
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            data = {}
        if not isinstance(data, dict):
            data = {}
        out.append((p, m.group(1), int(m.group(2)) if m.group(2) else None, data))
    out.sort(key=lambda t: t[3].get("launch_epoch") if isinstance(t[3].get("launch_epoch"), (int, float)) else 0,
             reverse=True)
    return out


def marker_history_rows(checkout):
    rows = []
    try:
        for line in (checkout / "tmp" / "fleet-metrics-history.jsonl").read_text(encoding="utf-8").splitlines():
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(r, dict):
                rows.append(r)
    except OSError:
        pass
    return rows


def marker_retrod(data, rows):
    """True when a history row names one of the marker's sessions — ids may be recorded as prefixes on either side,
    the same test lib/fleet-markers.sh's fleet_marker_retrod makes — or when the marker names no session at all.
    `session_set` is the comma-joined string the history writer records; iterating it unsplit matched single characters,
    so one shared hex digit read every fleet as retro'd (2026-11-01: three epic fleets never measured)."""
    keys = [str(k).strip() for k in (data.get("fleet_sessions") or []) if str(k).strip()]
    if not keys:
        return True
    for r in rows:
        for h in str(r.get("session_set") or "").split(","):
            h = h.strip()
            if h and any(k.startswith(h) or h.startswith(k) for k in keys):
                return True
    return False


def marker_line(path, slug, epoch, data, retrod):
    def when(v):
        return datetime.fromtimestamp(v, timezone.utc).strftime("%Y-%m-%d %H:%MZ") if isinstance(v, (int, float)) else "?"
    le, dl = data.get("launch_epoch"), data.get("deadline_epoch")
    state = "stopped" if data.get("stopped") else (f"deadline {when(dl)}" if isinstance(dl, (int, float)) else "no deadline")
    kind = f"archived run  --fleet {slug}@{epoch}" if epoch else f"live          --fleet {slug}"
    n = len(data.get("fleet_sessions") or [])
    return (f"  {slug:<14} launched {when(le):<18} {state:<28} {n:>2} session(s)  "
            f"{'retro-d' if retrod else 'NOT retro-d':<11}  {kind}  [{path.name}]")


def resolve_marker(checkout, args, req_keys, explicit_window):
    """The marker this run measures: (path, data, how) or (None, {}, None) when no marker applies.

    One marker per fleet means the retro has to say which fleet it measures. --fleet names it (a live one by slug, an
    archived run by slug@launch_epoch). --sessions picks the marker sharing the most keys, else a lone marker that
    records no set; a set no marker shares measures with no marker at all, so no launch filter and no deadline. A
    window flag takes the newest live marker for its launch_epoch and deadline. A bare run with ONE marker measures
    it, as before; with several it measures the one fleet /fleet-retro has not yet recorded (fleet-metrics-history.jsonl
    shares no session with it), and when that is not one fleet it lists them and exits 2 — the operator chooses with
    --fleet (adding --no-record to compare an already-recorded fleet) rather than the script guessing."""
    markers = fleet_markers(checkout)
    if args.fleet:
        slug, _, ep = args.fleet.partition("@")
        slug = slug.lower()
        want = [m for m in markers if m[1] == slug and ((not ep and m[2] is None) or (ep.isdigit() and m[2] == int(ep)))]
        if not want:
            print(f"ERROR: no marker for --fleet {args.fleet} under {checkout / 'tmp'}. Recorded fleets:", file=sys.stderr)
            rows = marker_history_rows(checkout)
            for m in markers:
                print(marker_line(*m, marker_retrod(m[3], rows)), file=sys.stderr)
            sys.exit(2)
        return want[0][0], want[0][3], f"--fleet {args.fleet}"
    if not markers:
        return None, {}, None
    if req_keys:
        best = max(markers, key=lambda m: len({str(k) for k in (m[3].get("fleet_sessions") or [])} & req_keys))
        best_set = {str(k) for k in (best[3].get("fleet_sessions") or [])}
        # A lone marker serves a hand-typed set only when it records no set of its own (it predates fleet_sessions).
        # One recording a disjoint set is another run's, and its launch_epoch would drop the named ledgers as a prior fleet's.
        if best_set & req_keys or (len(markers) == 1 and not best_set):
            return best[0], best[3], None
        return None, {}, None
    if explicit_window:
        live = [m for m in markers if m[2] is None]
        pick = live[0] if live else markers[0]
        return pick[0], pick[3], None
    if len(markers) == 1:
        return markers[0][0], markers[0][3], "recorded"
    rows = marker_history_rows(checkout)
    cands = [m for m in markers if m[3].get("fleet_sessions") and not marker_retrod(m[3], rows)]
    if len(cands) == 1:
        return cands[0][0], cands[0][3], "recorded"
    head = ("Several un-retro'd fleets here" if cands
            else "Every recorded fleet here is already in tmp/fleet-metrics-history.jsonl")
    print(f"{head} — name one with --fleet <slug>[@<launch_epoch>] (add --no-record to compare an already-recorded "
          f"fleet), or scope with --sessions:", file=sys.stderr)
    for m in (cands or markers):
        print(marker_line(*m, marker_retrod(m[3], rows)), file=sys.stderr)
    sys.exit(2)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--checkout", default=".")
    ap.add_argument("--fleet",
                    help="Which fleet to measure, by marker: <slug> for a running fleet's tmp/fleet-deadline-<slug>.json "
                         "(team, or the lowercased epic id), <slug>@<launch_epoch> for an archived run. Several fleets "
                         "run side by side in one checkout; --list-fleets shows them.")
    ap.add_argument("--list-fleets", action="store_true",
                    help="List every fleet marker under tmp/ — slug, launch, deadline, sessions, whether the history "
                         "already has its row — and exit.")
    ap.add_argument("--hours", type=float, default=None,
                    help="Window in hours (36 when nothing else scopes the run — see --sessions)")
    ap.add_argument("--since")
    ap.add_argument("--until",
                    help="ISO date/datetime (UTC); exclude sessions whose activity starts after it. "
                         "With --since, scopes to exactly one fleet when another starts inside the "
                         "window.")
    ap.add_argument("--sessions",
                    help="Comma-separated run keys (e.g. 7d1f4d17,40a56675,9c0e0a3b). Overrides "
                         "every window flag. With no scope flag at all, the set the launch recorded "
                         "in the fleet's marker (fleet_sessions) is used — see --fleet for which marker.")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--allow-partial", action="store_true",
                    help="Persist a trend row even when --sessions excluded a ledger-less session "
                         "active in the same window. Reading a partial measurement is fine; this is "
                         "the opt-in to WRITE one into the cross-run ledger.")
    ap.add_argument("--allow-overlap", action="store_true",
                    help="Persist a trend row even when its session set shares a session with an "
                         "existing row of a different set (a top-up carried that session out of an "
                         "already-recorded fleet, so its earlier hours and ships are counted twice).")
    ap.add_argument("--no-record", action="store_true",
                    help="Measure and report without writing the cross-run trend ledger: the comparison run over "
                         "an older fleet, whose row this run could only rebuild from what survives.")
    ap.add_argument("--rerecord", action="store_true",
                    help="Replace this set's trend row even when it was recorded before the current launch or "
                         "measured more reviews than this run finds.")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--linear-issues", nargs="*", default=None,
                    help="Linear issue export(s) — a GraphQL response or bare node list with "
                         "identifier/createdAt/creator — joined against the shipped set for the "
                         "provenance split")
    args = ap.parse_args()

    checkout = Path(args.checkout).resolve()
    try:
        checkout = Path(subprocess.run(
            ["git", "-C", str(checkout), "rev-parse", "--show-toplevel"],
            capture_output=True, text=True, encoding="utf-8", timeout=15, check=True).stdout.strip())
    except (subprocess.SubprocessError, OSError):
        pass

    if args.list_fleets:
        rows = marker_history_rows(checkout)
        markers = fleet_markers(checkout)
        if not markers:
            print(f"No fleet marker under {checkout / 'tmp'} (tmp/fleet-deadline-<slug>.json).")
            return 0
        print(f"Fleet markers under {checkout / 'tmp'} (a launch expires a fleet once the history has its row):")
        for m in markers:
            print(marker_line(*m, marker_retrod(m[3], rows)))
        return 0

    # A fleet is a session set, not a time range. Precedence: an explicit --sessions set; an explicit
    # window (--since/--until/--hours/--all); the set the launch recorded in the fleet's marker
    # (resolve_marker says which marker that is); the default window. A window scopes by WHEN, never
    # by membership — a targeted `/auto <ID>` run writes a ledger of the same shape, and measured
    # 2026-08-29 a bare --since read 21, then 11, then 26 sessions against real fleets of 3 and 5 — so
    # the recorded set is the default whenever the launch wrote one (every /fleet-launch since 2026-08-29).
    req_keys = {k.strip() for k in args.sessions.split(",") if k.strip()} if args.sessions else None
    scope = "--sessions" if req_keys else None
    explicit_window = bool(args.since or args.until or args.all or args.hours is not None)
    marker_path, marker_data, _marker_how = resolve_marker(checkout, args, req_keys, explicit_window)
    if req_keys is None and not explicit_window:
        recorded = marker_data.get("fleet_sessions")
        if isinstance(recorded, list) and recorded:
            req_keys = {str(k).strip() for k in recorded if str(k).strip()}
            scope = f"fleet_sessions from tmp/{marker_path.name} ({len(req_keys)})"
    if args.hours is None:
        args.hours = 36.0
    if scope is None:
        scope = "--all" if args.all else (f"--since {args.since}" if args.since else f"--hours {args.hours:g}")

    if req_keys or args.all:
        cutoff = None
    elif args.since:
        cutoff = datetime.fromisoformat(args.since).replace(tzinfo=timezone.utc)
    else:
        cutoff = datetime.now(timezone.utc) - timedelta(hours=args.hours)
    until = datetime.fromisoformat(args.until).replace(tzinfo=timezone.utc) \
        if args.until and not req_keys else None

    # A ledger whose last write lands at or before launch_epoch belongs to a PRIOR fleet: fleet-launch
    # stamps that epoch as it dispatches, so such a session had not started when the write happened.
    # The tie is the trap — measured 2026-08-21, a prior session's ledger matched launch_epoch to the
    # second and rode a whole retro as a fleet member, inflating shipped 5→7, session-hours 7.4→12.0,
    # and severity/origin mixes with a run nobody was measuring. Mirrors fleet-status.sh's -le.
    launch_epoch = marker_data.get("launch_epoch")

    dirs = [d for d in PROJ.glob(transcript_dir_glob(checkout)) if d.is_dir()]

    states = []
    prior_run_keys = set()
    single_excluded = []
    for p in sorted((checkout / "tmp").glob("auto-state-*.json")):
        if req_keys is not None and p.stem.replace("auto-state-", "") not in req_keys:
            continue
        mtime = datetime.fromtimestamp(p.stat().st_mtime, timezone.utc)
        if cutoff and mtime < cutoff:
            continue
        # int() the mtime: launch_epoch is whole seconds while st_mtime carries a fraction, so a raw
        # `<=` lets a same-second ledger through on the sub-second remainder (…573.448 > …573) and the
        # filter silently does nothing. fleet-status.sh compares `stat -f %m`, which truncates already.
        if isinstance(launch_epoch, (int, float)) and int(p.stat().st_mtime) <= launch_epoch:
            prior_run_keys.add(p.stem.replace("auto-state-", ""))
            continue
        try:
            st = json.loads(p.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            continue
        # A single-run ledger (a targeted or one-shot /auto) is not a fleet member. Stamped by /auto
        # since 2026-08-29; an older ledger is classified from its transcript's opening turn. An
        # explicitly named key is measured whatever its mode — the operator asked.
        if req_keys is None:
            key = p.stem.replace("auto-state-", "")
            mode = st.get("mode") if isinstance(st, dict) else None
            if mode not in ("loop", "single"):
                mode = next((auto_session_mode(t) for d in dirs for t in sorted(d.glob(f"{key}*.jsonl"))
                             if "subagents" not in t.parts), None)
            if mode == "single":
                single_excluded.append(key)
                continue
        states.append((p, st, mtime))

    linear_paths = [Path(p) for p in args.linear_issues] if args.linear_issues else \
        [checkout / "tmp" / "fleet-shipped-issues.json", checkout / "tmp" / "fleet-linear-window.json"]
    linear_idx, linear_read = linear_issue_index(linear_paths)
    set_census(linear_idx)

    def measure(run_key, state, mtime, ledger_missing=False):
        state, ledger_normalized, ledger_dropped = normalize_ledger(state)
        agg = new_agg()
        transcripts = []
        for d in dirs:
            transcripts += list(d.glob(f"{run_key}*.jsonl"))
            transcripts += list(d.glob(f"{run_key}*/subagents/*.jsonl"))
        # Parents before every subagent, across dirs: a named subagent's type is resolved through the
        # name→type map the parent scan builds (subagent_meta), so the parent must be folded first.
        transcripts.sort(key=lambda p: "subagents" in p.parts)
        for tpath in transcripts:
            # tpath.parts, not `"/subagents/" in str(tpath)` — str() uses the OS separator, so the substring
            # check silently fails on Windows backslash paths and every delegate transcript is misfiled as main.
            if "subagents" in tpath.parts:
                agg["subagents"] += 1
                scan_transcript(tpath, agg, *subagent_meta(tpath, agg["named_types"]))
            else:
                scan_transcript(tpath, agg)
        return {"run_key": run_key, "state": state, "state_mtime": mtime,
                "ledger_missing": ledger_missing,
                "ledger_offschema": {"normalized": ledger_normalized, "dropped": ledger_dropped},
                "transcripts": len(transcripts), "agg": agg,
                "effort_lanes": effort_lanes(checkout, run_key),
                "spawn_policy": spawn_policy_summary(checkout, run_key),
                "boundary_compactions": boundary_compactions(checkout, run_key),
                "rate_limit_peaks": rate_limit_peaks(run_key)}

    # Second discovery pass: an /auto session whose ledger no longer exists. See auto_session_mode —
    # a deleted state file must surface as a flagged session, never as a fleet that was one session
    # smaller than it really was. Keyed on the transcript stem's leading segment, which is what
    # /auto uses for <runKey>.
    ledgerless = []
    # Ledger-less sessions that --sessions filtered OUT. Not an error — the operator scoped the run —
    # but a silent one, and the headline it produces is appended to the cross-run trend ledger as fact.
    # The harm is unexercised rather than measured: the one 2026-08-25 candidate turned out to be the
    # operator's own interactive session, correctly excluded on both counts (out of span, and not an
    # /auto run). That near-miss is why the span bound and the auto_session_mode probe both gate this —
    # without them the warning fired on 18 sessions from earlier fleets, every exclusion correct.
    excluded_ledgerless = {}
    state_keys = {p.stem.replace("auto-state-", "") for p, _, _ in states}
    # Seed with the prior-run keys too, or this pass re-adopts every ledger the launch_epoch filter just
    # dropped: its adopt-the-real-ledger branch below reads the same state file straight back off disk,
    # so filtering pass 1 alone silently changes nothing.
    seen_keys = set(state_keys) | prior_run_keys
    for d in dirs:
        for tpath in sorted(d.glob("*.jsonl")):
            run_key = tpath.stem.split("-")[0]
            if run_key in seen_keys:
                continue
            excluded_by_req = req_keys is not None and run_key not in req_keys
            mtime = datetime.fromtimestamp(tpath.stat().st_mtime, timezone.utc)
            if cutoff and mtime < cutoff:
                continue
            # An explicitly requested key skips the probe — the operator named it. An EXCLUDED key
            # was never vouched for, so it takes the probe like an undirected one.
            if req_keys is None or excluded_by_req:
                mode = auto_session_mode(tpath)
                if mode is None:
                    continue
                # A single run (targeted or one-shot /auto) is not a fleet member — the undirected
                # route through which 13 of the 21 extras entered the 2026-08-29 retro.
                if mode == "single":
                    if req_keys is None:
                        single_excluded.append(run_key)
                    seen_keys.add(run_key)
                    continue
            if excluded_by_req:
                # A session with a ledger on disk was excluded deliberately and is fully recoverable
                # by re-running with a wider scope; only a LEDGER-LESS one vanishes without trace.
                if not (checkout / "tmp" / f"auto-state-{run_key}.json").exists():
                    excluded_ledgerless.setdefault(run_key, mtime)
                continue
            seen_keys.add(run_key)
            # A ledger that merely sorted out of the window in pass 1 is NOT a missing ledger. The two
            # passes filter on different mtimes — pass 1 on the state file's, this one on the transcript's
            # — so a session that worked in-window while its ledger last changed before the cutoff lands
            # here with the file still sitting on disk. Flagging it fires "ran without a surviving ledger",
            # which the retro reads as a real fault (/auto Step 4 never ran) and which costs a chase every
            # run: on the 2026-08-06 fleet it fired 6 times, more than every genuine fault that run
            # combined. Adopt the real ledger instead of guessing — recorded-vs-observed then still works,
            # so a genuine unrecorded ship is still caught.
            spath = checkout / "tmp" / f"auto-state-{run_key}.json"
            try:
                states.append((spath, json.loads(spath.read_text(encoding="utf-8")),
                               datetime.fromtimestamp(spath.stat().st_mtime, timezone.utc)))
                continue
            except (json.JSONDecodeError, OSError):
                pass
            ledgerless.append((run_key, mtime))

    # A requested key with nothing on disk is a hard error, never a silent drop — a silently
    # smaller set is exactly the mislabeled-fleet failure --sessions exists to fix.
    if req_keys is not None:
        missing = sorted(req_keys - seen_keys)
        if missing:
            print(f"--sessions: no auto-state file or transcript found for: {', '.join(missing)}",
                  file=sys.stderr)
            return 1

    if not states and not ledgerless:
        print(f"No auto-state files or /auto transcripts under {checkout}/tmp matching the window. "
              f"Try --hours/--since/--until/--all, or --sessions <run-keys>.", file=sys.stderr)
        return 1

    sessions = []
    for path, state, mtime in states:
        sessions.append(measure(path.stem.replace("auto-state-", ""), state, mtime))
    for run_key, mtime in ledgerless:
        sessions.append(measure(run_key, {}, mtime, ledger_missing=True))
    sessions.sort(key=lambda s: s["agg"]["first"] or datetime.max.replace(tzinfo=timezone.utc))

    # A file mtime is not activity: transcript trailing metadata (ai-title/agent-name rows) can touch
    # a long-finished session's file days later, and the adoption pass above then pools that session
    # into this fleet's totals (2026-08-13: a run whose last message was Aug 10 05:56 UTC entered an
    # Aug 13 retro through an Aug 13 00:58 metadata touch — 25 shipped reported for a fleet that
    # shipped 19, 49.8 session-hours for 36.9). The window means activity, so gate on the measured
    # last message timestamp — and report who was dropped rather than shrinking the fleet silently.
    # Sessions with no measurable activity (agg.last is None) are kept: absence of transcripts is a
    # fault to surface, not staleness.
    excluded_stale = []
    if cutoff or until:
        kept = []
        for s in sessions:
            if cutoff and s["agg"]["last"] is not None and s["agg"]["last"] < cutoff:
                excluded_stale.append({"run_key": s["run_key"],
                                       "end_epoch": s["agg"]["last"].timestamp(),
                                       "ended": f"{s['agg']['last']:%Y-%m-%dT%H:%M:%SZ}"})
            # --until means "started after the window": a later fleet's session, measured by its
            # own first activity — a state-file or transcript mtime is a last-write, not a start.
            elif until and s["agg"]["first"] is not None and s["agg"]["first"] > until:
                excluded_stale.append({"run_key": s["run_key"],
                                       "end_epoch": s["agg"]["first"].timestamp(),
                                       "started": f"{s['agg']['first']:%Y-%m-%dT%H:%M:%SZ}"})
            else:
                kept.append(s)
        sessions = kept
    if not sessions:
        print(f"All matched sessions fell outside the window "
              f"({', '.join(e['run_key'] for e in excluded_stale)}). "
              f"Try --hours/--since/--until/--all, or --sessions <run-keys>.",
              file=sys.stderr)
        return 1

    rewake_rows = read_rewake_log()
    rewakes = {s["run_key"]: rewake_gauge(s["agg"], s["run_key"], rewake_rows)
               for s in sessions} if rewake_rows is not None else {}
    rewake_tot = {k: sum(r[k] for r in rewakes.values())
                  for k in ("stop", "api", "save", "spurious", "injected")} \
        if rewake_rows is not None else None

    all_shipped = set()
    issue_run = {}
    for s in sessions:
        shipped = set(s["state"].get("shipped") or []) | observed_ships(s["agg"])
        all_shipped |= shipped
        for issue in shipped:
            issue_run.setdefault(issue, s["run_key"])
    merged = git_merged(checkout, all_shipped)

    # The fleet deadline, when the marker survived (fleet-stop moves a future deadline to the stop time and
    # leaves a passed one alone; a launch without a duration never wrote one). Read once for every consumer: the stall clipping below, the
    # pool-exhausted gauge and the early-drain flag.
    fleet_deadline_dt = None
    if isinstance(marker_data.get("deadline_epoch"), (int, float)):
        fleet_deadline_dt = datetime.fromtimestamp(marker_data["deadline_epoch"], tz=timezone.utc)

    # When each session's ships landed: git's committer date where a commit carries the id, else the
    # earliest SHIPPED tag. Both capacity detectors below key on this — the ledger's shipped[]
    # survives compaction but carries no times, and the tags alone missed 6 of 21 ships on the
    # 2026-09-16 BFP fleet.
    landings = {}
    for s in sessions:
        times = {}
        for issue in set(s["state"].get("shipped") or []) | observed_ships(s["agg"]):
            when = merged.get(issue, {}).get("landed_at") or s["agg"]["ship_times"].get(issue)
            if when:
                times[issue] = when
        landings[s["run_key"]] = times

    # Pool exhausted: the whole fleet idling on an empty or GATED certified pool after its last ship.
    # Per deadline-drained session, the tail from its last productive moment (a landing or a canceled
    # attempt — a cancel after the last ship is work, not idling; skips and failures carry no
    # timestamp) to the deadline; a session that shipped nothing idled from its first pick. A deadline
    # drain proves the session was alive and polling the pool right through the deadline, so its whole
    # tail is pool idle. `halted` and ledger-less sessions are excluded. Measured 2026-09-16: three
    # sessions held 4.1h, 3.3h and 3.0h on a keeper-gated Planned column (10.4 session-hours, 28% of
    # the fleet) while every per-session row read clean and Flags said None.
    #
    # An Agent dispatch after that moment moves it: a hold tick dispatches none, so the session was
    # working an issue that then failed or parked, and the tail starts at its last dispatch. Measured
    # 2026-11-13: a session picked an issue five minutes after its last landing and worked it past
    # the deadline to a `needs decision` park, and the 1.9h from that landing to the deadline was the
    # fleet's whole idle tail.
    def last_productive_of(s):
        times = list(landings[s["run_key"]].values()) + s["agg"]["cancel_times"]
        if times:
            return max(times), False
        if s["agg"]["first"]:
            return s["agg"]["first"], True
        return None, False

    idle_tails = {}   # run_key -> (idle hours, idled from its first pick)
    if fleet_deadline_dt is not None:
        for s in sessions:
            if s["state"].get("status") != "drained" or "deadline" not in (s["state"].get("reason") or ""):
                continue
            last_productive, from_first = last_productive_of(s)
            if last_productive is None:
                continue
            dispatched = s["agg"].get("last_agent_dispatch")
            if dispatched and dispatched > last_productive:
                last_productive, from_first = dispatched, False
            idle_tails[s["run_key"]] = (
                max(0.0, (fleet_deadline_dt - last_productive).total_seconds() / 3600), from_first)

    # HELD TO THE END: a session that was holding on the pool and then DIED before the deadline gate
    # could write `drained`. PLANNED-HOLD and BLOCKED-HOLD never write `drained`, by design, so a
    # holding session that is killed, reaped or loses a wakeup used to fall out of this gauge — and
    # the gauge went blank on exactly the runs a gated pool dominates. Measured 2026-09-19: all three
    # ledgers read `active`, no Pool exhausted line printed and idle% was `-`, while the fleet shipped
    # nothing in its last 24.8 of 36 session-hours. The test is STRUCTURAL, never prose: the kill
    # flag's own condition (an `active` ledger, wakeups armed, no stop-wakeup, no terminal tag, not
    # alive), the fleet deadline passed, the FINAL wakeup `noop: true` (a hold tick), and no Agent
    # dispatch after the last productive moment — a noop wakeup is also what a session arms while it
    # waits on review delegates, and that is work in flight, not a hold. Not the wakeup's reason
    # text, and not an `AUTO-CONTINUE: no pick` tag: on that run no session emitted the tag in its
    # final iteration, and the three final reasons shared no token.
    #
    # The tail is SPLIT at the last turn. Last productive moment -> last turn is pool idle and joins
    # the gauge. Last turn -> deadline is FORFEITED: a dead session's evidence says nothing about the
    # pool after its last turn (one session's final hold named an issue that a sibling released 26
    # minutes later — a chained pool, not an empty one), so those hours are a session fault, printed
    # on the kill flag and never counted as pool idle. Clipping at the last turn is also what keeps
    # the share under 100%: its denominator is the summed transcript span, and an unclipped tail on
    # that run would have printed 149%.
    forfeited = {}    # run_key -> hours from its last turn to the deadline, every kill-shaped session
    held_tails = {}   # run_key -> (held hours, idled from its first pick); a subset of `forfeited`
    if fleet_deadline_dt is not None and fleet_deadline_dt <= datetime.now(timezone.utc):
        for s in sessions:
            st, a = s["state"], s["agg"]
            if not (st.get("status") == "active" and a["wakeups"] > 0 and a["wakeup_stops"] == 0
                    and a["terminal_tags"] == 0 and a["last"]) \
                    or session_alive(st.get("pid"), st.get("pidStart")):
                continue
            last_turn = min(a["last"], fleet_deadline_dt)
            forfeited[s["run_key"]] = max(0.0, (fleet_deadline_dt - last_turn).total_seconds() / 3600)
            last_productive, from_first = last_productive_of(s)
            final_wakeup = a.get("last_wakeup")
            if last_productive is None or not (final_wakeup and final_wakeup[1]):
                continue
            if a.get("last_agent_dispatch") and a["last_agent_dispatch"] > last_productive:
                continue
            held_tails[s["run_key"]] = (
                max(0.0, (last_turn - last_productive).total_seconds() / 3600), from_first)

    # Keyed on the FLEET-WIDE last productive moment, not on the smallest tail: a held session's
    # clipped tail can be minutes long (0.3h on that run) and would otherwise suppress the line.
    to_deadline = [h for h, _ in idle_tails.values()] + [held_tails[k][0] + forfeited[k] for k in held_tails]
    pool_exhausted_h = round(min(to_deadline), 1) if to_deadline else None
    idle_tail_session_hours = round(sum(h for h, _ in idle_tails.values())
                                    + sum(h for h, _ in held_tails.values()), 1) if to_deadline else None
    forfeited_session_hours = round(sum(forfeited.values()), 1) if forfeited else None

    # Headroom throttle: session-hours parked by /auto's fleet headroom gate (fleet-headroom.sh). A THROTTLE
    # answer parks the session until its next probe — or its last turn, when none follows — so parked time
    # is the sum of those intervals, per session and fleet-wide, with the reading source each probe named.
    # The gauge the 2026-10-04/05 run lacked: 12 of 39 probes said THROTTLE against the token-sum probe's
    # 1,500,000 default (its calibration file had vanished a week earlier), 6.2 session-hours sat parked with
    # 146 issues pickable, and the 2.5h of it after the last ships rode the idle-tail gauge (idle%) as an empty
    # pool. Reported BESIDE that gauge, never folded into it: idle% keeps its meaning and the overlap is printed.
    throttle = {}
    for s in sessions:
        probes = sorted(s["agg"]["headroom_probes"], key=lambda pr: pr[0])
        intervals = []
        for i, (pt, kind, _src) in enumerate(probes):
            if kind != "THROTTLE":
                continue
            end = probes[i + 1][0] if i + 1 < len(probes) else s["agg"]["last"]
            if end and end > pt:
                intervals.append((pt, end))
        in_tail = 0.0
        if fleet_deadline_dt is not None and (s["run_key"] in idle_tails or s["run_key"] in held_tails):
            tail_lo, _ = last_productive_of(s)
            for lo, hi in intervals:
                a_, b_ = max(lo, tail_lo), min(hi, fleet_deadline_dt)
                if b_ > a_:
                    in_tail += (b_ - a_).total_seconds() / 3600
        throttle[s["run_key"]] = {
            "probes": len(probes),
            "throttled": sum(1 for pr in probes if pr[1] == "THROTTLE"),
            "parked_h": round(sum((hi - lo).total_seconds() for lo, hi in intervals) / 3600, 2),
            "parked_in_idle_tail_h": round(in_tail, 2),
            "sources": dict(Counter(src for _, _, src in probes)),
        }
    throttle_parked_h = round(sum(v["parked_h"] for v in throttle.values()), 1)
    throttle_in_tail_h = round(sum(v["parked_in_idle_tail_h"] for v in throttle.values()), 1)
    throttle_probes = sum(v["probes"] for v in throttle.values())
    throttle_throttled = sum(v["throttled"] for v in throttle.values())
    throttle_sources = Counter()
    for v in throttle.values():
        throttle_sources.update(v["sources"])

    # Mid-run holds: PLANNED-HOLD / BLOCKED-HOLD hours per session (hold_gauge). Reported BESIDE idle% like the throttle gauge,
    # never folded into it: idle% keys on the fleet's last ship and a hold writes no ledger status, so a session held for ten
    # hours while a sibling kept shipping was invisible to it. The part of a hold past a session's last productive moment is in
    # both numbers, and `in_idle_tail_h` is how much.
    holds = {}
    for s in sessions:
        g = hold_gauge(s["agg"], fleet_deadline_dt)
        in_tail = 0.0
        if fleet_deadline_dt is not None and (s["run_key"] in idle_tails or s["run_key"] in held_tails):
            tail_lo, _ = last_productive_of(s)
            for lo, hi in g["intervals"]:
                a_, b_ = max(lo, tail_lo), min(hi, fleet_deadline_dt)
                if b_ > a_:
                    in_tail += (b_ - a_).total_seconds() / 3600
        g["in_idle_tail_h"] = in_tail
        holds[s["run_key"]] = g
    # The no-pick gauge: hold_gauge's intervals over EVERY no-pick tick. An untagged tick is an outcome line to the hold gauge above,
    # so `held` keeps its meaning and this is its superset; the difference is no-pick time no hold tag names.
    nopicks = {}
    for s in sessions:
        a = s["agg"]
        untagged = set(a["nopick_ticks"])
        g = hold_gauge({"hold_ticks": a["hold_ticks"] + [(t, "UNTAGGED", (False, None)) for t in a["nopick_ticks"]],
                        "outcome_times": [t for t in a["outcome_times"] if t not in untagged],
                        "loop_starts": a["loop_starts"], "last": a["last"]}, fleet_deadline_dt)
        g["untagged_ticks"] = g["kinds"].get("UNTAGGED", 0)
        nopicks[s["run_key"]] = g
    nopick_total_h = sum(g["hours"] for g in nopicks.values())
    nopick_ticks_total = sum(g["ticks"] for g in nopicks.values())
    nopick_untagged_total = sum(g["untagged_ticks"] for g in nopicks.values())
    hold_total_h = sum(g["hours"] for g in holds.values())
    hold_ticks_total = sum(g["ticks"] for g in holds.values())
    hold_in_tail_h = sum(g["in_idle_tail_h"] for g in holds.values())
    hold_sessions = [k for k, g in holds.items() if g["ticks"]]
    sessions_by_key = {s["run_key"]: s for s in sessions}

    # Early drain: ONE session drained while its siblings kept picking — the pool was gated, not
    # empty (a `blocks` chain behind in-flight work, an empty fetch, a label flap, work certified
    # after the drain). Against a deadline that session's remaining hours were forfeited; with none, H runs
    # to the siblings' last activity and is their own remaining run, not lost capacity. Measured 2026-09-05: a
    # session drained 10.4h before the deadline (22% of the fleet) while two siblings shipped 12
    # more, and no flag fired. K counts each sibling's landings after the drain MINUS ONE: /auto
    # ships one issue per invocation, so every sibling has at most one in flight at T and lands it
    # after T even when the pool really is empty; a sibling's SECOND landing after T proves a pick
    # after T. A compacted sibling that lost its tags and has no commit under-counts, never over.
    early_drain = {}   # run_key -> {"hours": H, "sibling_ships": K, "horizon": "deadline" | "siblings"}
    for s in sessions:
        st = s["state"]
        if st.get("status") != "drained" or "deadline" in (st.get("reason") or ""):
            continue
        drained_at = s["agg"]["last"]
        if drained_at is None:
            continue
        others = [o for o in sessions if o is not s]
        if fleet_deadline_dt is not None:
            horizon, horizon_name = fleet_deadline_dt, "deadline"
        else:
            horizon = max((o["agg"]["last"] for o in others if o["agg"]["last"]), default=None)
            horizon_name = "siblings"
        if horizon is None:
            continue
        after = sum(max(0, sum(1 for when in landings[o["run_key"]].values() if when > drained_at) - 1)
                    for o in others)
        early_drain[s["run_key"]] = {
            "hours": round(max(0.0, (horizon - drained_at).total_seconds() / 3600), 1),
            "sibling_ships": after, "horizon": horizon_name}

    # Shipped-issue provenance: how much of the throughput is work the pipeline minted for itself
    # (review deferrals, /reflect filings) vs pre-existing backlog. Issues/hour looks identical
    # either way — this join is what tells a draining backlog from a treadmill.
    fleet_first = min((s["agg"]["first"] for s in sessions if s["agg"]["first"]), default=None)
    provenance, prov_counts, prov_creators = {}, Counter(), Counter()
    for issue in sorted(all_shipped):
        rec = linear_idx.get(issue)
        created = rec["created_at"] if rec else None
        if not created or not fleet_first:
            klass = "unknown"
        elif created >= fleet_first:
            klass = "during_run"
        elif fleet_first - created <= timedelta(days=7):
            klass = "week_before"
        else:
            klass = "older"
        provenance[issue] = {"class": klass,
                             "created_at": created.strftime("%Y-%m-%dT%H:%M:%SZ") if created else None,
                             "creator": (rec or {}).get("creator")}
        prov_counts[klass] += 1
        if rec and rec.get("creator"):
            prov_creators[rec["creator"]] += 1
    # The census is the created-in-window export by name; an explicit --linear-issues list passes it last.
    census_path = next((Path(p) for p in reversed(linear_read) if Path(p).name == "fleet-linear-window.json"),
                       Path(linear_read[-1]) if args.linear_issues and linear_read else None)
    filings = census_filings(sessions, linear_idx, census_path, len(all_shipped))
    bash_long = sum(s["agg"]["bash_long"] for s in sessions)
    bash_ceiling = sum(s["agg"]["bash_ceiling"] for s in sessions)
    prov_known = len(all_shipped) - prov_counts["unknown"]
    fresh_share = round((prov_counts["during_run"] + prov_counts["week_before"]) / prov_known, 3) \
        if prov_known else None

    # With an explicit session set there is no time window — scope the verdict sweep to the
    # selected sessions' own activity span instead, or every verdict on disk pools into this run.
    v_cutoff, v_until = cutoff, until
    if req_keys is not None:
        firsts = [s["agg"]["first"] for s in sessions if s["agg"]["first"]]
        lasts = [s["agg"]["last"] for s in sessions if s["agg"]["last"]]
        v_cutoff = min(firsts) if firsts else None
        v_until = max(lasts) if lasts else None
    window_verdicts = parse_verdicts(checkout, v_cutoff, launch_epoch, v_until)
    # Churn is this fleet's reviews only: the window admits any verdict persisted while the fleet ran, and an interactive
    # /full or /quality-review beside it writes the same tmp/ file. A verdict is the fleet's when a session in the set
    # shipped, failed or canceled its issue, or dispatched a reviewer for it — the dispatch witness keeps what no ledger
    # list or tag records: a ledger-less session's BLOCKED-ON-REVIEW, and a session killed between its review and Step 4.
    # `skipped` stays out: a pick-time decline is often the operator's own claim on the issue.
    fleet_issue_run = dict(issue_run)
    for s in sessions:
        worked = set(s["state"].get("failed") or []) | set(s["state"].get("canceled") or []) \
            | s["agg"]["cancel_tags"] \
            | {d["issue"] for d in s["agg"]["dispatches"]
               if d["issue"] and d["agent_type"] in ("quality-reviewer", "quality-verifier")}
        for issue in sorted(worked):
            fleet_issue_run.setdefault(issue, s["run_key"])
    verdicts = [v for v in window_verdicts if v["issue"] in fleet_issue_run]
    foreign_verdicts = sorted(v["issue"] for v in window_verdicts if v["issue"] not in fleet_issue_run)
    # Both counts run over unique ids, now only a backstop for an id one line names twice: the 2026-09-16 fleet's
    # 12 citations for 9 created issues were three `(existing …)` re-citations of an issue another review created in
    # the window, and parse_verdicts drops those itself.
    filed_total = len({i for v in verdicts for i in v["filed"]})
    # The ratio is filings per ship, so verdicts for the fleet's own failed or canceled issues stay out of the numerator.
    filed_matched = len({i for v in verdicts if v["issue"] in all_shipped for i in v["filed"]})
    filed_per_shipped = round(filed_matched / len(all_shipped), 2) if all_shipped else None
    # Verdict existence is checked against every file on disk, not just the window — the filename
    # alone names the issue, and a review persisted just before the cutoff is not a missing verdict.
    verdict_issues_all = {p.stem.replace("quality-review-verdict-", "").upper()
                          for p in (checkout / "tmp").glob("quality-review-verdict-*.md")}

    lanes, impl_models, runs_with_records = developer_lanes(sessions)
    for v in verdicts:
        if v["issue"] in impl_models:
            v["implemented_by"] = impl_models[v["issue"]]
        elif fleet_issue_run.get(v["issue"]) in runs_with_records:
            v["implemented_by"] = ["main-loop"]
        else:
            v["implemented_by"] = None
    # Impl-origin findings per issue grouped by implementing tier — the join that adjudicates the
    # flag table's impl-heavy row. Zero-impl issues count (a tier's clean record IS the signal);
    # verdicts with findings but no origin tags stay out, since their impl count is unknown, not 0 — as do
    # off-schema verdicts, whose 0 resolved is a missing line rather than a quiet review.
    tier_join = {}
    for v in verdicts:
        if v["implemented_by"] and (v["origin"] or (v["resolved"] == 0 and "Findings resolved" not in v["missing_fields"])):
            label = "+".join(dict.fromkeys(tier_short(m) for m in v["implemented_by"]))
            tier_join.setdefault(label, []).append(v["origin"].get("impl", 0))
    fleet_tokens = Counter()
    fleet_usage = {}
    for s in sessions:
        fleet_tokens.update(s["agg"]["tokens"])
        for k, u in s["agg"]["usage"].items():
            fleet_usage.setdefault(k, Counter()).update(u)
    fleet_cost, unpriced = est_cost(fleet_usage)
    fleet_think = thinking_share([s["agg"] for s in sessions])
    # Subagent messages with a final usage row, fleet-wide. Below 100% every subagent output figure
    # in this report is a lower bound — the missing rows would only raise them. The share travels
    # on the history row so a trend read knows which fleets' ktok/issue and $/Mtok are floors.
    sub_msgs_total = sum(len(s["agg"]["sub_msgs"]) for s in sessions)
    sub_msgs_final = sum(sum(s["agg"]["sub_msgs"].values()) for s in sessions)
    sub_final_share = round(sub_msgs_final / sub_msgs_total, 3) if sub_msgs_total else None
    out_per_shipped = round(sum(fleet_tokens.values()) / len(all_shipped)) if all_shipped else None
    cost_per_shipped = round(fleet_cost / len(all_shipped), 2) if all_shipped else None
    tests = tests_per_shipped(checkout, merged, all_shipped)

    fleet_ctx = Counter()
    for s in sessions:
        fleet_ctx.update(s["agg"]["ctx_volume"])
    ctx_ge150_share, ctx_ge200_share, ctx_total_vol = ctx_shares(fleet_ctx)

    # The headline row this run contributes to the cross-run trend. Cost-per-issue decomposes as
    # output-tokens-per-issue (work per issue: churn, or harder issues) x $-per-output-token (context
    # weight per unit of work) — the two move independently, so both are carried.
    total_out = sum(fleet_tokens.values())
    cyc_all = [v["cycles"] for v in verdicts if v["cycles"] is not None]
    resolved_all = sum(v["resolved"] for v in verdicts)
    tagged_all = sum(sum(v["origin"].values()) for v in verdicts)
    fleet_lanes = fleet_effort_lanes(sessions)
    fleet_spawn = fleet_spawn_policy(sessions)
    fleet_boundary = fleet_boundary_compactions(sessions, len(all_shipped))
    fleet_rl = fleet_rate_limit_peaks(sessions, fleet_first)
    fleet_headroom = headroom_verdict(sessions, fleet_rl)
    api_err = fleet_api_errors(sessions)
    headline = {
        "recorded_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "fleet_start": fleet_first.strftime("%Y-%m-%dT%H:%M:%SZ") if fleet_first else None,
        "session_set": ",".join(sorted(s["run_key"] for s in sessions)),
        "sessions": len(sessions),
        "session_hours": None,  # filled below once session_hours exists
        "shipped": len(all_shipped),
        "est_cost_usd": round(fleet_cost, 2),
        "cost_per_shipped_usd": cost_per_shipped,
        "output_tokens_per_shipped": out_per_shipped,
        "usd_per_mtok_output": round(fleet_cost / total_out * 1e6, 2) if total_out else None,
        "subagent_final_row_share": sub_final_share,
        "reviews": len(verdicts),
        "avg_cycles": round(sum(cyc_all) / len(cyc_all), 2) if cyc_all else None,
        "findings_per_review": round(resolved_all / len(verdicts), 1) if verdicts else None,
        "crit_high_per_review": round(sum(v["sev"]["CRIT"] + v["sev"]["HIGH"] for v in verdicts)
                                      / len(verdicts), 2) if verdicts else None,
        "plan_origin_share": round(sum(v["origin"].get("plan", 0) for v in verdicts) / tagged_all, 3)
                             if tagged_all else None,
        "ctx_share_ge150k": round(ctx_ge150_share, 3) if ctx_ge150_share is not None else None,
        "ctx_share_ge200k": round(ctx_ge200_share, 3) if ctx_ge200_share is not None else None,
        "filed_per_shipped": filed_per_shipped,
        "rspec_examples_net": tests["rspec_examples_net"],
        "vitest_tests_net": tests["vitest_tests_net"],
        "story_exports_net": tests["story_exports_net"],
        "measured_ships": tests["measured_ships"],
        "rspec_examples_per_shipped": tests["rspec_examples_per_shipped"],
        "vitest_tests_per_shipped": tests["vitest_tests_per_shipped"],
        "story_exports_per_shipped": tests["story_exports_per_shipped"],
        "inserted_lines_per_shipped": tests["inserted_lines_per_shipped"],
        "tests_per_kloc": tests["tests_per_kloc"],
        "fresh_shipped_share": fresh_share,
        "pool_exhausted_h": pool_exhausted_h,
        "idle_tail_session_hours": idle_tail_session_hours,
        "forfeited_session_hours": forfeited_session_hours,
        "idle_tail_share": None,  # filled below once session_hours exists
        "throttle_session_hours": throttle_parked_h,
        "throttle_share": None,  # filled below once session_hours exists
        "hold_session_hours": round(hold_total_h, 1),
        "hold_share": None,  # filled below once session_hours exists
        "nopick_session_hours": round(nopick_total_h, 1),
        "nopick_share": None,  # filled below once session_hours exists
        "census_filed_per_shipped": filings.get("census_filed_per_shipped"),
        "bash_ceiling_share": round(bash_ceiling / bash_long, 3) if bash_long else None,
        "rewritten_request_share": fleet_lanes["rewritten_request_share"] if fleet_lanes else None,
        "non_judgment_token_share": fleet_lanes["non_judgment_token_share"] if fleet_lanes else None,
        "peak_five_hour_pct": (fleet_rl["peaks"].get("five_hour") or {}).get("percent") if fleet_rl else None,
        "five_hour_fits_sessions": fleet_headroom["fits_sessions"] if fleet_headroom else None,
    }

    # Burn against the moving windows the account actually meters. /auto-prep sizes a fleet from
    # these: the 5h peak caps CONCURRENCY (n x 5 x rate), the weekly caps total session-hours.
    all_events = [e for s in sessions for e in s["agg"]["token_events"]]
    peak_5h, peak_5h_at = rolling_peak(all_events, 5)
    peak_wk, peak_wk_at = rolling_peak(all_events, 168)
    session_hours = sum(((s["agg"]["last"] - s["agg"]["first"]).total_seconds() / 3600)
                        for s in sessions if s["agg"]["first"] and s["agg"]["last"])
    headline["session_hours"] = round(session_hours, 1)
    headline["idle_tail_share"] = round(idle_tail_session_hours / session_hours, 3) \
        if idle_tail_session_hours is not None and session_hours else None
    headline["throttle_share"] = round(throttle_parked_h / session_hours, 3) if session_hours else None
    headline["hold_share"] = round(hold_total_h / session_hours, 3) if session_hours else None
    headline["nopick_share"] = round(nopick_total_h / session_hours, 3) if session_hours else None
    # --sessions carries NO time bound, so every ledger-less /auto session the project has ever
    # held counts as "excluded" — 18 of them on the 2026-08-25 checkout, all from earlier fleets and
    # every one a correct exclusion. Only an exclusion OVERLAPPING the measured fleet's own span can
    # be a session this fleet ran and this report is silently missing. Bounding on that span is what
    # separates the signal from a roster of everything that ever ran here.
    partial_scope = False
    if excluded_ledgerless:
        firsts = [x["agg"]["first"] for x in sessions if x["agg"]["first"]]
        lasts = [x["agg"]["last"] for x in sessions if x["agg"]["last"]]
        if firsts and lasts:
            lo, hi = min(firsts), max(lasts)
            overlapping = {k: v for k, v in excluded_ledgerless.items() if lo <= v <= hi}
            if overlapping:
                partial_scope = not args.allow_partial
                listed = ", ".join(f"{k} (last active {v:%Y-%m-%d %H:%M}Z)"
                                   for k, v in sorted(overlapping.items()))
                print(f"WARNING: --sessions excluded {len(overlapping)} ledger-less /auto session(s) "
                      f"active inside this fleet's own span: {listed}", file=sys.stderr)
                print("         They wrote no auto-state file, so their ships, hours and tokens are "
                      "absent from every number above.", file=sys.stderr)
                if partial_scope:
                    print("         No trend row written. Re-run with --since/--hours to include "
                          "them, or --allow-partial to persist this partial measurement anyway.",
                          file=sys.stderr)

    # A rate averaged over EVERY session in the window is the wrong number to size a fleet with: it
    # pools dense fleet sessions with idle and interactive ones and lands roughly half the truth
    # (measured 55.9k vs 84.9k on the same BF data). Scope it to the peak window instead — that is
    # the densest observed fleet activity, and the only place the rate reflects a session actually
    # working. Sizing then scales a proportion (peak x n/concurrency) rather than trusting a mean.
    peak_5h_concurrency, peak_5h_rate = 0, None
    peak_5h_cache_read, peak_5h_total = None, None
    # The at-peak divisor credits every session overlapping the window with all 5h, so sessions shorter
    # than the window pull the rate under the true burn (2026-10-17: 9.35 in-window session-hours against
    # a divisor of 15 — 39,832 at-peak against ~63,900 in-window). Reported beside it, never in its place.
    peak_5h_in_window_h, peak_5h_in_window_rate, peak_5h_partial = 0.0, None, 0
    if peak_5h_at:
        w0 = peak_5h_at.timestamp()
        w1 = w0 + 5 * 3600
        cache_events = [e for s in sessions for e in s["agg"]["cache_events"]]
        peak_5h_cache_read = sum(e[1] for e in cache_events if w0 <= e[0] < w1)
        peak_5h_total = sum(e[2] for e in cache_events if w0 <= e[0] < w1)
        peak_5h_concurrency = sum(
            1 for s in sessions
            if s["agg"]["first"] and s["agg"]["last"]
            and s["agg"]["first"].timestamp() < w1 and s["agg"]["last"].timestamp() > w0)
        if peak_5h_concurrency:
            peak_5h_rate = round(peak_5h / (peak_5h_concurrency * 5))
        overlaps_h = [max(0.0, (min(s["agg"]["last"].timestamp(), w1) - max(s["agg"]["first"].timestamp(), w0)) / 3600)
                      for s in sessions if s["agg"]["first"] and s["agg"]["last"]]
        peak_5h_in_window_h = sum(overlaps_h)
        peak_5h_partial = sum(1 for h in overlaps_h if 0 < h < 5 - 1 / 3600)
        if peak_5h_in_window_h > 0:
            peak_5h_in_window_rate = round(peak_5h / peak_5h_in_window_h)
    # /auto-prep sizes from the burst peak, and a row per fleet is what lets it take the max over
    # recent unthrottled runs instead of inheriting the latest retro's — which on 2026-09-15 was a
    # starved fleet (3 shipped in 36h) whose 553k peak sized the next run 3.5x under its realized burn.
    headline["peak_5h_output_tokens"] = peak_5h
    headline["output_tokens_per_session_hour_at_peak"] = peak_5h_rate
    headline["output_tokens_per_in_window_session_hour"] = peak_5h_in_window_rate
    history, overlaps, kept = record_history(checkout, headline,
                                             record=not args.all and not partial_scope and not args.no_record,
                                             allow_overlap=args.allow_overlap, launch_epoch=launch_epoch,
                                             rerecord=args.rerecord)
    if kept:
        stored, reason = kept
        print(f"NOTE: kept the stored trend row for {stored.get('session_set')} (recorded {stored.get('recorded_at')}): "
              f"{reason}. --rerecord overwrites it; --no-record skips the write.", file=sys.stderr)
    for r in overlaps:
        shared = ",".join(sorted(set(headline["session_set"].split(","))
                                 & set((r.get("session_set") or "").split(","))))
        print(f"WARNING: this session set shares {shared} with the trend row for the fleet started "
              f"{r.get('fleet_start')} ({r.get('session_set')}, {r.get('shipped')} shipped, "
              f"{r.get('session_hours')} session-hours). "
              + ("Trend row written anyway (--allow-overlap)." if args.allow_overlap else "No trend row written."),
              file=sys.stderr)
        if not args.allow_overlap:
            print("         If that row is an earlier fleet a top-up carried these sessions out of, their earlier "
                  "hours and ships are in it AND in every total above — report the post-relaunch leg instead "
                  "(fleet-retro Step 1).", file=sys.stderr)
            print("         If it is a mis-scoped or provisional row of this same fleet, delete it from "
                  "tmp/fleet-metrics-history.jsonl and re-run. --allow-overlap persists this row anyway.",
                  file=sys.stderr)
    # The previous fleet for the tests gauge: the newest ledger row of another session set that carries it.
    prev_tests = next((r for r in reversed(history)
                       if r.get("session_set") != headline["session_set"]
                       and (r.get("rspec_examples_per_shipped") is not None
                            or r.get("vitest_tests_per_shipped") is not None
                            or r.get("story_exports_per_shipped") is not None)), None)
    prev_ex = prev_tests.get("rspec_examples_per_shipped") if prev_tests else None
    prev_vt = prev_tests.get("vitest_tests_per_shipped") if prev_tests else None
    prev_st = prev_tests.get("story_exports_per_shipped") if prev_tests else None
    burn_rate_all = round(sum(fleet_tokens.values()) / session_hours) if session_hours else None
    stall_groups = quota_stalls(sessions)

    # A stall gap that straddles the fleet deadline is only "lost" up to the deadline — quiet after it
    # is wind-down the run owed anyway (2026-08-16 pm: ~0.9 of a reported 4.2 lost session-hours were
    # post-deadline; BF-1206). The marker may be gone by retro time; clipping is best-effort.
    def lost_seconds(g):
        """Sum of a stall group's gap seconds, each gap clipped at the fleet deadline when known."""
        total = 0
        for m in g:
            secs = m[2]["seconds"] or 0
            if fleet_deadline_dt is not None and secs:
                if m[0] >= fleet_deadline_dt:
                    secs = 0
                elif m[0] + timedelta(seconds=secs) > fleet_deadline_dt:
                    secs = (fleet_deadline_dt - m[0]).total_seconds()
            total += secs
        return total
    # Only a group the harness actually refused (a limit message in some member's transcript) rewrites
    # the sizing basis — an unattributed stall may be a machine sleep or daemon restart, and a ceiling
    # taken from one would under-size the next fleet against a limit that never bound.
    cutoff_groups = [g for g in stall_groups if any(m[1]["agg"]["first_limit_hit"] for m in g)]
    # Read the meters where the allowance actually bound: the EARLIEST quiet time in the group, since
    # every later one is already draining as siblings sit idle.
    all_cache_events = [e for s in sessions for e in s["agg"]["cache_events"]]
    cutoff_meters = [dict(runs=[m[1]["run_key"] for m in g], at=g[0][0],
                          **trailing_at(all_events, all_cache_events, g[0][0]))
                     for g in cutoff_groups]

    if args.json:
        print(json.dumps({
            "checkout": str(checkout),
            "sessions": [{
                "run_key": s["run_key"],
                "recorded_shipped": s["state"].get("shipped") or [],
                "observed_shipped": sorted(observed_ships(s["agg"])),
                "code_free": sorted(s["agg"]["no_code"]),
                "observed_by": {"tags": sorted(s["agg"]["ship_tags"]), "calls": sorted(s["agg"]["ship_calls"]),
                                "outcomes": sorted(s["agg"]["ship_outcomes"])},
                "recorded_canceled": s["state"].get("canceled") or [],
                "observed_canceled": sorted(s["agg"]["cancel_tags"]),
                "status": s["state"].get("status"), "reason": s["state"].get("reason"),
                "ledger_missing": s["ledger_missing"],
                "span_h": round(((s["agg"]["last"] - s["agg"]["first"]).total_seconds() / 3600), 2)
                          if s["agg"]["first"] and s["agg"]["last"] else None,
                "start_epoch": s["agg"]["first"].timestamp() if s["agg"]["first"] else None,
                "end_epoch": s["agg"]["last"].timestamp() if s["agg"]["last"] else None,
                "wakeups": s["agg"]["wakeups"], "wakeup_stops": s["agg"]["wakeup_stops"],
                "loop_firings": s["agg"]["loop_firings"], "human_prompts": s["agg"]["human_prompts"],
                "terminal_tags": s["agg"]["terminal_tags"],
                "dispatch": dict(s["agg"]["dispatch"]),
                "sleep_blind_h": round(s["agg"]["sleep_blind_s"] / 3600, 2),
                "sleep_marker_h": round(s["agg"]["sleep_marker_s"] / 3600, 2),
                "classifier_blocks": len(s["agg"]["classifier_blocks"]),
                "classifier_unavailable": len(s["agg"]["classifier_unavailable"]),
                "dangling_tool_calls": s["agg"]["dangling"],
                "linear_ratelimited": s["agg"]["linear_ratelimited"],
                "api_errors": sum(s["agg"]["api_errors"].values()),
                "bash_ceiling": {"hits": s["agg"]["bash_ceiling"], "long_calls": s["agg"]["bash_long"]},
                "subagent_transcripts": s["agg"]["subagents"],
                "named_dispatches": s["agg"]["named_dispatches"],
                "drained_early_h": (early_drain.get(s["run_key"]) or {}).get("hours"),
                "sibling_ships_after_drain": (early_drain.get(s["run_key"]) or {}).get("sibling_ships"),
                "drain_horizon": (early_drain.get(s["run_key"]) or {}).get("horizon"),
                "idle_tail_h": round(idle_tails[s["run_key"]][0], 1) if s["run_key"] in idle_tails
                else round(held_tails[s["run_key"]][0], 1) if s["run_key"] in held_tails else None,
                "forfeited_h": round(forfeited[s["run_key"]], 1) if s["run_key"] in forfeited else None,
                "throttle": throttle.get(s["run_key"]),
                "held": {
                    "hours": round(holds[s["run_key"]]["hours"], 2), "ticks": holds[s["run_key"]]["ticks"],
                    "backlog_empty_ticks": holds[s["run_key"]]["backlog_empty_ticks"],
                    "pool_ran_out": holds[s["run_key"]]["pool_ran_out"],
                    "backlog_waiting_max": holds[s["run_key"]]["backlog_waiting_max"],
                    "kinds": holds[s["run_key"]]["kinds"],
                    "in_idle_tail_h": round(holds[s["run_key"]]["in_idle_tail_h"], 2),
                    "intervals": [{"start": f"{lo:%Y-%m-%dT%H:%M:%SZ}", "end": f"{hi:%Y-%m-%dT%H:%M:%SZ}"}
                                  for lo, hi in holds[s["run_key"]]["intervals"]]},
                "no_pick": {
                    "hours": round(nopicks[s["run_key"]]["hours"], 2), "ticks": nopicks[s["run_key"]]["ticks"],
                    "untagged_ticks": nopicks[s["run_key"]]["untagged_ticks"], "kinds": nopicks[s["run_key"]]["kinds"],
                    "intervals": [{"start": f"{lo:%Y-%m-%dT%H:%M:%SZ}", "end": f"{hi:%Y-%m-%dT%H:%M:%SZ}"}
                                  for lo, hi in nopicks[s["run_key"]]["intervals"]]},
                "ledger_offschema": s["ledger_offschema"],
                "rewakes": {k: v for k, v in rewakes[s["run_key"]].items()
                            if k != "spurious_lines"} if s["run_key"] in rewakes else None,
                "output_tokens": {f"{t}/{m}": n for (t, m), n in s["agg"]["tokens"].most_common()},
                "subagent_final_rows": {"messages": len(s["agg"]["sub_msgs"]),
                                        "with_final_row": sum(s["agg"]["sub_msgs"].values())},
                "usage": {f"{t}/{m}": dict(u) for (t, m), u in s["agg"]["usage"].items()},
                "context_volume_tokens": {b: s["agg"]["ctx_volume"][b] for b in CTX_BUCKETS
                                          if s["agg"]["ctx_volume"][b]},
                "ctx_share_ge200k": (lambda sh: round(sh[1], 3) if sh[1] is not None else None)(
                    ctx_shares(s["agg"]["ctx_volume"])),
                "est_cost_usd": round(est_cost(s["agg"]["usage"])[0], 4),
                "main_thinking_share_est": thinking_share([s["agg"]]),
                "effort_lanes": s["effort_lanes"],
                "spawn_policy": s["spawn_policy"],
                "boundary_compactions": s["boundary_compactions"],
                "long_gaps": [{"minutes": round(g[0] / 60, 1), "tool": g[1], "what": g[2]}
                              for g in sorted(s["agg"]["gaps"], reverse=True)[:5]],
            } for s in sessions],
            "review_churn": [{
                "issue": v["issue"], "run": fleet_issue_run.get(v["issue"]),
                "verdict": v["verdict"], "cycles": v["cycles"], "findings_resolved": v["resolved"],
                "severity": dict(v["sev"]), "origin": dict(v["origin"]), "filed": v["filed"],
                "missing_fields": v["missing_fields"], "implemented_by": v["implemented_by"],
            } for v in verdicts],
            "foreign_verdicts": foreign_verdicts,
            "filed_per_shipped": filed_per_shipped,
            "developer_lanes": {lane: {m: n for m, n in c.most_common()}
                                for lane, c in lanes.items()},
            "impl_origin_by_tier": {label: {
                "n": len(vals), "mean": round(sum(vals) / len(vals), 2),
                "median": median(vals), "values": sorted(vals),
            } for label, vals in sorted(tier_join.items())},
            "output_tokens": {f"{t}/{m}": n for (t, m), n in fleet_tokens.most_common()},
            "usage": {f"{t}/{m}": dict(u) for (t, m), u in
                      sorted(fleet_usage.items(), key=lambda kv: -kv[1]["output"])},
            "est_cost_usd": round(fleet_cost, 4),
            "unpriced_models": sorted(unpriced),
            "main_thinking_share_est": fleet_think,
            "effort_lanes": fleet_lanes,
            "spawn_policy": fleet_spawn,
            "boundary_compactions": fleet_boundary,
            "subagent_final_rows": {"messages": sub_msgs_total, "with_final_row": sub_msgs_final,
                                    "share": sub_final_share},
            "per_shipped": {"output_tokens": out_per_shipped, "est_cost_usd": cost_per_shipped},
            "tests_per_shipped": tests,
            "context_distribution": {
                "volume_tokens": {b: fleet_ctx[b] for b in CTX_BUCKETS if fleet_ctx[b]},
                "share_ge150k": headline["ctx_share_ge150k"],
                "share_ge200k": headline["ctx_share_ge200k"],
            },
            "shipped_provenance": {
                "issues": provenance,
                "counts": dict(prov_counts),
                "fresh_shipped_share": fresh_share,
                "sources_read": linear_read,
            },
            "history": history,
            "rewakes": rewake_tot,
            "api_errors": api_err,
            "filings": filings,
            "bash_ceiling": {"hits": bash_ceiling, "long_calls": bash_long, "share": headline["bash_ceiling_share"]},
            "pool_exhausted": {
                "hours_before_deadline": pool_exhausted_h,
                "idle_tail_session_hours": idle_tail_session_hours,
                "idle_tail_share": headline["idle_tail_share"],
                "sessions": {k: round(h, 1) for k, (h, _) in idle_tails.items()},
                # Died holding on the pool, before the deadline gate could write `drained`: held_h joins
                # the idle tail, forfeited_h (its last turn -> the deadline) never does.
                "held_sessions": {k: {"held_h": round(h, 1), "forfeited_h": round(forfeited[k], 1)}
                                  for k, (h, _) in held_tails.items()},
                "forfeited_session_hours": forfeited_session_hours,
                # Hours of the idle tails above that a THROTTLE had parked: a throttle, not an empty pool.
                "throttled_within_tail_session_hours": throttle_in_tail_h,
            },
            "holds": {
                "session_hours": round(hold_total_h, 1), "share": headline["hold_share"],
                "ticks": hold_ticks_total, "sessions_holding": len(hold_sessions),
                # Hours of the holds above that also sit inside the idle tails (a hold past the session's last ship).
                "within_idle_tail_session_hours": round(hold_in_tail_h, 1),
            },
            "no_pick": {
                "session_hours": round(nopick_total_h, 1), "share": headline["nopick_share"],
                "ticks": nopick_ticks_total, "untagged_ticks": nopick_untagged_total,
            },
            "throttle": {
                "parked_session_hours": throttle_parked_h,
                "share": headline["throttle_share"],
                "probes": throttle_probes, "throttled_probes": throttle_throttled,
                "sources": dict(throttle_sources),
            },
            "windows": {
                "peak_5h_output_tokens": peak_5h,
                "peak_5h_cache_read_tokens": peak_5h_cache_read,
                "peak_5h_total_billable_tokens": peak_5h_total,
                "peak_5h_window_start": peak_5h_at.isoformat() if peak_5h_at else None,
                "peak_168h_output_tokens": peak_wk,
                "peak_168h_window_start": peak_wk_at.isoformat() if peak_wk_at else None,
                "readings": fleet_rl,
                "headroom": fleet_headroom,
                "session_hours": round(session_hours, 2),
                "peak_5h_concurrency": peak_5h_concurrency,
                "output_tokens_per_session_hour_at_peak": peak_5h_rate,
                "peak_5h_in_window_session_hours": round(peak_5h_in_window_h, 2),
                "output_tokens_per_in_window_session_hour": peak_5h_in_window_rate,
                "output_tokens_per_session_hour_all_sessions": burn_rate_all,
                "quota_stall_groups": [{
                    # Distinct sessions, first-quiet order — one session contributes several MARKS to a
                    # cluster (its longest silence plus each limit-anchored gap), and a mark list read
                    # as a session list overcounted a 4-session fleet as 8 (BF-1206).
                    "runs": list(dict.fromkeys(m[1]["run_key"] for m in g)),
                    "kind": "recovered" if any(m[2]["kind"] == "recovered" for m in g) else "unrecovered",
                    "quiet_at": f"{g[0][0]:%Y-%m-%dT%H:%M:%SZ}",
                    "resumed_at": (f"{max(m[2]['resumed'] for m in g if m[2]['resumed']):%Y-%m-%dT%H:%M:%SZ}"
                                   if any(m[2]["resumed"] for m in g) else None),
                    "lost_session_hours": round(lost_seconds(g) / 3600, 1),
                    "lost_clipped_at_deadline": fleet_deadline_dt is not None,
                    "reset_at": (f"{max(m[2]['reset_at'] for m in g if m[2].get('reset_at')):%Y-%m-%dT%H:%M:%SZ}"
                                 if any(m[2].get("reset_at") for m in g) else None),
                    "resumed_before_reset": any(m[2].get("resumed_before_reset") for m in g),
                    "avoidable_recovery_lag_hours": (
                        round(sum(m[2]["recovery_lag_s"] for m in g if m[2].get("recovery_lag_s")) / 3600, 2)
                        if any(m[2].get("recovery_lag_s") is not None for m in g) else None),
                    # Which allowance refused the run, straight from the harness message. Decides the
                    # sizing lever: weekly -> duration, 5-hour -> concurrency, session -> neither.
                    "limit_kind": sorted({m[1]["agg"]["first_limit_hit"][1] for m in g
                                          if m[1]["agg"]["first_limit_hit"]}) or None,
                } for g in stall_groups],
                # Present ONLY when the run was cut off, and then the peaks above are ceilings rather
                # than floors. This is the column to size the next fleet against.
                "cutoff_trailing_5h": [{**{k: v for k, v in c.items() if k != "at"},
                                        "at": f"{c['at']:%Y-%m-%dT%H:%M:%SZ}"} for c in cutoff_meters],
            },
            "merge_reconciliation": {
                i: {**m, "landed_at": m["landed_at"].isoformat() if m["landed_at"] else None}
                for i, m in merged.items()},
            "excluded_stale": excluded_stale,
            "scope": scope,
            "single_runs_excluded": sorted(single_excluded),
        }, indent=2))
        return 0

    print(f"# Fleet metrics — {checkout.name}\n")
    print(f"Checkout: `{checkout}`  ·  sessions: {len(sessions)}  ·  scope: {scope}"
          f"  ·  window: {'all' if not cutoff else cutoff.strftime('%Y-%m-%d %H:%M UTC')}\n")
    if single_excluded:
        print("Not fleet members, excluded from an undirected scope (single-run /auto — a targeted or "
              "one-shot invocation; name them with --sessions to measure them): "
              + ", ".join(f"`{k}`" for k in sorted(single_excluded)) + "\n")
    if excluded_stale:
        print("Excluded from the window (stale: last activity before it; late: started after --until): "
              + ", ".join(f"`{e['run_key']}` (" + (f"ended {e['ended']}" if "ended" in e
                          else f"started {e['started']}") + ")" for e in excluded_stale) + "\n")

    print("## Per session\n")
    print("| run | span | ctx>=200k | shipped (rec/obs) | canceled (rec/obs) | wakeups | dispatch bg/sync/ign | blind sleep | marker | cls denied/unavail | dangling | linear rl | throttled | held | no-pick | api err | ceiling |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    tot = Counter()
    for s in sessions:
        a = s["agg"]
        span = ((a["last"] - a["first"]).total_seconds() / 3600) if a["first"] and a["last"] else 0.0
        rec, obs = len(s["state"].get("shipped") or []), len(observed_ships(a))
        crec, cobs = len(s["state"].get("canceled") or []), len(a["cancel_tags"])
        if s["ledger_missing"]:
            rec, crec = "-", "-"   # no ledger to record against; obs is the only truth for this row
        blind_pct = f"{a['sleep_blind_s'] / 3600:.1f}h ({100 * a['sleep_blind_s'] / (span * 3600):.0f}%)" if span else "-"
        unrecorded = observed_ships(a) - set(s["state"].get("shipped") or [])
        flag = "  ⚠" if (a["wakeups"] == 0 and a["loop_firings"]) or unrecorded or s["ledger_missing"] else ""
        _, s_ge200, s_ctx_total = ctx_shares(a["ctx_volume"])
        ctx_cell = f"{100 * s_ge200:.0f}%" if s_ctx_total else "-"
        print(f"| `{s['run_key']}`{flag} | {span:.1f}h | {ctx_cell} | {rec}/{obs} | {crec}/{cobs} | "
              f"{a['wakeups']} ({a['wakeup_stops']} stop) | "
              f"{a['dispatch']['background']}/{a['dispatch']['sync']}/{a['dispatch']['ignored']} | {blind_pct} | "
              f"{a['sleep_marker_s'] / 3600:.1f}h | {len(a['classifier_blocks'])}/{len(a['classifier_unavailable'])} | {a['dangling']} | {a['linear_ratelimited']} | "
              f"{throttle[s['run_key']]['parked_h']:.1f}h ({throttle[s['run_key']]['throttled']}/{throttle[s['run_key']]['probes']}) | "
              + (f"{holds[s['run_key']]['hours']:.1f}h ({holds[s['run_key']]['ticks']})" if holds[s["run_key"]]["ticks"] else "-")
              + " | "
              + (f"{nopicks[s['run_key']]['hours']:.1f}h ({nopicks[s['run_key']]['ticks']}, "
                 f"{nopicks[s['run_key']]['untagged_ticks']} untagged)" if nopicks[s["run_key"]]["ticks"] else "-")
              + f" | {sum(a['api_errors'].values())} | {a['bash_ceiling']}/{a['bash_long']} |")
        tot["span"] += span
        tot["blind"] += a["sleep_blind_s"]
        tot["marker"] += a["sleep_marker_s"]
        tot["cls"] += len(a["classifier_blocks"])
        tot["cls_unavail"] += len(a["classifier_unavailable"])
        tot["lrl"] += a["linear_ratelimited"]
        tot["bg"] += a["dispatch"]["background"]
        tot["sync"] += a["dispatch"]["sync"]
        tot["ign"] += a["dispatch"]["ignored"]
    blind_share = f"({100 * tot['blind'] / tot['span'] / 3600:.0f}% of fleet wall-clock)" if tot["span"] else "(no transcript window)"
    ign_note = f" / {tot['ign']} ignored (run_in_background absent on harness)" if tot["ign"] else ""
    named = sum(s["agg"]["named_dispatches"] for s in sessions)
    print(f"\n**Totals** — {tot['span']:.1f} session-hours · blind sleep {tot['blind'] / 3600:.1f}h "
          f"{blind_share} · marker polls "
          f"{tot['marker'] / 3600:.1f}h · dispatch {tot['bg']} background / {tot['sync']} sync{ign_note} · "
          f"{named} named dispatches · {tot['cls']} classifier denials / {tot['cls_unavail']} unavailable · "
          f"{tot['lrl']} Linear RATELIMITED · "
          f"{sum(fleet_tokens.values()):,} output tokens · headroom-parked {throttle_parked_h:.1f}h"
          + (f" ({100 * headline['throttle_share']:.0f}% of fleet; {throttle_throttled}/{throttle_probes} probes THROTTLE; "
             f"source {', '.join(f'{k} x{n}' for k, n in throttle_sources.most_common())})"
             if throttle_probes else " (no headroom probes seen)")
          + (f" · held {hold_total_h:.1f}h ({100 * headline['hold_share']:.0f}% of fleet; {hold_ticks_total} no-pick ticks in "
             f"{len(hold_sessions)} of {len(sessions)} sessions)" if hold_sessions and headline["hold_share"] is not None else "")
          + (f" · no-pick {nopick_total_h:.1f}h ({100 * headline['nopick_share']:.0f}% of fleet; {nopick_ticks_total} ticks, "
             f"{nopick_untagged_total} untagged — held plus the no-pick time no hold tag names)"
             if nopick_ticks_total and headline["nopick_share"] is not None else "")
          + (f" · {api_err['count']} API error(s) in {len(api_err['sessions'])} of {len(sessions)} sessions" if api_err else "")
          + (f" · {bash_ceiling} of {bash_long} main-loop foreground Bash calls of {LONG_FOREGROUND_S}s or more ran to the "
             f"{BASH_TIMEOUT_CEILING_S}s ceiling ({100 * bash_ceiling / bash_long:.0f}%)" if bash_long else "")
          + "\n")
    if rewake_tot is not None:
        print(f"rewakes {rewake_tot['stop']} stop ({rewake_tot['save']} save / "
              f"{rewake_tot['spurious']} spurious) + {rewake_tot['api']} api · "
              f"{rewake_tot['injected']} injected turns\n")
    if pool_exhausted_h is not None and pool_exhausted_h >= 1:
        tails = ", ".join(
            [f"`{k}` {h:.1f}h" + (" (idle from its first pick)" if from_first else "")
             for k, (h, from_first) in sorted(idle_tails.items(), key=lambda kv: -kv[1][0])]
            + [f"`{k}` {h:.1f}h held" + (" (idle from its first pick)" if from_first else "")
               for k, (h, from_first) in sorted(held_tails.items(), key=lambda kv: -kv[1][0])])
        share = f"{100 * headline['idle_tail_share']:.0f}%" if headline["idle_tail_share"] is not None else "?"
        held_clause = f", {len(held_tails)} held to the end without a terminal write" if held_tails else ""
        held_note = (
            f" The held session(s) died before the deadline gate could write `drained`: only the hours "
            f"up to each one's last turn are pool idle, and a further "
            f"{sum(forfeited[k] for k in held_tails):.1f} session-hours after those last turns were "
            f"FORFEITED — a session fault, not a prep finding (see Flags).") if held_tails else ""
        print(f"**Pool exhausted** — last ship {pool_exhausted_h:.1f}h before the deadline; "
              f"{idle_tail_session_hours:.1f} session-hours ({share} of the fleet) idle on an empty or "
              f"gated pool ({len(idle_tails)} of {len(sessions)} sessions deadline-drained{held_clause}: "
              f"{tails})"
              + (f", of which {throttle_in_tail_h:.1f} session-hours were headroom-parked — a throttle, not an empty "
                 f"pool (Totals)" if throttle_in_tail_h else "")
              + (f", of which {hold_in_tail_h:.1f} session-hours were also PLANNED-HOLD/BLOCKED-HOLD ticks (Totals, `held`)"
                 if hold_in_tail_h else "")
              + f". An empty or gated pool is a prep finding, not a session fault — read it "
              f"beside the Remaining pool census (fleet-retro Step 3). Skips and failures after the "
              f"last ship carry no timestamp and are counted as idle.{held_note}\n")
    if ctx_total_vol:
        buckets = " · ".join(f"{CTX_LABELS[b]} {100 * fleet_ctx[b] / ctx_total_vol:.0f}%"
                             for b in CTX_BUCKETS if fleet_ctx[b])
        print(f"**Context distribution** — {ctx_total_vol:,} billable prompt tokens, by context size "
              f"at call time: {buckets} → **{100 * ctx_ge150_share:.0f}% at >=150k, "
              f"{100 * ctx_ge200_share:.0f}% at >=200k**. The context gauge: since 2026-10-09 "
              f"fleet-launch adds no `--autocompact` cap — mods/loop-boundary compacts each /auto session "
              f"at its iteration boundaries (Boundary compactions, below) and the engine's own threshold "
              f"governs inside an iteration — so this share is read against the 2026-09-24 baseline under "
              f"the retired 500k cap (96% at >=200k, 36% at >=400k): a fall is the boundary compaction "
              f"working, a rise with volume above ~460k is iterations outgrowing the old cap, and the "
              f"launch override `-- --autocompact 500000` restores it if $/Mtok out rises with it. Size "
              f"distribution alone cannot show compaction THRASH — also check cadence: compact_boundary "
              f"rows per session should be a handful per issue, tens of minutes apart; spacing collapsing "
              f"to minutes is the orbit signature (band ≈ live working set), and a compact carrying 140k+ "
              f"forward is re-injected path-scoped rules, fixed by trimming the rule.\n")

    print("## Review churn\n")
    if verdicts:
        print("| issue | run | verdict | cycles | findings | C/H/M | origins | filed | impl by |")
        print("|---|---|---|---|---|---|---|---|---|")
        for v in verdicts:
            origins = " ".join(f"{k}:{n}" for k, n in v["origin"].most_common()) or "-"
            findings = "?" if "Findings resolved" in v["missing_fields"] else v["resolved"]
            impl_by = "+".join(dict.fromkeys(tier_short(m) for m in v["implemented_by"])) \
                if v["implemented_by"] else "-"
            print(f"| {v['issue']} | `{fleet_issue_run.get(v['issue'], '-')}` | {v['verdict']} | "
                  f"{v['cycles'] if v['cycles'] is not None else '?'} | {findings} | "
                  f"{v['sev']['CRIT']}/{v['sev']['HIGH']}/{v['sev']['MED']} | {origins} | "
                  f"{len(v['filed'])} | {impl_by} |")
        cyc = [v["cycles"] for v in verdicts if v["cycles"] is not None]
        resolved_total = sum(v["resolved"] for v in verdicts)
        tagged = sum(sum(v["origin"].values()) for v in verdicts)
        origin_tot = Counter()
        for v in verdicts:
            origin_tot.update(v["origin"])
        origins = " ".join(f"{k}:{n}" for k, n in origin_tot.most_common()) or "none"
        ratio = (f"{filed_per_shipped} filed per shipped issue ({filed_matched} from its shipped issues' reviews)"
                 if filed_per_shipped is not None else "no shipped issues to pair against")
        print(f"\n**Churn totals** — {len(verdicts)} reviews · avg cycles "
              f"{sum(cyc) / len(cyc):.1f} (max {max(cyc)}) · {resolved_total} findings resolved · "
              f"severity C/H/M {sum(v['sev']['CRIT'] for v in verdicts)}/"
              f"{sum(v['sev']['HIGH'] for v in verdicts)}/{sum(v['sev']['MED'] for v in verdicts)} · "
              f"origin-tagged {tagged}/{resolved_total} ({origins}) · "
              f"{filed_total} deferred filings from this fleet's reviews → {ratio}. Review-pipeline filings only — "
              f"the **Filed (census)** line under Shipped-issue provenance is the full filing count.\n")
        if tier_join:
            parts = " | ".join(
                f"{label} n={len(vals)} · mean {sum(vals) / len(vals):.1f} · median {median(vals):.1f}"
                for label, vals in sorted(tier_join.items()))
            print(f"**Implementing-tier join** — impl-origin findings per issue, grouped by the tier "
                  f"that ran that issue's implementation dispatch: {parts}. This is the precondition "
                  f"for the flag table's impl-heavy row: fix batches are pinned to sonnet-tier by "
                  f"/quality-review, so the by-agent token table cannot answer what tier implements — "
                  f"route an impl-heavy mix at developer model/effort only when the impl findings sit "
                  f"on the lower tier HERE.\n")
    else:
        print("- no review verdicts for this fleet's issues in the window\n")
    if foreign_verdicts:
        # Capped because --all pools every verdict on disk.
        shown = ", ".join(foreign_verdicts[:20]) + (f" (+{len(foreign_verdicts) - 20} more)" if len(foreign_verdicts) > 20 else "")
        print(f"Not this fleet's reviews — verdicts in the window for issues no session in the set shipped, failed, "
              f"canceled or dispatched a review for (typically an interactive review beside the fleet); counted in nothing "
              f"above: {shown}\n")

    print("## Shipped-issue provenance\n")
    if not all_shipped:
        print("- no shipped issues in the window\n")
    elif not linear_read:
        print(f"- no Linear export found ({', '.join(p.name for p in linear_paths)}) — provenance "
              f"unknown for all {len(all_shipped)} shipped issue(s). Retro Step 3 writes "
              f"`tmp/fleet-linear-window.json` (created-in-window census); for full coverage also "
              f"write `tmp/fleet-shipped-issues.json` — the shipped set queried by identifier with "
              f"`createdAt` and `creator {{ name displayName }}`.\n")
    else:
        creators = ", ".join(f"{name} ({n})" for name, n in prov_creators.most_common(4))
        fresh = (f"Fresh share **{100 * fresh_share:.0f}%** of the {prov_known} known — the treadmill "
                 f"gauge: work the pipeline minted for itself vs pre-existing backlog. "
                 if fresh_share is not None else "")
        by_creator = (f"Top creators: {creators}. " if prov_creators else
                      "No creator field in the export — include `creator { name displayName }` in the "
                      "query for the by-creator split. ")
        print(f"Of {len(all_shipped)} shipped: **{prov_counts['during_run']} created during this run**, "
              f"{prov_counts['week_before']} in the 7 days before launch, {prov_counts['older']} older, "
              f"{prov_counts['unknown']} unknown (absent from the export). {fresh}{by_creator}"
              f"Sources: {', '.join(Path(p).name for p in linear_read)}.\n")
    if not filings["measured"]:
        print(f"**Filed (census)** — not measured: {filings['reason']}.\n")
    else:
        made = len(filings["attributed"])
        rows = made + len(filings["named_only"]) + len(filings["excluded"])
        by = ", ".join(f"`{k}` x{n}" for k, n in filings["by_session"].items())
        left = filings["excluded"] + filings["named_only"]
        ops = [r["id"] for r in left if r["kind"] == "operator-login"]
        others = [r["id"] for r in left if r["kind"] != "operator-login"]
        named = ", ".join(f"{r['id']} (`{r['named_by']}`, +{r['delta_s']:.0f}s)" for r in filings["named_only"])
        ratio = filings["census_filed_per_shipped"]
        print(f"**Filed (census)** — {made} of the {rows} issue(s) in `{filings['source']}` created since the fleet started "
              f"were created by its sessions" + (f" ({by})" if by else "") + ": a create call's own result names each within "
              f"{CENSUS_AFTER_S}s of its createdAt. Not counted: {len(others)} under another creator"
              + (f" ({', '.join(others)})" if others else "") + f", {len(ops)} under the operator's login with no fleet create "
              f"record" + (f" ({', '.join(ops)})" if ops else "")
              + (f"; of these a fleet session named {len(filings['named_only'])} inside the window with no create call behind "
                 f"it — a pool read, or a create wrapped in a script — so read those by hand: {named}" if named else "")
              + (f". Census R = {made} / {len(all_shipped)} shipped = **{ratio}**.\n" if ratio is not None
                 else ". No shipped issue to form R against.\n"))

    if tests["measured_ships"]:
        tests_line = (f"Tests per shipped issue: {signed_one(tests['rspec_examples_per_shipped'])} rspec examples, "
                      f"{signed_one(tests['vitest_tests_per_shipped'])} vitest tests, "
                      f"{signed_one(tests['story_exports_per_shipped'])} story exports (net declarations across "
                      f"{tests['measured_ships']} of {len(all_shipped)} landed ships; previous fleet "
                      f"{signed_one(prev_ex)} / {signed_one(prev_vt)} / {signed_one(prev_st)}) · "
                      f"{'-' if tests['inserted_lines_per_shipped'] is None else tests['inserted_lines_per_shipped']} inserted lines per ship · "
                      f"{'-' if tests['tests_per_kloc'] is None else format(tests['tests_per_kloc'], '.1f')} tests per kloc")
    elif all_shipped:
        tests_line = (f"Tests per shipped issue: nothing could be measured — none of the {len(all_shipped)} shipped issue(s) "
                      f"has a landing commit in this checkout's history, or git was unavailable")
    else:
        tests_line = "Tests per shipped issue: no shipped issues to measure"
    print("## Output tokens by agent type\n")
    if fleet_tokens:
        total_out = sum(fleet_tokens.values())
        print("| agent type | model | output tokens | share | est cost |")
        print("|---|---|---|---|---|")
        for (typ, model), n in fleet_tokens.most_common():
            c, _ = est_cost({(typ, model): fleet_usage.get((typ, model), Counter())})
            print(f"| {typ} | {model} | {n:,} | {100 * n / total_out:.0f}% | "
                  f"{f'${c:,.2f}' if price_of(model) else 'unpriced'} |")
        per_ship = (f"${cost_per_shipped:,.2f} / {out_per_shipped:,} output tokens per shipped issue "
                    f"({len(all_shipped)} shipped)" if all_shipped else "no shipped issues to normalize against")
        think = (f"main-loop thinking ≈ {100 * fleet_think:.0f}% of its output tokens (residual estimate)"
                 if fleet_think is not None else "main-loop thinking share unmeasurable")
        unpriced_note = f" · excluded from $ (no price row): {', '.join(sorted(unpriced))}" if unpriced else ""
        print(f"\n**Cost estimate** — ${fleet_cost:,.2f} at list prices (input + cache + output; cache "
              f"writes at the 1h-TTL rate) · {per_ship} · {think}{unpriced_note}\n")
        print(tests_line + "\n")
        if sub_msgs_total:
            bound = ("" if sub_msgs_final == sub_msgs_total else
                     " — every subagent output figure above is a LOWER BOUND: a message with no final "
                     "row is credited its largest streamed count, a placeholder of a few tokens, so "
                     "the missing rows could only raise the subagent rows, ktok/issue and the burn "
                     "rates, and lower $/Mtok out")
            print(f"**Subagent usage rows** — {sub_msgs_final:,} of {sub_msgs_total:,} subagent messages "
                  f"({100 * sub_msgs_final / sub_msgs_total:.0f}%) carry a final usage row{bound}.\n")
        if any(lanes.values()):
            def lane_cell(c):
                return ", ".join(f"{m} {n:,}" for m, n in c.most_common()) or "none"
            unattr = (f" · unattributed {sum(lanes['unattributed'].values()):,}"
                      if lanes["unattributed"] else "")
            print(f"**Developer lanes** — implementation {sum(lanes['impl'].values()):,} "
                  f"({lane_cell(lanes['impl'])}) · post-review fix {sum(lanes['fix'].values()):,} "
                  f"({lane_cell(lanes['fix'])}){unattr}. The developer rows above sum both lanes; "
                  f"tier questions about /start Step 8 read the implementation lane only.\n")
        if fleet_lanes:
            cells = " · ".join(
                f"{lane} {v['requests']} req / {v['output_tokens']:,} out"
                + (f" ({v['rewritten']} rewritten)" if v["rewritten"] else "")
                for lane, v in fleet_lanes["lanes"].items() if v["requests"])
            trans = ", ".join(f"{k} x{n}" for k, n in fleet_lanes["transitions"].items())
            print(f"**Effort lanes** — {fleet_lanes['sessions_with_ledger']} of {len(sessions)} sessions carry an "
                  f"effort-phase ledger: {cells} → {100 * (fleet_lanes['rewritten_request_share'] or 0):.0f}% of "
                  f"the main loop's ledgered requests went out at a rewritten effort ({trans}); "
                  f"{100 * (fleet_lanes['non_judgment_token_share'] or 0):.0f}% of their output tokens fell in "
                  f"the mechanical or polling lane. The lane split is the direct effort gauge; the thinking "
                  f"share above stays a residual estimate over every request.\n")
        else:
            print("**Effort lanes** — no effort-phase ledger in this fleet (mods/effort-phase not loaded), so the "
                  "thinking share above is the only effort gauge.\n")
        if fleet_spawn:
            rules = ", ".join(f"{k} x{n}" for k, n in fleet_spawn["rules"].items()) or "none"
            print(f"**Spawn policy** — {fleet_spawn['decisions']} decisions in {fleet_spawn['sessions_with_ledger']} "
                  f"session(s), {fleet_spawn['enforced']} enforced ({rules}). A `would:` rule is a spawn the mod "
                  f"only logged, in a session it did not judge autonomous.\n")
        if fleet_boundary:
            paths = ", ".join(f"{k} x{n}" for k, n in fleet_boundary["paths"].items()) or "none"
            passes = ", ".join(f"{k} x{n}" for k, n in fleet_boundary["passes"].items()) or "none"
            per = fleet_boundary["per_shipped"]
            print(f"**Boundary compactions** — {fleet_boundary['compactions']} in "
                  f"{fleet_boundary['sessions_with_ledger']} of {len(sessions)} session(s)"
                  + (f", {per} per shipped issue" if per is not None else "")
                  + f": mean {fleet_boundary['mean_before'] or 0:,} → {fleet_boundary['mean_after'] or 0:,} tokens "
                  f"({paths}; {fleet_boundary['accepted']} accepted); looping turns passed through: {passes}. "
                  f"Tokens are the context of the last request before the boundary and of the next iteration's "
                  f"first request, so the mean after is the session floor the mod restarts each iteration at.\n")
        else:
            print("**Boundary compactions** — no loop-boundary ledger in this fleet (mods/loop-boundary not loaded), so "
                  "context accumulated across iterations up to the engine's own threshold.\n")
    else:
        print("- no usage data found in transcripts\n")
        print(tests_line + "\n")

    print("## Rate-limit windows\n")
    if peak_5h:
        print(f"| window | peak output tokens | window started |")
        print(f"|---|---|---|")
        print(f"| 5h (burst) | {peak_5h:,} | {peak_5h_at:%Y-%m-%d %H:%M UTC} |")
        print(f"| 168h (weekly) | {peak_wk:,} | {peak_wk_at:%Y-%m-%d %H:%M UTC} |")
        if peak_5h_cache_read:
            print(f"\nIn that same 5h window: **{peak_5h_cache_read:,} cache-read** and "
                  f"**{peak_5h_total:,} total billable** tokens "
                  f"({peak_5h_cache_read / peak_5h:,.0f}x the output volume). Output tokens are the "
                  f"sizing unit by convention, not by evidence — on 2026-08-06 a fleet was cut off at "
                  f"an output peak BELOW one a previous run had survived, which is what a limit "
                  f"metering some other quantity looks like. Record every column every run, and compare "
                  f"across runs ONLY within one `limit_kind`: three cutoffs once agreed on total "
                  f"billable to 0.08% while diverging 23% on output, and two of them were weekly limits "
                  f"against one per-session limit — unrelated ceilings coinciding.")
        # Mean exceeding the at-peak rate fingerprints a peak window that landed OUTSIDE the run under
        # review (overlap-counted concurrency inflates the divisor — e.g. an unscoped --since admitting
        # the morning-after interactive sessions). Heuristic, not proof: an idle-heavy fleet can trip it
        # legitimately, so WARN and let the operator re-scope; never refuse or alter a figure. Under a
        # session set no outsider can enter — the state loop filters on the requested keys and transcripts
        # are globbed by run key — so there the same inversion means members ran only part of the window,
        # and the banner names that with the in-window rate instead of re-scoping advice that does nothing.
        rate_inverted = (burn_rate_all is not None and peak_5h_rate is not None
                         and burn_rate_all > peak_5h_rate)
        # A fleet too short for a 5h window (a one-turn fixture, a run killed at its first pick) has no peak rate.
        print(f"\nAt the 5h peak: **{peak_5h_concurrency} concurrent sessions**, "
              f"**{'n/a' if peak_5h_rate is None else f'{peak_5h_rate:,}'} output tokens per session-hour**.  "
              f"Across all {len(sessions)} sessions ({session_hours:,.0f} session-hours) the mean is "
              f"{'n/a' if burn_rate_all is None else f'{burn_rate_all:,}'}"
              + (".\n" if rate_inverted else
                 " — lower because it pools idle and interactive sessions with fleet "
                 "ones. **Size with the peak rate, not the mean.**\n"))
        if peak_5h_in_window_rate is not None:
            print(f"Per in-window session-hour: **{peak_5h_in_window_rate:,}** "
                  f"({peak_5h_in_window_h:.2f} session-hours of the {peak_5h_concurrency} sessions fell inside the "
                  f"window, against the {peak_5h_concurrency * 5} the at-peak divisor assumes).\n")
        if rate_inverted and req_keys is not None and peak_5h_in_window_rate is not None:
            launch_note = ""
            if isinstance(launch_epoch, (int, float)):
                launch_dt = datetime.fromtimestamp(launch_epoch, timezone.utc)
                launch_note = (f" The window starts {peak_5h_at:%Y-%m-%d %H:%M UTC}, "
                               f"{(peak_5h_at.timestamp() - launch_epoch) / 3600:+.1f}h from the launch at "
                               f"{launch_dt:%Y-%m-%d %H:%M UTC}; a member attached after the fleet is the one "
                               f"out-of-run case a session set admits, since member transcripts are read without "
                               f"an upper bound.")
            print(f"> **The at-peak rate understates burn here — size on the in-window rate "
                  f"({peak_5h_in_window_rate:,}), not on {peak_5h_rate:,}.** {peak_5h_partial} of "
                  f"{peak_5h_concurrency} sessions ran only part of the 5h window ({peak_5h_in_window_h:.2f} "
                  f"in-window session-hours against {peak_5h_concurrency}x5={peak_5h_concurrency * 5}), so the "
                  f"all-sessions mean ({burn_rate_all:,}) exceeds the at-peak rate. This scope is a session set, "
                  f"so no outside session is inflating the divisor.{launch_note}\n")
        elif rate_inverted:
            print(f"> **The peak 5h window probably falls OUTSIDE the run under review — do not size "
                  f"on {peak_5h_rate:,}.** The all-sessions mean ({burn_rate_all:,}) EXCEEDS the "
                  f"at-peak rate, which the sizing guidance assumes cannot happen: "
                  f"`peak_5h_concurrency` counts sessions whose lifespan merely overlaps the window, "
                  f"so a window landing on post-fleet interactive sessions inflates the divisor and "
                  f"collapses the rate. The window starts {peak_5h_at:%Y-%m-%d %H:%M UTC} — check it "
                  f"against the fleet's own span and re-run with `--sessions` (or `--until`) if it "
                  f"falls outside.\n")
        if cutoff_groups:
            print("**This run was CUT OFF, so both peaks above are CEILINGS, not floors** — they bound "
                  "the allowance from above where an un-throttled run bounds it from below. This is the "
                  "one observation that can LOWER the next fleet's size; reporting it as a floor raises "
                  "the next fleet on evidence that argues for shrinking it. Size against the "
                  "cutoff-window meters below, not against the peak.\n")
        elif stall_groups:
            print("A stall group exists but no member's transcript carries a harness limit message, so "
                  "whether this run was cut off is NOT established — a machine sleep or daemon restart "
                  "leaves the same fingerprint. Treat the peaks as floors only after ruling out a quota "
                  "cutoff (see the stall fingerprint below); size nothing on this run until the cause "
                  "is known.\n")
        else:
            print("Both peaks are FLOORS on the real ceilings — they record what was survived, and every "
                  "observation comes from a run that was never throttled hard enough to notice. Size a "
                  "fleet so its projected burn stays under the observed peak, never up to a limit these "
                  "numbers do not establish. Scale by proportion — at concurrency `n` expect roughly "
                  f"`{peak_5h:,} x n/{peak_5h_concurrency}` per 5h window — and treat that as an "
                  "over-estimate: the rate sags as sessions are added, because merge-queue "
                  "serialization buys idle time.\n")
    else:
        print("- no timestamped usage found; rolling-window burn not computable\n")
    if fleet_rl:
        def reading(kind):
            pk = fleet_rl["peaks"].get(kind)
            if not pk:
                return "no reading"
            return (f"**{pk['percent']}% used** at {pk.get('at') or '?'} (`{pk['run_key']}`)"
                    + (f" on `{pk['account']}`" if pk.get("account") else ""))
        inh = fleet_rl.get("five_hour_inherited")
        lead = "A higher" if fleet_rl["peaks"].get("five_hour") else "The highest reading,"
        inherited_note = (f" {lead} {inh['percent']}% at {inh.get('at') or '?'} (`{inh['run_key']}`) fell in a 5h block already "
                          f"running when the fleet started, so it carries usage from before the launch and is left out of the "
                          f"peak and the verdict." if inh else "")
        tr = fleet_rl.get("five_hour_transient")
        transient_note = (f" A five_hour window showed on {tr['readings']} of the {tr['of']} reading(s) the fleet took in one 5h "
                          f"block ({tr['percent']}% at {tr.get('at') or '?'}, `{tr['run_key']}`) — a transient on an account whose "
                          f"other readings there carry only seven_day, so it is left out of the peak and the verdict." if tr else "")
        print(f"**Window readings** — {fleet_rl['sessions_with_history']} of {len(sessions)} session(s) kept a mods/rate-limits "
              f"history ({fleet_rl['readings']} readings): peak five_hour {reading('five_hour')} in a 5h block the fleet ran "
              f"from its start; peak seven_day {reading('seven_day')}.{inherited_note}{transient_note} These are the account's own meter, so "
              f"they answer what the token peaks above cannot — how close the 5h window came to its limit. Sessions on one "
              f"account share its windows, so the fleet's peak is the highest any of them saw.\n")
        if not fleet_headroom and inh and not fleet_rl["peaks"].get("five_hour"):
            print("**Headroom verdict** — none: no 5h block began inside the fleet's span, so every reading carries usage from "
                  "before the launch and cannot say how many sessions the window fits.\n")
        elif not fleet_headroom and tr and not fleet_rl["peaks"].get("five_hour"):
            print("**Headroom verdict** — none: the account reports no five_hour window, so there is no 5h block to size. The "
                  "weekly meter's movement over the fleet span is the account-side figure "
                  "(skills/fleet-retro/references/windows.md).\n")
        if fleet_headroom:
            hv = fleet_headroom
            more = hv["more_sessions"]
            verdict = (f"**{more} more session{'s' if more != 1 else ''} would have fit**" if more > 0 else
                       f"**{-more} too many: the window would have filled**" if more < 0 else
                       "**exactly at capacity — no room for another**")
            others = hv["other_sessions"]
            who = ("all this fleet's" if not others else
                   f"{hv['fleet_sessions_active']} of this fleet and {len(others)} other(s) on the same account: "
                   + ", ".join(f"`{o['run_key']}` ({o['project'] or 'project unknown'})" for o in others))
            print(f"**Headroom verdict** — at the peak reading ({hv['five_hour_pct']}% at {hv['at']}"
                  f"{', on `' + hv['account'] + '`' if hv.get('account') else ''}) the 5h block had run "
                  f"{hv['block_elapsed_h']}h of 5 and {hv['sessions_active']} session(s) were on the meter — {who} — burning "
                  f"~{hv['pct_per_session_hour']}% of the window per session-hour, so a whole block fits ~{hv['fits_sessions']} "
                  f"concurrent session(s) at this workload: {verdict}. The meter is account-wide and the count reads "
                  f"mods/rate-limits histories, so a session that kept none is invisible to it; the share assumes burn scales "
                  f"with the session count, and a reading moves only when "
                  f"the window moves a whole point — so take the fit as a bracket of one, not a count to the session.\n")
    else:
        print("**Window readings** — none: no session kept a mods/rate-limits history (`~/.claude/local/rate-limits/"
              "<session>.jsonl`), so how full the 5h window got is unmeasured. rate-limits@alienfast-claude must be enabled "
              "before a launch for its sessions to record one.\n")
    for c in cutoff_meters:
        print(f"- **cutoff-window meters** — in the 5h ENDING at {c['at']:%Y-%m-%d %H:%M UTC}, when the "
              f"allowance bound: **{c['output_tokens']:,} output**, "
              f"**{c['cache_read_tokens']:,} cache-read**, "
              f"**{c['total_billable_tokens']:,} total billable**. Carry all three to the next retro, "
              f"but compare them ONLY against a cutoff with the same `limit_kind` — a 5h window is the "
              f"wrong instrument for a weekly cutoff, and two different limits agreeing closely on one "
              f"column is a coincidence that reads exactly like a discovery (it happened: see "
              f"`trailing_at`).\n")
    if stall_groups:
        for g in stall_groups:
            # Distinct sessions, not marks — one session contributes several marks (longest silence
            # plus each limit-anchored gap), and the mark list printed as "8 sessions" on a 4-session
            # fleet (BF-1206).
            run_keys = list(dict.fromkeys(m[1]["run_key"] for m in g))
            keys = ", ".join(f"`{k}`" for k in run_keys)
            when = g[-1][0]
            lost = lost_seconds(g) / 3600
            clip_note = (f" (gaps clipped at the fleet deadline {fleet_deadline_dt:%H:%M UTC} — "
                         f"post-deadline quiet is wind-down)" if fleet_deadline_dt is not None else "")
            resumed = [m[2]["resumed"] for m in g if m[2]["resumed"]]
            kinds = sorted({m[1]["agg"]["first_limit_hit"][1] for m in g
                            if m[1]["agg"]["first_limit_hit"]})
            print(f"- **quota-stall fingerprint** — {len(run_keys)} sessions ({keys}) went quiet within "
                  f"120s of each other at {when:%Y-%m-%d %H:%M UTC}. "
                  f"A deadline wind-down ends sessions one at a time, each tagged; an account-level "
                  f"cutoff stops them together, mid-issue.")
            if kinds:
                lever = {"weekly": "**duration / total session-hours**, NOT concurrency",
                         "5-hour": "**concurrency (`n`)**",
                         "session": "**concurrency (`n`)** — despite the name. Measured 2026-08-14: "
                                    "`session` cutoffs reset on exact 5h boundaries and refuse every "
                                    "session then making a request, so it is the account-level 5h "
                                    "window; route it as `5-hour`",
                         "usage": "unknown — read the message text"}
                print(f"  Limit named by the harness: **{'/'.join(kinds)}**. "
                      + " ".join(f"The lever for `{k}` is {lever.get(k, 'unknown')}." for k in kinds)
                      + " Do not infer this from the stall's shape — the limits produce the same "
                        "synchronized-silence fingerprint and carry different levers.")
            lags = [m[2].get("recovery_lag_s") for m in g if m[2].get("recovery_lag_s") is not None]
            if lags and not any(l > 0 for l in lags) and any(m[2].get("resumed_before_reset") for m in g):
                reset_at = max(m[2]["reset_at"] for m in g if m[2].get("reset_at"))
                print(f"  **Resumed before the named reset ({reset_at:%Y-%m-%d %H:%M UTC}): no avoidable recovery "
                      f"lag.** The wait was the allowance's own, ended early from outside the loop (an "
                      f"operator switching accounts, say), so nothing here points at the recovery hook.")
            elif lags:
                worst = max(lags) / 3600
                avoidable = sum(l for l in lags if l > 0) / 3600
                print(f"  **Recovery lag: {avoidable:.2f} session-hours idle AFTER the allowance had "
                      f"already reset** (worst single session {worst:.2f}h). The allowance's own "
                      f"duration is unavoidable; this is not. A session cut off mid-iteration has no "
                      f"ScheduleWakeup pending (it is turn-ending by contract) and fires no Stop hook "
                      f"(an API-killed turn fires StopFailure instead), so only `hooks/auto-rewake.sh` "
                      f"can wake it — check `~/.claude/logs/auto-rewake.log` for whether it retried, "
                      f"stood down or was capped, `~/.claude/logs/auto-stall-watch.log` for whether the "
                      f"watcher flagged it, and whether anyone acted.")
            elif kinds:
                # This branch is the else of `if lags:` — it means NO RECOVERY LAG WAS COMPUTABLE, not
                # that no limit message exists (the kind two lines up came from one). Printing "no
                # limit message found" here contradicted the weekly limit the same block had just
                # named, on a run whose transcripts carried the message in every session (BF-1206).
                print("  Recovery lag not computable for this group: the limit message's reset time "
                      "did not parse to a wall-clock instant, or resume preceded the reset — the "
                      "cutoff itself IS established by the limit kind above.")
            else:
                print("  No harness limit message found in these transcripts, so the cause is NOT "
                      "established as an allowance cutoff — check for a machine sleep, a daemon "
                      "restart, or a network outage before sizing anything on this.")
            if resumed:
                print(f"  They resumed by {max(resumed):%Y-%m-%d %H:%M UTC} and drained normally, so "
                      f"their terminal tags and end-of-run bookkeeping look clean — **{lost:.1f} "
                      f"session-hours produced nothing**{clip_note}. Size the next fleet against the "
                      f"allowance this run actually had, not the wall-clock it was given.\n")
            else:
                print("  None emitted a terminal tag, so they never recovered. Check those worktrees "
                      "for unfinished work before reaping anything.\n")

    print("## Cross-run trend\n")
    if args.all:
        print("- not recorded for --all sweeps (an all-time pool is not a fleet); each windowed run "
              "adds one row to `tmp/fleet-metrics-history.jsonl`. Stored history:\n")
    if history:
        def cell(v, fmt="{}"):
            return fmt.format(v) if v is not None else "-"

        def pct(v):
            return f"{round(100 * v)}%" if v is not None else "-"
        print("| fleet start | n | hours | shipped | $/issue | ktok/issue | $/Mtok out | sub-final% | "
              "cycles | find/rev | C+H/rev | plan% | ctx>=200k% | filed/ship | ex/ship | vt/ship | st/ship | fresh% | idle% | "
              "thr% | hold% | rewr% | 5h% | ins/ship | t/kloc | np% | R | ceil% |")
        print("|" + "---|" * 28)
        for r in history[-6:]:
            mark = " ←" if r.get("session_set") == headline["session_set"] and not args.all else ""
            fs = (r.get("fleet_start") or "?")[:16].replace("T", " ")
            ktok = round(r["output_tokens_per_shipped"] / 1000) if r.get("output_tokens_per_shipped") else None
            print(f"| {fs}{mark} | {cell(r.get('sessions'))} | {cell(r.get('session_hours'))} | "
                  f"{cell(r.get('shipped'))} | {cell(r.get('cost_per_shipped_usd'), '${}')} | "
                  f"{cell(ktok)} | {cell(r.get('usd_per_mtok_output'), '${}')} | "
                  f"{pct(r.get('subagent_final_row_share'))} | "
                  f"{cell(r.get('avg_cycles'))} | {cell(r.get('findings_per_review'))} | "
                  f"{cell(r.get('crit_high_per_review'))} | {pct(r.get('plan_origin_share'))} | "
                  f"{pct(r.get('ctx_share_ge200k'))} | {cell(r.get('filed_per_shipped'))} | "
                  f"{signed_one(r.get('rspec_examples_per_shipped'))} | {signed_one(r.get('vitest_tests_per_shipped'))} | "
                  f"{signed_one(r.get('story_exports_per_shipped'))} | "
                  f"{pct(r.get('fresh_shipped_share'))} | {pct(r.get('idle_tail_share'))} | "
                  f"{pct(r.get('throttle_share'))} | {pct(r.get('hold_share'))} | {pct(r.get('rewritten_request_share'))} | "
                  f"{cell(r.get('peak_five_hour_pct'), '{}%')} | {cell(r.get('inserted_lines_per_shipped'))} | "
                  f"{cell(r.get('tests_per_kloc'), '{:.1f}')} | {pct(r.get('nopick_share'))} | "
                  f"{cell(r.get('census_filed_per_shipped'))} | {pct(r.get('bash_ceiling_share'))} |")
        if len(history) > 6:
            print(f"\n({len(history) - 6} earlier row(s) in the ledger, not shown)")
        print("\nRead $/issue as its two factors: ktok/issue is work per shipped issue (churn or harder "
              "issues — cycles, find/rev and plan% say which), $/Mtok out is billable context per unit "
              "of work (ctx>=200k% names the driver — the loop-boundary lever since 2026-10-09, the autocompact cap before). sub-final% is the share of "
              "subagent messages whose final usage row was written: below 100% that row's ktok/issue is a "
              "floor and its $/Mtok out a ceiling, and a `-` is a row measured before the gauge existed. "
              "ex/ship, vt/ship and st/ship are the tests-per-shipped gauges: the net rspec examples, vitest tests and story "
              "exports the fleet's landed ships added, per measured ship, and a `-` is a row recorded before the gauge (or that "
              "column) existed. ins/ship and t/kloc, appended after 5h% so earlier columns keep their positions, size-normalize them: "
              "the gross lines the same landed diffs inserted per measured ship, and net tests per thousand of those lines. The "
              "per-ship gauges move with issue size, so read a change in them against ins/ship and judge a rise by t/kloc. "
              "fresh% is the treadmill "
              "gauge: the share of shipped issues created during or within 7 days before the run. "
              "idle% is the pool-exhausted gauge: session-hours sessions sat on an empty or gated pool "
              "after their last ship — a deadline-drained session to the deadline, one that died "
              "holding only to its last turn — as a share of the fleet's summed transcript span. thr% is the "
              "headroom-throttle gauge: session-hours parked by fleet-headroom.sh's THROTTLE between picks, as a "
              "share of the same span; it overlaps idle% wherever a park ran past the last ship, and the Pool "
              "exhausted line says by how much. hold% is the mid-run hold gauge: session-hours sessions spent in PLANNED-HOLD or "
              "BLOCKED-HOLD (their `AUTO-CONTINUE: no pick` ticks), as a share of the same span; it counts a hold wherever it falls, "
              "so it overlaps idle% on the part of a hold past a session's last ship and thr% never, and it is the only gauge that "
              "sees a session held while a sibling kept shipping. rewr% is the effort-phase gauge: the share of the main "
              f"loop's ledgered requests sent at an effort other than the one the engine had set (the mechanical "
              f"and polling lanes); a `-` is a fleet with no effort-phase ledger. 5h% is the highest five_hour reading any "
              f"session's mods/rate-limits history recorded in a 5h block that began inside the fleet's span — a block already "
              f"running at launch carries earlier usage — the account's own meter, so read it beside n for headroom (the "
              f"Headroom verdict line does that arithmetic); a `-` is a fleet with no history or no such block. np%, appended "
              f"after t/kloc, is the no-pick gauge: session-hours over EVERY `AUTO-CONTINUE: no pick` tick, hold-tagged or not, as a "
              f"share of the same span — hold% plus the no-pick time no hold tag names (a candidate dropped as a sibling's "
              f"live-owned worktree, which a dead session's stamp can fake); a `-` is a row recorded before the gauge. R is the "
              f"census reproduction ratio: issues the fleet's own sessions created (the Filed (census) line) per shipped issue, "
              f"where filed/ship counts review-pipeline filings alone; a `-` is a row recorded before the gauge or measured "
              f"without a current census export. ceil%, appended last, is the share of main-loop foreground Bash calls of "
              f"{LONG_FOREGROUND_S}s or more that ran to the tool's {BASH_TIMEOUT_CEILING_S}s timeout — a machine-contention "
              f"signal to read beside n, which names no mechanism and counts waits written to run to the ceiling.\n")
    elif not args.all:
        print("- first recorded fleet — the trend accrues one row per windowed run in "
              "`tmp/fleet-metrics-history.jsonl`\n")

    print("## Flags\n")
    flagged = False
    for s in sessions:
        a, st = s["agg"], s["state"]
        rec, obs = set(st.get("shipped") or []), observed_ships(a)
        if s["ledger_missing"]:
            flagged = True
            span = ((a["last"] - a["first"]).total_seconds() / 3600) if a["first"] and a["last"] else 0.0
            print(f"- **`{s['run_key']}` ran without a surviving ledger** — an /auto session spanning "
                  f"{span:.1f}h with {len(obs)} observed ship(s) ({', '.join(sorted(obs)) or 'none'}) and "
                  f"no `tmp/auto-state-{s['run_key']}.json`. Its run bookkeeping was deleted (usually by "
                  f"a sibling's /auto Step 0 GC) or never written; the shipped/canceled/skipped/failed "
                  f"counts for this row come from transcript tags alone and undercount if the session "
                  f"was compacted.")
        off = s["ledger_offschema"]
        if off["normalized"] or off["dropped"]:
            flagged = True
            n_off = off["normalized"] + off["dropped"]
            print(f"- **`{s['run_key']}` ledger carries {n_off} off-schema entr{'y' if n_off == 1 else 'ies'} (objects where "
                  f"/auto writes bare ids)** — {off['normalized']} normalized to `.issue`"
                  + (f", {off['dropped']} dropped (no string id)" if off["dropped"] else "")
                  + "; every shipped/canceled count in this report reads the normalized ledger.")
        if a["loop_firings"] and a["wakeups"] == 0:
            flagged = True
            print(f"- **`{s['run_key']}` never armed a ScheduleWakeup** across {a['loop_firings']} "
                  f"loop firing(s) — the silent loop-death shape. Recorded status "
                  f"`{st.get('status')}`, terminal tags emitted: {a['terminal_tags']}.")
        # A session killed mid-loop arms wakeups normally and simply never terminates, so the
        # "never armed" flag above cannot see it (it requires wakeups == 0, making the two
        # mutually exclusive). Its signature is a still-`active` ledger with zero stop-wakeups —
        # which is also what a session that is STILL RUNNING looks like, so the liveness check is
        # what separates them; without it, a retro run mid-fleet calls every live session killed.
        # Killing a session in `claude agents` is the documented way to abort in-flight work
        # (skills/fleet-status/SKILL.md), so this is routine — and it always strands a Linear
        # claim and a preserved worktree for a human to clean up.
        if st.get("status") == "active" and a["wakeups"] > 0 and a["wakeup_stops"] == 0 \
                and a["terminal_tags"] == 0 \
                and not session_alive(st.get("pid"), st.get("pidStart")):
            flagged = True
            print(f"- **`{s['run_key']}` ended without recording an outcome** — ledger still "
                  f"`active` after {a['wakeups']} wakeup(s) and no stop-wakeup, so it was killed "
                  f"mid-loop or died. `~/.claude/daemon.log` separates the two (`bg settled <id> "
                  f"(killed)` for an operator kill; `bg retire <id>: … idle 60m|61m` for a session "
                  f"whose armed wakeup never fired), and `~/.claude/logs/auto-rewake.log` says what "
                  f"the recovery hook did about it."
                  + (f" Its last turn was {forfeited[s['run_key']]:.1f}h before the fleet deadline — "
                     f"FORFEITED session-hours, a session fault"
                     + (f"; the {held_tails[s['run_key']][0]:.1f}h before that it spent holding on the "
                        f"pool, which the Pool exhausted line counts" if s["run_key"] in held_tails else "")
                     + "." if s["run_key"] in forfeited else "")
                  + " Check for a stranded Linear claim and a preserved worktree.")
        # The complement of the kill shape above: the loop ENDED correctly — a terminal tag and/or
        # ScheduleWakeup(stop: true) — and only the ledger's terminal-status write was dropped.
        # Measured 2026-08-22 (3-session fleet): one session emitted `NO-CANDIDATES: fleet deadline
        # reached` and armed its stop wakeup one second later, having shipped all 3 of its issues,
        # but its ledger still read {"status":"active","reason":""} five hours later while both
        # siblings read `drained` with a populated reason. Do NOT key on the ledger mtime against
        # the deadline: the surviving write is the previous iteration's ship, which lands AFTER the
        # deadline (measured +15.0 min), so a mtime test would not fire on the session this was
        # written for. No liveness gate either, unlike the kill flag above: a stop-wakeup or a
        # terminal tag proves the loop is over by contract, while the recorded pid is the shared
        # fleet ROOT (alive while any sibling runs), so gating on it would suppress the flag
        # exactly when a mid-fleet operator needs it.
        if st.get("status") == "active" and (a["wakeup_stops"] > 0 or a["terminal_tags"] > 0):
            flagged = True
            print(f"- **`{s['run_key']}` wound down but never finalized its ledger** — it emitted "
                  f"{a['terminal_tags']} terminal tag(s) and {a['wakeup_stops']} stop-wakeup(s), so "
                  f"the loop ended as designed, but `status` is still `active` (reason "
                  f"'{st.get('reason') or ''}'). /auto Step 2's deadline gate (or a Step 4 halt row) "
                  f"owed a `drained`/`halted` write that never landed. Nothing is stranded and no "
                  f"work was lost — but /fleet-status reads this same field, so the session renders "
                  f"as live or wedged and invites a needless kill.")
        # Only an UNRECORDED ship is a fault. The reverse — recorded issues absent from the
        # transcript — is the ordinary result of a compacted session losing its earlier tags, and
        # flagging it buries the real signal under a false one on every long-running session.
        # Skipped when the ledger is gone entirely: "Step 4 never ran" would be a wrong diagnosis
        # (it did run; the file it wrote was deleted), and the ledger-missing flag above says it.
        if (obs - rec) and not s["ledger_missing"]:
            flagged = True
            print(f"- **`{s['run_key']}` shipped without recording it** — transcript shows "
                  f"{sorted(obs - rec)}, absent from the state file (recorded {sorted(rec) or '[]'}). "
                  f"Step 4 never ran; the run's own tally undercounts.")
        # The one cross-session flag: a drain nobody else saw. Computed above (early_drain) so the JSON
        # row carries H and K even below the emit threshold; the line fires only on a real forfeiture.
        ed = early_drain.get(s["run_key"])
        if ed and ed["hours"] >= 1 and ed["sibling_ships"] >= 1:
            flagged = True
            before = "the deadline" if ed["horizon"] == "deadline" else "its siblings' last activity"
            print(f"- **`{s['run_key']}` drained {ed['hours']}h before {before} while siblings picked "
                  f"and shipped {ed['sibling_ships']} more issue(s)** (reason '{st.get('reason') or ''}') "
                  f"— the pool was gated, not empty: a `blocks` chain behind in-flight work (now "
                  f"`BLOCKED-HOLD` in next-candidates.sh, a prose gate /auto must obey), an empty fetch "
                  f"the double-run also hit, a label flap, issues certified mid-run after the drain, or an epic scope "
                  f"drained to its keeper-gated remainder (`EPIC-DRAINED`) that the keeper then reopened. "
                  f"Read that session's last `/next` output and `linear-cli relations list` on the "
                  f"issues siblings shipped next. "
                  + (f"Forfeited ≈{ed['hours']} session-hours." if ed["horizon"] == "deadline" else
                     f"No deadline: these {ed['hours']}h are the siblings' own remaining run, including the "
                     f"{ed['sibling_ships']} issue(s) they picked after this drain — not forfeited capacity; the cost "
                     f"is at most the wait on those picks (compare each one's Linear createdAt with the drain time)."))
        # The mid-run hold: >=1h in PLANNED-HOLD / BLOCKED-HOLD while a sibling landed ships inside the hold intervals. A fleet
        # launched with mixed `backlog` tokens produces it, and neither idle% nor the drained-early flag can see it. Not a hold
        # whose every stating PLANNED-HOLD tick said Backlog had nothing pickable either (hold_gauge's `pool_ran_out`): next-candidates.sh
        # prints that clause only under the fallback, so the ticks themselves prove the token (the ledger's `backlog` does not
        # survive the next launch), and the hold is the pool running out — the landings inside it are siblings finishing in-flight
        # work, and the hours already sit in `held` and idle% (2026-10-20: four `backlog` sessions on an empty pool, three flags,
        # each read as a mixed launch). A BLOCKED-HOLD tick never prints the clause and does not count against the proof.
        # A hold whose ticks state Backlog candidates waiting flags with or without a landing, and says so: those ticks prove the
        # session ran without `backlog`, so a uniform launch reaches the same lever a mixed one does (2026-10-28: three sessions
        # held behind 2 candidates their own fleet filed, flagged only where a sibling's landing fell inside, read as mixed) —
        # unless a surviving ledger carries the token: the fallback opens only once nothing in Planned/Todo is pickable now, so a
        # candidate ranked pickable that no session can pick holds `backlog` sessions too (2026-11-09: a deleted session's stamp).
        hg = holds[s["run_key"]]
        if hg["hours"] >= 1 and not hg["pool_ran_out"]:
            landed = {}
            for o in sessions:
                if o is s:
                    continue
                n_in = sum(1 for when in landings[o["run_key"]].values()
                           if any(lo <= when <= hi for lo, hi in hg["intervals"]))
                if n_in:
                    landed[o["run_key"]] = n_in
            waiting = hg["backlog_waiting_max"]
            if landed or waiting:
                flagged = True
                kinds = ", ".join(f"{k} x{n}" for k, n in sorted(hg["kinds"].items()))
                who = ", ".join(f"`{k}` x{n}" + (" (carries `backlog`)" if sessions_by_key[k]["state"].get("backlog") else "")
                                for k, n in sorted(landed.items()))
                mixed = (" Its ledger lacks `backlog` while a sibling that landed ships carries it: a Planned/Todo column "
                         "that is gated parks only the sessions launched without the token."
                         if not st.get("backlog") and not s["ledger_missing"]
                         and any(sessions_by_key[k]["state"].get("backlog") for k in landed) else "")
                carries = bool(st.get("backlog")) and not s["ledger_missing"]
                gated = ("" if not waiting else
                         f" Its PLANNED-HOLD ticks named up to {waiting} Backlog candidate(s) waiting behind the gate although "
                         "its ledger carries `backlog`: the fallback opens only once nothing in Planned/Todo is pickable now, so a "
                         "candidate ranked pickable that no session could pick held it shut — read the ticks for the candidate "
                         "they dropped (a sibling's claim, or a dead session's worktree stamp reading alive)." if carries else
                         f" Its PLANNED-HOLD ticks named up to {waiting} Backlog candidate(s) waiting behind the gate, withheld "
                         "because it ran without `backlog`: a `backlog` launch would have worked them.")
                head = (f"held {hg['hours']:.1f}h while siblings landed {sum(landed.values())} ship(s)" if landed
                        else f"held {hg['hours']:.1f}h with Backlog candidates waiting behind the gate")
                print(f"- **`{s['run_key']}` {head}** — {hg['ticks']} no-pick tick(s) ({kinds})"
                      + (f"; landings inside the hold: {who}." if landed else ".") + mixed + gated
                      + (" `BLOCKED-HOLD` waits on a sibling's in-flight issue by design, so read its hours against that."
                         if "BLOCKED-HOLD" in hg["kinds"] else ""))
        # No-pick time no hold tag names: /auto ends untagged when every candidate drops as a sibling's live-owned worktree, which
        # is transient by design — an hour of it means the "live" owner is not.
        npg = nopicks[s["run_key"]]
        untagged_h = max(0.0, npg["hours"] - holds[s["run_key"]]["hours"])
        if npg["untagged_ticks"] and untagged_h >= 1:
            flagged = True
            print(f"- **`{s['run_key']}` sat {untagged_h:.1f}h on no-pick ticks no hold tag names** — {npg['untagged_ticks']} "
                  f"untagged of {npg['ticks']} no-pick tick(s), outside `held`. /auto ends untagged when every candidate drops "
                  f"as a sibling's live-owned worktree, a transient state: read the ticks for the worktree they name and run "
                  f"`~/.claude/scripts/wt-owner.sh` on it — a deleted session's stamp reading alive holds every session.")
        if a["dangling"]:
            flagged = True
            print(f"- `{s['run_key']}` has {a['dangling']} tool call(s) with no result — an "
                  f"unanswered prompt or a killed turn.")
        if a["linear_ratelimited"]:
            flagged = True
            print(f"- `{s['run_key']}` got {a['linear_ratelimited']} Linear RATELIMITED answer(s) — the account's per-user "
                  f"request window ran out (2,500/hour on an API key, shared by every session on the machine). Count the "
                  f"ranker runs in that hour across sessions, and check whether a pick re-ranked right after the error.")
        if a["classifier_blocks"]:
            flagged = True
            print(f"- `{s['run_key']}` hit {len(a['classifier_blocks'])} classifier block(s):")
            for c in a["classifier_blocks"][:3]:
                print(f"    - `{c}`")
        if a["classifier_unavailable"]:
            flagged = True
            print(f"- `{s['run_key']}` got {len(a['classifier_unavailable'])} classifier-unavailable result(s) — "
                  f"the check failed, not a denial, and the call is retried as-is; a wait over 2 min has so far "
                  f"always been the host asleep (`pmset -g log`), never the service:")
            for label, secs in a["classifier_unavailable"][:3]:
                wait = "wait unknown" if secs is None else f"{secs:.0f}s" if secs < 120 else f"{secs / 60:.1f} min"
                print(f"    - `{label}` after {wait}")
        rw = rewakes.get(s["run_key"])
        if rw and rw["spurious"]:
            flagged = True
            print(f"- **`{s['run_key']}` was rewoken {rw['spurious']} time(s) while it was already "
                  f"working** — of {rw['stop']} `rewake kind=stop` decision(s) in "
                  f"`{REWAKE_LOG}`, {rw['spurious']} had a turn open between the arm "
                  f"hooks/auto-rewake.sh waited on and the injection that rewake produced, so the "
                  f"session was never silent. {rw['injected']} injected turn(s) landed here, each "
                  f"telling a healthy loop to run another iteration; they arrive as "
                  f"`task-notification` and are main-loop output in every other table.")
            for c in rw["spurious_lines"][:3]:
                print(f"    - `{c}`")
    # The gate reads the account's own window meter and fails open without one, so a session whose every probe answered
    # `source=none` ran the whole fleet ungated: nothing would have parked it short of a mid-issue cutoff. The same fault wore a
    # different face before 2026-10-13 — the token-sum probe parked 6.2 session-hours on its built-in default on 2026-10-04/05.
    blind = {k: v for k, v in throttle.items() if v["probes"] and v["sources"].get("none", 0) == v["probes"]}
    if blind:
        flagged = True
        who = ", ".join(f"`{k}` ({v['probes']} probe{'s' if v['probes'] != 1 else ''})" for k, v in sorted(blind.items()))
        print(f"- **Headroom gate ran blind** — {who}: every fleet-headroom.sh probe answered `source=none` (no "
              f"mods/rate-limits reading for the session or the machine), so the gate failed open on every pick and nothing "
              f"would have parked the session short of a mid-issue cutoff. rate-limits@alienfast-claude must be enabled before "
              f"launch; /fleet-launch prints the burst reading, so check that line before the next run.")
    unmetered = {k: v["sources"]["unmetered"] for k, v in throttle.items() if v["sources"].get("unmetered")}
    if unmetered:
        who = ", ".join(f"`{k}` ({n}/{throttle[k]['probes']})" for k, n in sorted(unmetered.items()))
        print(f"- Headroom gate unmetered — {who}: on these probes the account reported no five_hour window (a subscription with "
              f"no 5-hour window — Claude Ultra — reports only seven_day), so the gate read the weekly window against its own "
              f"reserve instead (fleet-headroom.sh --weekly-reserve; before 2026-11-02 it passed every such pick). Not a fault, "
              f"but every 5h-keyed gauge above covers only the hours the meter carried the window "
              f"(skills/fleet-retro/references/windows.md); the weekly is the account's only window there — cswap rotates on it "
              f"and the gate parks on it.")
    if api_err:
        flagged = True
        kinds = ", ".join(f"`{k}` x{n}" for k, n in api_err["by_kind"].items())
        print(f"- **API errors** — {api_err['count']} refused request(s) in {len(api_err['sessions'])} of {len(sessions)} "
              f"session(s) ({api_err['main']} main loop, {api_err['subagent']} subagent) between {api_err['first'] or '?'} and "
              f"{api_err['last'] or '?'}: {kinds}. One kind across most sessions in one window is the API edge or the machine's "
              f"network, not a session fault; read what each session did next — paused and retried, or dropped the step the "
              f"refused subagent was carrying.")
    # fleet-launch.sh checks only that mods/loop-boundary is enabled, not that it fires; its first fleet (2026-10-10) passed
    # every looping turn as `prefix`, and the context gauge read the uncompacted run as the mod working.
    if fleet_boundary and all_shipped and fleet_boundary["accepted"] == 0:
        flagged = True
        passes = ", ".join(f"`{k}` x{n}" for k, n in fleet_boundary["passes"].items()) or "none"
        tried = fleet_boundary["compactions"]
        print(f"- **`loop-boundary` compacted nothing across {len(all_shipped)} shipped issue(s)** — "
              f"{fleet_boundary['sessions_with_ledger']} session(s) carried its ledger"
              + (f"; {tried} boundary attempt(s), none accepted (read the rows' `skipped`/`error`)" if tried else "")
              + f"; looping turns passed through: {passes}. The mod is loaded but never fired, so these sessions had no "
              f"compaction between iterations: read the context gauge as uncapped, not as the mod working.")
    code_free = sorted({i for s in sessions for i in s["agg"]["no_code"]} & all_shipped)
    missing = [i for i, m in merged.items() if not m["commit"] and i not in code_free]
    if missing:
        flagged = True
        print(f"- **Shipped but no commit found**: {', '.join(missing)} — verify before trusting the count.")
    if code_free:
        print(f"- Code-free ships — {', '.join(code_free)}: finish-merge.sh printed NO-CODE: (no commits beyond source — a "
              f"deploy-gated measurement or a keeper issue), so there is no landing commit to find; not a missing merge.")
    no_verdict = sorted(i for i in all_shipped if i not in verdict_issues_all)
    if no_verdict:
        flagged = True
        print(f"- **Shipped with no persisted review verdict**: {', '.join(no_verdict)} — either "
              f"/quality-review never persisted (its Output-block mandate failed) or the issue shipped "
              f"outside the review pipeline. The churn table undercounts by these.")
    malformed = [v for v in verdicts if v["missing_fields"]]
    if malformed:
        flagged = True
        detail = "; ".join(f"{v['issue']} (no {', '.join(v['missing_fields'])} line)" for v in malformed)
        print(f"- **Off-schema verdict body**: {detail} — composed as free-form prose instead of the "
              f"Output-block schema, so its findings data is unparseable and the churn totals "
              f"undercount. The review ran; only the machine-readable record is lost.")
    # The block stays block-scoped on purpose: a file-wide read would fold deferred and open items' tags into the
    # resolved-findings mix. So name the verdict instead, and say whether its tags exist somewhere a human can recover.
    untagged = [v for v in verdicts if v["resolved"] > 0 and not v["missing_fields"] and not sum(v["sev"].values())]
    if untagged:
        flagged = True
        detail = "; ".join(
            f"{v['issue']} (`{v['path']}` — {v['sev_tags_in_file']} severity tag(s) elsewhere in the file)"
            if v["sev_tags_in_file"] else f"{v['issue']} (`{v['path']}` — no severity tags anywhere in the file)"
            for v in untagged)
        print(f"- **Resolved findings with no severity tag in the `Findings resolved:` block**: {detail} — the "
              f"count is read but the retro scans tags only inside that block (up to the next unindented line), so "
              f"these findings add nothing to the severity mix, the origin mix or the trend ledger's plan% column. "
              f"Tags elsewhere in the file are recoverable by hand; the schema puts them in the block's parenthetical.")
    no_edges = [v["issue"] for v in verdicts if v["filed"] and not v["edges_recorded"]]
    if no_edges:
        flagged = True
        print(f"- **Filed issues with no `Collision edges:` record**: {', '.join(sorted(no_edges))} — "
              f"the verdict names deferred filings but never says whether sibling edges were wired or "
              f"none were owed, so retro Step 4's edge audit starts blind on these (unwired "
              f"same-mechanism siblings recurred on two consecutive fleets; BF-1226).")
    cur_ex, cur_vt, cur_st = (tests["rspec_examples_per_shipped"], tests["vitest_tests_per_shipped"],
                              tests["story_exports_per_shipped"])

    prev_kloc = prev_tests.get("tests_per_kloc") if prev_tests else None
    prev_ins = prev_tests.get("inserted_lines_per_shipped") if prev_tests else None
    cur_kloc, cur_ins = tests["tests_per_kloc"], tests["inserted_lines_per_shipped"]
    # The sum is over the gauges both fleets measured: one gauge rising while the others fall is a shift between layers.
    pairs = [(c, p) for c, p in ((cur_ex, prev_ex), (cur_vt, prev_vt), (cur_st, prev_st)) if c is not None and p is not None]
    # Either figure moves alone with issue size, so the flag needs both: larger ships raise the per-ship count while tests per
    # 1,000 inserted lines fall (2026-11-03: landings averaged 1,620 inserted lines against 658 the fleet before), and smaller
    # ships raise the density while the per-ship count falls (2026-11-13: 351 against 536, 33.2 tests/kloc against 24.4 and a
    # summed +11.6 against +13.1).
    cur_sum, prev_sum = sum(c for c, _ in pairs), sum(p for _, p in pairs)
    if cur_kloc is not None and prev_kloc is not None and cur_kloc > prev_kloc and pairs and cur_sum > prev_sum:
        flagged = True
        print(f"- **Tests per shipped issue rose**: rspec {signed_one(cur_ex)} vs {signed_one(prev_ex)}, vitest "
              f"{signed_one(cur_vt)} vs {signed_one(prev_vt)}, stories "
              f"{signed_one(cur_st)} vs {signed_one(prev_st)} (summed over the gauges both fleets measured: "
              f"{signed_one(cur_sum)} vs {signed_one(prev_sum)}); tests/kloc {cur_kloc:.1f} vs "
              f"{prev_kloc:.1f}, ins/ship {'-' if cur_ins is None else cur_ins} vs {'-' if prev_ins is None else prev_ins} — "
              f"ships are adding tests where the issue sits rather than where the mechanism lives; read the project's layer contract and route the duplicate "
              f"arms to /test-sweep")
    no_merge = [i for i, m in merged.items() if m["commit"] and not m["merge"]]
    if no_merge:
        print(f"- Landed without a merge commit of either shape — no `Merge <ID>` and no "
              f"`Merge pull request #N from …<id>` (usually a fast-forward, worth one check): "
              f"{', '.join(no_merge)}")
    if not flagged:
        print("- None. Every session armed its heartbeat, recorded its outcome, and hit no blocks.")

    print("\n## Slowest calls\n")
    for s in sessions:
        gaps = sorted(s["agg"]["gaps"], reverse=True)[:3]
        if gaps:
            print(f"- `{s['run_key']}`: " + "; ".join(f"{g[0] / 60:.0f}m {g[1]} ({g[2][:52]})" for g in gaps))
    return 0


if __name__ == "__main__":
    sys.exit(main())
