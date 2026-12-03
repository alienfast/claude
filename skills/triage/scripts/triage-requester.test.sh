#!/usr/bin/env bash
# Functional suite for the requester hold: an ask the filer must answer by a date, or the issue is canceled. Drives the real scripts
# (requester-facts.jq, triage-cheap-pass.sh, triage-scan.sh, triage-requester.sh, triage-apply.sh, triage-requester-notify.sh) against a
# fixture checkout, with linear-cli and claude as PATH shims under a faked HOME, so no case reaches Linear or a model.
#
# What it pins, because each is a way to cancel someone's request wrongly or to never ask them at all: a hold's assignee is not a claim; a
# reply or a description edit after the ask takes the issue out of the silent path; a cancel waits for the date and re-reads the issue live;
# the hold lands before the ask is posted; the ask is short enough to answer (the date, a one-line lead, at most three short questions,
# nothing technical), is the newest comment, and is refused when it is not; and a requester is messaged once per run, with their events
# kept until the delivery hook says SENT.
#
# GROW THIS SUITE, NEVER PRUNE IT. Add the case WITH the fix.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
trap 'exit 130' INT TERM

command -v jq >/dev/null 2>&1 || { echo "triage-requester.test: jq is required" >&2; exit 2; }
command -v zsh >/dev/null 2>&1 || { echo "triage-requester.test: zsh is required" >&2; exit 2; }

pass=0; fail=0
ckeq() { # ckeq <label> <want> <got>
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1"
  else fail=$((fail+1)); echo "  FAIL  $1 (want '$2' got '$3')"; fi
}
has() { # has <label> <needle> <file>
  if grep -qF -- "$2" "$3" 2>/dev/null; then pass=$((pass+1)); echo "  PASS  $1"
  else fail=$((fail+1)); echo "  FAIL  $1"; echo "        missing: $2"; fi
}
lacks() { # lacks <label> <needle> <file>
  if grep -qF -- "$2" "$3" 2>/dev/null; then fail=$((fail+1)); echo "  FAIL  $1"; echo "        unexpected: $2"
  else pass=$((pass+1)); echo "  PASS  $1"; fi
}

FAKEHOME="$ROOT/home"; mkdir -p "$FAKEHOME/.cargo/bin"
FIX="$ROOT/fix"; mkdir -p "$FIX"
LOG="$ROOT/linear.log"; : > "$LOG"

cat > "$FAKEHOME/.cargo/bin/linear-cli" <<'SHIM'
#!/usr/bin/env bash
LOG="${SHIM_LOG:?}"; FIX="${SHIM_FIX:?}"
printf '%s\n' "$(IFS='|'; printf '%s' "$*")" >> "$LOG"
var() { local n="$1" a; shift; for a in "$@"; do case "$a" in "$n="*) printf '%s' "${a#*=}"; return ;; esac; done; }
text="$*"
case "${1:-} ${2:-}" in
  "users me") echo '{"email":"me@example.com"}' ;;
  "labels list") echo '[{"id":"l-nr","name":"needs requester","parent":null},{"id":"l-nd","name":"needs decision","parent":null}]' ;;
  "statuses list") echo '{"statuses":[{"id":"s-c","name":"Canceled"}]}' ;;
  "issues comment") mkdir -p "$FIX/comments"; n=$(ls "$FIX/comments" | wc -l | tr -d ' '); cat > "$FIX/comments/$n-$3.md" ;;
  "issues update") echo "$5" > "$FIX/state-$3" ;;
  "issues get") st=Backlog; [ -f "$FIX/state-$3" ] && st=$(cat "$FIX/state-$3"); printf '{"id":"u-%s","state":{"name":"%s"},"labels":{"nodes":[]}}\n' "$3" "$st" ;;
  "api query")
    id=$(var id "$@")
    case "$text" in
      *'issues(filter'*) cat "$FIX/pool.json" ;;
      *'users(filter'*) cat "$FIX/users.json" ;;
      *'comments(first:50)'*) cat "$FIX/live-$id.json" ;;
      *'assignee { email } creator { email }'*) cat "$FIX/issue-$id.json" ;;
      *'history(first:50)'*) if [ -f "$FIX/history-$id.json" ]; then cat "$FIX/history-$id.json"; else echo '{"data":{"issue":{"history":{"nodes":[]}}}}'; fi ;;
      *'state{name type}'*) if [ -f "$FIX/gate-$id.json" ]; then cat "$FIX/gate-$id.json"; else echo '{"data":{"issue":{"state":{"name":"Backlog","type":"backlog"},"assignee":null,"labels":{"nodes":[]}}}}'; fi ;;
      *) echo "shim: unexpected query: $text" >&2; exit 9 ;;
    esac ;;
  "api mutate")
    case "$text" in
      *issueAddLabel*) printf '{"data":{"issueAddLabel":{"success":true,"issue":{"identifier":"x","labels":{"nodes":[{"id":"%s","name":"x"}]}}}}}\n' "$(var labelId "$@")" ;;
      *issueRemoveLabel*) echo '{"data":{"issueRemoveLabel":{"success":true,"issue":{"identifier":"x","labels":{"nodes":[]}}}}}' ;;
      *issueUpdate*) cat "$FIX/update.json" ;;
      *) echo "shim: unexpected mutation: $text" >&2; exit 9 ;;
    esac ;;
  *) echo "shim: unexpected call: $*" >&2; exit 9 ;;
