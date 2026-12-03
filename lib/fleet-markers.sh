#!/bin/bash
# fleet-markers.sh — the per-fleet marker and recommendation files under a checkout's tmp/. Sourced by every fleet
# script and hook that reads them; lib/fleet-markers.test.sh covers it, and fleet-launch.test.sh drives the writer.
#
# A fleet is keyed by its SLUG: the lowercased epic id of an epic-scoped fleet (`bf-2948`), `team` for a team-wide one.
# Several fleets run side by side in one checkout, each with its own files, and no reader ever guesses which fleet a
# session belongs to — the slug comes from the session's own `/auto` arguments, the hook's transcript, or the epic a
# caller names:
#   tmp/fleet-deadline-<slug>.json                 the LIVE marker fleet-launch.sh writes (skills/fleet-launch/SKILL.md
#                                                  § The deadline contract); at most one per slug, a top-up rewrites it
#   tmp/fleet-deadline-<slug>.<launch_epoch>.json  an ended run of that slug a later launch of the same slug displaced,
#                                                  kept until /fleet-retro has measured it (a fleet-metrics-history.jsonl
#                                                  row names one of its sessions); never read as the running fleet
#   tmp/fleet-recommendation-<slug>.json           what /auto-prep (`team`) or /epic-prep (the epic's slug) sized it at
# Until 2026-10-28 a checkout had ONE fleet-deadline.json and ONE fleet-recommendation.json, so a second epic could not
# launch while any fleet ran: the launch rewrote the marker the running sessions read, and the prep's recommendation
# overwrote the running fleet's sizing before its retro could compare against it.

fleet_slug() { # <scope or empty> → the slug: the scope lowercased, `team` when empty
  local s
  s=$(printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  if [ -n "$s" ]; then printf '%s' "$s"; else printf 'team'; fi
}

# <duration as typed: "10h", "10 hours", "90m", "45 minutes"> → seconds; returns 1 on anything else. Every launcher that
# takes a time budget parses it here, so a budget typed for one reads the same for the other.
fleet_duration_secs() {
  local d
  d=$(printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  if [[ "$d" =~ ^([0-9]+)(h|hr|hrs|hour|hours)$ ]]; then printf '%s' "$(( BASH_REMATCH[1] * 3600 ))"
  elif [[ "$d" =~ ^([0-9]+)(m|min|mins|minute|minutes)$ ]]; then printf '%s' "$(( BASH_REMATCH[1] * 60 ))"
  else return 1; fi
}

fleet_marker_path() { printf '%s/tmp/fleet-deadline-%s.json' "$1" "$2"; }        # <main checkout> <slug>
fleet_rec_path()    { printf '%s/tmp/fleet-recommendation-%s.json' "$1" "$2"; }  # <main checkout> <slug>

# <path> → its stem after the prefix, without .json: `bf-2948` for a live marker, `bf-2948.1793221071` for an archived one.
fleet_marker_stem() { local stem; stem=${1##*/fleet-deadline-}; printf '%s' "${stem%.json}"; }
fleet_marker_slug() { local stem; stem=$(fleet_marker_stem "$1"); printf '%s' "${stem%%.*}"; }   # <path> → slug
fleet_marker_archived() { case "$(fleet_marker_stem "$1")" in *.*) return 0 ;; *) return 1 ;; esac; }  # <path> → 0 when archived

# <main checkout> → every live marker, one path per line, sorted by name. Exit 0 with nothing printed when none.
fleet_live_markers() {
  local f
  for f in "$1"/tmp/fleet-deadline-*.json; do
    [ -f "$f" ] || continue
    fleet_marker_archived "$f" && continue
    printf '%s\n' "$f"
  done
  return 0
}

# <main checkout> → every marker, live and archived, one path per line, sorted by name.
fleet_all_markers() {
  local f
  for f in "$1"/tmp/fleet-deadline-*.json; do [ -f "$f" ] && printf '%s\n' "$f"; done
  return 0
}

# <path> → 0 while the marker's fleet still picks: not stopped, and its deadline (when it has one) still ahead. An
# unreadable marker reads as running — a wrong "running" only delays a caller, a wrong "ended" lets one act under a fleet.
fleet_marker_running() {
  local stopped dl
  stopped=$(jq -r '.stopped // false' "$1" 2>/dev/null) || stopped=""
  [ "$stopped" = "true" ] && return 1
  dl=$(jq -r '.deadline_epoch // empty' "$1" 2>/dev/null) || dl=""
  if [[ "$dl" =~ ^[0-9]+$ ]] && [ "$dl" -le "$(date +%s)" ]; then return 1; fi
  return 0
}

# <path> <fleet-metrics-history.jsonl> → 0 when /fleet-retro has measured this fleet: some history row's session_set
# shares a session with the marker's fleet_sessions. Ids may be recorded as prefixes on either side, so match by prefix
# in both directions. A marker naming no session has nothing to measure and reads as measured.
fleet_marker_retrod() {
  local sessions hist s h
  sessions=$(jq -r '.fleet_sessions[]? // empty' "$1" 2>/dev/null) || sessions=""
  [ -n "$sessions" ] || return 0
  [ -f "$2" ] || return 1
  # session_set is the comma-joined string fleet-metrics.py writes; `.session_set[]?` on it yielded nothing (2026-11-01).
  hist=$(jq -r '(.session_set // "") | select(type == "string") | split(",")[] | select(length > 0)' "$2" 2>/dev/null) || hist=""
  for s in $sessions; do
    for h in $hist; do
      case "$s" in "$h"*) return 0 ;; esac
      case "$h" in "$s"*) return 0 ;; esac
    done
  done
  return 1
}

