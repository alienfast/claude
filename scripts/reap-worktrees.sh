#!/bin/bash
# reap-worktrees.sh — reclaim completed/abandoned /start wt worktrees.
#
# /start wt creates a worktree at <repo>/.claude/worktrees/<issue-lower> (see start-wt-setup.sh).
# Three flows leave that worktree behind, and nothing else reclaims it afterward:
#
#   1. `/finish pr` (worktree mode) — the PR merges asynchronously on GitHub *later*, so /finish
#      cannot clean up at the time it runs; the SHIPPED-PR tag tells the user to remove the worktree
#      after the PR lands, but that hand-off is manual and easily forgotten.
#   2. An issue Canceled/Done directly in Linear (no live /start session) — /start Step 8.5 only
#      surfaces cleanup while a session is running, so a cancel outside that window orphans the worktree.
#   3. `/finish merge` whose cleanup failed — finish-merge.sh lands the merge, then `git worktree remove`
#      refuses over an untracked or modified file it will never --force past; it prints CLEANUP-FAILED and
#      leaves the worktree, its branch, and its refs/finish-merge orig ref behind (2026-10-07: eleven basefund
#      issues, a tool-written AGENTS.md in each). The branch tip is then a sibling of source, not an ancestor,
#      so "merged" here is also decided by content (content_contained below).
#
# This is the missing reconciler: a local launchd job (reap-worktrees-cron.sh) runs it periodically.
# It mirrors the deferred-merge drainer (drain-merge-queue.sh + merge-queue.sh): pure shell + git,
# best-effort gh/linear, per-repo serialized via with-repo-lock.py against the SAME key finish-merge.sh
# uses, so a reap can never race an in-flight `/finish merge`.
#
# REAP DISCIPLINE — destroy only on positive evidence of completion, never on mere inactivity:
#   A worktree is reaped iff ALL hold:
#     • PROVENANCE: /start wt created it — its per-worktree config carries the start.source-branch stamp
#       start-wt-setup.sh writes, or a sidecar identity loads for it — or the user opted it in with
#       `git config --worktree reap.managed true`. Every rule below encodes the /start wt lifecycle (one
#       issue, one branch, merged once = done); a hand-made or EnterWorktree worktree has no stamp and no
#       such lifecycle — for one the user iterates in and merges repeatedly, "merged" is its resting state
#       after every round. Measured 2026-09-08: api-memo, hand-made, clean and three hours idle, was reaped
#       eight minutes after hotfixes landed on origin/main, and its branch deleted with it. Reported KEEP.
#     • NOT PINNED: `git config --worktree reap.keep true` keeps any worktree, stamped or not, until it is
#       unset; only a queued merge outranks it (the drainer removes that worktree when its merge lands).
#     • completion evidence (any one):
#         - its branch is merged into its source branch or the repo default: an ancestor of it, OR contained
#           by content — a dry-run merge (`git merge-tree --write-tree <ref> <branch>`) yields <ref>'s own
#           tree, which is how a finish-merge.sh divergent merge reads afterwards — OR
#         - its PR state is MERGED (gh), OR
#         - its Linear issue state type is terminal: completed|canceled|duplicate.
#     • no unsaved commits: every commit on the branch is reachable from a durable ref — it is
#       merged into mainline OR present on its origin remote-tracking branch (pushed).
#     • clean working tree: `git status --porcelain` is empty, i.e. no tracked modifications and no
#       untracked non-ignored files. We NEVER pass --force, so untracked work is never destroyed;
#       gitignored scratch (tmp/, node_modules) does not block removal.
#     • no in-flight deferred merge: no <repo>/.claude/merge-queue/<issue>.json marker.
#     • NOT a live/in-progress worktree — EVERY liveness guard must pass (added after PL-459, where
#       this reaper removed a freshly-created worktree mid-implementation: a zero-commit branch is
#       trivially an ancestor of its source, so the "merged" evidence fired on a worktree whose owning
#       session had just set it up; its edits then landed in the main checkout because the worktree's
#       .git was gone):
#         - NOT IN USE (guard C): no live Claude harness process has its cwd inside the worktree — the direct
#           process signal (lsof + the harness comm allowlist), independent of the stamp and of git activity,
#           and it outranks every evidence rule. A session that merges from inside the worktree and keeps
#           working, or finishes one issue and plans the next in the same worktree, does no git ops for hours
#           while "merged" or "issue terminal, zero commits" both read as done: three interactive sessions
#           were reaped that way in one week (2026-09-23 BF-2074 twice, 2026-09-24 BF-2101), each then TERMed
#           by the orphan sweep for sitting in the directory this script had just removed.
#         - IDLE: no git activity in the worktree within WORKTREE_REAP_GRACE_MIN minutes (default 60) —
#           the per-worktree index mtime is stale, indicating no live session is touching it. A live
#           session's frequent git ops (checkpoints, add, status) keep the index fresh; it goes stale
#           only after the session ends.
#         - COMMITTED WORK, or completion evidence that does not depend on it. A zero-commit branch
#           (tip == baseline) is what PL-459 tripped over, so for one the trivially-true "merged"
#           evidence — by ancestry or by content, it satisfies both — does not count. Evidence INDEPENDENT
#           of commit count still does: a terminal Linear
#           issue means the work is over whether or not it ever earned a commit, and an owning session
#           that is provably dead or has released its claim (wt_owner_alive) means nobody is coming back
#           for it. So a `/start wt` worktree whose issue was canceled in Linear before the first commit,
#           or whose session died before it, IS reaped — idle and a clean tree still required, which
#           together leave nothing recoverable to lose. (Guard skipped when no baseline is recorded —
#           pre-identity-stamp/legacy worktrees keep prior behavior.)
#   ABANDONED-for-resumption worktrees (branch unmerged, PR open, issue still active) fail the
#   evidence test and are preserved automatically — no special-casing needed.
#
# KNOWN LIMITATIONS (accepted trade-offs; each leans toward keeping work safe):
#   • Guard C sees a session only where its cwd is: a session that drives a worktree from OUTSIDE it (cwd in
#     the main checkout, `git -C <wt> …`) is invisible to it and is covered by the index-mtime guard alone —
#     which a worktree whose work is ALREADY merged/PR-merged/issue-terminal, then git-idle past the grace,
#     still fails. That was every reap before guard C existed; it is now narrow, and `reap.keep` closes it for
#     a worktree you mean to return to. Without lsof guard C stands down for the pass (WARNed once) and that
#     pre-guard-C behavior is what runs. No heartbeat backs the index guard: the owning session's job-dir
#     mtime was evaluated and rejected (it tracks dir creation, not activity). The stamped owner tuple
#     (wt_owner_alive and the WTID_OWNER_* globals) IS a true session signal, but it only ever reports
#     that a session is GONE — nothing refreshes it while one works — so it is consulted where absence
#     is the question: guard A below.
#   • Owner death/release is reap-side evidence only for a zero-commit worktree, and it under-fires in a
#     fleet: every `claude agents` session resolves the same fleet-ROOT harness pid, so a session that
#     dies while its root still runs reads `alive` and its worktree stays preserved until the root exits.
#     `released` is what covers the interim — /auto's documented walk-away paths call wt-disown.sh.
#     Reaping on `released` deliberately includes /auto's stall/park worktrees, whose issues are still
#     resumable: a zero-commit CLEAN worktree holds nothing, so deletion is lossless by construction —
#     the issue's next start re-forks an identical worktree in seconds: a park, and an empty orphan /auto's
#     sweep returns, sit in Planned for the ranking; a stall stays In Progress, which no unattended path
#     offers, until a typed /auto <ID> or /start resumes it. The same bound caps the `dead` verdict's
#     inherited risk: its evidence quality is wt-identity.sh's harness recognition (a comm allowlist), so
#     a live session whose harness comm falls outside that allowlist — a nonstandard wrapper binary, or a
#     misconfigured CLAUDE_HARNESS_PID pointing at one — can read as dead, and lose only an empty,
#     re-creatable directory.
#   • The zero-commit + terminal-issue reap narrows the PL-459 mechanism rather than closing it: a live
#     session idle past the grace, on an issue canceled underneath it, still loses its worktree DIR (not
#     its work — the clean-tree and zero-commit facts are what make it empty), and would write to the
#     main checkout if it then resumed. Accepted: reaching that window takes a terminal issue AND
#     idleness AND nothing uncommitted, which in combination is not a session in progress.
#
# Each pass also sweeps what a removed worktree leaves behind: the branch and refs/finish-merge orig ref a
# landed merge kept when its directory later went by hand (sweep_merged_branch_leftovers), host processes
# whose cwd was inside it (sweep_orphan_processes), its docker stack (sweep_orphan_stacks), and its identity
# sidecar under .claude/worktree-identity/ when no removal path deleted it (sweep_stale_identity_sidecars) —
# each documented at its definition. A worktree this script reaps loses its orig ref with its branch.
#
# Subcommands:
#   reap [<repo_root>]   Reap eligible worktrees. No arg → every registered repo (the launchd path).
#                        Mutating; serialized per repo under the common-git-dir lock.
#   list [<repo_root>]   Dry run: print the verdict for every worktree, mutate nothing, take no lock.
#   __reap_one <repo>    Internal: the per-repo body, invoked by `reap` under the lock.
#
# Registered repos are the union of two self-registering newline lists: ~/.claude/worktree-repos.txt
# (written by start-wt-setup.sh at every worktree birth — the complete set) and
# ~/.claude/merge-queue-repos.txt (repos that have deferred a merge — a subset, included for safety).