esac
SHIM
chmod +x "$FAKEHOME/.cargo/bin/linear-cli"
cat > "$FAKEHOME/.cargo/bin/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$TRIAGE_TEST_ARGV"
printf '%s' "$TRIAGE_TEST_OUTPUT"
STUB
chmod +x "$FAKEHOME/.cargo/bin/claude"
run() { HOME="$FAKEHOME" SHIM_LOG="$LOG" SHIM_FIX="$FIX" "$@"; }

R="$ROOT/repo"; mkdir -p "$R"
git -C "$R" init -q
git -C "$R" config user.email t@example.com
git -C "$R" config user.name t
git -C "$R" config commit.gpgsign false
echo a > "$R/f"; git -C "$R" add -A; git -C "$R" commit -q -m base
SHA=$(git -C "$R" rev-parse --short=10 HEAD)

ASK_OPEN='**Answer needed by 2999-01-01, or this request will be canceled.**'
ASK_PAST='**Answer needed by 2000-01-01, or this request will be canceled.**'
HELD='[{"name":"needs requester"}]'
OK_HOLD='{"data":{"issueUpdate":{"success":true,"issue":{"dueDate":"2999-01-01","assignee":{"email":"r@example.com"}}}}}'
OK_RELEASE='{"data":{"issueUpdate":{"success":true,"issue":{"dueDate":null,"assignee":null}}}}'
echo '{"data":{"users":{"nodes":[{"id":"u-r","active":true}]}}}' > "$FIX/users.json"

echo "== requester-facts.jq: what counts as an answer =="
facts() { jq -c --arg today "$2" -f "$HERE/requester-facts.jq" <<<"$1"; }
f=$(facts '{"labels":{"nodes":[{"name":"needs requester"}]},"dueDate":"2026-12-08","comments":{"nodes":[{"createdAt":"2026-12-01T10:00:00Z","body":"**Answer needed by 2026-12-08, or this request will be canceled.**"},{"createdAt":"2026-12-01T10:00:05Z","body":"triage-revalidated: abc 2026-12-01 verdict=filer subjects=none"},{"createdAt":"2026-12-03T09:00:00Z","body":"On the transaction list."}]},"history":{"nodes":[{"createdAt":"2026-11-01T00:00:00Z","updatedDescription":true},{"createdAt":"2026-12-04T00:00:00Z","updatedDescription":true}]}}' 2026-12-08)
ckeq "the marker posted after the ask is not a reply; the requester's comment is" 1 "$(jq -r '.replies' <<<"$f")"
ckeq "a description edit before the ask is not an answer; one after it is" 1 "$(jq -r '.desc_edits' <<<"$f")"
ckeq "the due date itself is still inside the window" false "$(jq -r '.overdue' <<<"$f")"
f=$(facts '{"labels":{"nodes":[{"name":"needs requester"}]},"dueDate":null,"comments":{"nodes":[{"createdAt":"2026-12-01T10:00:00Z","body":"**Answer needed by 2026-12-08, or this request will be canceled.**"}]}}' 2026-12-09)
ckeq "with the due date field cleared, the date falls back to the ask's own first line" 2026-12-08 "$(jq -r '.due' <<<"$f")"
ckeq "the day after the date is overdue" true "$(jq -r '.overdue' <<<"$f")"
f=$(facts '{"labels":{"nodes":[{"name":"needs decision"}]},"comments":{"nodes":[{"createdAt":"2026-10-15T10:00:00Z","body":"Robert, triage revalidated this"}]}}' 2026-12-09)
ckeq "an ask from before the hold existed is not an ask" null "$(jq -r '.ask_at' <<<"$f")"

