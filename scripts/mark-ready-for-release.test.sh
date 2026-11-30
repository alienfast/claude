#!/usr/bin/env bash
# Regression suite for mark-ready-for-release.sh — the one transition point /finish and the
# merge-queue drainer share, and since 2026-09-11 the epic auto-close walk. Fixtures pin: the
# verified transition itself (exit 1 when nothing moves it); the parent walk closing an epic when
# the last child releases and recursing to the grand-epic; staying open while a sibling is In
# Review (not terminal here) or In Progress; never touching an unlabeled parent; ignoring a
# childless epic; a parent failure that WARNs while the child's exit stays 0; --done moving the
# issue itself to Done; the epic's target following its children — Done when every child is
# settled, Ready for Release while one still waits for its release; and the commit-subject guard —
# a release transition refused when only a commit body or a longer id names the issue, or outside
# a git checkout, with --done ungated and a subject longer than a pipe buffer not costing the match; and a team
# with no Ready for Release state — its issue and its epic go straight to Done, ungated, while a team whose
# states cannot be read moves nothing.
#
# linear-cli is a PATH shim over a tiny file-backed store (state-<ID>, parent-<ID>, labels-<ID>,
# children-<ID>) that records every `issues update` in order; HOME is an empty dir so the script's
# cargo-bin PATH prepend cannot resurrect the real CLI. linear-remove-label.sh runs for real
# against the shim (its `labels list` names no `stalled` label, so the stalled check no-ops).
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/mark-ready-for-release.sh"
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

DB="$WORK/db"
mkdir -p "$DB" "$WORK/bin" "$WORK/home"

# The graph:
#   EP-0 (epic) ─┬─ EP-1 (epic) ─┬─ EP-2 In Progress
#                │               └─ EP-3 In Review
#                └─ EP-9 Done
#   EP-5 (no label) ── EP-6 In Progress
#   EP-8 (epic, its update is refused by the shim) ── EP-7 In Progress
#   EP-10 (epic, no children) ── (nothing)      EP-11 In Progress, child of EP-10? no — EP-11 has no parent
#   EP-12 (epic) ── EP-13 In Progress, EP-14 Canceled
#   EP-30 (epic) ── EP-31 Done, EP-32 In Progress            (--done on EP-32 → EP-30 Done)
#   EP-40 (epic) ── EP-41 Ready for Release, EP-42 In Progress (--done on EP-42 → EP-40 Ready for Release)
set_issue() { # set_issue <ID> <state> [parent|-] [labels-csv|-] [children-space-list]
  printf '%s' "$2" > "$DB/state-$1"
  [ "${3:--}" != "-" ] && printf '%s' "$3" > "$DB/parent-$1"
  [ "${4:--}" != "-" ] && printf '%s' "$4" > "$DB/labels-$1"
  [ -n "${5:-}" ] && printf '%s' "$5" > "$DB/children-$1"
  return 0
}
set_issue EP-0  Planned       -    epic "EP-1 EP-9"
set_issue EP-1  Planned       EP-0 epic "EP-2 EP-3"
set_issue EP-2  "In Progress" EP-1
set_issue EP-3  "In Review"   EP-1
set_issue EP-9  Done          EP-0
set_issue EP-5  Planned       -    -    "EP-6"
set_issue EP-6  "In Progress" EP-5
set_issue EP-8  Planned       -    epic "EP-7"
set_issue EP-7  "In Progress" EP-8
set_issue EP-10 Planned       -    epic
set_issue EP-12 Backlog       -    epic "EP-13 EP-14"
set_issue EP-13 "In Progress" EP-12
set_issue EP-14 Canceled      EP-12
set_issue EP-20 "In Progress" -
set_issue EP-30 Planned       -     epic "EP-31 EP-32"
set_issue EP-31 Done          EP-30
set_issue EP-32 "In Progress" EP-30
set_issue EP-40 Planned       -     epic "EP-41 EP-42"
set_issue EP-41 "Ready for Release" EP-40
set_issue EP-42 "In Progress" EP-40
# SM is a team with no Ready for Release state; NS is a team whose states cannot be read.
#   SM-1 (epic) ── SM-2 In Progress, SM-3 Done      SM-4 In Progress, named by no commit subject
set_issue SM-1  Planned       -    epic "SM-2 SM-3"
set_issue SM-2  "In Progress" SM-1
set_issue SM-3  Done          SM-1
set_issue SM-4  "In Progress" -
set_issue NS-1  "In Progress" -