set -eo pipefail

SELF="$HOME/.claude/scripts/reap-worktrees.sh"
LOCK_HELPER="$HOME/.claude/scripts/with-repo-lock.py"
WT_SUBDIR=".claude/worktrees"
MQ_SUBDIR=".claude/merge-queue"
WT_REGISTRY="$HOME/.claude/worktree-repos.txt"
MQ_REGISTRY="$HOME/.claude/merge-queue-repos.txt"
# Liveness grace (minutes): a worktree whose index was touched within this window is treated as having
# a live session and is never reaped. Default 60 (= the launchd reap interval), so only worktrees idle
# for a full cycle are eligible. Override via env for testing or a different cadence. VALIDATED to a
# positive integer — a non-numeric or 0/negative value would otherwise make the arithmetic below
# evaluate to 0 (silently disabling the guard) or raise a `set -e` error that aborts the whole run.
REAP_GRACE_MIN="${WORKTREE_REAP_GRACE_MIN:-60}"
case "$REAP_GRACE_MIN" in
  '' | *[!0-9]* | 0 | 0[0-9]* )
    echo "reap-worktrees.sh: WORKTREE_REAP_GRACE_MIN='$REAP_GRACE_MIN' is not a positive integer; using 60." >&2
    REAP_GRACE_MIN=60 ;;
esac
# An all-digits value can still be too large: recent_activity()'s `REAP_GRACE_MIN * 60` is fixed-width
# shell arithmetic, and a huge value would wrap (possibly negative) instead of erroring — silently
# disabling liveness guard B. Cap at 7 digits (up to 9,999,999 minutes, ~19 years) and fall back the
# same way as the non-numeric case above.
if [ "${#REAP_GRACE_MIN}" -gt 7 ]; then
  echo "reap-worktrees.sh: WORKTREE_REAP_GRACE_MIN='$REAP_GRACE_MIN' is out of range; using 60." >&2
  REAP_GRACE_MIN=60
fi

err()  { echo "reap-worktrees.sh: $*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# Seconds a docker call in the stack sweep may take before it counts as failed (stack-slot bounds its docker probes at 5). Overridable for tests;
# anything but a small positive integer falls back to the default.
STACK_DOCKER_BOUND_SECS="${REAP_STACK_DOCKER_BOUND_SECS:-5}"
case "$STACK_DOCKER_BOUND_SECS" in
  '' | *[!0-9]* | 0 | 0[0-9]* | ???*) STACK_DOCKER_BOUND_SECS=5 ;;
esac

# Reuse the shared worktree-identity loader (defines wt_identity_load, which arbitrates the three
# identity tiers against each other and returns the winner whole). Guarded so a missing library never
# aborts the reaper — recorded_baseline falls back to a direct git-config read when it is unavailable.
# shellcheck source=/dev/null
[ -f "$HOME/.claude/scripts/wt-identity.sh" ] && . "$HOME/.claude/scripts/wt-identity.sh"

# Absolute common-git-dir for a repo — the lock key finish-merge.sh uses (its "Lock key" comment),
# so holding it here makes a reap mutually exclusive with any in-flight /finish merge of the same repo.
# --path-format=absolute returns git's own absolute form, identical from any worktree or the main
# checkout, and avoids the MSYS `pwd -P` divergence the old `cd … && pwd -P` had (see standards/git-windows.md
# "Comparing paths").
repo_key_for() {
  local repo="$1" key
  key=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  { [ -n "$key" ] && [ "$key" != "/" ]; } || return 1
  printf '%s\n' "$key"
}

