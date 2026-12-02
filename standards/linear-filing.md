# Filing a Linear Issue as an Agent

Every issue an agent files on its own initiative takes this recipe, whatever skill prompted it: a deferred review item,
a `/finish` promise, a record a project convention asks for ("file the flake you re-ran past"), a boundary route-out,
an ad-hoc follow-up noticed on the way out. A one-line convention that says *file it* names the trigger, never the
procedure. Five obligations travel together, and a filing made outside the recipe routinely drops all five: search
before filing; create through `linear-create-child.sh` under the originating issue; class labels and a priority at
create; collision edges; a routing label last. The body shape and the label semantics are
[issue-spec.md](issue-spec.md)'s. File items one at a time, in order, so a failure splits the set cleanly into filed,
failed and never-attempted.

## 1. Search before filing

**One fix shape at several sites is one issue.** Before searching, group the batch: two or more findings of the same
defect class with the same fix shape at different sites — each dialog's save echoing the fields it loaded, each
client-set write skipping the same re-read — file as one class-scoped issue at the highest severity among them, with one
Success Criteria checkbox per site naming its subject or greppable shape ([issue-spec.md](issue-spec.md)'s
site-enumeration form), so `/finish` checks each off and `/auto-prep`'s collision pass sees every site. Search once per
group and record every absorbed item against the one ID (§ 6). A group whose combined fix outgrows one focused session
([issue-spec.md](issue-spec.md) § Quality bar) stays split. Sharing a file or a method is not sharing a fix shape: two
different defects there stay separate issues joined by collision edges (§ 4). An open sibling of the same shape at
another site is an **Adjacent but distinct** hit below, not **Same root cause** — its fix never reaches the new site —
so file beside it with `related`; never widen its description from here, since its criteria are a mandate only a person
extends, and `/auto-prep` Step 3's consolidation is where that widening is approved. (2026-11-11: one review filed three
issues within 25 seconds for three dialogs each echoing the fields it loaded, and another batch split one stale-read
class in two; the fleet retro consolidated both families by hand.)

