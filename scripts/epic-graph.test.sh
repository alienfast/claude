#!/usr/bin/env bash
# Regression suite for epic-graph.sh — the membership rule an epic-scoped fleet is limited to
# (keeper ruling 2026-09-11). Fixtures pin: a descendant reached through a terminal parent, a
# cross-team blocker, a blocker chain stopping at a terminal node (whose own blocker is never
# fetched), a child that is both descendant and blocker appearing once, dependents excluded from
# members and listed in the boundary, `related` found in both storage directions and de-duplicated
# internally, terminal outside issues dropped from the boundary (by state type AND by name), the
# non-epic and missing-root refusals, the fail-closed exit on an unreadable node, the fail-closed
# exit on a walked node whose connection runs past one page (and no refusal for a boundary node,
# which is read for its title and state only), the page size and page marker in the node query,
# and --ids. Membership never depends on discovery order: a grandchild that blocks the root (EP-80)
# and a deep descendant that blocks an earlier sibling (EP-90) keep their subtrees and their
# `descendant` kind, and a blocker outside the tree (EP-100) brings in its own blockers and never
# its children.
#
# Isolation: linear-cli is a PATH shim dispatching on the `id=` variable and logging every fetch
# and its arguments; HOME points at an empty dir so the script's cargo-bin PATH prepend cannot
# resurrect the real CLI.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/epic-graph.sh"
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

# node <ID> <title> <state> <type> <team> <labels-json> <parent|null> <children-json> <relations-json> <inverse-json>
node() {
  local parent='null'
  [ "$7" != "null" ] && parent="{\"identifier\":\"$7\"}"
  local last='"pageInfo":{"hasNextPage":false}'
  printf '{"data":{"issue":{"identifier":"%s","title":"%s","state":{"name":"%s","type":"%s"},"team":{"key":"%s"},"labels":{'"$last"',"nodes":%s},"parent":%s,"children":{'"$last"',"nodes":%s},"relations":{'"$last"',"nodes":%s},"inverseRelations":{'"$last"',"nodes":%s}}}}\n' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$parent" "$8" "$9" "${10}" > "$FIX/$1.json"
}
kids() { local out="[" sep=""; for c in "$@"; do out="$out$sep{\"identifier\":\"$c\"}"; sep=","; done; printf '%s]' "$out"; }
rel() { printf '{"type":"%s","relatedIssue":{"identifier":"%s"}}' "$1" "$2"; }      # this node → other
inv() { printf '{"type":"%s","issue":{"identifier":"%s"}}' "$1" "$2"; }             # other → this node