echo "== the script pass: a hold is never a claim, and an answer is never silence =="
mk() { # mk <id> <labels-json> <assignee|-> <due|-> <creator> <comments-json>
  jq -cn --arg id "$1" --argjson labels "$2" --arg a "$3" --arg due "$4" --arg c "$5" --argjson comments "$6" \
    '{identifier:$id, title:("title " + $id), description:"", createdAt:"1999-01-01T00:00:00Z", updatedAt:"1999-01-01T00:00:00Z", url:("https://x/" + $id),
      creator:{name:$c, email:$c}, assignee:(if $a == "-" then null else {email:$a} end), dueDate:(if $due == "-" then null else $due end), priority:0,
      state:{name:"Backlog", type:"backlog"}, labels:{nodes:$labels}, parent:null, relations:{nodes:[]}, inverseRelations:{nodes:[]}, comments:{nodes:$comments}}'
}
ask() { jq -cn --arg at "$1" --arg b "$2" '{createdAt:$at, body:$b, url:("https://x/c#" + $at), user:{name:"me"}}'; }
marker() { jq -cn --arg b "triage-revalidated: $SHA 1999-06-01 verdict=$1 subjects=f" '{createdAt:"1999-06-01T00:00:00Z", body:$b, user:{name:"me"}}'; }
{
  mk TT-1 "$HELD" r@example.com 2999-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_OPEN")]"
  mk TT-2 "$HELD" r@example.com 2000-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_PAST")]"
  mk TT-3 "$HELD" r@example.com 2999-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_OPEN"),$(ask 1999-12-26T00:00:00Z 'On the transaction list.')]"
  mk TT-4 "$HELD" r@example.com 2000-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_PAST")]"
  mk TT-5 '[]' other@example.com - r@example.com '[]'
  mk TT-6 '[{"name":"needs decision"}]' - - r@example.com "[$(marker filer)]"
  mk TT-7 '[{"name":"needs decision"}]' - - me@example.com "[$(marker filer)]"
  mk TT-8 "$HELD" r@example.com 2999-01-01 r@example.com '[]'
  mk TT-9 '[]' - - r@example.com "[$(marker spec)]"
  mk TT-10 "$HELD" - 2999-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_OPEN"),$(ask 1999-12-26T00:00:00Z 'On the transaction list.')]"
  mk TT-11 "$HELD" - 2999-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_OPEN")]"
  mk TT-12 "$HELD" - 2000-01-01 r@example.com "[$(ask 1999-12-25T00:00:00Z "$ASK_PAST")]"
} | jq -s '{data:{issues:{nodes:., pageInfo:{hasNextPage:false, endCursor:null}}}}' > "$FIX/pool.json"
echo '{"data":{"issue":{"history":{"nodes":[{"createdAt":"1999-12-27T00:00:00Z","updatedDescription":true}]}}}}' > "$FIX/history-TT-4.json"
CP="$ROOT/cheap"; mkdir -p "$CP"
out=$(cd "$R" && run zsh "$HERE/triage-cheap-pass.sh" --team TT --out "$CP" 2>&1); rc=$?
ckeq "the script pass ran" 0 "$rc"
[ "$rc" = 0 ] || echo "$out"
cls() { jq -r --arg id "$1" 'select(.id==$id) | .class' "$CP/triage-cheap.ndjson"; }
ckeq "held, inside the window, nothing from the requester: waiting" awaiting-requester "$(cls TT-1)"
ckeq "the ask comment's own link is recorded on the row" 'https://x/c#1999-12-25T00:00:00Z' "$(jq -r 'select(.id=="TT-1") | .ask_url' "$CP/triage-cheap.ndjson")"
ckeq "the requester as assignee does not make a held issue claimed" false "$(jq -r 'select(.id=="TT-1") | .claimed' "$CP/triage-cheap.ndjson")"
ckeq "held, past the date, nothing from the requester: silent" requester-silent "$(cls TT-2)"
ckeq "a comment after the ask: replied, though the window is still open" requester-replied "$(cls TT-3)"
ckeq "a description edit after the ask is an answer too, even past the date" requester-replied "$(cls TT-4)"
ckeq "an assignee with no hold is still a claim" claimed "$(cls TT-5)"
ckeq "an ask from before the hold, filed by someone else: undelivered, never skipped as unchanged" ask-undelivered "$(cls TT-6)"
ckeq "the same marker on the viewer's own filing stays the keeper's question" unchanged "$(cls TT-7)"
ckeq "the label without an ask is undelivered, not a wait with no end" ask-undelivered "$(cls TT-8)"
ckeq "only a filer verdict is an undelivered ask" unchanged "$(cls TT-9)"
ckeq "a requester who answered and unassigned themself, as the ask tells them to, is still read as replied" requester-replied "$(cls TT-10)"
ckeq "one who unassigned without answering is still waiting inside the window" awaiting-requester "$(cls TT-11)"
ckeq "and still silent past the date: unassigning is not an answer" requester-silent "$(cls TT-12)"
ckeq "the earlier ask is a fact on the row, whatever class the row ends up with" 'TT-6' "$(jq -r 'select(.earlier_ask) | .id' "$CP/triage-cheap.ndjson" | paste -sd, -)"
has "the coverage line counts the waiting rows apart from the candidates" 'waiting on requesters 2' <(printf '%s\n' "$out")

