# Pick-time edge cases

Read from `/auto` Step 2 when `/next` returns an epic-scoped verdict, or when the top candidate waits on a deploy.

## Epic-scoped holds and drains

- Once only *need the keeper* members remain in the scope and no member is in flight, `/next` returns the drained
  headline with an `_EPIC-DRAINED: …_` note. It is a verdict, not a hold: take Step 2's No candidates path, including
  the double-run confirmation. The tag carries the note verbatim —
  `NO-CANDIDATES: epic BF-1826 — <the EPIC-DRAINED note verbatim> <shipped>/<canceled>/<skipped>/<failed> this run.`
  — and the state file's `reason` is `epic <ID>: only keeper-gated members remain, nothing in flight`.
- While a member is still in flight the ranking carries `_In flight: N member(s) — <IDs>. A landing can file certified
  children…_` under the scope line, on every scoped run. A `PLANNED-HOLD` with that line: wait **600s**; a sibling's
  landing is the wake signal. The same line turns Step 2's *all remaining candidates were already attempted* exit into
  the same **600s** hold: a session that latches `drained` with four siblings mid-issue is gone when their reviews file
  the sub-issues it would have taken (2026-10-23: a BF-2792 session ended at 16:56 on one skipped member with a 22:36
  deadline and four members in flight). Latch `drained` only when the line is absent.
- A Backlog member is never withheld under the scope: `--root` implies the Backlog fallback, so a `_BACKLOG-FALLBACK: …_`
  pick is ordinary epic work — a review's deferred sub-issue, an unpromoted member — taken once nothing Planned/Todo
  in the scope is pickable. Carry the note into the summary as usual; it never means the team's Backlog.
- The `AUTO-CONTINUE: no pick — …` tag prefixes the note with `epic <ID>: `, since the note's counts are the epic's.

## A deploy-gated candidate is a push-then-wait, never a hold for the keeper

The shape: the spec's blocker line says the blocker must be live in production, not merely merged (the contract half
of an expand/contract migration waiting on its expand's deploy), and `/next` ranks the issue because the blocker is
`Ready For Release`. Production deploys from origin, and `/finish`'s merge mode never pushes.

Not the shape, and never a hold: an open PR or unmerged branch that edits the same files, or a certification note
saying to run the issue after it merges. Same files with different intent is mechanics git reconciles when the branch
lands; the pick proceeds on its fork source with the overlap recorded (`standards/linear-workflow.md` § Terminal
States). Adding the label and a `blocks` edge to such a candidate hides a human-planned issue behind a gate no human
set (BF-3115, 2026-11-09).

Neither of those, and neither a push-then-wait nor a proceed: the files and symbols the candidate's criteria name are
absent from the fork source because its blocker shipped on another branch. Pushing the launch branch lands nothing for
it and it cannot be built here, so park it `needs decision` naming the branch and what is absent. Blocker code on no
pushed ref at all (a teammate's local work) is the same shape and the same park, never `human`: name the blocker issue
where the branch would go. (2026-12-02: two issues whose code sat only on a teammate's unpushed branch were each parked
`human`, and both shipped unattended the same day once the branch was pushed.) Never add the label: in that shape it
is a person's (`standards/issue-spec.md` § The `deploy-gated` label, the branch shape).

1. `next-candidates.sh` withholds an issue carrying the `deploy-gated` label until its blockers reach the project's
   `$LINEAR_DEPLOYED_STATES` (`standards/issue-spec.md` § The `deploy-gated` label), counting it as the keeper's so the
   Backlog fallback opens instead of the whole fleet holding on it. A candidate of this shape that IS offered was filed
   without the label: add it — `~/.claude/scripts/linear-add-label.sh <ID> deploy-gated`, plus the `blocks` edge from
   the release issue if missing — so the next pick reads the hold from the ranking.
2. Run `~/.claude/scripts/auto-push-main.sh` from the main checkout.
   - `PUSHED` or `NOTHING-TO-PUSH` → origin carries the blocker's merge. Confirm the deploy the project's way (its
     `CLAUDE.md` names the check; a project with no check treats the push itself as the gate). Until it answers yes,
     treat the pick as a `BLOCKED-HOLD`: no pick, no `status` change, an `AUTO-CONTINUE` no-pick naming the blocker,
     the sha and the push line, and under self-paced `/loop` a **600s** `ScheduleWakeup` (`noop: true`). Once it
     answers yes, take the candidate.
   - `DISABLED` → the project has not granted the push (`AUTO_PUSH_MAIN` unset): hold, naming the push the keeper must
     make.
   - `DIVERGED` → hold and name it; a human reconciles origin.
   - `FETCH-FAILED`/`PUSH-FAILED` → transient infrastructure: the `retrying in ~15m` variant (`api-failures.md`).
3. The push is lazy: main batches, because every push is a CI build, and this pick and the deadline wind-down are the
   only two moments a session pushes — never after a merge.
