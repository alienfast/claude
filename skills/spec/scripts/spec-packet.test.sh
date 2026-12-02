#!/usr/bin/env bash
# Regression suite for spec-packet.py. Fixture-pins: `check` on a complete packet, on one missing a section and
# carrying a (decided:) marker and a `None` checkbox, and on a close whose draft builds nothing; `extract` joining a
# hard-wrapped draft without changing its words, lifting each marked block to its own file, and reading a draft inside
# a ````markdown fence; `original` answering MATCH, CHANGED and NO-ORIGINAL. linear-cli is a PATH shim.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/spec-packet.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0

ck() { # ck <label> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — expected [$2] got [$3]"; fi
}
ck_has() { # ck_has <label> <needle> <haystack-file>
  if grep -F -- "$2" "$3" >/dev/null; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — missing [$2]"; fi
}
ck_lacks() { # ck_lacks <label> <needle> <haystack-file>
  if grep -F -- "$2" "$3" >/dev/null; then FAIL=$((FAIL+1)); echo "FAIL: $1 — found [$2]"; else PASS=$((PASS+1)); fi
}

mkdir -p "$WORK/bin" "$WORK/p"
cat > "$WORK/bin/linear-cli" <<EOF
#!/bin/bash
cat "$WORK/live-\${3:-}.json" 2>/dev/null || exit 1
EOF
chmod +x "$WORK/bin/linear-cli"
export PATH="$WORK/bin:$PATH"

head_sections() { # the sections every packet carries ahead of its draft; $1 = disposition
  cat <<EOF
# TT-1 — A filed title

- Measured at: abc on 2026-01-01
- Subjects: a.rb
- Filed: Backlog · Medium · bug · 1 comments
- Disposition: $1

## Brief
A brief.

## Root cause or symptom?
The cause.

## Why it is this way
- Why? Because.

## Worth doing?
Recommended: proceed — yes

## Assumed about the world outside the repo
None.

## Decisions
### D1 — First
Kind: behavior
### D2 — Second
Kind: scope

## Settled without asking
- Nothing.

EOF
}
tail_sections() {
  cat <<'EOF'

## Metadata
- Priority: Medium → Low

## Collisions
- none

## Research record
- Earlier research: none
EOF
}
good_draft() {
  cat <<'EOF'
## Draft

## Problem

A person opens the page and the first line of this paragraph is wrapped
onto a second line that belongs to the same paragraph.

## Desired Outcome

It works.

## Requirements

### Must Have

- [ ] The first requirement, which is long enough that it was wrapped
      onto a continuation line.
- [ ] The second requirement.

## Success Criteria

- [ ] A criterion.

## Boundaries

### Out of Scope

- Something else.

## Original request

> The original text,
> on two lines.
EOF
}

# A: complete, raw draft, two marked blocks.
{ head_sections draft; good_draft; tail_sections; cat <<'EOF'

## Other text to post

<!-- post:comment:TT-9:start -->
An evidence comment that was
wrapped.
<!-- post:comment:TT-9:end -->

<!-- post:new-issue:Side-Thing:start -->
## Problem

A side problem.
<!-- post:new-issue:Side-Thing:end -->
EOF
} > "$WORK/p/TT-1.md"

python3 "$SCRIPT" check "$WORK/p/TT-1.md" > "$WORK/a.out"; ck "A check exit" 0 $?
ck_has "A verdict" "OK $WORK/p/TT-1.md disposition=draft decisions=2 checkboxes=3 blocks=2" "$WORK/a.out"

python3 "$SCRIPT" extract "$WORK/p/TT-1.md" > "$WORK/a.ext"; ck "A extract exit" 0 $?
ck "A extract verdict" "EXTRACTED 3" "$(sed -n '1p' "$WORK/a.ext")"
ck_has "A paragraph joined" "the first line of this paragraph is wrapped onto a second line that belongs" "$WORK/p/post/tt-1.md"
ck_has "A list item joined" "- [ ] The first requirement, which is long enough that it was wrapped onto a continuation line." "$WORK/p/post/tt-1.md"
ck_has "A quote lines kept apart" "> on two lines." "$WORK/p/post/tt-1.md"
ck_lacks "A draft heading not carried" "## Draft" "$WORK/p/post/tt-1.md"
ck_has "A comment block" "An evidence comment that was wrapped." "$WORK/p/post/tt-1.comment.tt-9.md"
ck_has "A new-issue block" "A side problem." "$WORK/p/post/tt-1.new-issue.side-thing.md"