# The graph under epic EP-1:
#   EP-2 (Backlog child) → child EP-5; blocks OT-1 (open), OT-2 (In Review — terminal by NAME), EP-6; related EP-4 (stored here) and EP-3 (a walked terminal node — never boundary)
#   EP-3 (Done child)    → child EP-6 (open grandchild through a terminal parent); blocked by OT-9 (never fetched: terminal nodes do not expand)
#   EP-4 (Planned child) → blocks EP-1 (chain tail → parent: both descendant and blocker); blocked by XT-7 (cross-team); related from OT-3 (stored on OT-3's side)
#   XT-7 (XT Backlog)    → blocked by XT-8 (Ready for Release, type completed — terminal by TYPE, stops the chain; XT-9 never fetched)
node EP-1 "the epic"          Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-2 EP-3 EP-4)" '[]' "[$(inv blocks EP-4)]"
node EP-2 "backlog child"     Backlog backlog   EP '[]' EP-1 "$(kids EP-5)" "[$(rel blocks OT-1),$(rel blocks OT-2),$(rel blocks EP-6),$(rel related EP-4),$(rel related EP-3)]" '[]'
node EP-3 "done child"        Done    completed EP '[]' EP-1 "$(kids EP-6)" '[]' "[$(inv blocks OT-9)]"
node EP-4 "planned child"     Planned unstarted EP '[{"name":"specified"}]' EP-1 '[]' "[$(rel blocks EP-1)]" "[$(inv blocks XT-7),$(inv related OT-3),$(inv related EP-2)]"
node EP-5 "grandchild"        Backlog backlog   EP '[]' EP-2 '[]' '[]' '[]'
node EP-6 "open under done"   Backlog backlog   EP '[]' EP-3 '[]' '[]' "[$(inv blocks EP-2)]"
node XT-7 "cross-team blocker" Backlog backlog  XT '[]' null '[]' "[$(rel blocks EP-4)]" "[$(inv blocks XT-8)]"
node XT-8 "shipped blocker"   "Ready for Release" completed XT '[]' null '[]' "[$(rel blocks XT-7)]" "[$(inv blocks XT-9)]"
node OT-1 "outside dependent" Planned unstarted OT '[]' null '[]' '[]' "[$(inv blocks EP-2)]"
node OT-2 "reviewed dependent" "In Review" started OT '[]' null '[]' '[]' "[$(inv blocks EP-2)]"
node OT-3 "outside related"   Backlog backlog   OT '[]' null '[]' "[$(rel related EP-4)]" '[]'
# EP-9: an epic whose child cannot be fetched (the shim errors on EP-FAIL) — fail closed.
node EP-9 "broken epic"       Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-FAIL)" '[]' '[]'
# more_pages <ID> <connection> — mark a fixture's connection as having a further page.
more_pages() {
  jq -c --arg c "$2" '.data.issue[$c].pageInfo = {hasNextPage: true}' "$FIX/$1.json" > "$FIX/$1.json.tmp" && mv "$FIX/$1.json.tmp" "$FIX/$1.json"
}
# EP-50: an epic whose children run past one page — the 51st child and everything under it would silently leave the scope.
node EP-50 "paged epic"       Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-5)" '[]' '[]'
more_pages EP-50 children
# EP-60: an epic that blocks an outside issue whose own relations run past one page.
node EP-60 "epic with a busy dependent" Planned unstarted EP '[{"name":"epic"}]' null '[]' "[$(rel blocks OT-60)]" '[]'
node OT-60 "busy outside dependent" Planned unstarted OT '[]' null '[]' '[]' "[$(inv blocks EP-60)]"
more_pages OT-60 inverseRelations
# EP-70: an epic whose child is blocked by a cross-team issue whose blockers run past one page.
node EP-70 "epic with a paged blocker" Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-71)" '[]' '[]'
node EP-71 "blocked child"    Planned unstarted EP '[]' EP-70 '[]' '[]' "[$(inv blocks XT-70)]"
node XT-70 "paged blocker"    Backlog backlog   XT '[]' null '[]' "[$(rel blocks EP-71)]" '[]'
more_pages XT-70 inverseRelations

# EP-80: a grandchild that blocks the epic (the root is queued its blocker in the same level as its children) and holds an open child.
#   EP-80 → child EP-81 → child EP-82 (blocks EP-80) → child EP-83
node EP-80 "epic blocked by a grandchild" Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-81)" '[]' "[$(inv blocks EP-82)]"
node EP-81 "child"            Planned unstarted EP '[]' EP-80 "$(kids EP-82)" '[]' '[]'
node EP-82 "grandchild blocking the root" Planned unstarted EP '[]' EP-81 "$(kids EP-83)" "[$(rel blocks EP-80)]" '[]'
node EP-83 "great-grandchild" Backlog backlog   EP '[]' EP-82 '[]' '[]' '[]'
# EP-90: a deep descendant that blocks a sibling processed earlier in the same level.
#   EP-90 → children EP-91 (blocked by EP-95), EP-92 → child EP-95 (blocks EP-91) → child EP-96
node EP-90 "epic with a late-met blocker" Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-91 EP-92)" '[]' '[]'
node EP-91 "early sibling"    Planned unstarted EP '[]' EP-90 '[]' '[]' "[$(inv blocks EP-95)]"
node EP-92 "late sibling"     Planned unstarted EP '[]' EP-90 "$(kids EP-95)" '[]' '[]'
node EP-95 "deep blocker of a sibling" Planned unstarted EP '[]' EP-92 "$(kids EP-96)" "[$(rel blocks EP-91)]" '[]'
node EP-96 "child of the deep blocker" Backlog backlog EP '[]' EP-95 '[]' '[]' '[]'
# EP-100: a blocker outside the tree holds children of its own, and a blocker of its own — the blocker chain is followed, its children never (they may belong to another epic).
#   EP-100 → child EP-101 (blocked by XT-100 → child XT-101; XT-100 blocked by XT-102)
node EP-100 "epic with an outside blocker" Planned unstarted EP '[{"name":"epic"}]' null "$(kids EP-101)" '[]' '[]'
node EP-101 "blocked child"   Planned unstarted EP '[]' EP-100 '[]' '[]' "[$(inv blocks XT-100)]"
node XT-100 "outside blocker with children" Backlog backlog XT '[]' null "$(kids XT-101)" "[$(rel blocks EP-101)]" "[$(inv blocks XT-102)]"
node XT-101 "child of an outside blocker" Backlog backlog XT '[]' XT-100 '[]' '[]' '[]'
node XT-102 "blocker of the blocker" Backlog backlog XT '[]' null '[]' "[$(rel blocks XT-100)]" '[]'