echo "== the scan: silence is canceled by the script, an early non-answer is left alone =="
row() { # row <id> <class> <due>
  jq -cn --arg id "$1" --arg cl "$2" --arg due "$3" '{id:$id, title:("title " + $id), stage:"Backlog", lane:"uncertified", class:$cl, claimed:false, subjects:["f"], labels:["needs requester"],
    created:"1999-01-01T00:00:00Z", creator:"r@example.com", creator_email:"r@example.com", url:("https://x/" + $id), hold:true, ask_at:"1999-12-25T00:00:00Z", due:$due, ask_rounds:1, replies:0, desc_edits:0}'
}
S1="$ROOT/scan1"; mkdir -p "$S1"; { row SS-1 requester-silent 2000-01-01; row SS-2 awaiting-requester 2999-01-01; } > "$S1/triage-cheap.ndjson"
out=$(cd "$R" && run env TRIAGE_TEST_ARGV="$ROOT/argv1" TRIAGE_TEST_OUTPUT='{}' zsh "$HERE/triage-scan.sh" --out "$S1" 2>&1); rc=$?
ckeq "the scan exits clean with only held rows" 0 "$rc"
ckeq "a silent, overdue ask gets a cancel proposal" cancel "$(jq -r '.disposition' "$S1/triage-proposals/SS-1.json" 2>/dev/null)"
ckeq "the script's proposal says why: unanswered" unanswered "$(jq -r '.requester_answer' "$S1/triage-proposals/SS-1.json" 2>/dev/null)"
ckeq "an issue inside its window gets no proposal" no "$([ -e "$S1/triage-proposals/SS-2.json" ] && echo yes || echo no)"
ckeq "neither row launches an agent" no "$([ -f "$ROOT/argv1" ] && echo yes || echo no)"
verdict() { printf '{"structured_output":{"sha":"abcdef0123","issues":[{"id":"%s","disposition":"cancel","verdict":"NEEDS-FILER","requester_answer":"unanswered","evidence":"still wanted"}]},"total_cost_usd":0,"is_error":false}' "$1"; }
S2="$ROOT/scan2"; mkdir -p "$S2"; row RR-1 requester-replied 2999-01-01 > "$S2/triage-cheap.ndjson"; echo "# digest" > "$S2/triage-digest-RR-1.md"
out=$(cd "$R" && run env TRIAGE_TEST_ARGV="$ROOT/argv2" TRIAGE_TEST_OUTPUT="$(verdict RR-1)" zsh "$HERE/triage-scan.sh" --out "$S2" 2>&1); rc=$?
ckeq "a scan whose only record is deferred still exits clean, with no proposal on disk" 0 "$rc"
has "the agent is told the issue is on a requester hold" 'REQUESTER HOLD: asked 1999-12-25, answer due 2999-01-01' "$ROOT/argv2"
ckeq "a reply that answers nothing is not canceled while the window is open" no "$([ -e "$S2/triage-proposals/RR-1.json" ] && echo yes || echo no)"
has "the deferral is logged" 'deferred' "$S2/triage-scan.log"
S4="$ROOT/scan4"; mkdir -p "$S4"; echo "# digest" > "$S4/triage-digest-EE-1.md"
row EE-1 touched 2999-01-01 | jq -c '. + {hold:false, labels:["needs decision"], earlier_ask:true}' > "$S4/triage-cheap.ndjson"
out=$(cd "$R" && run env TRIAGE_TEST_ARGV="$ROOT/argv4" TRIAGE_TEST_OUTPUT='{"structured_output":{"sha":"abcdef0123","issues":[{"id":"EE-1","disposition":"ask-filer","verdict":"NEEDS-FILER","evidence":"x"}]},"total_cost_usd":0,"is_error":false}' zsh "$HERE/triage-scan.sh" --out "$S4" 2>&1)
has "an issue whose code moved since an undelivered ask still tells the agent about the ask" 'EARLIER ASK NOT DELIVERED' "$ROOT/argv4"
S3="$ROOT/scan3"; mkdir -p "$S3"; row RR-2 requester-replied 2000-01-01 > "$S3/triage-cheap.ndjson"; echo "# digest" > "$S3/triage-digest-RR-2.md"
out=$(cd "$R" && run env TRIAGE_TEST_ARGV="$ROOT/argv3" TRIAGE_TEST_OUTPUT="$(verdict RR-2)" zsh "$HERE/triage-scan.sh" --out "$S3" 2>&1)
ckeq "the same reply past the date is a cancel proposal" cancel "$(jq -r '.disposition' "$S3/triage-proposals/RR-2.json" 2>/dev/null)"

echo "== triage-requester.sh: the hold and its release =="
: > "$LOG"; echo "$OK_HOLD" > "$FIX/update.json"
out=$(run zsh "$HERE/triage-requester.sh" hold TT-1 r@example.com 2999-01-01); rc=$?
ckeq "hold confirms from the mutation's answer" 'HELD TT-1 assignee=r@example.com due=2999-01-01' "$out"
ckeq "hold exits 0" 0 "$rc"
has "the label goes on" 'labelId=l-nr' "$LOG"
has "an earlier ask's needs decision comes off" 'issueRemoveLabel' "$LOG"
has "the requester and the date go in one update" 'uid=u-r|--variable|due=2999-01-01' "$LOG"
: > "$LOG"; echo '{"data":{"issueUpdate":{"success":true,"issue":{"dueDate":"2999-01-01","assignee":null}}}}' > "$FIX/update.json"
out=$(run zsh "$HERE/triage-requester.sh" hold TT-1 r@example.com 2999-01-01); rc=$?
ckeq "an answer that does not show the assignee is not a hold" 2 "$rc"
has "and says so on the verdict line" 'NOT-HELD TT-1' <(printf '%s\n' "$out")
: > "$LOG"; echo '{"data":{"users":{"nodes":[{"id":"u-x","active":false}]}}}' > "$FIX/users.json"
out=$(run zsh "$HERE/triage-requester.sh" hold TT-1 gone@example.com 2999-01-01); rc=$?
ckeq "a requester with no active account is refused" 2 "$rc"
lacks "and nothing is written for them" 'api|mutate' "$LOG"
echo '{"data":{"users":{"nodes":[{"id":"u-r","active":true}]}}}' > "$FIX/users.json"
run zsh "$HERE/triage-requester.sh" hold TT-1 r@example.com tomorrow >/dev/null 2>&1; ckeq "a date that is not a date is a usage error" 1 "$?"
: > "$LOG"; echo "$OK_RELEASE" > "$FIX/update.json"; echo '{"data":{"issue":{"assignee":{"email":"r@example.com"},"creator":{"email":"r@example.com"}}}}' > "$FIX/issue-TT-1.json"
out=$(run zsh "$HERE/triage-requester.sh" release TT-1)
ckeq "release confirms" 'RELEASED TT-1' "$out"
has "release unassigns the requester" 'assigneeId: null' "$LOG"
: > "$LOG"; echo '{"data":{"issueUpdate":{"success":true,"issue":{"dueDate":null,"assignee":{"email":"dev@example.com"}}}}}' > "$FIX/update.json"
echo '{"data":{"issue":{"assignee":{"email":"dev@example.com"},"creator":{"email":"r@example.com"}}}}' > "$FIX/issue-TT-1.json"
out=$(run zsh "$HERE/triage-requester.sh" release TT-1)
ckeq "release still confirms when someone else took the issue over" 'RELEASED TT-1' "$out"
lacks "and leaves their claim alone" 'assigneeId' "$LOG"
: > "$LOG"; echo "$OK_RELEASE" > "$FIX/update.json"; echo '{"data":{"issue":{"assignee":null,"creator":{"email":"r@example.com"}}}}' > "$FIX/issue-TT-1.json"
out=$(run zsh "$HERE/triage-requester.sh" release TT-1)
ckeq "release confirms when the requester already unassigned themself" 'RELEASED TT-1' "$out"
has "the label still comes off" 'issueRemoveLabel' "$LOG"