# Repo default branch: origin/HEAD's target, else a local main/master, else "main".
default_branch_for() {
  local repo="$1" ref
  ref=$(git -C "$repo" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then printf '%s\n' "${ref#refs/remotes/origin/}"; return 0; fi
  local b
  for b in main master; do
    git -C "$repo" rev-parse --verify --quiet "refs/heads/$b" >/dev/null 2>&1 && { printf '%s\n' "$b"; return 0; }
  done
  printf 'main\n'
}

# True iff <dir> is its OWN registered linked worktree. A linked worktree carries its own .git
# gitdir-pointer FILE and its git dir is <main>/.git/worktrees/<name>; an orphaned remnant (a husk that a
# session's ledger writes recreated after the worktree was removed — reclaim_husk — or a partial Windows
# removal that deleted the pointer but couldn't unlink locked node_modules / long paths) has
# no .git, so `git -C "$dir" rev-parse` silently resolves UP to the main checkout's .git — every git
# query in evaluate_worktree would then read MAIN's state (notably a constantly-fresh index, which
# recent_activity() misreads as "active"). We detect this via git's own structure (the absolute git
# dir sits under a worktrees/ admin dir), NOT a path-string comparison: on Windows/MSYS `pwd -P`
# normalizes inconsistently across C:/ vs /c/ vs mount aliases (e.g. /tmp), so resolved-path equality
# is unreliable. The `.git`-pointer gate is what actually rejects an orphan (it has none, so rev-parse
# would walk up to main); the pattern then confirms the resolved git dir is worktree-shaped —
# `*/worktrees/*` covers both the standard layout (…/.git/worktrees/<name>) and submodule /
# separate-git-dir repos (…/.git/modules/<name>/worktrees/<name>), rather than hard-coding a `.git` name.
is_registered_worktree() {
  local dir="$1" gd
  [ -e "$dir/.git" ] || return 1
  gd=$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gd" in */worktrees/*) return 0 ;; *) return 1 ;; esac
}

# Is <child> an ancestor of <parent>? False (not erroring) when <parent> doesn't resolve.
is_ancestor() {
  local repo="$1" child="$2" parent="$3"
  git -C "$repo" rev-parse --verify --quiet "$parent" >/dev/null 2>&1 || return 1
  git -C "$repo" merge-base --is-ancestor "$child" "$parent" 2>/dev/null
}

# True when <ref> already carries <branch>'s content: a dry-run merge of <branch> into <ref> yields <ref>'s own
# tree. This is what finish-merge.sh's divergent merge looks like afterwards — it lands a NEW merge commit on
# source (parents [source, the branch's original tip], the worktree's resolved tree) and leaves the worktree
# branch's own tip a sibling of source, which is_ancestor can never see: eleven basefund worktrees read
# "active" that way on 2026-10-07. A conflict exits 1 and still prints a tree id on its first line, and a git
# without --write-tree (< 2.38) exits non-zero too; both read as not merged. A zero-commit branch is trivially
# contained, so guard A gates this exactly as it gates the ancestor test (PL-459).
content_contained() {
  local repo="$1" branch="$2" ref="$3" out tree
  tree=$(git -C "$repo" rev-parse --verify --quiet "${ref}^{tree}" 2>/dev/null) || return 1
  out=$(git -C "$repo" merge-tree --write-tree "$ref" "$branch" 2>/dev/null) || return 1
  [ -n "$tree" ] && [ "${out%%$'\n'*}" = "$tree" ]
}

# Echo how <branch> is merged into <ref> — the ref alone (an ancestor) or "<ref> (by content)" — or nothing.
merged_into_ref() {
  local repo="$1" branch="$2" ref="$3"
  if is_ancestor "$repo" "$branch" "$ref"; then printf '%s\n' "$ref"; return 0; fi
  if content_contained "$repo" "$branch" "$ref"; then printf '%s (by content)\n' "$ref"; return 0; fi
  return 1
}

# Echo the first durable ref the branch is merged into (local/remote source, local/remote default),
# or nothing. Empty result ⇒ not merged anywhere we consider mainline.
merged_into() {
  local repo="$1" branch="$2" source="$3" def ref
  def=$(default_branch_for "$repo")
  for ref in "$source" "origin/$source" "$def" "origin/$def"; do
    [ -n "$ref" ] || continue
    merged_into_ref "$repo" "$branch" "$ref" && return 0
  done
  return 1
}

# The ref finish-merge.sh keeps a worktree branch's original tip under (its orig_ref), deleted with the branch.
orig_ref_for() { printf 'refs/finish-merge/%s-orig\n' "$(printf '%s' "$1" | tr '/' '-')"; }

# True when every commit on <branch> is present on its origin remote-tracking branch (pushed).
# Uses refs/remotes/origin/<branch> directly rather than @{upstream}, so it holds even when /finish
# pushed without -u (no upstream configured). Branch names with slashes (rosskevin/pl-380-…) are fine.
is_pushed() {
  local repo="$1" branch="$2" rb="refs/remotes/origin/$2" ahead
  git -C "$repo" rev-parse --verify --quiet "$rb" >/dev/null 2>&1 || return 1
  ahead=$(git -C "$repo" rev-list --count "$rb..$branch" 2>/dev/null || echo 1)
  [ "$ahead" = 0 ]
}

# Best-effort: is the branch's PR merged on GitHub? Empty/!MERGED/offline/no-gh ⇒ non-zero (unknown).
pr_is_merged() {
  local repo="$1" branch="$2" state
  have gh || return 1
  state=$(cd "$repo" && gh pr view "$branch" --json state --jq .state 2>/dev/null || true)
  [ "$state" = "MERGED" ]
}

# Best-effort Linear state type for an issue (completed|canceled|started|…); empty on any failure.
linear_state_type() {
  local issue="$1"
  # linear-cli installs to ~/.cargo/bin, which is not on a non-interactive PATH.
  export PATH="$HOME/.cargo/bin:$PATH"
  have linear-cli || return 0
  have jq || return 0
  # `issues get -o json` omits state.type (only state.name); query it via the API.
  linear-cli api query -q -o json -v id="$issue" \
    'query($id:String!){issue(id:$id){state{type}}}' 2>/dev/null \
    | jq -r '.data.issue.state.type // empty' 2>/dev/null || true
}

# The baseline (fork-point) commit /start recorded for this worktree, or empty if none is recorded.
# Reuses wt_identity_load when available (only sidecars whose recorded WT_DIR matches this worktree are
# eligible, so a stale same-issue sidecar can't supply a wrong baseline, and the surviving tiers are
# arbitrated by corroboration). Falls back to a direct git-config read if the loader isn't sourced.
# Empty ⇒ legacy/pre-stamp worktree, and the zero-commit guard then no-ops.
recorded_baseline() {
  local repo="$1" dir="$2" slug="$3"
  if declare -f wt_identity_load >/dev/null 2>&1 && wt_identity_load "$dir" "$slug"; then
    printf '%s' "$WTID_BASELINE"
    return 0
  fi
  git -C "$dir" config --worktree --get start.baseline-sha 2>/dev/null || true
}

# reap.keep as the user wrote it: pinned unless unset or parsing false, so a mistyped value ("tru") still
# keeps — a pin is a request to preserve, and the only safe reading of an ambiguous one is yes. A repo
# without extensions.worktreeConfig fails every --worktree read (rc 128), which reads as unset here.
is_pinned() {
  local dir="$1" raw
  raw=$(git -C "$dir" config --worktree --get reap.keep 2>/dev/null || true)
  [ -n "$raw" ] || return 1
  [ "$(git -C "$dir" config --worktree --get --type=bool reap.keep 2>/dev/null || echo invalid)" != false ]
}

# True when /start wt created this worktree (header, PROVENANCE): start.source-branch is the oldest key the
# stamp writes; a loadable sidecar identity covers a worktree whose config was wiped. reap.managed opts a
# hand-made worktree in, and unlike the pin it must parse to exactly true — it authorizes destruction.
is_managed() {
  local dir="$1" slug="$2"
  [ "$(git -C "$dir" config --worktree --get --type=bool reap.managed 2>/dev/null || true)" = true ] && return 0
  [ -n "$(git -C "$dir" config --worktree --get start.source-branch 2>/dev/null || true)" ] && return 0
  declare -f wt_identity_load >/dev/null 2>&1 && wt_identity_load "$dir" "$slug" >/dev/null 2>&1
}

# True when the worktree's index was modified within REAP_GRACE_MIN minutes — a cheap liveness proxy
# (a live session's git ops keep the index fresh; it goes stale only after the session ends). MUST be
# called BEFORE any index-writing git op in evaluate_worktree (e.g. `git status`) to avoid self-poison.
# Caller (evaluate_worktree) guarantees a registered worktree via is_registered_worktree first, so
# --absolute-git-dir resolves to THIS worktree's index, not the main checkout's ever-fresh one.
# Resolves the index via --absolute-git-dir (the worktree's own git dir, guaranteed absolute on git
# >=2.13) — unambiguous, unlike `rev-parse --git-path index` whose relative form is .git-dir-relative.
recent_activity() {
  local dir="$1" gd idx mtime now grace
  gd=$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  idx="$gd/index"
  [ -f "$idx" ] || return 1
  # GNU-first is the safe order: BSD rejects -c cleanly (no stdout), while GNU "accepts" -f as
  # filesystem-status and pollutes stdout despite failing — reversed order corrupts mtime silently.
  mtime=$(stat -c %Y "$idx" 2>/dev/null || stat -f %m "$idx" 2>/dev/null || true)
  case "$mtime" in ''|*[!0-9]*) mtime= ;; esac
  [ -n "$mtime" ] || return 1
  now=$(date +%s)
  grace=$(( REAP_GRACE_MIN * 60 ))
  [ "$(( now - mtime ))" -lt "$grace" ]
}

# Harness recognition for liveness guard C and the orphan sweep: the comm allowlist wt-identity.sh's
# wtid_harness_pid uses (the native binary), plus an npm-installed CLI, which runs under `node` and is told
# apart from a dev server only by its package path in argv. `ps -o comm=` rather than lsof's `c` field: lsof
# reports the kernel's comm, the exec'd binary's own name, so a harness reached through a symlink or wrapper
# — the suite's session fixture is one — would read as its target there.
is_harness_pid() {
  local pid="$1" comm base
  comm=$(ps -o comm= -p "$pid" 2>/dev/null | tail -1)
  base=$(basename "$comm" 2>/dev/null)
  case "$base" in
    claude|claude.exe|claude-code) return 0 ;;
    node) case "$(ps -o args= -p "$pid" 2>/dev/null | tail -1)" in *anthropic-ai/claude-code*) return 0 ;; esac ;;
  esac
  return 1
}