Probe for an open issue already covering the defect: `linear-cli search issues "<token>"` (the helper
`~/.claude/scripts/linear-dedup-search.sh <token>...` runs exactly that search one token per call, refuses phrases
(`--phrase` for verbatim title text), keeps stderr and stops on RATELIMITED (exit 3 = wait), and tags terminal hits
`prior-art:` for the body's `Prior art:` line) with the finding's most
distinctive identifiers, the file's basename when it is distinctive and the predicate or operation, **one token per
call**, two or three calls, never several words in one. `search issues` matches a contiguous phrase, so two identifiers
that are not adjacent in the target match nothing and exit 0, indistinguishable from a clean result, and a query worded
as a description of the defect is a guaranteed empty one (linear skill gotcha #14). Make one of those calls the shared
module the fix depends on (the store, read guard or fold its Evidence names), not only the surface where the symptom
shows: a sibling filed from another issue's review shares that module and need not share one surface identifier.
Search the module's stem, the shortest token its file family shares, since the sibling may cite another file of the
family: a sibling citing `historyLoadStore.ts` is found by `historyLoad` and missed by `historyLoadRead`. Also check
the current run's already-filed list. The search is a snapshot, and a sibling session can file the same fix between it
and your create, so pass the same tokens to the create as `--search <token>` (§ 3): it re-runs them immediately before
creating and refuses (exit 5) on an open hit filed in the last hour that the body, the parent or a `--seen <ID>` does
not name. (2026-11-15: three sessions filed one fix shape within 4.5 minutes, BF-3306, BF-3310 and BF-3311, the last off
a search 14 minutes old; two of them shipped rival hooks, which BF-3314 then had to reconcile.) On a hit:

- **Same root cause, and the change already in your working tree meets its Desired Outcome** → the fix is that
  issue's deliverable, not an occurrence to record. Say so to the user at once, claim it
  (`~/.claude/scripts/linear-claim.sh <ID> --state "In Progress"`; `/finish` never claims), and ship it through
  `/finish <ID>` (`push` only when the user's grant includes one — [git.md](git.md) § Commit and Push Authorization),
  which checks off the requirements, posts the completion comment and moves the state
  ([linear-workflow.md](linear-workflow.md) § Terminal States for Dependency Resolution, the close-out paragraph).
  An evidence comment does none of that, so the issue stays pickable and a later session re-derives the fix. The same
  hit found before any code is written is `/start <ID>` from the outset. (BF-2911, 2026-10-29: certified two days
  earlier, re-diagnosed from scratch, fixed, pushed by hand after an evidence comment, and finished only when the
  user asked why `/finish` had not run.)
- **Same root cause, fix not in your tree** → do not create. Append the evidence as a comment (`~/.claude/scripts/linear-post.sh comment`),
  raise its priority or labels if the new evidence warrants it, and record `<ID> (existing — evidence appended)`; a
  dedup counts as filed, not dropped.
- **Adjacent but distinct** → file, then `linear-cli relations add <new> <existing> -r related`. When the hit is open
  against the same file, the new item will be `specified`, and the hit is itself `specified` (not uncertified, not
  `needs decision`, not `solo`), wire `linear-cli relations add <existing> <new> -r blocks` instead: existing blocks new,
  the no-discernible-order default. Behind a blocker that never ships unattended, keep `related`. If the hit already
  sits in a chain, read `linear-cli relations list <hit>` (both `.relations[]` and `.inverseRelations[]`) and attach at
  the tail ([issue-spec.md](issue-spec.md) § Certification includes collision edges).
- **Superseded** (same gap, but the hit's premise has dissolved) → file the successor with the fresh evidence, then
  `linear-cli relations add <OLD> <NEW> -r duplicate` (the first argument becomes the Duplicate and auto-closes) with a
  one-line comment naming what dissolved; or, when the hit is certified and its spec still fits, refresh it instead of
  filing. Never leave two open owners of one gap.
- **Terminal** (Done or Canceled, judged by state *name*) → never blocks the filing, but the body names it:
  `Prior art: <ID> (Done): <its fix's scope>; filing because <what still fails>`, so the groomer can ask whether the fix
  regressed or never covered this path.
- **`In Progress`, or `specified` and fleet-pickable** → its fix may absorb this finding even when its body describes a
  different defect. Add `Verify against <ID> once it ships: its fix may absorb this.` to the body and record the item as
  `<new> (may be absorbed by <ID>)`; do not hold the filing and do not fetch the sibling's plan.

A dedup inherits the hit's premise. Grep the file for the code its Problem quotes; if that code is gone,
`git log -S '<quoted string>' -- <file>` names the sibling that removed it. Re-ask the root-cause question against
current code before appending or citing the issue from a code comment, and name the claim that no longer holds.

## 2. Write the body

`mkdir -p tmp` once, then `Write` the description to a fixed per-item path under the worktree's `tmp/`:
`tmp/linear-filing-<slug>.md`, where `<slug>` is the finding's own distinctive token, so concurrent sessions in different
worktrees never share a path. a `mktemp -u` command substitution is refused in worktree-isolated sessions
([git-worktrees.md](git-worktrees.md)), and a pre-created empty file makes the Write tool refuse the write. Pass the
helper the same **absolute** path the Write used: Bash cwd drifts across tool calls, and a relative path then fails the
helper's `body file not found` pre-flight. Confirm the Write landed content; an empty body file files a zero-byte
description without error.

The body is the compact certifiable shape of [issue-spec.md](issue-spec.md): `## Problem` as a story with the
measurements and `file:line` under `## Evidence`, `## Desired Outcome`, `## Success Criteria` as checkboxes, and an
optional `## Boundaries` that excludes deliverables, never mechanisms, when the root cause is undiagnosed (`(decided:
<who/why>)` only when relaying a human's recorded call; never author `(assumed)`). Optional is deliberate: issue-spec.md's
quality bar exempts this shape from its Boundaries item while the outcome and criteria confine the deliverable to the one
defect filed (§ Quality bar). The title carries no severity prefix
and no routing word: the priority field carries the grade and the label carries the route. When a criterion cites a
measurement this run produced (a repro rate, a baseline count, a remedy matrix), paste the runnable apparatus into the
body or a comment, or commit it where the repo keeps such scripts; a prose summary makes the next session re-pay the
whole setup before it can confirm the problem exists.

**A genuine human pick** (a product or design call, two defensible behaviors nothing pins) files without `specified`,
with `needs decision` in the create's label arg beside any class label, and the body saying what must be decided. An
empirical question the session could not settle is not a pick: write it as a directed measurement with the response to
each outcome prescribed, and certify. Before filing a decision, read the decisions on the worked issue and on every
ancestor in its parent chain (`linear-cli issues get <ID> -o json | jq -r .description` per ancestor; the digest lists
them by title only). One that already answers the question is filed as a request to reopen it: quote the decision and
the issue that records it, state the evidence it did not weigh, and close with the two outcomes (it stands, cancel this
issue citing it; it is reversed, record the reversal there and keep this issue as the work). Skip every `blocks` edge for
a decision filing and wire `related` instead. **Human-performed work** files with `human` in the label arg the same way,
keeping `specified` when the body meets the bar.

## 3. Create through the helper

```bash
~/.claude/scripts/linear-create-child.sh --allow-unrouted [--allow-planned] --search <token> [--search <token>]... [--seen <ID>]... <PARENT|-> <TEAM> <Backlog|Planned> "<title>" /abs/path/tmp/linear-filing-<slug>.md <class-labels|-> <1|2|3> >| tmp/linear-filing-<slug>.id; echo "EXIT=$?"
```

Read the id back with `cat tmp/linear-filing-<slug>.id`; empty means no issue exists. The `EXIT=` line, printed in the
same call before anything else runs, is what the exit-status rules below branch on.

- **Search tokens**: § 1's tokens, one `--search` each. `--seen <ID>` acknowledges a hit you already weighed in § 1
  and filed beside; the parent and any identifier the body names need no flag. The flag only lifts the create-time
  refusal and wires no edge: an open hit you judged adjacent but distinct still takes § 1's edge after the create, and
  a batch sibling only the adjacent-pair edge § 4 gives it. (2026-12-02: four open hits filed earlier and passed as
  `--seen` sat with no edge though each shared a file or an alert with the new issue: BF-3496's BF-3443 and BF-3471,
  BF-3467's BF-2453, BF-3391's BF-1417.)
- **Parent**: the originating issue, or `-` for a top-level issue when the context has none; never invent one. The helper
  creates the issue, links the parent with `relations parent`, and verifies the link, failing hard on an orphan.
  `linear-cli issues create` has no `--parent` flag, and a hand-rolled create-then-link is skipped or silently fails
  when filing several in a row, so never hand-roll it. Parent linkage does not make the parent an epic.
- **State**: `Backlog` by default; the human curates Planned. `Planned`, behind the leading `--allow-planned`, only for
  a Critical/High item (priority 1–2) or one taking the `security` class label; the flag is the audit record that the
  placement was asserted at file time. Never Triage: an omitted state lands in the team default, which on a
  triage-enabled team is Triage, invisible to `/next` and `/auto`. If the team rejects both names,
  `linear-cli statuses list -t <TEAM>` and take the first state matching `/^(planned|backlog|to.?do)$/i` exactly (never
  a `ready` prefix, which latches onto release and review states); with no match, ask which state is "ready to work, not
  yet prioritized" rather than falling through to the default (an unattended run files into the default and records
  the deviation).
- **Class labels**, comma-separated in one slot, each applied independently: `security` (unauthorized access or
  disclosure, a viewer-scoping leak, PII exposure, a cross-boundary write, including latent ones a code change would
  make reachable); `bug` (a behavioral defect of shipped code; a live security defect is `security,bug`); neither for
  coverage gaps, hardening and docs, which must not jump the queue disguised as defects. A parent carrying `security`
  whose child's Problem is the same failure class passes it on: labels do not propagate through the create, and the
  child's own label sets its rank and its Planned-at-birth state. `simple` when the item is Medium, takes no `security`,
  is not a decision or `human` filing, and the concrete remedy passes [issue-spec.md](issue-spec.md) § The `simple`
  label's risk test under the mechanical-lane bound (no choice between valid alternatives, a single file or subject plus
  spec, no public contract or schema change, roughly under 15 lines, checkable by the project check plus a targeted run);
  doubt means no label. `deploy-gated` (§ The `deploy-gated` label) when the body's own criteria wait on a release rather
  than a merge; it goes in the create, like `needs decision`, so the gate exists before the item is pickable, and it reads
  the parent→child `blocks` edge below or a `blocks` edge from the release issue when the parent is not it. `needs
  decision` and `human` go here too (step 2). `specified` never goes in the create (step 5). A reply token such as
  `suggested` is never a label; the helper refuses an unknown label (exit 2) rather than minting it.
- **Priority** is required: Critical → 1, High → 2, Medium → 3. A severity in the title or body is invisible to
  `/next`'s ranking, which reads the field.

### Exit status

The helper prints the id on every path where the issue was created; empty stdout means no issue exists.

- **0**: filed and parent-linked.
- **2**: filed and linked, a class label did not attach. Keep it, annotate
  `(<label> not attached — add manually: ~/.claude/scripts/linear-add-label.sh <ID> <label>)`, continue.
- **3** (or **4**, which is 3 plus 2): the parent is at Linear's sub-issue nesting cap (10 ancestors), so the helper
  wired a `related` peer edge instead. The issue is filed and usable: skip the parent re-query for it, annotate
  `(related, not sub-issue — parent at Linear's nesting cap)`, continue.
- **5** (no id): the create-time re-search found an open issue filed in the last hour that the body, the parent and
  `--seen` leave unnamed; stderr lists each. Nothing was created. Read each per § 1's hit rules: same root cause →
  append your evidence to it and record `(existing — evidence appended)`; the same fix shape at another site → regroup
  into one issue; adjacent but distinct → re-run the same create adding `--seen <ID>`, then wire § 1's edge to it.
- **1 with no id and `create-time search` or `could not read the issues filed` in stderr**: nothing was created. A rate
  limit means wait for the hourly window, never an immediate retry; otherwise re-run the same create.
- **1 with an id on stdout**: the issue exists but its state or linkage could not be established; stderr says which.
  Record it with stderr's first line and continue.
- **1 with no id, stderr naming a local precondition** (`body file not found`, the `usage:` line, `priority must be 0-4`,
  `refusing to file UNROUTED`, `refusing caller-passed state` for `Planned` without its flag or `Triage` under any): a
  pre-flight refusal. Nothing was created;
  correct the invocation, re-run the same create, continue. `linear-file-improvement.sh` and `linear-post.sh` carry the
  same pre-flight and the same `body file not found` string.
- **1 with no id and `failed to create issue`, `issue created but no identifier returned`, or `'<cmd>' not found on
  PATH`**: the create itself failed and the issue may or may not exist. **Stop filing**: the remaining creates would run
  against the same failing API, widening the set whose existence is uncertain. Record the item as unfiled with
  stderr's first line (`the issue may exist unlinked; check Linear, then re-file or link manually`) and every later item
  as not attempted. An unreadable body file surfaces here too (the pre-flight tests existence only), which is the
  correct conservative branch.

After each create, re-verify the link from outside the helper: `linear-cli issues get <ID> -o json | jq -r
'.parent.identifier'` prints the parent. If that read errors or prints `null` after an exit-0 create, the issue exists
and is tracked: annotate `(parent link unverified — confirm or re-link: linear-cli relations parent <ID> <PARENT>)` and
continue; each later create verifies itself independently.

## 4. Wire collision edges

- **Parent → child**: `linear-cli relations add <PARENT> <ID> -r blocks` for every item that will be `specified`, hence
  fleet-pickable, while the parent is still in flight. The parent's work has not reached the source branch, and
  `next-candidates.sh` otherwise ranks a child of an In Progress parent best. The edge self-clears when `/finish` moves
  the parent to Ready For Release. Skip it for a `-` parent, a nesting-cap peer, a decision filing, and when the caller's
  run is already failing (the parent then stalls and the edge would strand the child). A `human` route-out whose act is
  performed on what the parent ships (a deploy of its stack, a verification on an environment running its code) takes
  this edge whether or not it is `specified`, since the person's act waits on the code; one whose act needs none of the
  parent's code (a vendor template, a secret, a DNS record) takes `-r related`.
- **Across a batch of two or more**: group the new issues by the files and the enclosing methods their findings name.
  One method body, or one item's fix a prerequisite of another's → chain in filed order with `blocks`, adjacent pairs
  only. Same file only → `related` between adjacent pairs; `next-candidates.sh` soft-de-ranks a candidate whose
  `related` partner is in flight and `/finish` gates the merged tree, so same-file siblings may ship concurrently.
- **Across epic branches**: while another epic fleet runs in the checkout (`<main-checkout>/tmp/fleet-deadline-<slug>.json`
  names its `branch` and `base`), the files a filing names may already be rewritten or deleted there, and neither the
  filer's own tree nor any Linear search shows it — a `/spec`-groomed member names no files, so a basename search finds
  agent filings, never the sibling that rewrote the surface. Before certifying, diff that branch for every file the body
  names: `git diff --stat <base>...<branch> -- <files>`. A hit takes `related` to the open member sharing the file (or
  the epic's open child nearest it) plus a comment naming the branch and the change, and the filing record states the
  precondition — the operator merges that branch into this epic's before the next launch, since no body line steers a
  fork. Never `blocks` from that epic or its members: `epic-graph.sh` follows a blocker and its transitive blockers into
  this scope (for an epic its members block, most of its graph) and a pick here forks them onto this epic's branch.
  (2026-11-04: BF-3065, filed into BF-3049's graph, named a locale file `epic/bf-2982` had rewritten and pinned a dialog
  whose entry component it had deleted; a `blocks` from BF-2982 put BF-3045 in `next-candidates.sh --root BF-3049`.)

Edges are best-effort: a failed `relations add` annotates the item (`collision edge to <ID> not wired — add manually`)
and never stops filing or changes a verdict.

## 5. Certify last

`specified` is what makes an item pickable, and under `/auto`'s hot-handoff rule a session's own filing is its very next
pick, so it goes on after every edge above is wired: `~/.claude/scripts/linear-add-label.sh <ID> specified` per item. The
state was set at create; the column is not the race, the label is. `specified` is workspace-level and always exists, so
the helper's exit 2 here is `write failed` or `could not confirm`: re-run once, which is safe (linear gotcha #17), and
annotate the item if it still exits 2. Certify on the bar, not on convenience: a
body below [issue-spec.md](issue-spec.md)'s quality bar is rewritten while the evidence is hot (verify the mechanism, or
write the open empirical question as a directed measurement), and only a genuine human pick withholds the label (step 2).

A certified filing is a pick a fleet makes within hours, and `/auto-prep`'s fleet-hostility test never sees an issue filed
mid-run, so apply it here: a body whose acceptance holds a machine-wide resource for hours — a load campaign, repeated
cold runs of a lane that takes a machine-wide lock — takes `solo` beside `specified`, with the comment naming the ground
([solo-qualification.md](../skills/auto-prep/references/solo-qualification.md) § (c)). BF-3010 (2026-10-31) was filed and
certified at 17:11Z, picked at 21:20Z, and loaded the machine for twelve hours: its three siblings' `pnpm check` medians
tripled and 15% of their runs hit the Bash cap.

Every filing ends carrying a routing label some consumer reads — `specified`, `needs decision`, `human` or `keeper`, or
for `/sentry` and `/dependency-updater` their own `sentry` / `dependencies` — never a class label alone
([issue-spec.md](issue-spec.md) § An agent filing never lands unrouted). Two gates enforce it:
`quality-review-write-verdict.sh` reads every id on a verdict's `Deferred filed as issues:` line back from Linear and
exits 3 on one with none of the four (its ids are `/quality-review`'s, which never files a producer label) or priority
None (route it with the two commands its stderr names, then re-run the same call), and `linear-create-child.sh` refuses
a label slot with no routing label unless the call passes `--allow-unrouted`, which is why only a caller that certifies
in a later step of the same run passes it. A sibling filed unrouted is not precedent: route the new filing, and route
the sibling while you are there.

## 6. Record

Each item lands in exactly one place in the caller's record (`Deferred filed as issues`, `Deferred dropped`, `Open
items`, or the skill's equivalent) with its annotations. The caller supplies what this recipe does not: the finding's
severity (the priority and the state), its provenance (the parent, the verbatim finding and its evidence), and its
disposition.