python3 "$SCRIPT" extract "$WORK/p/TT-1.md" --out "$WORK/elsewhere" > /dev/null; ck "A --out exit" 0 $?
ck "A --out wrote the draft" yes "$([ -s "$WORK/elsewhere/tt-1.md" ] && echo yes || echo no)"

# B: a section missing, a marker only a person may write, and a checkbox reading None.
{ head_sections draft | grep -v -e '^## Root cause' -e '^The cause\.'; good_draft | sed -e 's/^- \[ \] The second requirement\./- [ ] None/' \
    -e 's/^- Something else\./- Something else. (decided: someone)/'; tail_sections; } > "$WORK/p/TT-2.md"
python3 "$SCRIPT" check "$WORK/p/TT-2.md" > "$WORK/b.out"; ck "B check exit" 2 $?
ck_has "B verdict" "FAILED $WORK/p/TT-2.md" "$WORK/b.out"
ck_has "B missing section" "no section '## Root cause or symptom?'" "$WORK/b.out"
ck_has "B marker" "draft carries a (decided:) marker" "$WORK/b.out"
ck_has "B none checkbox" "a checkbox reads 'None'" "$WORK/b.out"

# C: a close builds nothing, so the draft needs no template headings and only the block is lifted.
{ head_sections cancel; printf '## Draft\n\nNothing to build.\n'; tail_sections; cat <<'EOF'

## Other text to post

<!-- post:comment:TT-3:start -->
Satisfied by other work.
<!-- post:comment:TT-3:end -->
EOF
} > "$WORK/p/TT-3.md"
python3 "$SCRIPT" check "$WORK/p/TT-3.md" > "$WORK/c.out"; ck "C check exit" 0 $?
ck_has "C verdict" "disposition=cancel decisions=2 checkboxes=0 blocks=1" "$WORK/c.out"
python3 "$SCRIPT" extract "$WORK/p/TT-3.md" > "$WORK/c.ext"; ck "C extract exit" 0 $?
ck "C lifts the block only" "EXTRACTED 1" "$(sed -n '1p' "$WORK/c.ext")"

# D: an older packet fenced its draft; the fence's content is the draft.
{ head_sections draft; printf '## Draft\n\n````markdown\n'; good_draft | sed '1,2d'; printf '````\n'; tail_sections; } > "$WORK/p/TT-4.md"
python3 "$SCRIPT" check "$WORK/p/TT-4.md" > "$WORK/d.out"; ck "D check exit" 0 $?
python3 "$SCRIPT" extract "$WORK/p/TT-4.md" > /dev/null; ck "D extract exit" 0 $?
ck "D starts at the template" "## Problem" "$(sed -n '1p' "$WORK/p/post/tt-4.md")"
ck_lacks "D drops the fence" '````' "$WORK/p/post/tt-4.md"

# original: the live description against the draft's quoted block, whitespace aside.
printf '{"description":"The original text,\\non two lines."}\n' > "$WORK/live-TT-1.json"
python3 "$SCRIPT" original TT-1 "$WORK/p/post/tt-1.md" > "$WORK/o1.out"; ck "original match exit" 0 $?
ck "original match" "MATCH" "$(cat "$WORK/o1.out")"
printf '{"description":"The original text, edited since."}\n' > "$WORK/live-TT-1.json"
python3 "$SCRIPT" original TT-1 "$WORK/p/post/tt-1.md" > "$WORK/o2.out"; ck "original changed exit" 2 $?
ck_has "original changed" "CHANGED at word 3" "$WORK/o2.out"
python3 "$SCRIPT" original TT-9 "$WORK/p/post/tt-1.md" > "$WORK/o3.out"; ck "original unreadable exit" 2 $?
ck_has "original unreadable" "CHANGED could not read TT-9" "$WORK/o3.out"
python3 "$SCRIPT" original TT-1 "$WORK/p/post/tt-1.comment.tt-9.md" > "$WORK/o4.out"; ck "no original exit" 2 $?
ck "no original" "NO-ORIGINAL" "$(cat "$WORK/o4.out")"

python3 "$SCRIPT" > /dev/null 2>&1; ck "usage exit" 1 $?

echo "spec-packet: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