# Liveness guard C — pids of live Claude harness processes whose cwd is inside <dir>, space-separated; empty
# when there are none, or when lsof cannot answer, in which case the guard stands down for the pass (WARNed
# once) and the index-mtime guard alone decides — the pre-guard-C behavior. lsof reports the resolved cwd, so
# the worktree is compared in its physical form. No ancestry exclusion here, unlike the sweep: a harness among
# this script's own ancestors that sits inside the worktree IS a live session in it (someone ran `list` from
# there), and keeping is the right answer.
CWD_SCAN_WARNED=""
live_sessions_in() {
  local dir="$1" phys out rc=0 pid="" line cwd pids=""
  if ! have lsof; then
    [ -n "$CWD_SCAN_WARNED" ] || { err "lsof not found — live-session guard disabled for this pass (index-mtime guard only)"; CWD_SCAN_WARNED=1; }
    return 0
  fi
  phys=$( (cd "$dir" 2>/dev/null && pwd -P) || true )
  [ -n "$phys" ] || return 0
  out=$(lsof -b -a -d cwd -u "$(id -u)" -Fpn 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -n "$CWD_SCAN_WARNED" ] || { err "lsof exited $rc — live-session guard disabled for this pass (index-mtime guard only)"; CWD_SCAN_WARNED=1; }
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      p*) pid="${line#p}" ;;
      n*) cwd="${line#n}"
          [ -n "$pid" ] || continue
          case "$cwd" in "$phys"|"$phys"/*) ;; *) continue ;; esac
          is_harness_pid "$pid" || continue
          pids="$pids $pid" ;;
    esac
  done <<< "$out"
  printf '%s' "${pids# }"
}

# Ledger names a husk may hold: reap-tmp.sh's mod-ledger and mod-probe lanes, minus effort-probe-* (written to the
# session cwd itself, never under tmp/) and never auto-state-*.json (/auto writes it only to the main checkout, so one
# inside a husk is an anomaly for a human to read, not a file to move).
husk_ledger_name() {
  case "$1" in
    effort-ledger-*.jsonl|loop-boundary-*.jsonl|spawn-policy-*.jsonl|loop-boundary-probe-*) return 0 ;;
  esac
  return 1
}

# Reclaim a ledger-only husk: a directory under .claude/worktrees/ that git no longer lists, holding nothing but
# harness ledgers directly under tmp/. The ledger mods (effort-phase, loop-boundary, spawn-policy) resolve their path
# once at session start, and until 2026-10-10 that path was the worktree on a session resumed inside one, so every
# write after /finish removed the worktree recreated the directory. Three sat in basefund for nine days, each printing
# STRAY on every hourly pass — and a husk is not inert: every `[ -d <owner> ]` liveness test reads it as a live
# checkout, so the project's stack-slot registry kept two slots and their docker stacks, and the stack-sweep gate
# below saw nothing dead (2026-10-19).
#
# Candidate iff ALL hold: no .git entry; every entry under the directory is tmp/ itself or a regular file directly
# under tmp/ whose name husk_ledger_name admits (a symlink or a nested path is never one); the newest file is older
# than the grace, so a session still writing keeps it; and no live Claude session has its cwd inside (guard C — a
# leftover host process does not hold it, and the orphan sweep reaches that process once the directory is gone).
# reap moves each file with `mv -n` into <repo>/tmp/ — where the mods write today, fleet-metrics.py globs them, and
# reap-tmp's mod-ledger lane ages them out — then rmdirs tmp/ and the husk. rmdir is the safety: a file the move
# left behind (its name already present in <repo>/tmp/ — BSD mv -n exits 0 and keeps the source, so presence, not
# exit status, is the check) or anything the rule missed makes it fail, and the directory stays with the STRAY hand
# remedy. Nothing under .claude/worktrees/ is ever `rm -rf`ed here. The admin entry is not pruned: a husk's went
# with its worktree, and `git worktree prune` would reach every other missing worktree too.
# Exit 0 when the directory was a husk and a verdict line was printed, 1 when it is not one (the caller prints STRAY).
reclaim_husk() {
  local repo="$1" dir="$2" mode="$3" issue entry name mtime now grace newest=0 n=0 live age_h f moved=0 left=0
  issue=$(basename "$dir" | tr '[:lower:]' '[:upper:]')
  [ -e "$dir/.git" ] && return 1
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    [ -L "$entry" ] && return 1
    if [ "$entry" = "$dir/tmp" ]; then [ -d "$entry" ] || return 1; continue; fi
    name=${entry#"$dir/tmp/"}
    { [ "$name" != "$entry" ] && [ -f "$entry" ]; } || return 1
    case "$name" in */*) return 1 ;; esac
    husk_ledger_name "$name" || return 1
    mtime=$(stat -c %Y "$entry" 2>/dev/null || stat -f %m "$entry" 2>/dev/null || true)
    case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
    [ "$mtime" -gt "$newest" ] && newest=$mtime
    n=$((n + 1))
  done < <(find "$dir" -mindepth 1 2>/dev/null)
  [ "$n" -gt 0 ] || return 1
  now=$(date +%s); grace=$(( REAP_GRACE_MIN * 60 ))
  if [ $(( now - newest )) -lt "$grace" ]; then
    printf '  %-12s %s\n' "$issue" "HUSK — $n ledger file(s) only, no .git; the newest was written within ${REAP_GRACE_MIN}m, deferring (a session may still be writing)."
    return 0
  fi
  live=$(live_sessions_in "$dir")
  if [ -n "$live" ]; then
    printf '  %-12s %s\n' "$issue" "HUSK — $n ledger file(s) only, no .git; KEEP — in use: a live Claude session (pid $live) has its cwd inside. Close or resume it by hand."
    return 0
  fi
  age_h=$(( (now - newest) / 3600 ))
  if [ "$mode" = list ]; then
    printf '  %-12s %s\n' "$issue" "HUSK — $n ledger file(s) only, no .git, newest ${age_h}h old; reap moves them to $repo/tmp/ and removes the directory."
    return 0
  fi
  mkdir -p "$repo/tmp" 2>/dev/null || { printf '  %-12s %s\n' "$issue" "HUSK — $n ledger file(s) only, but $repo/tmp/ cannot be created; left in place ($dir)."; return 0; }
  for f in "$dir"/tmp/*; do
    [ -e "$f" ] || continue
    name=$(basename "$f")
    # Re-checked at the move: a file that appeared since the scan is not a ledger until it is.
    if [ -f "$f" ] && [ ! -L "$f" ] && husk_ledger_name "$name"; then mv -n "$f" "$repo/tmp/$name" 2>/dev/null || true; fi
    if [ -e "$f" ]; then
      left=$((left + 1))
      err "WARN: husk $issue: $name left in $dir/tmp/ — already present in $repo/tmp/, or not a ledger"
    else
      moved=$((moved + 1))
    fi
  done
  if [ "$left" -eq 0 ] && rmdir "${dir:?}/tmp" 2>/dev/null && rmdir "${dir:?}" 2>/dev/null; then
    printf '  %-12s %s\n' "$issue" "REAPED-HUSK — $moved ledger file(s) moved to $repo/tmp/, directory removed."
  else
    printf '  %-12s %s\n' "$issue" "STRAY — husk partly reclaimed: $moved ledger file(s) moved to $repo/tmp/, $left left behind, directory kept ($dir). Inspect, then: rm -rf '$dir'"
  fi
  return 0
}

# Evaluate one worktree dir. mode=list prints the verdict only; mode=reap also removes when eligible.
# Assumes (reap mode) the per-repo lock is held by the caller.
evaluate_worktree() {
  local repo="$1" dir="$2" mode="$3"
  local slug issue branch source reason merged_ref ltype dirty baseline zero_commit live

  slug=$(basename "$dir")
  issue=$(printf '%s' "$slug" | tr '[:lower:]' '[:upper:]')

  # Must be its OWN registered linked worktree. A stray dir (admin pruned, manual rm, a husk recreated by a
  # session's ledger writes, or a partial Windows removal that left content but deleted the .git pointer)
  # resolves rev-parse UP to the main checkout, so every git query below would silently read MAIN's state
  # (a fresh index → false "active", HEAD → main, etc.). A ledger-only husk is reclaimed (reclaim_husk);
  # anything else is surfaced with cleanup guidance, and this script never `rm -rf`s an arbitrary path.
  if ! is_registered_worktree "$dir"; then
    reclaim_husk "$repo" "$dir" "$mode" && return 0
    printf '  %-12s %s\n' "$issue" "STRAY — not a registered worktree ($dir): git no longer lists it. Either a session's ledger mods kept writing under it after the worktree was removed (a session started before 2026-10-10 resolved its ledger root to the worktree), or a partial removal (Windows locked files/long paths) left content behind. Inspect for unsaved work, then: rm -rf '$dir' && git -C '$repo' worktree prune"
    return 0
  fi

  branch=$(git -C "$dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  if [ -z "$branch" ]; then
    printf '  %-12s %s\n' "$issue" "SKIP — detached HEAD; cannot reason about it safely."
    return 0
  fi

  source=$(git -C "$dir" config --worktree --get start.source-branch 2>/dev/null || true)
  [ -n "$source" ] || source=$(default_branch_for "$repo")

  # Safety: a deferred merge owns this worktree — the drainer will remove it when the merge lands.
  if [ -f "$repo/$MQ_SUBDIR/$slug.json" ]; then
    printf '  %-12s %s\n' "$issue" "SKIP — merge queued; the merge-queue drainer owns this worktree."
    return 0
  fi

  # Pinned by the user. Placed after the merge-queue check on purpose: the drainer removes a queued worktree
  # when its merge lands whatever this config says, so SKIP is the accurate verdict there.
  if is_pinned "$dir"; then
    printf '  %-12s %s\n' "$issue" "KEEP — pinned (reap.keep); never auto-reaped. Unpin: git -C '$dir' config --worktree --unset reap.keep"
    return 0
  fi

  # Provenance — every gate below assumes the /start wt lifecycle (header, PROVENANCE).
  if ! is_managed "$dir" "$slug"; then
    printf '  %-12s %s\n' "$issue" "KEEP — unmanaged (no /start wt identity stamp); only /start wt worktrees are auto-reaped. Opt in: git -C '$dir' config --worktree reap.managed true"
    return 0
  fi

  # Liveness guard C — a live session is INSIDE the worktree: a Claude harness process whose cwd is under this
  # directory. It runs before every evidence rule because each of them can read "done" while a human keeps
  # working here — /finish merge from inside the worktree and carry on (merged), finish one issue and plan the
  # next in the same worktree (issue terminal, zero commits) — and neither touches the index for hours, so
  # guard B does not see them either. Measured 2026-09-23/24: BF-2074 reaped twice and BF-2101 once under
  # exactly those readings, each session then TERMed by the sweep for sitting in the directory just removed.
  live=$(live_sessions_in "$dir")
  if [ -n "$live" ]; then
    printf '  %-12s %s\n' "$issue" "KEEP — in use: a live Claude session (pid ${live// /, }) has its cwd inside; never reaped while a session is inside."
    return 0
  fi

  # Liveness guard B — recent activity. The worktree's index was touched within REAP_GRACE_MIN minutes,
  # so a session is actively using it. Runs BEFORE the `git status` below, which can rewrite the index
  # and would otherwise reset this signal. It also precedes guard A, which needs the idle and clean-tree
  # facts settled before it will consider a zero-commit reap; both only read, so their order is free.
  if recent_activity "$dir"; then
    printf '  %-12s %s\n' "$issue" "KEEP — active within ${REAP_GRACE_MIN}m (index recently modified); deferring reap to avoid a live session."
    return 0
  fi

  # Zero committed work — DETECTED here, adjudicated by guard A below. No-op when no baseline is
  # recorded (legacy worktree), which leaves that worktree on the pre-guard evidence rules.
  zero_commit=0
  baseline=$(recorded_baseline "$repo" "$dir" "$slug")
  if [ -n "$baseline" ] && git -C "$dir" cat-file -e "${baseline}^{commit}" 2>/dev/null \
     && [ "$(git -C "$dir" rev-list --count "${baseline}..HEAD" 2>/dev/null || echo 1)" = "0" ]; then
    zero_commit=1
  fi

  dirty=0
  [ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ] && dirty=1

  reason=""

  # Liveness guard A — zero committed work disqualifies the *merged* evidence, not the worktree. A branch
  # with no commits beyond its baseline is trivially an ancestor of its source, so "branch merged" fires
  # on a worktree a session just forked; reaping that one landed its edits in the main checkout (PL-459).
  # Evidence independent of commit count is still good: a terminal Linear issue says the work is over
  # whether or not it ever earned a commit, which is the `/start wt` → canceled-in-Linear leak this guard
  # used to hold forever, and a provably dead or released owning session says the same from the other side —
  # nobody is coming back for it. Idle (guard B) and clean are already established, so such a worktree is empty.
  if [ "$zero_commit" = 1 ]; then
    if [ "$dirty" = 1 ]; then
      printf '  %-12s %s\n' "$issue" "KEEP — no commits since baseline and the worktree is dirty (just-forked/unstarted); a live session likely owns it."
      return 0
    fi
    # Clobbering the WTID_* globals here (wt_owner_alive re-loads) is safe: $baseline is snapshotted.
    if declare -f wt_owner_alive >/dev/null 2>&1; then
      wt_owner_alive "$dir" >/dev/null 2>&1 || true
      case "${WTID_OWNER_ALIVE:-}" in
        dead)     reason="owner session dead, no commits since baseline" ;;
        released) reason="owner session released, no commits since baseline" ;;
      esac
    fi
    if [ -z "$reason" ]; then
      ltype=$(linear_state_type "$issue")
      case "$ltype" in
        completed|canceled|duplicate) reason="Linear issue $ltype, no commits since baseline" ;;
        *)
          printf '  %-12s %s\n' "$issue" "KEEP — no commits since baseline (just-forked/unstarted); a live session likely owns it."
          return 0 ;;
      esac
    fi
  fi

  # Completion evidence. The local merged check is free; only consult gh/linear-cli when not locally
  # merged AND the tree is clean (a dirty worktree is never auto-reaped, so the network can't change
  # the outcome to a reap — skip it).
  if [ -z "$reason" ]; then
    if merged_ref=$(merged_into "$repo" "$branch" "$source"); then
      reason="branch merged into $merged_ref"
    elif [ "$dirty" = 0 ]; then
      if pr_is_merged "$repo" "$branch"; then
        reason="PR merged"
      else
        ltype=$(linear_state_type "$issue")
        case "$ltype" in
          completed|canceled|duplicate) reason="Linear issue $ltype" ;;
        esac
      fi
    fi
  fi

  if [ -z "$reason" ]; then
    printf '  %-12s %s\n' "$issue" "KEEP — active (not merged, no merged PR, issue not terminal)."
    return 0
  fi

  # Eligible by evidence — now the safety gates that protect work. A zero-commit branch clears the
  # unsaved-commits gate by definition (every commit it carries is the baseline's, already on the source
  # branch) and must not be run through is_pushed: guard A skipped merged_into, so merged_ref is empty,
  # and an unpushed zero-commit branch would be reported as having local-only commits it does not have.
  if ! { [ "$zero_commit" = 1 ] || [ -n "$merged_ref" ] || is_pushed "$repo" "$branch"; }; then
    printf '  %-12s %s\n' "$issue" "KEEP — $reason, but the branch has local-only commits (not merged, not pushed). Resolve manually."
    return 0
  fi
  if [ "$dirty" = 1 ]; then
    printf '  %-12s %s\n' "$issue" "KEEP — $reason, but the worktree is dirty (uncommitted/untracked). To clear: git -C '$repo' worktree remove --force '$dir' && git -C '$repo' branch -D '$branch'"
    return 0
  fi

  if [ "$mode" = "list" ]; then
    printf '  %-12s %s\n' "$issue" "REAP-ELIGIBLE — $reason."
    return 0
  fi

  # mode=reap: remove without --force (the clean check guarantees nothing untracked is lost). Gate the
  # branch delete on a successful worktree removal — a deleted branch beside a stale dir is the worse
  # half-state. -D is safe: we proved the branch is merged or fully pushed, so no work is orphaned — a branch
  # merged by content has every change already in the ref's tree, and in the finish-merge.sh shape its own commits
  # also stay reachable through the landed merge's second parent; only its catch-up merges of source go with it.
  if git -C "$repo" worktree remove "$dir"; then
    git -C "$repo" branch -D "$branch" 2>/dev/null \
      || echo "    WARN: removed worktree but could not delete branch $branch; delete manually: git -C '$repo' branch -D '$branch'" >&2
    git -C "$repo" update-ref -d "$(orig_ref_for "$branch")" 2>/dev/null || true
    git -C "$repo" worktree prune 2>/dev/null || true
    declare -f wt_identity_cleanup >/dev/null 2>&1 && wt_identity_cleanup "$dir" "$slug" "$repo"
    printf '  %-12s %s\n' "$issue" "REAPED — $reason; worktree and branch removed."
  else
    printf '  %-12s %s\n' "$issue" "FAILED — $reason, but git worktree remove refused; left intact for inspection."
  fi
}

# Reclaim host processes (dev servers, watchers, job runners) a removed worktree left running. Every teardown
# path is git-only, and the worktree's own pidfiles go with the directory, so a resolved-cwd sweep here is the
# only handle left. What makes killing safe is the gate: a process is a candidate only when its cwd is under
# <repo>/.claude/worktrees/<name> and that <name> directory DOES NOT EXIST — compared as a path STRING,
# because a deleted directory cannot be resolved. A live worktree, or a sibling of a dead one, therefore can
# never be selected. NEVER match on argv/process name: puma and sidekiq rewrite their proctitle, so a
# `pkill -f` pass misses real orphans and can hit unrelated processes; resolved cwd is the only reliable key.
# The one name-keyed rule runs in the SAFE direction: a Claude harness process (is_harness_pid) is never a
# victim. One parked in a removed worktree is a broken session, not a host process — reported as
# LIVE-SESSION and left to the human, since killing it destroys whatever they still had in it.
# lsof reports symlink-resolved paths (/private/var, not /var), so the repo root must be compared in its
# PHYSICAL form — and an unresolvable root would leave a prefix that matches outside the repo entirely, so
# that case sweeps nothing rather than guessing.
# The reaper's own process tree can appear as a candidate: with-repo-lock.py execvp's in place, so only
# two hops (this shell, its parent) are visible from $$/$PPID even though the invoking harness or terminal
# sits several hops higher and may share the caller's cwd if that cwd is inside a worktree this pass
# removes. Walk the full ppid chain instead, capped at 64 so a `ps` failure or an unexpected cycle can't
# hang the sweep — mainline chains are a handful of hops deep, so the cap is never reached in practice.
sweep_ancestry_pids() {
  local pid=$$ ppid n=0 pids=" $$ "
  while [ "$pid" != 1 ] && [ "$n" -lt 64 ]; do
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$ppid" in ''|*[!0-9]*) break ;; esac
    pids="$pids$ppid "
    pid="$ppid"
    n=$((n+1))
  done
  printf '%s' "$pids"
}

# Re-verify identity immediately before EVERY signal (TERM and, after the grace, KILL): a pid can exit and
# be recycled between the lsof snapshot (or the previous signal) and now, and a bare signal only proves a
# pid exists, not that it is still the process this sweep selected. Re-querying lsof for THIS pid and
# requiring the SAME cwd it was selected under, with the worktree dir still absent, re-confirms identity;
# any mismatch, ESRCH, or lsof failure means skip — the process is gone or isn't the one picked, and
# guessing is not an option here. This also catches lsof's own transient children and process-substitution
# helpers from the selection pass: they are dead by the time a signal is due, so they fail verification
# instead of producing a bogus REAPED-PROC line.
sweep_verify_victim() {
  local pid="$1" cwd="$2" prefix="$3" out cur_cwd name
  out=$(lsof -b -a -p "$pid" -d cwd -Fn 2>/dev/null) || return 1
  cur_cwd=$(printf '%s\n' "$out" | sed -n 's/^n//p' | head -n1)
  [ -n "$cur_cwd" ] && [ "$cur_cwd" = "$cwd" ] || return 1
  name="${cwd#"$prefix"}"; name="${name%%/*}"
  [ -n "$name" ] && [ ! -d "$prefix$name" ]
}

# Signals one victim after re-verifying it, and logs REAPED-PROC only when the signal actually landed —
# not merely attempted — so a log line never claims cleanup that EPERM/ESRCH silently skipped.
sweep_signal_victim() {
  local pid="$1" cwd="$2" prefix="$3" sig="$4"
  sweep_verify_victim "$pid" "$cwd" "$prefix" || return 0
  if kill "-$sig" "$pid" 2>/dev/null; then
    printf '  REAPED-PROC pid=%s cwd=%s\n' "$pid" "$cwd"
  elif kill -0 "$pid" 2>/dev/null; then
    err "WARN: pid $pid still alive but $sig delivery failed (permission denied?); cwd=$cwd"
  else
    err "WARN: pid $pid gone before $sig could be delivered; cwd=$cwd"
  fi
}

# Runs <cmd...> for at most <secs> seconds: its stdout on stdout, its stderr discarded, its own exit status returned, 124 on a timeout. Both docker
# calls in the stack sweep go through it because they run under the repo lock `/finish merge` shares, and a daemon that answers `docker info` can
# still wedge the next call. macOS ships no `timeout`, so this is a polling watchdog, as stack-slot's run_bounded is; stdout goes through a file so
# a killed command's orphaned children cannot hold a pipe open.
bounded_run() {
  local secs="$1" out pid ticks=0 rc; shift
  out=$(mktemp) || return 125
  "$@" >"$out" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$ticks" -ge $((secs * 10)) ]; then
      pkill -P "$pid" 2>/dev/null || true
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f "$out"
      return 124
    fi
    sleep 0.1
    ticks=$((ticks + 1))
  done
  wait "$pid" 2>/dev/null && rc=0 || rc=$?
  cat "$out"; rm -f "$out"
  return "$rc"
}

# The two gate predicates below decide whether `tools/stack-slot reap` has teardown work (its pass 1 or pass 2). They read the registry
# ($HOME/.basefund/stack-slots/<N>.slot), docker, lsof and git directly rather than invoking `tools/stack-slot`, so the hourly check takes no registry
# lock and changes nothing. Each mirrors the tool function named on it; change them together.
#
# Registry arm, mirroring cmd_reap pass 1. True (exit 0) iff an entry would be torn down: slot >= 2 (FLOOR), not flagged by corrupt_slot_reason
# (every check mirrored), and an owner that owner_state calls gone or husk -- a well-formed entry with no owner= line reads as gone there too.
# An owner git cannot resolve is kept and warned about by the tool, so it is no trigger. A husk (reclaim_husk) is a directory with no .git of its
# own that git resolves to another toplevel. A <N>.slot that is a directory is neither unreadable nor empty and counts no owner= line, so the tool
# reads it as ownerless (gone) and so does this arm; grep's error on it is silenced.
_stack_slot_registry_has_reclaimable_entry() {
  local reg_dir="$HOME/.basefund/stack-slots" f n owner trimmed top owner_lines
  [ -d "$reg_dir" ] || return 1
  for f in "$reg_dir"/*.slot; do
    [ -e "$f" ] || continue
    n=$(basename "$f" .slot)
    case "$n" in ''|*[!0-9]*) continue ;; esac
    [ "$n" -le 1 ] && continue
    { [ -r "$f" ] && [ -s "$f" ]; } || continue
    owner_lines=$(grep -c '^owner=' "$f" 2>/dev/null || true)
    [ "${owner_lines:-0}" -le 1 ] || continue
    owner=$(sed -n 's/^owner=//p' "$f" 2>/dev/null || true)
    trimmed="${owner#"${owner%%[![:space:]]*}"}"; trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    [ "$owner" = "$trimmed" ] || continue
    case "$owner" in ''|/*) ;; *) continue ;; esac
    { [ -e "$owner" ] && [ ! -d "$owner" ]; } && continue
    [ -d "$owner" ] || return 0
    top=$( (unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE; git -C "$owner" rev-parse --show-toplevel) 2>/dev/null || true )
    [ -n "$top" ] || continue
    { [ "$top" = "$owner" ] || [ -e "$owner/.git" ]; } || return 0
  done
  return 1
}

# Docker arm, mirroring cmd_reap pass 2 and slot_ingress_https_port. True iff a bf-s<N> compose project (N >= 2) has no registry entry and nothing
# listening on its slot's ingress port; pass 2 only reports a listening one. The caller has established docker, its daemon and lsof (stack-slot's own
# listener test reads a missing lsof as nothing listening). A failed or timed-out `compose ls` skips the probe, logged, and is no trigger.
# The pattern admits no leading zero: a name like bf-s08 would make the port arithmetic below fail on an invalid octal and abort the run, and
# stack_derive never creates one, so it is deliberately not counted.
_stack_slot_has_unregistered_orphan() {
  local reg_dir="$HOME/.basefund/stack-slots" p num projects
  # -q, not --format '{{.Name}}': compose's ls accepts only table|json for --format; 2>/dev/null would swallow the rejection, so the loop would see nothing.
  projects=$(bounded_run "$STACK_DOCKER_BOUND_SECS" docker compose ls --all -q) || {
    err "  (docker compose ls failed or timed out -- unregistered stack probe skipped)"
    return 1
  }
  for p in $(printf '%s\n' "$projects" | grep -E '^bf-s[1-9][0-9]*$' || true); do
    num=${p#bf-s}
    [ "$num" -le 1 ] && continue
    [ -e "$reg_dir/$num.slot" ] && continue
    lsof -ti tcp:"$(( 8443 + (num - 1) * 100 ))" -sTCP:LISTEN >/dev/null 2>&1 && continue
    return 0
  done
  return 1
}

# Reclaim a removed worktree's docker stack. Every teardown path in this script is git-only, so removing a
# worktree leaves its stack slot's containers running while the slot's registry entry is lazily reclaimed --
# after which another checkout can allocate that slot and collide with the still-live containers (and a
# reallocated slot's db_setup then DROPs the databases the survivor is using). The project's own
# `tools/stack-slot reap` already tears down exactly that population and skips anything still listening;
# nothing invoked it automatically, which is the whole of the gap. The teardown stays delegated to the tool; the
# predicates above mirror only its classification, to choose between a full and a disk-only reap.
#
# `stack-slot reap` was designed for interactive, on-demand use; this calls it from an hourly unattended job
# instead, so the full reap runs only when the two predicates above find teardown work. Both arms are needed:
# `allocate` skips a slot whose unregistered containers still run and leaves them to pass 2, so without the
# docker arm those orphans have no registry entry to trigger on and accumulate until `allocate` dies with
# "no free stack slot". A db-only stack never has a listener, so pass 2 reads an unregistered one as abandoned.
#
# That gate is right for the teardown passes and WRONG for the disk pass, which is why the two are
# split below. Docker VM disk pressure is orthogonal to abandonment -- a machine full of perfectly healthy,
# actively-owned stacks is exactly the state that fills it, since what accumulates is build cache and images
# rather than anything a slot owns. Measured 2026-09-25: the VM hit 100%, redis could no longer BGSAVE, and
# `stop-writes-on-bgsave-error yes` turned every redis write on the machine into MISCONF -- surfacing as 121
# rspec failures that read as a broken diff. Every slot owner was alive, so a gated sweep would
# have run zero times in the hours it took to build.
#
# The disk pass is used only where this checkout's tool parses the flag. A stack-slot from before it dispatches
# `cmd_reap "$@"` into a function that reads no arguments, so `reap --disk-only` there does not fail -- it
# silently runs the FULL reap, hourly, on every checkout whose project side has not landed, which is the full-reap
# run with nothing to reclaim that the gate above exists to avoid. Probing the source for the parser arm keeps the
# old behavior on an old tool, and the probe touches neither docker nor the registry lock.
#
# A failed full reap (the registry lock held past its bound, a stale lock) must not cost the hour's disk pass, so it
# falls back to `--disk-only` where the tool has it.
sweep_orphan_stacks() {
  local repo="$1" mode="$2" args=() full_ok=1 disk_ok=0 rc=0
  local slot_tool="$repo/tools/stack-slot"
  [ -x "$slot_tool" ] || return 0   # repo has no stack-slot registry -- nothing to sweep
  if [ "$mode" = list ]; then
    echo "  (stack sweep available: run '$slot_tool reap')"
    return 0
  fi
  have docker || { err "  (docker not found -- stack sweep skipped)"; return 0; }
  # An unreachable daemon must skip rather than run: `stack-slot reap` reads docker to decide what is
  # abandoned, and a daemon that answers nothing would make every stack look already-gone.
  bounded_run "$STACK_DOCKER_BOUND_SECS" docker info >/dev/null || { err "  (docker daemon unavailable -- stack sweep skipped)"; return 0; }
  # stack-slot's pass 2 reads a missing lsof as nothing listening and tears down a live unregistered stack, so the full reap is never chosen without it.
  have lsof || { full_ok=0; err "  (lsof not found -- full stack reap skipped)"; }
  grep -q -- '--disk-only)' "$slot_tool" 2>/dev/null && disk_ok=1
  if [ "$full_ok" = 1 ] && { _stack_slot_registry_has_reclaimable_entry || _stack_slot_has_unregistered_orphan; }; then
    args=(reap)
  elif [ "$disk_ok" = 1 ]; then
    args=(reap --disk-only)
  else
    return 0   # nothing to tear down and the tool predates the disk pass -- nothing it can do
  fi
  "$slot_tool" "${args[@]}" 2>&1 | sed 's/^/  /' || rc=$?
  [ "$rc" -eq 0 ] && return 0
  if [ "${#args[@]}" -eq 1 ] && [ "$disk_ok" = 1 ]; then
    err "  (stack sweep 'reap' failed -- running the disk pass)"
    "$slot_tool" reap --disk-only 2>&1 | sed 's/^/  /' || err "  (stack sweep 'reap --disk-only' failed -- skipped)"
  else
    err "  (stack sweep '${args[*]}' failed -- skipped)"
  fi
}

sweep_orphan_processes() {
  local repo="$1" mode="$2" phys prefix pid cwd rest name entry victims=() ancestry lsof_out lsof_rc line
  have lsof || { err "  (lsof not found — orphan process sweep skipped)"; return 0; }
  # Without ps the ancestry walk collapses to $$ alone — LESS protection than the pre-walk $$/$PPID floor —
  # so the sweep must not run at all: skipping is the fail-safe, exactly like the lsof gate above.
  have ps || { err "  (ps not found — orphan process sweep skipped; ancestry protection unavailable)"; return 0; }
  phys=$( (cd "$repo" 2>/dev/null && pwd -P) || true )
  [ -n "$phys" ] || { err "cannot resolve physical path, orphan process sweep skipped: $repo"; return 0; }
  prefix="$phys/$WT_SUBDIR/"
  ancestry=$(sweep_ancestry_pids)

  # Capture to a variable instead of piping through process substitution so lsof's OWN exit status is
  # checkable: a stream truncated mid-write (stale mount, killed lsof) would otherwise read identically to
  # "no matches" and hand the parser a truncated final line, whose cut-off name reads as a nonexistent dir
  # and would false-positive a LIVE worktree's process as an orphan. Skip the whole sweep for this repo
  # instead and let the next cycle retry. `&& … || …` (not `|| true`) is what lets the exit code survive
  # under `set -e` without aborting the script on the routine "no matches" case.
  lsof_out=$(lsof -b -a -d cwd -u "$(id -u)" -Fpn 2>/dev/null) && lsof_rc=0 || lsof_rc=$?
  if [ "$lsof_rc" -ne 0 ]; then
    err "lsof exited $lsof_rc scanning processes, orphan process sweep skipped: $repo"
    return 0
  fi

  pid=""
  while IFS= read -r line; do
    case "$line" in
      p*) pid="${line#p}" ;;
      n*)
        cwd="${line#n}"
        [ -n "$pid" ] || continue
        case "$ancestry" in *" $pid "*) continue ;; esac
        case "$cwd" in "$prefix"*) ;; *) continue ;; esac
        # lsof escapes non-printables (e.g. a literal newline) into literal backslash sequences, so a slug
        # containing one would read back as a name matching no on-disk dir — "missing" — and get killed
        # despite the worktree being live. Real slugs are issue-id-shaped and never contain a backslash,
        # so skipping the entry is the fail-safe direction; killing on a misread name is not.
        case "$cwd" in *'\'*) continue ;; esac
        rest="${cwd#"$prefix"}"
        name="${rest%%/*}"
        [ -n "$name" ] || continue
        if [ -d "$prefix$name" ]; then continue; fi
        if is_harness_pid "$pid"; then
          printf '  LIVE-SESSION pid=%s cwd=%s (worktree removed; a session is never a sweep target — close or resume it by hand)\n' "$pid" "$cwd"
          continue
        fi
        victims+=("$pid $cwd") ;;
    esac
  done <<< "$lsof_out"

  [ "${#victims[@]}" -gt 0 ] || return 0

  for entry in "${victims[@]}"; do
    pid="${entry%% *}"; cwd="${entry#* }"
    if [ "$mode" = "list" ]; then
      printf '  ORPHAN-PROC pid=%s cwd=%s\n' "$pid" "$cwd"
    else
      sweep_signal_victim "$pid" "$cwd" "$prefix" TERM
    fi
  done
  [ "$mode" != "list" ] || return 0

  sleep 2
  for entry in "${victims[@]}"; do
    pid="${entry%% *}"; cwd="${entry#* }"
    sweep_signal_victim "$pid" "$cwd" "$prefix" KILL
  done
  return 0
}

# Reclaim identity sidecars whose worktree is gone. wt-identity.sh stamps every /start wt worktree into
# <repo>/.claude/worktree-identity/wt-identity-<slug>.env, and the removal paths (finish-merge.sh, this script,
# finish-recover.sh) delete it with the worktree — but a worktree removed by hand or by the harness's own
# teardown leaves its file behind, and until 2026-10-07 no path deleted any: basefund held 1,025 of them
# against one live worktree. A sidecar outliving its worktree is not inert, either — every loader has to
# defend against a stale same-issue sidecar being read for a recreated worktree.
#
# A sidecar is stale iff the conventional path for its slug does not exist AND the directory it records
# (WT_IDENTITY_WT_DIR, absent on a stamp from before the field) does not exist either — a repo moved since
# the stamp keeps its sidecars. The REAP_GRACE_MIN window applies as to worktrees: a sidecar written within
# it is left alone whatever it points at. Only `wt-identity-*.env` regular files are candidates — the
# directory's .gitignore and finish-recover.sh's recover-<slug>.patch are not — and each goes with one
# bounded `rm -f`. The slug list is capped so a backlog of hundreds prints as a count, not a page.
sweep_stale_identity_sidecars() {
  local repo="$1" mode="$2" id_dir="$1/.claude/worktree-identity" f slug wt_dir mtime now grace n=0 shown="" extra=0
  [ -d "$id_dir" ] || return 0
  now=$(date +%s); grace=$(( REAP_GRACE_MIN * 60 ))
  shopt -s nullglob
  for f in "$id_dir"/wt-identity-*.env; do
    { [ -f "$f" ] && [ ! -L "$f" ]; } || continue
    slug=$(basename "$f" .env); slug=${slug#wt-identity-}
    [ -n "$slug" ] || continue
    [ -d "$repo/$WT_SUBDIR/$slug" ] && continue
    wt_dir=$(sed -n '/^WT_IDENTITY_WT_DIR=/{s///p;q;}' "$f" 2>/dev/null || true)
    { [ -n "$wt_dir" ] && [ -d "$wt_dir" ]; } && continue
    mtime=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || true)
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    [ $(( now - mtime )) -ge "$grace" ] || continue
    if [ "$mode" != list ]; then
      rm -f "$f" 2>/dev/null || { err "WARN: could not remove stale identity sidecar $f"; continue; }
    fi
    n=$((n + 1))
    if [ "$n" -le 8 ]; then shown="$shown $slug"; else extra=$((extra + 1)); fi
  done
  shopt -u nullglob
  [ "$n" -gt 0 ] || return 0
  [ "$extra" -gt 0 ] && shown="$shown (+$extra more)"
  if [ "$mode" = list ]; then
    printf '  STALE-IDENTITY %d sidecar(s) whose worktree is gone would be removed:%s\n' "$n" "$shown"
  else
    printf '  REAPED-IDENTITY %d sidecar(s) whose worktree is gone removed:%s\n' "$n" "$shown"
  fi
}

# Reclaim what a landed merge leaves when its worktree is gone but its branch is not. finish-merge.sh records
# each worktree branch's original tip under refs/finish-merge/<branch, slashes as dashes>-orig and deletes the
# ref with the branch on a clean removal; a removal it could not make (its CLEANUP-FAILED) keeps both, and the
# hand cleanup of the directory that follows routinely forgets them (basefund 2026-10-07: three such branches).
# A branch is a candidate only on that signature — its orig ref exists and no worktree has it checked out —
# and goes only when it is merged (ancestor, or by content) into a ref that already carries its original tip,
# the parent the landed merge commit names: the default branch first, then whatever else contains the tip,
# never the branch's own remote copy, a branch checked out in a linked worktree, or a branch with an orig ref
# of its own (an issue branch forked after the merge contains it too and is not a mainline). An orig ref whose
# branch is gone is dead bookkeeping and goes on its own. The dashed ref name is not invertible, so the branch
# is found by matching.
sweep_merged_branch_leftovers() {
  local repo="$1" mode="$2" refs heads def checked_out linked ref key branch b orig_tip cand target
  refs=$(git -C "$repo" for-each-ref --format='%(refname)' refs/finish-merge/ 2>/dev/null) || return 0
  [ -n "$refs" ] || return 0
  heads=$(git -C "$repo" for-each-ref --format='%(refname)' refs/heads/ 2>/dev/null || true)
  def=$(default_branch_for "$repo")
  checked_out=$(git -C "$repo" worktree list --porcelain 2>/dev/null | sed -n 's/^branch refs\/heads\///p')
  linked=$(git -C "$repo" worktree list --porcelain 2>/dev/null | awk 'NR>1 && /^worktree /{l=1} l && /^branch /{print substr($0,8)}')
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    key=${ref#refs/finish-merge/}; key=${key%-orig}
    branch=""
    while IFS= read -r b; do
      [ -n "$b" ] || continue
      [ "$(printf '%s' "${b#refs/heads/}" | tr '/' '-')" = "$key" ] && { branch="${b#refs/heads/}"; break; }
    done <<< "$heads"
    if [ -z "$branch" ]; then
      if [ "$mode" = list ]; then
        printf '  STALE-MERGE-REF %s — its branch is gone; reap deletes the ref\n' "$ref"
      elif git -C "$repo" update-ref -d "$ref" 2>/dev/null; then
        printf '  REAPED-MERGE-REF %s — its branch was gone\n' "$ref"
      else
        err "WARN: could not delete $ref; delete manually: git -C '$repo' update-ref -d '$ref'"
      fi
      continue
    fi
    printf '%s\n' "$checked_out" | grep -qxF -- "$branch" && continue
    orig_tip=$(git -C "$repo" rev-parse --verify --quiet "$ref" 2>/dev/null) || continue
    target=""
    for cand in "$def" "origin/$def" $(git -C "$repo" for-each-ref --format='%(refname:short)' --contains "$orig_tip" refs/heads/ refs/remotes/origin/ 2>/dev/null); do
      [ -n "$cand" ] || continue
      [ "$cand" = "$branch" ] || [ "$cand" = "origin/$branch" ] && continue
      printf '%s\n' "$linked" | grep -qxF -- "refs/heads/$cand" && continue
      # A branch with an orig ref of its own is another finish-merge worktree branch (a sibling leftover forked
      # after this one landed carries it too), never the mainline it merged into.
      printf '%s\n' "$refs" | grep -qxF -- "$(orig_ref_for "$cand")" && continue
      git -C "$repo" merge-base --is-ancestor "$orig_tip" "$cand" 2>/dev/null || continue
      target=$(merged_into_ref "$repo" "$branch" "$cand") && break
      target=""
    done
    [ -n "$target" ] || continue
    if [ "$mode" = list ]; then
      printf '  STALE-BRANCH %s — merged into %s; its worktree is gone; reap deletes the branch and %s\n' "$branch" "$target" "$ref"
    elif git -C "$repo" branch -D "$branch" >/dev/null 2>&1; then
      git -C "$repo" update-ref -d "$ref" 2>/dev/null || true
      printf '  REAPED-BRANCH %s — merged into %s; worktree already gone; branch and %s deleted\n' "$branch" "$target" "$ref"
    else
      err "WARN: could not delete branch $branch (merged into $target); delete manually: git -C '$repo' branch -D '$branch' && git -C '$repo' update-ref -d '$ref'"
    fi
  done <<< "$refs"
}

# Body of a per-repo reap, run under the common-git-dir lock by cmd_reap. A best-effort fetch refreshes
# remote-tracking refs so the merged/pushed checks see the current origin state (offline is fine).
cmd_reap_one() {
  local repo="$1" wt_root="$1/$WT_SUBDIR" dir had_any=0
  git -C "$repo" fetch --quiet 2>/dev/null || true
  echo "$repo:"
  # A missing worktrees dir is exactly the state with the most orphans (the whole dir was removed out from
  # under a running process), so it must not skip the sweep below — only the evaluate_worktree loop is
  # conditional on the dir existing.
  if [ -d "$wt_root" ]; then
    shopt -s nullglob
    for dir in "$wt_root"/*/; do
      dir="${dir%/}"
      had_any=1
      evaluate_worktree "$repo" "$dir" reap
    done
    shopt -u nullglob
    [ "$had_any" = 1 ] || echo "  (no worktrees)"
  else
    echo "  (no worktrees directory)"
  fi
  sweep_merged_branch_leftovers "$repo" reap
  sweep_stale_identity_sidecars "$repo" reap
  sweep_orphan_processes "$repo" reap
  sweep_orphan_stacks "$repo" reap
}

