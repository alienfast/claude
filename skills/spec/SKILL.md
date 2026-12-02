---
name: spec
description: Groom a Linear issue into a certified spec — research, interview the user, rewrite the description in the canonical shape, attach `specified` (the /auto pickup gate). No args surfaces the uncertified roster to pick from; `prep` researches and drafts a batch unattended and `sit` walks the user through confirming it; a "Decide X" issue takes the decision-grade path. Use when the user says 'spec', 'spec next', 'spec prep', 'spec sit', 'groom this issue', 'certify PL-XX', 'debate this decision issue', or invokes /spec.
argument-hint: "[ISSUE-ID | prep [N | ID...] | sit]"
---

# Spec (Certify an Issue)

Turns a rough human-entered issue into a **certified spec** and marks it `specified` — the label that makes it eligible
for `/next specified` and autonomous `/auto` pickup. The certification contract, canonical template, and quality bar
live in [standards/issue-spec.md](../../standards/issue-spec.md) — read it before grooming.

**Boundary:** `/spec` designs the WHAT — problem, desired outcome, success criteria, scope. Never the HOW.
Implementation planning is `/start` Step 6's job, in plan mode, at execution time. A spec that prescribes implementation
duplicates that step and constrains it with stale assumptions.

## Interactive-only — refuse autonomous contexts

`/spec` interviews a human and requires signoff (Step 5); there is no autonomous mode. Invoked with an `auto` token, or
from an unattended context with no user to interview, stop immediately: `ERROR: /spec is interactive-only — it needs a
human for the interview and signoff. Run it directly.` `/auto` never dispatches `/spec`; its NO-CANDIDATES message only
*suggests* a human run it. The one exception is `prep`, which may run unattended because it writes packets to `tmp/`
and nothing to Linear: no claim, no label, no comment.

## When to Use

- `/auto` reported `NO-CANDIDATES … Run /spec to certify backlog issues`
- A human filed a rough issue that should become agent-buildable
- Processing the Triage inbox (grooming doubles as triage acceptance)
- Re-grooming an issue whose scope shifted since certification

## Arguments

```text
/spec [ISSUE-ID | prep [N | ID...] | sit]
```

- *(none)* → **pick mode** (Step 1): present the top uncertified issues; the user chooses.
- `ISSUE-ID` → groom that issue directly (start at Step 2).
- `prep [N | ID...]` → **prepare** packets for the top N uncertified issues (default 15) or the named ones, unattended.
- `sit` → **the sitting**: walk the user through the prepared packets and write what they confirm.

Error on any other token (including `auto` — see above).

## Batch: prepare, then sit

For more than two or three issues, research ahead and confirm in one sitting. Measured over 15 issues against 70
interview-style groomings: about 5 attended minutes an issue instead of about 18, because the user never waits on
research and the recommended option is already applied to a draft they can read.

**`prep`** — no Linear writes, no claims:

1. Take the roster in Step 1's order (or the named ids), and group issues that share an area into families of two or
   three; a shared decision is then researched and asked once.
2. Dispatch one `general-purpose` agent per family in the background. Its prompt names
   [references/packet-brief.md](references/packet-brief.md) as the brief to follow, its issue ids, its packet paths
   (`tmp/spec-prep/<ID>.md`), its scratch directory (`tmp/spec-prep/work-<family>/`), any earlier research on disk
   (a `/triage` proposal) and whatever this session has already established. Budget roughly 10 agent-minutes and
   200k tokens an issue.
3. When they return, run `scripts/spec-packet.py check tmp/spec-prep/*.md`, re-read each issue's comments for anything
   newer than the packet, and report the index: per issue its disposition and its count of decisions. Then stop.

Prepare close to the sitting. Research goes stale: prepared 47 days ahead, 3 packets of 15 held as written.

**`sit`** — read [references/sitting.md](references/sitting.md) and follow it. It replaces Steps 3 to 5 for a prepared
issue (the packet is the research, its decisions are the interview, the answers are the signoff) and runs Step 6
through `scripts/spec-apply.sh`. Expect about one issue in three to be sent back for a packet on its cause; that runs
in the background while the sitting goes on.

## Workflow

### Step 1: Pick mode — surface uncertified candidates (no-arg form)