echo "== triage-apply.sh ask-filer: the hold, then the ask =="
A="$ROOT/apply"; mkdir -p "$A/triage-proposals"
arow() { # arow <id> <creator> <hold> <rounds> <due> <replies> <stage>
  jq -cn --arg id "$1" --arg c "$2" --argjson hold "$3" --argjson rounds "$4" --arg due "$5" --argjson replies "$6" --arg stage "$7" '{id:$id, title:("title " + $id), url:("https://x/" + $id), creator:$c, creator_email:$c, stage:$stage,
    hold:$hold, ask_at:(if $hold then "1999-12-25T00:00:00Z" else null end), due:(if $due == "-" then null else $due end), ask_rounds:$rounds, replies:$replies, desc_edits:0}'
}
{ arow AA-1 r@example.com false 0 - 0 Triage; arow AA-2 me@example.com false 0 - 0 Backlog; arow CC-1 r@example.com true 1 2000-01-01 0 Backlog; arow CC-2 r@example.com true 1 2000-01-01 0 Backlog; arow CC-3 r@example.com true 1 2000-01-01 0 Backlog; } > "$A/triage-cheap.ndjson"
prop() { # prop <id> <disposition> [requester_answer]
  jq -n --arg id "$1" --arg d "$2" --arg ra "${3:-}" '{id:$id, disposition:$d, verdict:"NEEDS-FILER", sha:"abcdef0123", scanned_at:"2026-12-01T00:00:00Z", subjects:["f"],
    evidence:"EVIDENCE app/models/thing.rb", report:"REPORT BODY", questions:["Where should the search box live?"]}
    + (if $ra == "" then {} else {requester_answer:$ra} end)' > "$A/triage-proposals/$1.json"
}
prop AA-1 ask-filer
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-1 --due 2999-01-01 --dry-run 2>&1)
has "the dry run names the hold it would place" 'would hold AA-1: assignee=r@example.com due=2999-01-01' <(printf '%s\n' "$out")
ckeq "the ask's first line is the date and the consequence" "$ASK_OPEN" "$(sed -n '1p' "$A/triage-apply-bodies/AA-1-ask-filer.md")"
has "the ask carries the question" 'Where should the search box live?' "$A/triage-apply-bodies/AA-1-ask-filer.md"
ckeq "the ask is the date, a one-line lead, the questions and one closing line, and nothing else" "$(printf '%s\n\n%s\n\n%s\n\n%s' "$ASK_OPEN" 'R, we need 1 quick answer before we can build this:' '1. Where should the search box live?' 'Reply in a comment on this issue, then unassign yourself to clear it from your list.')" "$(cat "$A/triage-apply-bodies/AA-1-ask-filer.md")"
lacks "the ask carries none of the engineering evidence" 'app/models/thing.rb' "$A/triage-apply-bodies/AA-1-ask-filer.md"
lacks "nor the report" 'REPORT BODY' "$A/triage-apply-bodies/AA-1-ask-filer.md"
ckeq "a dry run leaves the proposal pending" yes "$([ -s "$A/triage-proposals/AA-1.json" ] && echo yes || echo no)"
: > "$LOG"; rm -rf "$FIX/comments"; echo "$OK_HOLD" > "$FIX/update.json"
jq -n --arg ask "$ASK_OPEN" '{data:{issue:{dueDate:"2999-01-01", labels:{nodes:[{name:"needs requester"}]}, history:{nodes:[]}, comments:{nodes:[{createdAt:"2026-12-01T00:00:00Z", body:$ask, url:"https://x/AA-1#comment-abc"}]}}}}' > "$FIX/live-AA-1.json"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-1 --due 2999-01-01 2>&1)
has "the ask is applied" 'asked AA-1 → r@example.com, answer due 2999-01-01' <(printf '%s\n' "$out")
ckeq "the hold lands before any comment is posted" issueUpdate "$(grep -nE 'issueUpdate|issues\|comment' "$LOG" | sed -n '1p' | grep -o 'issueUpdate')"
has "the marker is standalone, records a filer verdict, and goes up first" 'triage-revalidated: abcdef0123 2026-12-01 verdict=filer' "$FIX/comments/0-AA-1.md"
ckeq "the ask is the last comment posted, so it is the newest thing on the issue" "$ASK_OPEN" "$(sed -n '1p' "$FIX/comments/1-AA-1.md")"
ckeq "the requester is notified by one comment per issue: the ask and the marker are all that post" 2 "$(ls "$FIX/comments" | wc -l | tr -d ' ')"
ckeq "the ask is recorded for the requester's message" 'asked AA-1 r@example.com 2999-01-01' "$(jq -r '"\(.event) \(.id) \(.requester) \(.due)"' "$A/triage-requester-events.ndjson")"
ckeq "the recorded link is the ask comment's own, read back after posting" 'https://x/AA-1#comment-abc' "$(jq -r '.url' "$A/triage-requester-events.ndjson")"
ckeq "the applied proposal leaves the pending set" yes "$([ -s "$A/triage-proposals/applied/AA-1.json" ] && echo yes || echo no)"
prop AA-2 ask-filer; : > "$LOG"; rm -rf "$FIX/comments"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-2 --due 2999-01-01 2>&1)
lacks "the viewer's own filing gets no hold" 'issueUpdate' "$LOG"
has "it keeps the keeper's label" 'labelId=l-nd' "$LOG"
ckeq "and records no requester event" 1 "$(wc -l < "$A/triage-requester-events.ndjson" | tr -d ' ')"