# Resolve the repo set: an explicit arg, else the deduped union of both registries. Missing dirs are
# skipped with a warning so a stale registry entry can't abort the run.
resolve_repos() {
  local arg="${1:-}"
  if [ -n "$arg" ]; then printf '%s\n' "$arg"; return 0; fi
  { [ -f "$WT_REGISTRY" ] && cat "$WT_REGISTRY"; [ -f "$MQ_REGISTRY" ] && cat "$MQ_REGISTRY"; } 2>/dev/null \
    | awk 'NF && !seen[$0]++'
}

# The Linear workspace is a property of the REPO, but a linear-cli API key is scoped to one workspace and
# launchd hands this script no environment — so whatever single `current` profile the CLI falls back to is
# wrong for every registered repo but one, and the Linear evidence silently comes back empty for the rest
# (linear-cli is a soft dependency here, so an unauthorized/empty answer degrades to the local merged check
# instead of failing). Read the same per-repo value Claude Code itself uses.
#
# Empty output is deliberate and safe when a repo has no setting: an empty LINEAR_CLI_PROFILE behaves
# exactly like an unset one (falls back to `current`), preserving prior behavior for single-workspace users.
linear_profile_for() {
  local settings="$1/.claude/settings.local.json"
  [ -f "$settings" ] || return 0
  jq -r '.env.LINEAR_CLI_PROFILE // empty' "$settings" 2>/dev/null || true
}