cat > "$WORK/bin/linear-cli" <<EOF
#!/bin/bash
FIX="$FIX"
LOG="$WORK/fetch.log"
ARGS="$WORK/args.log"
id=""
for a in "\$@"; do case "\$a" in id=*) id="\${a#id=}" ;; esac; done
printf '%s\n' "\$id" >> "\$LOG"
printf '%s\n' "\$*" >> "\$ARGS"
case "\$id" in
  EP-FAIL) exit 1 ;;
esac
if [ -f "\$FIX/\$id.json" ]; then cat "\$FIX/\$id.json"; exit 0; fi
printf '%s\n' '{"code":2,"details":[{"message":"Entity not found: Issue","path":["issue"]}],"error":true,"message":"GraphQL error"}'
exit 2
EOF
chmod +x "$WORK/bin/linear-cli"

run() { # run <outfile> <args...> — stdout to <outfile>, stderr to <outfile>.err, echoes exit code
  local out="$1"; shift
  : > "$WORK/fetch.log"
  : > "$WORK/args.log"
  HOME="$WORK/home" PATH="$WORK/bin:$PATH" "$SCRIPT" "$@" > "$out" 2> "$out.err"
  echo "$?"
}
j() { jq -c "$2" "$1"; }

echo "epic-graph.sh —"

# ---- the full graph under EP-1 ----
OUT="$WORK/ep1.json"
rc=$(run "$OUT" EP-1)
ck "EP-1: exit"                 "0" "$rc"
ck "EP-1: root"                 '"EP-1"' "$(j "$OUT" '.root')"
ck "EP-1: members in discovery order, non-terminal only" '["EP-1","EP-2","EP-4","EP-5","EP-6","XT-7"]' "$(j "$OUT" '[.members[].identifier]')"
ck "EP-1: kinds (EP-4 blocks the root and is a descendant, not a blocker)" '["root","descendant","descendant","descendant","descendant","blocker"]' "$(j "$OUT" '[.members[].kind]')"
ck "EP-1: terminal nodes met on the walk" '["EP-3","XT-8"]' "$(j "$OUT" '[.terminal[].identifier]')"
ck "EP-1: terminal by TYPE and by NAME both recognized" '["completed","completed"]' "$(j "$OUT" '[.terminal[].state_type]')"
ck "EP-1: teams from members, cross-team included" '["EP","XT"]' "$(j "$OUT" '.teams')"
ck "EP-1: member fields" '{"identifier":"EP-4","title":"planned child","state":"Planned","state_type":"unstarted","team":"EP","labels":["specified"],"parent":"EP-1","kind":"descendant"}' "$(j "$OUT" '.members[2]')"
ck "EP-1: internal edges (blocks in order, related de-duplicated across both storage sides)" \
   '[{"from":"EP-2","to":"EP-6","type":"blocks"},{"from":"EP-4","to":"EP-1","type":"blocks"},{"from":"XT-7","to":"EP-4","type":"blocks"},{"from":"EP-2","to":"EP-4","type":"related"}]' \
   "$(j "$OUT" '.edges')"
