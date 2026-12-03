# pool-gate.zsh — sourced by triage-apply.sh and triage-apply-markers.sh: write only to an issue still in the pool.
#
# A proposal is a reading taken at scan time, a scan runs for hours beside a fleet that claims, ships and closes issues, and a
# pending proposal outlives its scan (2026-12-03: three proposals from 2026-11-12 sat pending on issues long since Done; as
# presented, apply would have moved one from Done to Canceled and marked another). The pool file cannot answer the question: it
# is as old as the scan, and re-running the script pass before applying is not the fix, because the held-cancel check compares
# the live issue with the row the scan read. So the gate reads each issue live.
#
# ME is the viewer; triage-apply.sh exports it so the markers call it nests per ask does not ask Linear again.
: ${ME:=$(linear-cli users me -o json 2>/dev/null | jq -r '.email // ""' 2>/dev/null)}
POOL_GATE_QUERY='query($id:String!){issue(id:$id){state{name type} assignee{email} labels{nodes{name}}}}'
# in_pool <id> — 0 in the pool (open, and unassigned or the viewer's) · 1 left it or claimed, printing what it is now · 2 unreadable.
# The hold assigns the requester itself, so a `needs requester` issue's assignee is not a claim.
in_pool() {
  local j; j=$(linear-cli api query -q -o json -v id="$1" "$POOL_GATE_QUERY" 2>/dev/null | jq -c '.data.issue | select(. != null)' 2>/dev/null)
  [ -n "$j" ] || return 2
  printf '%s' "$j" | jq -e --arg me "$ME" '(.state.type | IN("triage","backlog","unstarted"))
    and ((.assignee.email // "") as $a | $a == "" or $a == $me or ([.labels.nodes[].name] | index("needs requester") != null))' >/dev/null && return 0
  printf '%s' "$j" | jq -r '"now \(.state.name)\(if .assignee then ", assigned to \(.assignee.email)" else "" end)"'
  return 1
}