cmd_reap() {
  local repos=() repo key
  while IFS= read -r repo; do [ -n "$repo" ] && repos+=("$repo"); done < <(resolve_repos "${1:-}")
  [ "${#repos[@]}" -gt 0 ] || { echo "reap-worktrees: no repos registered ($WT_REGISTRY / $MQ_REGISTRY)"; return 0; }
  for repo in "${repos[@]}"; do
    [ -d "$repo" ] || { err "registered repo missing, skipping: $repo"; continue; }
    if ! key=$(repo_key_for "$repo"); then err "not a git repo, skipping: $repo"; continue; fi
    export LINEAR_CLI_PROFILE="$(linear_profile_for "$repo")"
    # Serialize per repo on the SAME key finish-merge.sh locks (absolute common git dir), so a reap and
    # an in-flight /finish merge of this repo never overlap. The lock helper re-execs SELF under flock.
    "$LOCK_HELPER" "$key" "$SELF" __reap_one "$repo"
  done
}

cmd_list() {
  local repos=() repo dir had_any
  while IFS= read -r repo; do [ -n "$repo" ] && repos+=("$repo"); done < <(resolve_repos "${1:-}")
  [ "${#repos[@]}" -gt 0 ] || { echo "reap-worktrees: no repos registered ($WT_REGISTRY / $MQ_REGISTRY)"; return 0; }
  for repo in "${repos[@]}"; do
    [ -d "$repo" ] || { echo "$repo — MISSING (stale registry entry)"; continue; }
    git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "$repo — not a git repo"; continue; }
    export LINEAR_CLI_PROFILE="$(linear_profile_for "$repo")"
    git -C "$repo" fetch --quiet 2>/dev/null || true
    echo "$repo:"
    had_any=0
    # A missing worktrees dir is exactly the state with the most orphans (the whole dir was removed out
    # from under a running process), so it must not skip the sweep below — see cmd_reap_one (same shape).
    if [ -d "$repo/$WT_SUBDIR" ]; then
      shopt -s nullglob
      for dir in "$repo/$WT_SUBDIR"/*/; do
        dir="${dir%/}"; had_any=1
        evaluate_worktree "$repo" "$dir" list
      done
      shopt -u nullglob
      [ "$had_any" = 1 ] || echo "  (no worktrees)"
    else
      echo "  (no worktrees directory)"
    fi
    sweep_merged_branch_leftovers "$repo" list
    sweep_stale_identity_sidecars "$repo" list
    sweep_orphan_processes "$repo" list
    sweep_orphan_stacks "$repo" list
  done
}

sub="${1:-}"
[ $# -gt 0 ] && shift || true
case "$sub" in
  reap)        cmd_reap "$@" ;;
  __reap_one)  cmd_reap_one "$@" ;;   # internal: invoked under the repo lock by cmd_reap
  list|"")     cmd_list "$@" ;;
  *)           err "unknown subcommand: $sub (expected reap|list)"; exit 1 ;;
esac