ck "EP-1: outside dependents — open one listed, In Review one dropped" '[{"identifier":"OT-1","title":"outside dependent","state":"Planned","state_type":"unstarted","team":"OT","blocked_by":["EP-2"]}]' "$(j "$OUT" '.boundary.dependents_outside')"
ck "EP-1: outside related, found from the partner's storage side; a walked terminal partner (EP-3) is not boundary" '[{"identifier":"OT-3","title":"outside related","state":"Backlog","state_type":"backlog","team":"OT","related_to":["EP-4"]}]' "$(j "$OUT" '.boundary.related_outside')"
ck "EP-1: dependents are not members" "0" "$(j "$OUT" '[.members[] | select(.identifier == "OT-1")] | length')"
ck_lacks "EP-1: a terminal node never expands its blockers (OT-9)" "OT-9" "$WORK/fetch.log"
ck_lacks "EP-1: the chain stops at a terminal blocker (XT-9)" "XT-9" "$WORK/fetch.log"
ck "EP-1: every node fetched exactly once" "1" "$(grep -cx 'EP-4' "$WORK/fetch.log")"
ck "EP-1: fetch count = 8 walked + 3 boundary" "11" "$(grep -c . "$WORK/fetch.log")"

# ---- --ids ----
OUT2="$WORK/ids.txt"
rc=$(run "$OUT2" --ids EP-1)
ck "--ids: exit" "0" "$rc"
ck "--ids: member identifiers one per line" "EP-1 EP-2 EP-4 EP-5 EP-6 XT-7" "$(tr '\n' ' ' < "$OUT2" | sed 's/ $//')"

# ---- refusals ----
OUT3="$WORK/nonepic.json"
rc=$(run "$OUT3" EP-2)
ck "non-epic root: exit 1" "1" "$rc"
ck "non-epic root: nothing on stdout" "0" "$(wc -c < "$OUT3" | tr -d ' ')"
ck_has "non-epic root: names the label" "does not carry the 'epic' label" "$OUT3.err"

OUT4="$WORK/anyroot.json"
rc=$(run "$OUT4" --any-root ep-2)
ck "--any-root: exit (lowercase id normalized)" "0" "$rc"
ck "--any-root: members" '["EP-2","EP-5"]' "$(j "$OUT4" '[.members[].identifier]')"
ck "--any-root: EP-6 is now an outside dependent" '["EP-6","OT-1"]' "$(j "$OUT4" '[.boundary.dependents_outside[].identifier]')"
ck "--any-root: EP-4 is now outside related" '["EP-4"]' "$(j "$OUT4" '[.boundary.related_outside[].identifier]')"

OUT5="$WORK/missing.json"
rc=$(run "$OUT5" EP-404)
ck "missing root: exit 1" "1" "$rc"
ck_has "missing root: message" "issue 'EP-404' not found" "$OUT5.err"
ck "missing root: not retried" "1" "$(grep -c . "$WORK/fetch.log")"

OUT6="$WORK/broken.json"
rc=$(run "$OUT6" EP-9)
ck "unreadable node: exit 2 (fail closed)" "2" "$rc"
ck "unreadable node: nothing on stdout" "0" "$(wc -c < "$OUT6" | tr -d ' ')"
ck_has "unreadable node: names the node and its kind" "could not fetch EP-FAIL (reached as descendant)" "$OUT6.err"