Read [references/pick-mode.md](references/pick-mode.md) and follow it: team scope resolves mechanically as in `/next`
(never ask which team); the roster comes from `next-candidates.sh --exclude-label specified --include-triage
--include-blocked`, plus a `--label 'needs decision'` run for parked issues; it is presented as **three stage buckets in
fixed order — Planned, Backlog, Triage — never one mixed list**, each bucket a numbered `ID — title — why it ranks`
list with its parked issues beneath it and an empty bucket rendered as its one-line proof; AskUserQuestion offers
options from the **first non-empty bucket only**, recommendation on top — a Backlog blocker of a Planned candidate
renders inside the Planned bucket as the one exception; all three empty → `Everything workable is already certified.`
and stop.

### Step 2: Claim, then research

1. **The issue itself:**

   ```bash
   ~/.claude/scripts/linear-context.sh <ID>          # digest: desc + deps + standalone AND anchored comments
   linear-cli issues get <ID> -o json -q             # raw .description for round-tripping; note .state.name, labels, .assignee
   ```

   The digest is for reading (anchored reviewer comments are invisible to plain `issues get` — linear skill gotcha #1);
   the raw `.description` is what Step 4 preserves verbatim.

   **Claim for the interview's duration.** When `.assignee` is empty, `linear-cli issues assign <ID> me` — **not**
   `issues update <ID> --assignee me`, which prints success at exit 0 whether or not the field was written (linear
   gotcha #8); `assign` echoes the server's resulting assignee. **Confirm `.assignee` on a fresh `issues get
   --no-cache` before interviewing**; still empty means re-issue it. Assignment is a claim
   (`standards/linear-workflow.md`): it hides the issue from **other people's** rankings — not from a sibling session
   sharing this Linear identity, where `next-candidates.sh` keeps an assigned-to-me issue at tier 1 — so in a fleet
   window re-grooming a `specified` issue *raises* its pick rank; wire `needs decision` or work it outside the window.
   Step 6 item 8 restores the pre-groom state, and every earlier exit restores it too (Error Handling). An issue already
   assigned to someone else is never touched — groom it without cycling their claim.
2. **Related work:** `linear-cli search issues "<keywords>"` (workspace-wide — no `--team` flag) for duplicates and
   overlap; `~/.claude/scripts/linear-deps-graph.sh <ID>` for blockers and parent context.
3. **Classify before dispatching research.** The issue is **decision-grade** when its deliverable is a decision rather
   than a buildable spec: the title or a "Decision needed" section asks a question ("Decide …"), two-plus candidate
   designs are named, an authorization or policy surface is in play, or other issues block on the answer. Read
   [references/decision-grade.md](references/decision-grade.md) and run its deltas over Steps 2–6 — starting with the
   deeper `architect` dispatch that replaces item 4. Everything else proceeds unchanged.
4. **Codebase context** — delegate one read-only exploration to ground the interview in current behavior:

   ```text
   Task for Explore agent: Given this issue summary <title + description>,
   identify current behavior, the user-facing surface it touches, and existing
   related mechanisms in the codebase. Do NOT propose an implementation
   approach, file-by-file plan, or technical design — return observations only:
   what exists today, where, and what the issue's problem statement corresponds
   to in the product.
   ```

5. **A moved gate, on both paths.** When the issue moves who may set a gating state (a confirmation, an approval, a
   ratification) to a new role, the research also enumerates every predicate that **reads** that state and what each
   grants the new setter, and every path that reverses the state and whether the new setter's mistake can be undone.
   The old setter's check may have been the only one between two capabilities the new setter already half-holds. Each
   grant the issue does not already intend, and each missing reversal, goes to the interview as a question in product
   terms, and the answer is written into the spec — otherwise it surfaces at review, after a green implementation.

### Step 3: Interview the user

**Issue brief first — the user answers from your summary, never from a Linear tab.** Immediately before the first
AskUserQuestion — directly above the dialog, not behind research narration — emit a compact brief: `<ID> — <title>`;
state / priority / estimate / labels; a 2–4 sentence digest of the description as filed; anything load-bearing from the
comments; the research findings that reframe the request; and **whether the issue is the cause or one symptom of
something larger**, with the siblings named and the reason the mechanism it touches exists (quote the comment, commit
or issue; say so when none is recorded). "Why is this allowed at all?" is the question a person asks first, and a
spec aimed at the symptom is confirmed as readily as one aimed at the cause.

Then elicit what the quality bar needs: problem + who's affected, desired outcome, success criteria, scope boundaries
(at least one explicit exclusion — deliverable exclusions; a mechanism-exclusion only to record containment the human
chose, marked `(decided: <who/why>)`, and none when the root cause is undiagnosed; add missing markings while regrooming
— `standards/issue-spec.md` § Out of Scope bounds the deliverable, never the evidence), priority. Do NOT ask about the
estimate — recommend one and apply it; a volunteered estimate still wins.

- **Walk the `### Nice to Have` list explicitly before certifying** — the tier is a brainstorm surface, and grooming is
  its one promotion moment. For each line offer: promote to `### Must Have`, keep (implemented only if it falls out
  easily, never deferred or filed), or delete. Batch into the existing dialogs; offer the interview's own brainstormed
  angles as *new* lines. A kept line certifies as non-binding color.
- Use AskUserQuestion with batched questions and **pre-filled drafts as options** — the user corrects rather than
  authors.
- **Recommend, don't menu.** Every question with a defensible default leads with a "(Recommended)" option stating why it
  fits this codebase and product. An option set you cannot rank is the signal to research more, not to ask anyway.
- Each dialog stands alone: restate the sliver of context the decision needs rather than assuming the brief is still on
  screen.
- Skip what the issue + research already answer confidently — confirm, don't re-ask. Iterate until every quality-bar
  item can be checked honestly.
- **An issue on `hold`** (the label in Step 2's read; `standards/issue-spec.md` § The `hold` label) takes one more
  question, in the last interview batch: certification will not make it pickable while the hold stays, so does the hold
  come off? State what the hold does and anything in the comments saying why it was set. Lead with *Keep the hold*
  unless the interview itself established that its reason is gone — a person set it and the label carries no reason
  to weigh. Never skip the question and never answer it yourself; Step 6 item 5 applies the answer.

**The bar is decisiveness — the spec's consumer is an unattended session that cannot ask anything.** Every judgment call
the implementation will face is either answered or explicitly excluded. When the interview surfaces an open question,
do not certify around it — route by what is missing:

- **Continue the interview** until the spec is decisive — the default; most gaps close with one more batched question.
- **A named human decision the user is not ready to make** → finish the spec, certify, and park it:
  `~/.claude/scripts/linear-add-label.sh <ID> 'needs decision'` plus a comment naming the pending decision (Step 6 item
  5 has the ordering).
- **The work turns out human-performed** with no agent-shippable slice → apply `human` instead and skip certification.
- **Mixed — human acts embedded in otherwise agent-shippable work** (a console action, a dashboard change, a
  ratification) → never label the whole issue; shrink the human surface. **Split**: the agent-shippable slice becomes
  its own certified issue and the human act reduces to a named prerequisite or checklist item — often not an issue at
  all. **Shrink in place**: when the human act *is* the core, re-shape it so agents prepare and the human ratifies. This
  is the receiving end of `/auto-prep`'s "flag it for `/spec` to split at the handoff."

  **Carve-out: a human act that gates whether the shipped code works in production is always its own tracked issue** —
  an operator-set secret or env var, a vendor-console setting, a DNS or webhook registration. "Often not an issue at
  all" covers a gate on the *agent's* progress, never on the *product's*: when the spec legitimately requires clean
  degradation, every downstream gate reads green while the feature sits dark in production. File it `human` at
  certification (the label records the executor, not spec quality) and place it in `Planned` via Step 6 item 2's
  `--allow-planned`, which this interactive run may use — a `human` issue there keeps the column from reading drained
  and is what `/auto-prep`'s release-scope audit reports. Its edges follow the `human` carve-out in
  `standards/issue-spec.md` § Certification includes collision edges: `related` when the dependent merely goes dark
  without the act, `blocks` from the `human` issue when the dependent's shipped behavior would be wrong without it, and
  the reverse — the agent issue `blocks` the `human` one — when the act is performed on what the agent ships (a
  hand-deploy after the merge).

An indecisive spec certified anyway does not ship — it burns an `/auto` slot and comes back as a skip or a review block.

### Step 4: Draft the spec

Write `tmp/spec-<id-lowercase>.md` in the canonical template shape ([standards/issue-spec.md](../../standards/issue-spec.md)).
Its Problem is the story the interview surfaced — the named actor, what they saw, the stake in their units, then the
mechanism — with the measurements it does not carry under `## Evidence` (that standard's § The Problem is a story).
Append the original human text verbatim as a trailing `## Original request` blockquote (from the raw description in
Step 2); omit it only when the original is empty or already spec-shaped (re-grooming a `/prd` body — edit in place). A
criterion that describes behavior names the layer that pins it — the drafter's call from Step 2's code read, never an
interview question. Self-check against the quality bar before presenting.

### Step 5: Signoff — implicit when the draft only codifies the interview

Show the user the full draft either way — it is about to overwrite the Linear description and must be visible in chat
before it lands. Whether to *ask* is what graduates:

- **Faithful codification → no approval prompt.** If every substantive element — problem, outcome, each criterion, each
  exclusion, priority — traces to an interview answer, to the issue's own description and comments, or to template
  boilerplate, the interview already WAS the approval (the estimate is exempt: recommended, never elicited). State in one
  line that the draft codifies the interview unchanged, present it, proceed to Step 6.
- **Material divergence → explicit approval, asked on the delta.** If the draft carries anything the interview never put
  to the user — a research-driven reframing, a criterion or exclusion you authored, a scope change discovered after
  their answers — lead with that delta, then iterate until they explicitly approve. No approval → release the claim and
  stop; nothing beyond Step 2's temporary claim has been written.

Cheapest way to stay on the first branch: fold anything drafting surfaces into a final interview batch as pre-filled
options rather than carrying it silently into the draft.

### Step 6: Apply to Linear (order matters)

`scripts/spec-apply.sh` performs items 1, 3, 4, 5, 6 (the edges you pass it), 7 and 8 and stops at the first that does
not hold; its first stdout line is the verdict (`CERTIFIED`, `APPLIED`, `STOPPED <step>`). It wires the edges ahead of
the label, so a blocked issue is never pickable. Sub-issues, the tier and the hold stay yours. The items below are what
it does and why.

1. **Description** — if the interview ran long, re-fetch the raw description first with
   `linear-cli issues get <ID> -o json -q --no-cache` (a stale cached copy would silently "confirm" a concurrent human
   edit, and the next command would clobber it) and reconcile any conflict. Then:

   ```bash
   ~/.claude/scripts/linear-post.sh description <ID> tmp/spec-<id-lowercase>.md
   ```

2. **Sub-issues** (only if the quality bar's sizing check failed — epic-sized work): offer a breakdown; for each child
   Write a spec-shaped body to `tmp/`, then:

   ```bash
   ~/.claude/scripts/linear-create-child.sh --allow-planned --allow-unrouted <ID> <TEAM> Planned "<title>" <body-file>   # Planned is deliberate here (interactive); item 5 certifies each child afterwards
   linear-cli relations add <BLOCKER> <BLOCKED> -r blocks     # blocker FIRST (-r blocked-by 400s — linear gotcha #10)
   ~/.claude/scripts/linear-add-label.sh <ID> epic            # the groomed issue is now a delegated epic — its children carry the work
   ```

   Each child is certified too (item 5 applies to every created issue).
3. **Metadata** from the interview, only what changed: `linear-cli issues update <ID> -p <priority> -e <estimate>`.
4. **State:** if — and only if — the issue is in `Triage`, move it: `~/.claude/scripts/linear-set-state.sh Planned <ID>` (a verified transition, gotcha #8; grooming
   is triage acceptance). **Blocker promotion:** a `Backlog` issue picked from the Planned bucket's `blocks
   <Planned-ID>` annotation moves to `Planned` the same way — the user's pick is the approval. Never touch any other
   state — assignment and In Progress belong to `/start`; the one exception is the decision-grade close to `Done`
   ([references/decision-grade.md](references/decision-grade.md)).
5. **Certify:**

   ```bash
   ~/.claude/scripts/linear-add-label.sh <ID> specified
   ~/.claude/scripts/linear-remove-label.sh <ID> 'needs decision'
   ```

   Never a bare `issues update -l`, which replaces the whole label set. Exit 2 on the add → its stderr names the
   case, and re-running the helper is safe (linear gotcha #17), so re-run once. A second `could not confirm` is
   inconclusive, not a failure: carry on through items 6–7 and report certification as unconfirmed. Any other second
   exit 2 → the spec landed but the issue is **not** certified: surface the helper's message, report certification
   incomplete, skip items 6–7. The
   removal is a no-op when the label is absent; when present, this certification is what clears it. The one
   exception: when this run is what parked the issue (Step 3), skip the removal and instead apply the label — with its
   naming comment — right after `specified` attaches.

   **Tier:** when the certified spec meets the `simple` semantics (`standards/issue-spec.md` § The `simple` label —
   risk-low, no open decision; effort does not matter), also `linear-add-label.sh <ID> simple` and say so in item 7's
   comment. Never on a `security`, `human`, `needs decision`, or `epic` issue — so never in a run that parked the issue
   or made it an epic; in doubt leave it off (`/auto-prep` re-audits both directions). Exit 2 on this add is
   inconclusive (linear gotcha #17), affects only the review tier, and never skips items 6–7.

   **Hold:** when the issue carries `hold`, apply Step 3's answer here, after the writes above have returned.
   *Remove* → `~/.claude/scripts/linear-remove-label.sh <ID> hold`.
   *Keep* → write nothing: the issue is certified and stays hidden from every ranking until a person removes the label,
   and item 7's comment and Step 7's report say so in place of the pickup handoff. A hold the interview never asked
   about (it attached mid-groom) is asked about now, never removed silently and never left unmentioned.
6. **Collision edges — wire them now; prose is not a control.** Certification makes the issue pickable, and grooming is
   the moment its touched files and methods are actually known (Step 2 just read the code) — the last reliable point to
   make sequencing mechanical. Check the issue (and every sub-issue just created) against other open issues touching
   the same code — including issues certified earlier in the same session, the commonest colliders — and run 2–3
   `linear-cli search issues "<token>"` probes on the change's most distinctive single tokens (method or predicate
   names, distinctive basenames; for a generic basename like `SKILL.md`, `CLAUDE.md` or `README.md` substitute the
   skill's directory name, the full repo-relative path of a nested file, or the project name), one token per call, never
   a composed phrase (matches are contiguous substrings; `~/.claude/scripts/linear-dedup-search.sh <token>...` runs them that
   way, keeps stderr and tags terminal hits `prior-art:`), and read the non-terminal hits for file overlap. Calibrate per
   [standards/issue-spec.md](../../standards/issue-spec.md) § Certification includes collision edges — `blocks` only for a
   prerequisite, a same-method collision (both edits in one region of a function body; disjoint branches are `related`,
   an edit every branch runs under collides with each), or a deliberate increment, blocker first (no discernible order →
   the earlier/already-open one); `related` plus a comment for a shared file, spec, locale, config, or mechanism; nothing
   for no overlap; never `blocks` behind an uncertified, `needs decision`, or `solo` collider. For a `blocks` edge, verify
   it took (`linear-cli relations list <BLOCKED>`) and confirm the blocked issue no longer appears in
   `next-candidates.sh` output run with a generous `--limit` (the default is 3, so absence at the default can be
   truncation; a `solo` or `hold` label alone also hides an issue there). A `related` edge changes no ranking, so that check does
   not apply. Report blocker status with the ranking's semantics: a blocker in any `TERMINAL_STATES` entry of
   `next-candidates.sh` (`Done`, `Canceled`/`Cancelled`, `Duplicate`, `Ready for Release`, `In Review` — by name,
   case-insensitive; `standards/linear-workflow.md` § Terminal States for Dependency Resolution) is RESOLVED, whatever
   Linear's UI shows.

   A constraint recorded only in prose is invisible to automation — `next-candidates.sh` reads relations and labels,
   never text — so two colliding certified issues WILL be picked concurrently unless the edge exists. Wire it
   immediately after item 5; the standard's accepted residual window is seconds, not a step to defer.
7. **Certification comment** (only after the label attached): Write a short body to `tmp/spec-comment-<id-lowercase>.md`
   — certified via `/spec`, one-line scope summary, sub-issues created (if any), original request preserved. **No hold
   in prose**: never "run this after PR X merges" or "wait for Y". An ordering requirement is the `blocks` edge item 6
   wired, and an edge to a Ready For Release blocker resolving is correct, not a gap — the dependent builds on its
   fork source and git reconciles the overlap at merge (`standards/linear-workflow.md` § Terminal States). The one gap
   is a dependent whose named files or symbols exist only on the blocker's branch: it cannot be built on the fork
   source, and it takes `deploy-gated` (`standards/issue-spec.md` § The `deploy-gated` label, the branch shape). An overlap
   with a long-lived branch is written as a collision advisory — the branch, the files, and what its edit does to
   them, so the implementer can tell mechanics from judgment — marked as not a hold. The "Timing note for pickup" on
   BF-3115 (2026-11-09) read as a gate: an unattended pickup returned the head of a three-issue Planned sequence as
   `deploy-gated`, and the fleet worked Backlog instead. Then:

   ```bash
   ~/.claude/scripts/linear-post.sh comment <ID> tmp/spec-comment-<id-lowercase>.md
   ```

8. **Release the claim:** if Step 2 claimed a previously-unassigned issue, restore that state —
   `linear-cli issues assign <ID>` (the bare form unassigns, linear gotcha #4). Certification is the handoff to
   unattended pickup, and the released claim is part of it: an assignment left behind reads as a person's in-flight
   work and hides the issue from every teammate's ranking. An issue that carried an assignee before grooming keeps it.

### Step 7: Report and continue

Compact summary: what was rewritten, state moved (Triage → Planned, or a Backlog blocker promoted), label applied,
collision edges wired, sub-issues created, the temporary claim released — and the handoff line: *eligible for
`/next specified` and `/auto` pickup*, or, for an issue whose hold was kept, *certified, still on `hold` — no
unattended pickup until the label is removed*. In pick mode, re-run the roster and re-render all three buckets for every
subsequent pick, announcing a drained bucket as its own milestone line (`references/pick-mode.md` § After each
certification). Stop when the user is done.

## What /spec must NOT do

- **No implementation planning** — no technical approach, no code plan, no key-file lists, no verification-command
  blocks. `/start` Step 6 (plan mode) owns all of that.
- **No persistent claiming** — no In Progress, no branch creation, no code edits beyond the committed decision-comment
  rewrite (`references/decision-grade.md` § Output), and no assignment that outlives the grooming: Step 2's temporary
  claim is the one assignment it makes, and every exit path releases it.
- **No certification without signoff** — Step 5's approval is implicit only for a draft that purely codifies the
  interview; a spec carrying material the user never saw never gets the label.
- **No silent hold change** — a `hold` label comes off only on the user's answer to Step 3's question, and a kept
  hold is named in the report; certifying a held issue and announcing it eligible for pickup is a false handoff.
- **No undisposed exits** — every run ends with the issue certified (optionally parked `needs decision`), labeled
  `human` and left uncertified, closed `Done` (decision-grade), or restored to its pre-groom state with the claim
  released. Stopping to ask permission for a state move this skill's own path prescribes is an undisposed exit, not
  caution.

## Error Handling

- **Issue not found / linear-cli failure** → surface the error verbatim and stop.
- **Any exit after Step 2's claim that never reaches Step 6 item 8** — signoff withheld, an error below, the work turning
  out `human`, the user moving on — release the claim before stopping (`linear-cli issues assign <ID>`): a dangling
  assignment hides the issue from teammates' rankings indefinitely.
- **`linear-add-label.sh` exit 2** → its stderr names the case; re-run once, which is safe (linear gotcha #17). A
  second `could not confirm` is inconclusive: finish the collision step and the comment, and report certification as
  unconfirmed. Any other second exit 2 → the spec landed but the issue is NOT certified; give the helper's message
  (it carries the create command when the label is missing) and stop before the collision step and the comment.
- **Explore agent unavailable** → proceed on Linear context alone and say so before the interview.
- **`linear-cli auth status` logged out** → prompt: `linear-cli auth oauth`.