# <path> → how a human names this fleet on a command line: `epic:<SCOPE>` or `team`, from the marker's scope, else its slug.
fleet_marker_token() {
  local scope slug
  scope=$(jq -r '.scope // empty' "$1" 2>/dev/null) || scope=""
  if [ -n "$scope" ]; then printf 'epic:%s' "$scope"; return; fi
  slug=$(fleet_marker_slug "$1")
  if [ "$slug" = team ]; then printf 'team'; else printf 'epic:%s' "$(printf '%s' "$slug" | tr '[:lower:]' '[:upper:]')"; fi
}

# <main checkout> <deadline epoch, empty for an open-ended launch> → runs the project's own launch-time checks, when it ships any:
# <main checkout>/.claude/fleet-preflight.sh. Each stdout line it prints becomes a `WARN:` on stderr; a non-zero exit or a timeout is one
# WARN of its own. Always returns 0: a launch never waits on or refuses over a project's preflight, and the script's status never reaches
# the caller's `set -e`. FLEET_PREFLIGHT_TIMEOUT (seconds, default 60) bounds it; macOS ships no `timeout`, so the run is polled, as
# scripts/claude-freshness.sh polls its fetch.
fleet_project_preflight() {
  local script="$1/.claude/fleet-preflight.sh" limit="${FLEET_PREFLIGHT_TIMEOUT:-60}" out pid ticks rc=0 line
  [ -f "$script" ] && [ -x "$script" ] || return 0
  [[ "$limit" =~ ^[0-9]+$ ]] && [ "$limit" -ge 1 ] || limit=60
  mkdir -p "$1/tmp"
  out=$(mktemp "$1/tmp/fleet-preflight.XXXXXX") || return 0
  ( cd "$1" && FLEET_DEADLINE_EPOCH="${2:-}" exec "$script" ) >"$out" 2>/dev/null </dev/null &
  pid=$!
  ticks=$(( limit * 5 ))
  while kill -0 "$pid" 2>/dev/null && [ "$ticks" -gt 0 ]; do
    sleep 0.2
    ticks=$(( ticks - 1 ))
  done
  if kill -0 "$pid" 2>/dev/null; then
    # Neither stop may fail the caller: pkill exits 1 when the script holds no child (it exec'd its command), and kill fails once a
    # script whose child was just stopped has exited by itself, which under load is the usual order.
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rc=timeout
  else
    wait "$pid" || rc=$?
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -n "$line" ]; then echo "WARN: $line" >&2; fi
  done <"$out"
  rm -f "$out"
  if [ "$rc" = timeout ]; then
    echo "WARN: .claude/fleet-preflight.sh did not finish in ${limit}s and was stopped — its checks did not run; launching anyway" >&2
  elif [ "$rc" -ne 0 ]; then
    echo "WARN: .claude/fleet-preflight.sh exited $rc — its checks did not complete; launching anyway" >&2
  fi
  return 0
}

# <deadline epoch, empty for an open-ended launch> → one `WARN:` on stderr per enrolled cswap login that has lapsed or lapses before
# the deadline (within two days when the launch has none), then one naming the fix. scripts/cswap-logins.sh owns the predicate and
# prints nothing on a machine that does not rotate accounts; a cswap it could not read becomes a WARN too, so a blind check never
# reads as a clean one. Always returns 0: a pool short an account runs a smaller fleet, it does not stop one.
fleet_login_preflight() {
  local probe line
  probe="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" 2>/dev/null && pwd)/cswap-logins.sh"
  [ -x "$probe" ] || return 0
  if [ -n "${1:-}" ]; then set -- --before "$1"; else set -- --within 2; fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -n "$line" ]; then echo "WARN: $line" >&2; fi
  done < <("$probe" "$@" 2>&1)
  return 0
}