echo "== triage-apply.sh ask-filer: an ask too long to answer is refused =="
jq '.questions = ["One?", "Two?", "Three?", "Four?"]' "$A/triage-proposals/applied/AA-1.json" > "$A/triage-proposals/AA-1.json"; : > "$LOG"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-1 --due 2999-01-01 2>&1)
has "a fourth question is refused" 'skip AA-1: the ask must be 1 to 3 questions' <(printf '%s\n' "$out")
lacks "and nothing is written for it" 'api|mutate' "$LOG"
jq --arg q "$(printf 'x%.0s' $(seq 1 161))" '.questions = [$q]' "$A/triage-proposals/applied/AA-1.json" > "$A/triage-proposals/AA-1.json"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-1 --due 2999-01-01 2>&1)
has "a question one character over the limit is refused" 'the longest 161' <(printf '%s\n' "$out")
jq --arg q "$(printf 'x%.0s' $(seq 1 160))" '.questions = [$q]' "$A/triage-proposals/applied/AA-1.json" > "$A/triage-proposals/AA-1.json"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-1 --due 2999-01-01 --dry-run 2>&1)
has "a question at the limit goes through" 'would hold AA-1' <(printf '%s\n' "$out")
jq '.questions = []' "$A/triage-proposals/applied/AA-1.json" > "$A/triage-proposals/AA-1.json"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids AA-1 --due 2999-01-01 2>&1)
has "an ask with no question is refused, never padded with a stock one" 'skip AA-1: the ask must be 1 to 3 questions' <(printf '%s\n' "$out")
rm -f "$A/triage-proposals/AA-1.json"

gate() { # gate <id> <state name> <state type> <assignee email|-> [label] — what the pool gate reads live
  jq -n --arg n "$2" --arg t "$3" --arg a "$4" --arg l "${5:-}" '{data:{issue:{state:{name:$n, type:$t}, assignee:(if $a == "-" then null else {email:$a} end),
    labels:{nodes:(if $l == "" then [] else [{name:$l}] end)}}}}' > "$FIX/gate-$1.json"
}

echo "== triage-apply.sh cancel: re-read live, never before the date =="
live() { # live <id> <due> <reply|->
  jq -n --arg due "$2" --arg reply "$3" --arg ask "$ASK_PAST" '{data:{issue:{dueDate:$due, labels:{nodes:[{name:"needs requester"}]}, history:{nodes:[]},
    comments:{nodes:([{createdAt:"1999-12-25T00:00:00Z", body:$ask}] + (if $reply == "-" then [] else [{createdAt:"2026-11-30T00:00:00Z", body:$reply}] end))}}}}' > "$FIX/live-$1.json"
}
prop CC-1 cancel unanswered; live CC-1 2000-01-01 'It should go on the transaction list.'; : > "$LOG"; rm -rf "$FIX/comments"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids CC-1 2>&1)
has "an answer that arrived after the scan stops the cancel" 'skip CC-1: the requester answered after the scan' <(printf '%s\n' "$out")
ckeq "the stale proposal is dropped for the next scan" no "$([ -e "$A/triage-proposals/CC-1.json" ] && echo yes || echo no)"
ckeq "nothing was posted" no "$([ -d "$FIX/comments" ] && echo yes || echo no)"
prop CC-2 cancel unanswered; live CC-2 2999-01-01 -; : > "$LOG"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids CC-2 2>&1)
has "an unanswered ask is not canceled before its date" 'skip CC-2: the answer window is open until 2999-01-01' <(printf '%s\n' "$out")
ckeq "that proposal stays pending" yes "$([ -s "$A/triage-proposals/CC-2.json" ] && echo yes || echo no)"
prop CC-3 cancel unanswered; jq '.model = "script"' "$A/triage-proposals/CC-3.json" > "$A/cc3.json" && mv "$A/cc3.json" "$A/triage-proposals/CC-3.json"
live CC-3 2000-01-01 -; : > "$LOG"; rm -rf "$FIX/comments"; echo "$OK_RELEASE" > "$FIX/update.json"
echo '{"data":{"issue":{"assignee":{"email":"r@example.com"},"creator":{"email":"r@example.com"}}}}' > "$FIX/issue-CC-3.json"
gate CC-3 Backlog backlog r@example.com 'needs requester'
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids CC-3 2>&1)
lacks "a held issue's requester is not a claim: the pool gate lets it through" 'skip CC-3' <(printf '%s\n' "$out")
ckeq "past the date with no answer, the cancel is two lines: what went unanswered, and how to reopen into the status it left" "$(printf '%s\n\n%s' 'Canceled by /triage: the questions asked on 1999-12-25 were not answered by 2000-01-01.' 'To reopen, answer them in a comment and move this issue back to Backlog.')" "$(cat "$FIX/comments/0-CC-3.md")"
ckeq "the issue is canceled" Canceled "$(cat "$FIX/state-CC-3" 2>/dev/null)"
has "the hold is released with it" 'RELEASED CC-3' <(printf '%s\n' "$out")
ckeq "the cancel is recorded for the requester's message, linking the issue when the row has no comment link" 'canceled CC-3 r@example.com https://x/CC-3' "$(jq -r 'select(.id=="CC-3") | "\(.event) \(.id) \(.requester) \(.url)"' "$A/triage-requester-events.ndjson")"
ckeq "and carries the status to move it back to" Backlog "$(jq -r 'select(.id=="CC-3") | .state' "$A/triage-requester-events.ndjson")"