cat > "$WORK/bin/linear-cli" <<EOF
#!/bin/bash
DB="$DB"
LOG="$WORK/updates.log"
stype() { case "\$1" in Done|"Ready for Release") echo completed ;; Canceled) echo canceled ;; Duplicate) echo duplicate ;; "In Progress"|"In Review") echo started ;; Backlog) echo backlog ;; *) echo unstarted ;; esac; }
case "\${1:-} \${2:-}" in
  "statuses list")
    [ "\${4:-}" = "NS" ] && exit 1
    [ "\${4:-}" = "SM" ] && { echo '{"statuses":[{"name":"Backlog","id":"m1"},{"name":"Planned","id":"m2"},{"name":"In Progress","id":"m3"},{"name":"In Review","id":"m4"},{"name":"Done","id":"m6"},{"name":"Canceled","id":"m7"}]}'; exit 0; }
    echo '{"statuses":[{"name":"Backlog","id":"s1"},{"name":"Planned","id":"s2"},{"name":"In Progress","id":"s3"},{"name":"In Review","id":"s4"},{"name":"Ready for Release","id":"s5"},{"name":"Done","id":"s6"},{"name":"Canceled","id":"s7"}]}' ;;
  "issues update")
    id="\$3"; shift 3
    [ "\$id" = "EP-8" ] && { echo "refused" >&2; exit 1; }
    [ "\$id" = "EP-20" ] && { echo "+ Updated issue (but nothing moved)"; exit 0; }
    while [ \$# -gt 0 ]; do case "\$1" in --state|-s) printf '%s' "\$2" > "\$DB/state-\$id"; printf '%s -> %s\n' "\$id" "\$2" >> "\$LOG"; shift 2 ;; *) shift ;; esac; done
    echo "+ Updated issue" ;;
  "issues get")
    id="\$3"; st=\$(cat "\$DB/state-\$id" 2>/dev/null || echo "?")
    printf '{"id":"uuid-%s","identifier":"%s","state":{"name":"%s"},"labels":{"nodes":[]}}\n' "\$id" "\$id" "\$st" ;;
  "issues assign") exit 0 ;;
  "labels list") echo '[{"color":"#000000","id":"l-epic","name":"epic","parent":null}]' ;;
  "api mutate") exit 1 ;;
  "api query")
    id=""; for a in "\$@"; do case "\$a" in id=*) id="\${a#id=}" ;; esac; done
    p=\$(cat "\$DB/parent-\$id" 2>/dev/null || true)
    if [ -z "\$p" ]; then echo '{"data":{"issue":{"parent":null}}}'; exit 0; fi
    pst=\$(cat "\$DB/state-\$p"); pl=\$(cat "\$DB/labels-\$p" 2>/dev/null || true)
    labels='[]'; [ -n "\$pl" ] && labels="[{\"name\":\"\$pl\"}]"
    kids='['; sep=''
    for c in \$(cat "\$DB/children-\$p" 2>/dev/null || true); do
      cst=\$(cat "\$DB/state-\$c"); kids="\$kids\$sep{\"identifier\":\"\$c\",\"state\":{\"name\":\"\$cst\",\"type\":\"\$(stype "\$cst")\"}}"; sep=','
    done
    kids="\$kids]"
    printf '{"data":{"issue":{"parent":{"identifier":"%s","state":{"name":"%s","type":"%s"},"labels":{"nodes":%s},"children":{"nodes":%s}}}}}\n' "\$p" "\$pst" "\$(stype "\$pst")" "\$labels" "\$kids" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/linear-cli"