# ---- a connection that runs past one page ----
OUT8="$WORK/paged.json"
rc=$(run "$OUT8" EP-50)
ck "paged children: exit 2 (fail closed)" "2" "$rc"
ck "paged children: nothing on stdout" "0" "$(wc -c < "$OUT8" | tr -d ' ')"
ck_has "paged children: names the node, its kind and the connection" "EP-50 (reached as root) holds a further page of children" "$OUT8.err"
ck "paged children: not retried, and its first page is not walked" "1" "$(grep -c . "$WORK/fetch.log")"
ck "the node query asks children for the API's largest page" "1" "$(sed -n '1p' "$WORK/args.log" | grep -o 'children(first:250)' | grep -c .)"
# A page is charged by its size, so a connection that fits the default page keeps it and carries only the marker.
ck "no other connection asks for a page" "1" "$(sed -n '1p' "$WORK/args.log" | grep -o '(first:' | grep -c .)"
# The refusal reads the marker, and an answer without one reads as whole: a query that stops asking for it restores the silent cut.
ck "the node query asks every connection for its page marker" "4" "$(sed -n '1p' "$WORK/args.log" | grep -o 'pageInfo{hasNextPage}' | grep -c .)"

OUT9="$WORK/pagedblocker.json"
rc=$(run "$OUT9" EP-70)
ck "paged blocker: exit 2 (fail closed)" "2" "$rc"
ck_has "paged blocker: names the node, its kind and the connection" "XT-70 (reached as blocker) holds a further page of inverseRelations" "$OUT9.err"

OUT10="$WORK/busy.json"
rc=$(run "$OUT10" EP-60)
ck "paged boundary node: exit 0 (read for its title and state only)" "0" "$rc"
ck "paged boundary node: still in the boundary report" '["OT-60"]' "$(j "$OUT10" '[.boundary.dependents_outside[].identifier]')"

# ---- membership is parentage, so it never depends on the order the walk meets a node ----
# A grandchild met first as the root's blocker is still a descendant, and the child under it is a member.
OUT11="$WORK/blocksroot.json"
rc=$(run "$OUT11" EP-80)
ck "descendant that blocks the root: exit" "0" "$rc"
ck "descendant that blocks the root: its child is a member" '["EP-80","EP-81","EP-82","EP-83"]' "$(j "$OUT11" '[.members[].identifier]')"
ck "descendant that blocks the root: kind is descendant, not blocker" '["root","descendant","descendant","descendant"]' "$(j "$OUT11" '[.members[].kind]')"
ck "descendant that blocks the root: every node fetched exactly once" "" "$(sort "$WORK/fetch.log" | uniq -d)"
# The same, when the blocked member is a sibling that the level processes before the one holding the blocker.
OUT12="$WORK/blockssibling.json"
rc=$(run "$OUT12" EP-90)
ck "descendant that blocks an earlier sibling: exit" "0" "$rc"
ck "descendant that blocks an earlier sibling: its child is a member" '["EP-90","EP-91","EP-92","EP-95","EP-96"]' "$(j "$OUT12" '[.members[].identifier]')"
ck "descendant that blocks an earlier sibling: kind is descendant, not blocker" '["root","descendant","descendant","descendant","descendant"]' "$(j "$OUT12" '[.members[].kind]')"
ck "descendant that blocks an earlier sibling: every node fetched exactly once" "" "$(sort "$WORK/fetch.log" | uniq -d)"
# A blocker outside the tree: its own blockers are members, its children are not (and are never fetched).
OUT13="$WORK/outsideblocker.json"
rc=$(run "$OUT13" EP-100)
ck "outside blocker with children: exit" "0" "$rc"
ck "outside blocker with children: blocker chain followed, children not members" '["EP-100","EP-101","XT-100","XT-102"]' "$(j "$OUT13" '[.members[].identifier]')"
ck "outside blocker with children: kinds" '["root","descendant","blocker","blocker"]' "$(j "$OUT13" '[.members[].kind]')"
ck_lacks "outside blocker with children: its child is never fetched (XT-101)" "XT-101" "$WORK/fetch.log"

OUT7="$WORK/badid.json"
rc=$(run "$OUT7" foo)
ck "malformed id: exit 1" "1" "$rc"
ck "malformed id: no fetch" "0" "$(grep -c . "$WORK/fetch.log")"
rc=$(run "$OUT7")
ck "no args: exit 1" "1" "$rc"
rc=$(run "$OUT7" EP-1 EP-2)
ck "two ids: exit 1" "1" "$rc"

echo "$PASS passed / $FAIL failed"
[ "$FAIL" -eq 0 ]