prop CC-3 cancel unanswered; jq '.model = "opus" | .evidence = "Reply: \"yes, still want this\""' "$A/triage-proposals/CC-3.json" > "$A/cc3.json" && mv "$A/cc3.json" "$A/triage-proposals/CC-3.json"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids CC-3 --dry-run 2>&1)
has "a cancel an agent judged quotes the reply it found no answer in" 'Reply: "yes, still want this"' "$A/triage-apply-bodies/CC-3-cancel.md"
rm -f "$A/triage-proposals/CC-3.json"
arow DD-1 r@example.com false 0 - 0 Backlog >> "$A/triage-cheap.ndjson"; prop DD-1 cancel
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids DD-1 --dry-run 2>&1)
has "an ordinary cancel keeps its report, in the collapsed form Linear renders" '+++ Revalidation report' "$A/triage-apply-bodies/DD-1-cancel.md"
lacks "and never in an HTML block, which Linear shows as plain text" '<details>' "$A/triage-apply-bodies/DD-1-cancel.md"

# 2026-12-03: three proposals from 2026-11-12 sat pending on issues long since Done; as presented, apply would have moved one from
# Done to Canceled and posted a marker on another. A fleet also claims issues while a scan runs, and the hold reassigns an issue.
echo "== the appliers write only to an issue still in the pool =="
arow EE-1 r@example.com false 0 - 0 Backlog >> "$A/triage-cheap.ndjson"; prop EE-1 cancel; gate EE-1 Done completed -
: > "$LOG"; rm -rf "$FIX/comments"; rm -f "$FIX/state-EE-1"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids EE-1 --dry-run 2>&1)
ckeq "a dry run keeps the proposal of an issue that left the pool" yes "$([ -s "$A/triage-proposals/EE-1.json" ] && echo yes || echo no)"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition cancel --ids EE-1 2>&1)
has "a proposal whose issue closed since the scan is skipped, naming the state it is in now" 'skip EE-1: now Done since the scan' <(printf '%s\n' "$out")
ckeq "the closed issue is never moved to Canceled" no "$([ -f "$FIX/state-EE-1" ] && echo yes || echo no)"
ckeq "nothing is posted on it" no "$([ -d "$FIX/comments" ] && echo yes || echo no)"
ckeq "its proposal is dropped, never filed under applied/, where the scan would skip the issue for good" no/no \
  "$([ -e "$A/triage-proposals/EE-1.json" ] && echo yes || echo no)/$([ -e "$A/triage-proposals/applied/EE-1.json" ] && echo yes || echo no)"
arow FF-1 r@example.com false 0 - 0 Backlog >> "$A/triage-cheap.ndjson"; prop FF-1 ask-filer; gate FF-1 Backlog backlog dev@example.com; : > "$LOG"
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids FF-1 --due 2999-01-01 2>&1)
has "an issue someone claimed since the scan is skipped, naming who has it" 'skip FF-1: now Backlog, assigned to dev@example.com since the scan' <(printf '%s\n' "$out")
lacks "and the hold never replaces its claimant with the requester" 'issueUpdate' "$LOG"
gate FF-2 Backlog backlog me@example.com; prop FF-2 ask-filer
out=$(cd "$R" && run zsh "$HERE/triage-apply.sh" --out "$A" --disposition ask-filer --ids FF-2 --due 2999-01-01 --dry-run 2>&1)
lacks "an issue assigned to the viewer is not a claim" 'skip FF-2' <(printf '%s\n' "$out")
rm -f "$A/triage-proposals/FF-2.json"
prop GG-1 keep; gate GG-1 Canceled canceled -; prop GG-2 keep; echo '{"data":{"issue":null}}' > "$FIX/gate-GG-2.json"; rm -rf "$FIX/comments"
out=$(run zsh "$HERE/triage-apply-markers.sh" --out "$A" --ids GG-1,GG-2 2>&1)
has "the marker pass skips an issue that left the pool" 'skip GG-1: now Canceled since the scan' <(printf '%s\n' "$out")
ckeq "posts nothing on it, and drops its proposal" no/no "$([ -d "$FIX/comments" ] && echo yes || echo no)/$([ -e "$A/triage-proposals/GG-1.json" ] && echo yes || echo no)"
has "an issue it cannot re-read is skipped too" 'skip GG-2: could not re-read it' <(printf '%s\n' "$out")
ckeq "and its proposal stays pending for the next pass" yes "$([ -s "$A/triage-proposals/GG-2.json" ] && echo yes || echo no)"
has "the summary line counts what left the pool" 'markers posted=0 failed=1 left-the-pool=1' <(printf '%s\n' "$out")
rm -f "$A/triage-proposals/GG-2.json"