# The repository the ships "landed in": one empty commit per released fixture id, since the guard refuses an id
# no subject names. The oldest subject is longer than a pipe buffer, so an implementation that pipes git log into
# grep -q dies of SIGPIPE on every case here. EP-50 is named only in EP-51's body, EP-60 only as a prefix of
# EP-600, EP-70 only in lower case.
set_issue EP-50 "In Progress" -
set_issue EP-51 "In Progress" -
set_issue EP-60 "In Progress" -
set_issue EP-70 "In Progress" -
G() { HOME="$WORK/home" git -C "$WORK/repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
mkdir -p "$WORK/norepo"
git init -q "$WORK/repo"
head -c 200000 /dev/zero | tr '\0' x | G commit -q --allow-empty -F -
for id in EP-2 EP-3 EP-6 EP-7 EP-13 EP-20 EP-600 NS-1; do G commit -q --allow-empty -m "$id: x"; done
G commit -q --allow-empty -m "Merge ep-70"
G commit -q --allow-empty -m "EP-51: x" -m "also fixes EP-50"

run_in() { # run_in <cwd> <outfile> <script-args...> — echoes the exit code
  : > "$WORK/updates.log"
  ( cd "$1" && HOME="$WORK/home" PATH="$WORK/bin:$PATH" GIT_CEILING_DIRECTORIES="$WORK" "$SCRIPT" "${@:3}" ) > "$2" 2> "$2.err"
  echo "$?"
}
run() { run_in "$WORK/repo" "$@"; } # run <outfile> <script-args...>
state() { cat "$DB/state-$1"; }

echo "mark-ready-for-release.sh —"

# ---- 1. a child releases while its sibling is In Review: the epic stays open ----
rc=$(run "$WORK/o1" EP-2)
ck "child transition exits 0"           "0" "$rc"
ck "child moved"                        "Ready for Release" "$(state EP-2)"
ck "epic untouched while a sibling is In Review" "Planned" "$(state EP-1)"
ck_has "sibling named as what keeps it open" "NOTE: epic EP-1 stays open — EP-3 [In Review] still open" "$WORK/o1.err"
ck "only the child was updated"         "EP-2 -> Ready for Release" "$(cat "$WORK/updates.log" | tr '\n' ';' | sed 's/;$//')"

# ---- 2. the last child releases: the epic closes, then the grand-epic (its other child is Done) ----
rc=$(run "$WORK/o2" EP-3)
ck "last child exits 0"                 "0" "$rc"
ck "epic closed"                        "Ready for Release" "$(state EP-1)"
ck "grand-epic closed by recursion"     "Ready for Release" "$(state EP-0)"
ck "transitions in order: child, epic, grand-epic" "EP-3 -> Ready for Release;EP-1 -> Ready for Release;EP-0 -> Ready for Release" "$(cat "$WORK/updates.log" | tr '\n' ';' | sed 's/;$//')"
ck_has "epic close reported"            "NOTE: epic EP-1 moved to 'Ready for Release' — its last child (EP-3) released" "$WORK/o2"
ck_has "grand-epic close reported"      "NOTE: epic EP-0 moved to 'Ready for Release' — its last child (EP-1) released" "$WORK/o2"

# ---- 3. an unlabeled parent is never touched, however complete ----
rc=$(run "$WORK/o3" EP-6)
ck "child under a plain parent exits 0" "0" "$rc"
ck "plain parent untouched"             "Planned" "$(state EP-5)"
ck "no parent update issued"            "EP-6 -> Ready for Release" "$(cat "$WORK/updates.log" | tr '\n' ';' | sed 's/;$//')"

# ---- 4. a parent the API refuses to move: WARN, child exit unchanged ----
rc=$(run "$WORK/o4" EP-7)
ck "parent failure leaves exit 0"       "0" "$rc"
ck "child still moved"                  "Ready for Release" "$(state EP-7)"
ck "refused parent left as it was"      "Planned" "$(state EP-8)"
ck_has "parent failure warned, with the remedy" "WARN: epic EP-8 is complete (every child terminal) but could not be moved to 'Ready for Release' — close it manually." "$WORK/o4.err"

# ---- 5. a sibling In Progress keeps a Backlog epic open; Canceled counts as terminal ----
rc=$(run "$WORK/o5" EP-13)
ck "backlog epic closes when the open sibling was the last (Canceled is terminal)" "Ready for Release" "$(state EP-12)"

# ---- 6. the verified transition itself: an update that reports success but moves nothing exits 1 ----
rc=$(run "$WORK/o6" EP-20)
ck "unmoved issue exits 1"              "1" "$rc"
ck_has "unmoved issue named"            "ERROR: EP-20 still not in 'Ready for Release' after the raw-mutation fallback" "$WORK/o6.err"

# ---- 7. usage ----
if HOME="$WORK/home" PATH="$WORK/bin:$PATH" "$SCRIPT" >/dev/null 2>&1; then FAIL=$((FAIL+1)); echo "FAIL: no-args exited 0"; else PASS=$((PASS+1)); fi
if HOME="$WORK/home" PATH="$WORK/bin:$PATH" "$SCRIPT" --done >/dev/null 2>&1; then FAIL=$((FAIL+1)); echo "FAIL: --done without an id exited 0"; else PASS=$((PASS+1)); fi
if HOME="$WORK/home" PATH="$WORK/bin:$PATH" "$SCRIPT" --bogus EP-20 >/dev/null 2>&1; then FAIL=$((FAIL+1)); echo "FAIL: unknown flag exited 0"; else PASS=$((PASS+1)); fi

# ---- 8. --done: the issue itself goes to Done; the epic follows when every child is settled ----
rc=$(run "$WORK/o8" --done EP-32)
ck "--done exits 0"                     "0" "$rc"
ck "--done moved the issue to Done"     "Done" "$(state EP-32)"
ck "epic with every child settled goes to Done" "Done" "$(state EP-30)"
ck "transitions in order: child, epic"  "EP-32 -> Done;EP-30 -> Done" "$(cat "$WORK/updates.log" | tr '\n' ';' | sed 's/;$//')"
ck_has "epic Done reported with the settled wording" "NOTE: epic EP-30 moved to 'Done' — every child is settled (last: EP-32)" "$WORK/o8"

# ---- 9. --done beside a sibling still waiting for its release: the epic goes to Ready for Release ----
rc=$(run "$WORK/o9" --done EP-42)
ck "--done beside a released sibling exits 0" "0" "$rc"
ck "the issue itself is Done"           "Done" "$(state EP-42)"
ck "epic waits for the sibling's release" "Ready for Release" "$(state EP-40)"
ck_has "epic release reported with the released wording" "NOTE: epic EP-40 moved to 'Ready for Release' — its last child (EP-42) released" "$WORK/o9"

# ---- 10. an id only a commit BODY names: refused before anything moves ----
rc=$(run "$WORK/o10" EP-50)
ck "body-only id exits 2"               "2" "$rc"
ck_has "refusal names the reason"       "REFUSED: EP-50 — no commit subject on any local ref names it" "$WORK/o10.err"
ck "refused issue left as it was"       "In Progress" "$(state EP-50)"
ck "no update issued on a refusal"      "" "$(cat "$WORK/updates.log")"

# ---- 11. --done is not gated: the no-repository-change shape has no commit to name it ----
rc=$(run "$WORK/o11" --done EP-50)
ck "--done on an unnamed id exits 0"    "0" "$rc"
ck "--done moved the unnamed id"        "Done" "$(state EP-50)"

# ---- 12. a longer id is not a match: EP-600's subject does not name EP-60 ----
rc=$(run "$WORK/o12" EP-60)
ck "prefix of a longer id exits 2"      "2" "$rc"
ck "prefix-only issue left as it was"   "In Progress" "$(state EP-60)"

# ---- 13. outside a git checkout (a drainer started from elsewhere): refused, with the cause named ----
rc=$(run_in "$WORK/norepo" "$WORK/o13" EP-51)
ck "non-repo cwd exits 2"               "2" "$rc"
ck_has "non-repo refusal names the cause" "is not a git checkout" "$WORK/o13.err"
ck "non-repo refusal moved nothing"     "In Progress" "$(state EP-51)"

# ---- 14. the same id from the repository: named in a subject, with the pipe-buffer-sized subject behind it ----
rc=$(run "$WORK/o14" EP-51)
ck "subject-named id exits 0"           "0" "$rc"
ck "subject-named id moved"             "Ready for Release" "$(state EP-51)"

# ---- 15. the sweep matches ids in any case, so the guard does too ----
rc=$(run "$WORK/o15" EP-70)
ck "lower-case subject exits 0"         "0" "$rc"
ck "lower-case-named id moved"          "Ready for Release" "$(state EP-70)"
ck_has "the landed state is printed"    "EP-70 -> Ready for Release" "$WORK/o15"
ck_lacks "no fallback note on a team with the state" "has no Ready-For-Release state" "$WORK/o15"

# ---- 16. a team with no Ready for Release state: straight to Done, and its epic with it ----
rc=$(run "$WORK/o16" SM-2)
ck "no-release-state team exits 0"      "0" "$rc"
ck "issue went straight to Done"        "Done" "$(state SM-2)"
ck "epic follows to Done"               "Done" "$(state SM-1)"
ck_has "the landed state is Done"       "SM-2 -> Done" "$WORK/o16"
ck_has "the fallback is announced"      "NOTE: team 'SM' has no Ready-For-Release state — SM-2 went straight to 'Done'" "$WORK/o16"

# ---- 17. Done has no sweep to feed, so the commit-subject guard does not apply: no subject, no checkout ----
rc=$(run_in "$WORK/norepo" "$WORK/o17" SM-4)
ck "unnamed id outside a checkout exits 0" "0" "$rc"
ck "unnamed id moved to Done"           "Done" "$(state SM-4)"

# ---- 18. unreadable states are not "no release state": nothing moves ----
rc=$(run "$WORK/o18" NS-1)
ck "unreadable states exit 1"           "1" "$rc"
ck "nothing moved on unreadable states" "In Progress" "$(state NS-1)"
ck "no update issued on unreadable states" "" "$(cat "$WORK/updates.log")"
ck_has "the cause is named"             "could not read a Done state for team 'NS'" "$WORK/o18.err"

echo "$PASS passed / $FAIL failed"
[ "$FAIL" -eq 0 ]