echo "== triage-requester-notify.sh: one message per requester, kept until delivered =="
N="$ROOT/notify"; mkdir -p "$N" "$R/.claude"
cat > "$R/.claude/triage-notify.sh" <<'HOOK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOOK_LOG"
case "$1" in fail*) echo "NOT-SENT $1: boom"; exit 1 ;; esac
case "$*" in *--dry-run*) echo "DRY-RUN $1"; echo "composed text"; exit 0 ;; esac
echo "SENT $1 messages=1"
HOOK
chmod +x "$R/.claude/triage-notify.sh"
evt() { jq -cn --arg e "$1" --arg id "$2" --arg t "$3" --arg who "$4" --arg due "$5" --arg st "${6:-Backlog}" '{event:$e, id:$id, title:$t, url:("https://x/" + $id), state:$st, requester:$who, due:$due, at:"2026-12-01T00:00:00Z"}'; }
seed() { { evt asked NN-1 'One [a]' r@example.com 2999-01-01; evt asked NN-1 'One [a]' r@example.com 2999-01-09; evt canceled NN-2 Two r@example.com 2000-01-01 Planned; evt asked NN-3 Three fail@example.com 2999-01-01; } > "$N/triage-requester-events.ndjson"; }
{ jq -cn '{id:"NN-4", title:"Four", url:"https://x/NN-4", ask_url:"https://x/NN-4#comment-q", creator_email:"r@example.com", hold:true, class:"awaiting-requester", due:"2999-02-02"}'
  jq -cn '{id:"NN-1", title:"One [a]", url:"https://x/NN-1", creator_email:"r@example.com", hold:true, class:"awaiting-requester", due:"2999-01-01"}'; } > "$N/triage-cheap.ndjson"
cat > "$ROOT/want.md" <<'WANT'
**2 of your Linear requests need an answer, or they will be canceled.**
Answer in a comment on each issue. Replies to this message are not read.

**New questions**

- [NN-1 One (a)](https://x/NN-1): answer by 2999-01-09

**Still waiting**

- [NN-4 Four](https://x/NN-4#comment-q): answer by 2999-02-02

**Canceled, no answer**

- [NN-2 Two](https://x/NN-2): to reopen, answer the questions on the issue and move it back to Planned
WANT
seed; export HOOK_LOG="$ROOT/hook.log"; : > "$HOOK_LOG"
out=$(cd "$R" && zsh "$HERE/triage-requester-notify.sh" --out "$N" --dry-run 2>&1); rc=$?
ckeq "a dry run fails on a requester the hook cannot reach, before anyone is messaged" 2 "$rc"
has "the reachable requester rehearses clean" 'DRY-RUN r@example.com' <(printf '%s\n' "$out")
has "with the hook's composed message shown" '    composed text' <(printf '%s\n' "$out")
has "the unreachable one is named with the hook's reason" 'NOT-NOTIFIED fail@example.com: NOT-SENT fail@example.com: boom' <(printf '%s\n' "$out")
has "a dry run reaches the hook as a dry run" '--dry-run' "$HOOK_LOG"
ckeq "a dry run moves no event" 4 "$(wc -l < "$N/triage-requester-events.ndjson" | tr -d ' ')"
ckeq "the message is the three sections: a follow-up once at its newest date, a waiting issue linked at its ask, a cancel naming its own status" "$(cat "$ROOT/want.md")" "$(cat "$N/triage-requester-digest/r@example.com.md")"
: > "$HOOK_LOG"
out=$(cd "$R" && zsh "$HERE/triage-requester-notify.sh" --out "$N" 2>&1); rc=$?
ckeq "a failed delivery is exit 2" 2 "$rc"
has "the delivered requester is reported" 'NOTIFIED r@example.com' <(printf '%s\n' "$out")
has "the failed one is reported with the hook's reason" 'NOT-NOTIFIED fail@example.com: NOT-SENT fail@example.com: boom' <(printf '%s\n' "$out")
lacks "a real send is never handed the dry-run flag" '--dry-run' "$HOOK_LOG"
ckeq "only the undelivered requester's event stays owed" fail@example.com "$(jq -r '.requester' "$N/triage-requester-events.ndjson" | sort -u)"
ckeq "the delivered events are kept as sent" 3 "$(wc -l < "$N/triage-requester-events.sent.ndjson" | tr -d ' ')"
has "the hook is handed the email and an absolute path" "r@example.com $(cd "$N" && pwd -P)/triage-requester-digest/r@example.com.md" "$HOOK_LOG"
rm "$R/.claude/triage-notify.sh"; seed
out=$(cd "$R" && zsh "$HERE/triage-requester-notify.sh" --out "$N" 2>&1); rc=$?
ckeq "a project with no delivery hook is exit 4, not a silent success" 4 "$rc"
has "and each message's file is named" 'NO-NOTIFIER r@example.com' <(printf '%s\n' "$out")
ckeq "with no hook, every event stays owed" 4 "$(wc -l < "$N/triage-requester-events.ndjson" | tr -d ' ')"

echo
echo "triage-requester: $pass passed, $fail failed"
[ "$fail" = 0 ]
