# Linear for stakeholders

How anyone on the team — engineer or not — can influence what the agents work on next.

> Linear is used for context just as much as the codebase.
> Linear is aspirational, code is ground-truth.

Linear is not a status report the agents write to — it is the **control plane** they read from. The board, its labels, its states, and the links between issues decide what an autonomous session picks up next. Change the board and you change the work.

## Executive summary

- **Agents pick up only certified issues** — those carrying the `specified` label. Everything else is invisible to autonomous runs, though humans can work it by hand.
- **Certification is a human gate for anything a person asks for.** `/spec` interviews a person, rewrites the issue into a standard shape (problem → outcome → testable success criteria), and applies the label. No interview, no label, no unattended pickup. The only issues certified without one are those the agents file from their own work: review follow-ups, toolkit improvements, production errors with a measured cause.
- **Ranking is mechanical**, computed fresh on every pick from labels, workflow state, priority, issue relations, and the assignee. Prose in a description or a comment never affects *when* something is worked — only *what* gets built once it is picked.
- **Your levers, strongest first:** `Planned` vs `Backlog` → `Urgent` priority → `security`/`bug` labels → `High` priority. Stage comes first: everything in Planned is worked before anything in Backlog, an `Urgent` Backlog issue included, so stage is the main thing deciding when something happens (see [the tiebreaks](#the-tiebreaks--this-is-the-real-ranking)).
- **An issue assigned to you with `needs requester` is waiting on your answer, and it has a deadline.** Reply in a comment by the due date or the request is canceled (see [When triage asks you a question](#when-triage-asks-you-a-question)).
- **To see a human-readable board**, filter your team's board on the label `specified` and invert the filter to *does not include* (save it as a view to keep it). The technical work the agents generate for themselves disappears and your product backlog is left.
- **Do not rename or delete these labels:** `specified`, `needs decision`, `needs requester`, `human`, `solo`, `hold`, `deploy-gated`, `simple`, `reflection`, `keeper`, `epic`, `security`, `bug`, `sentry`, `dependencies`, `stalled`. They are load-bearing — the automation matches on the exact names.

## What the agents actually read

An autonomous session ranks the whole workable backlog before every issue it picks. That ranking reads exactly five things:

| Signal | Where it lives | Effect |
| ------ | -------------- | ------ |
| Labels | Issue labels | Gate pickup (`specified`), hide from pickup (`needs decision`, `human`, `solo`, `hold`, `deploy-gated` until its blocker is live), boost (`reflection`, `security`, `bug`) |
| Workflow state | Issue status | Planned and Backlog are both workable, but Planned is finished first: while anything unfinished sits in Planned, agents leave Backlog alone. Triage and all terminal states are excluded |
| Priority | Issue priority | Orders work within a stage, `Urgent` first. It never lifts a Backlog issue over a Planned one |
| Relations | Blocks / blocked by / parent | A blocked issue is hidden until its blocker reaches Ready for Release or Done |
| Assignee | Issue assignee | An assignee is a claim. An issue assigned to a person is hidden from every agent until it is unassigned |

Nothing else counts. In particular:

- **Descriptions and comments** are read at *implementation* time — they are the requirements — but they are never a scheduling control. Writing "do this first" or "don't start this yet" in a description has no effect; a `blocks` relation does.
- **Dragging a card up or down inside a column does nothing.** It is the most natural thing to try and it fails silently — the card visibly moves and the queue is unchanged. Use priority instead.
- **Cycle membership does nothing.** See [What the cycle view is good for](#what-the-cycle-view-is-good-for).

## The certification gate — `specified`

`specified` means: *this issue's description is a certified spec, and an unattended agent may pick it up and ship it.* Certification requires a problem statement, an observable desired outcome, and testable success criteria — plus explicit scope boundaries.

It is applied by:

- **`/spec`** — grooms an existing or Triage issue: research, an interview with a human, then certification.
- **`/prd`** — creates net-new epics and sub-issues already in spec shape.
- **`/quality-review`** — files follow-up issues discovered during review, certifying only the ones carrying a real severity. A judgement call, made by the reviewing agent.
- **`/reflect`** — files improvements to the toolkit's own rules and skills.
- **`/triage`** — while revalidating the backlog, certifies an issue that is ready, each one approved by the person running it.
- **`/sentry`** — files production errors, certifying only those whose root cause was measured.
- **A human**, directly in Linear, when they judge a spec complete.

An issue with no testable criteria is not certifiable. In particular, a success criterion that says "decide whether X" can never ship unattended — the run just re-derives the same open question and stops. Decisions have to be made *before* certification and written into the description as the chosen behavior.

## Filtering the board back to human scale

The fleet generates a lot of technical issues for itself. To get the product view back:

1. Open the team view.
2. Add a filter: **Label → specified**.
3. Click the filter chip and switch it from *includes* to *does not include*.
4. Save it as a view if you want it to stick.

A team set up with `/linear-setup` has saved views for most of the filters below, each named after the team: **Needs Requester** and **Human** are two, and **Needs Spec** is the `needs decision` filter.

Four other filters worth keeping around:

- **Label → needs decision** — issues waiting on a human. This is where your input is most valuable; [When an agent parks an issue](#when-an-agent-parks-an-issue) covers how to clear one.
- **Label → needs requester** — issues waiting on the person who filed them, each with a due date. Yours also show up in your own assigned list; [When triage asks you a question](#when-triage-asks-you-a-question) covers what to do.
- **Label → human** — the work that is yours outright: outreach, remediation, sign-offs. Agents never take these, so nothing happens here unless a person picks it up.
- **Label → stalled** — issues an agent abandoned after a pipeline failure. Developer territory rather than stakeholder, but worth watching as a health signal.

## How the queue is ranked

Every pick sorts the entire workable backlog into tiers, then breaks ties within a tier. Three tiers jump the queue:

1. **Certified toolkit improvements** (`specified` + `reflection`) — fixes to the rules and skills themselves. They change how every later issue runs, so they ship ahead of the work they improve.
2. **Already assigned to the session** — finish what you started.
3. **Newly unblocked, or a sibling** of the issue just completed — transient, and only in the moment after an agent finishes something.

Everything else — nearly the whole backlog — sits in one bottom tier, which makes the tiebreaks the thing that actually decides order.

### The tiebreaks — this is the real ranking

Each rule below is applied in turn, and the first one that separates two issues decides which goes first.

1. **Stage: Planned before Backlog** — strictly, and for every issue. It outranks `Urgent` and the defect labels below, so a `Planned` improvement is picked ahead of an `Urgent` `Backlog` security fix. Deliberate: moving work to Backlog is how you defer a whole area, and a deferral that quietly exempted every defect would not be a deferral.
2. **`Urgent` priority** — within a stage it pierces everything below it. The deliberate "drop everything."
3. **`security` label** — within a stage, security defects lead.
4. **`bug` label** — then other defects, ahead of improvements.
5. **Remaining priority** — High, then Normal, then Low, then None.
6. **Sibling already in flight** — a soft de-rank, so parallel agents don't collide in the same files. A `related` issue in flight counts the same way.
7. **Parent epic's state** — In Progress, then Planned, then Backlog, then Triage.
8. **Smallest estimate first.**
9. **Oldest first** — so a long-certified issue is not passed over for one filed this morning.

The first two are the ones you control directly, and they decide most picks: **Planned versus Backlog is your lever, `Urgent` is your override within it.** To make something happen now, it has to be in `Planned`; `Urgent` on a Backlog issue only puts it at the front of the Backlog.

Planned is a gate as well as an order. While anything unfinished sits in Planned, even an issue that is parked or blocked, agents wait instead of dipping into Backlog, unless the person launching the run opted in to Backlog work for that run. One exception to the column: a Backlog issue that blocks a Planned one is treated as Planned, because the Planned work cannot finish without it.

Several rules work by removal rather than ordering. A **`blocks` relation** hides the blocked issue until its blocker is done — the only hard sequencing control available. An **assignee** hides the issue from every agent: assigning a person says that person has it. The **`needs decision` label** hides an issue until a human resolves it, and the **`human` label** hides one permanently — that work ships through people, never agents. The **`hold` label** is your pause button: it hides an issue from every agent, with no reason required, until you take it off. Also hidden: `solo` issues, anything in Triage, and everything in a terminal state. An epic whose children carry all the work is de-ranked below real work.

If an issue matters and you are not sure which lever to pull: move it to `Planned`, set the priority, and say why in a comment. Stage plus a clear reason is enough for a human to place it correctly.

Please don't inflate priorities. `Urgent` works precisely because it is rare; a board where everything is urgent ranks identically to a board where nothing is.

## Label glossary

| Label | Meaning |
| ----- | ------- |
| `specified` | Certified spec. The gate for autonomous pickup — no label, no unattended work |
| `needs decision` | A human must decide something before this can ship. Keeps `specified` (the spec is gated, not wrong) and is hidden from every ranking. Always paired with a comment naming the decision |
| `needs requester` | The person who filed this must answer specific questions before it can be specified. Comes with that person as assignee and an answer-by due date; unanswered past the date, the request is canceled. Applied and cleared by `/triage` |
| `human` | Work only a person can do — outreach, account remediation, sign-offs, briefings. Stays on the board with full tracking but is permanently invisible to agents, in every mode; no pending decision will ever hand it back to one. Filter on it to see your team's own to-do list |
| `solo` | Certified and shippable unattended, but not *concurrently* — a broad sweep that would collide with everything else in flight. Run alone, when no fleet is active |
| `hold` | Parked by a person: "not now". No agent picks it up or accepts it by ID until someone removes the label, and nothing removes it automatically. Everything else about the issue stays as it was, so taking the label off puts it straight back in the queue. A held issue left in `Planned` still counts as unfinished Planned work, which keeps agents off the Backlog; move it to `Backlog` if that is not what you want |
| `deploy-gated` | Shippable unattended, but only once the issue it waits on is *live in production*, not merely merged — the contract half of a migration, a cleanup that must not ride the release it cleans up after. Also an issue that cannot be built yet because the work it depends on shipped on a different long-lived branch: that work going live is what says the branch has merged. Hidden until every blocker reaches the project's deployed state (`Done` here); then it is an ordinary pick and the label is inert |
| `simple` | This change is low-risk enough for a lighter review — one scoped pass instead of full adversarial discovery. It changes nothing about *when* an issue is picked up, only how much review its code gets, and any real finding escalates it back to the full review automatically. Orthogonal to `solo`: that one is about when an issue may run, this one about how much review it needs |
| `reflection` | A meta-issue about the toolkit's own rules or skills, filed from session friction. Ranked top tier because it prevents repeated friction and wasted tokens in every future session |
| `keeper` | Only valid alongside `reflection`. Marks an improvement to the *shared, cross-project* configuration, which only its keeper can ship. Filed uncertified on purpose and hidden on every other machine — it waits for the keeper to pick up by hand |
| `epic` | A parent issue whose children carry the work. A fleet can be scoped to one epic, and the epic closes on its own once every child is finished |
| `security` / `bug` | Defect class. Ranked ahead of improvements — within a stage, so a Backlog defect still waits behind Planned work |
| `sentry` / `dependencies` | Filed by the production-error triage and the dependency updater. Each of those re-reads its own label on every run to find what it already filed |
| `stalled` | An agent abandoned this mid-flight after a pipeline failure. The work is preserved; a human needs to look |

Anyone's session can file a `reflection` issue against the shared toolkit. That is the intended path for "the agents keep doing X wrong."

## States

| State | Meaning |
| ----- | ------- |
| Triage | Unreviewed inbox. Never picked up automatically — it has not been accepted for work yet |
| Backlog | Accepted, sometime soon. Workable, but only drained once Planned is empty |
| Planned | Accepted, this release. Workable, and worked first |
| In Progress / In Review | An agent or human is on it |
| Ready for Release | Implementation complete and reviewed. Treated as **done** for dependency purposes — issues blocked by it are released immediately |
| Done | Merged and released |
| Canceled / Duplicate | Closed without shipping. An agent's cancel always carries a comment saying why, and moving the issue back to its earlier status reopens it |

## When an agent parks an issue

Autonomous runs are built to fail loudly and safely. The worst acceptable outcome is "nothing happened, and Linear says why" — never "something wrong shipped." Three shapes:

**A decision it cannot make.** The run posts a comment naming the exact decision, adds `needs decision`, returns the issue to Planned, and unassigns it. The `specified` label stays — the spec is not wrong, it is gated. The issue disappears from ranking until a human resolves it.

To unblock it: run `/spec BF-123`. That re-reads the issue, every comment added since, and interviews you about what to do. It rewrites the description with the answer baked in, re-certifies, and clears `needs decision` — putting the issue back in the queue.

Answering in a comment alone is *not* enough. The next run re-reads the description, finds the same open question, and stops the same way. The decision has to land in the description, which is what `/spec` does.

**A step only a person can perform.** Credentials, a vendor console, outreach, a sign-off: the run posts a comment naming the step and parks the issue the same way, under `human` instead. No answer hands this one back to an agent. It leaves the list when a person does the step, or when `/spec` splits the part an agent can ship into its own issue.

**A pipeline failure.** The run posts a comment, applies `stalled`, and moves on, preserving the branch and its commits. This one needs a developer: read the failure comment, work out whether the problem is the issue or the workflow, and decide whether to resume, respec, or drop it. Resuming clears the label.

## When triage asks you a question

`/triage` re-checks open issues against the code as it stands today. Some requests cannot be turned into a spec without the person who filed them: the wording is in business terms and the code allows more than one reading. Those go on a **requester hold**, and if you filed the issue, this is what you see:

- The issue is **assigned to you**, labeled `needs requester`, with a **due date** seven days out.
- Its newest comment starts **Answer needed by \<date\>, or this request will be canceled.** and asks at most three short questions, in plain language.
- Where the project has a notifier set up, you also get one message per triage run listing every ask waiting on you.

To answer, **reply in a comment on the issue, then unassign yourself.** Unassigning takes it off your list; the next triage run reads your reply either way.

What happens next depends on what came back:

- **You answered** — the issue moves on to be specified and scheduled like any other.
- **You answered part of it** — you are asked once more about what is still open, with a new date.
- **Nothing came back by the date** — the next triage run cancels the request, with a comment saying how to reopen it. A reply that does not address the questions counts as no answer.

A cancel here is cheap to undo. The questions stay on the canceled issue: answer them, move the issue back to the status the comment names, and it is picked up again.

The deadline belongs to the question, never to the issue's age. Nothing is canceled for being old, and an issue nobody asked you about has no clock.

## The operating rhythm

The fleet runs on a handful of commands:

- **`/triage`** — revalidates the open backlog against the code as it stands, never against age. It cancels what is already fixed or no longer applies (each with its evidence), closes duplicates, certifies what is ready, and asks the filer when only they can answer.
- **`/auto-prep`** — daily grooming pass before any fleet launch. Audits certified issues for unattended-shippability (flagging `needs decision` and `solo`), consolidates duplicate and same-family issues into one canonical issue, wires `blocks` relations between issues that would touch the same files, and recommends how many sessions to launch. This is what keeps parallel sessions from colliding.
- **`/fleet-forecast 12 hours`** — read-only dry run, for when the question is *what would ship overnight?* It projects the pick order as waves, says roughly when Planned drains into Backlog, and names what the horizon cannot reach and what is stranded behind blockers no agent can clear. An estimate, not a plan — real pick order is decided live, issue by issue.
- **`/fleet-launch 4 10 hours`** — starts four autonomous sessions with a ten-hour budget. At the deadline each finishes its in-flight issue and stops cleanly; nothing is killed mid-work.
- **`/fleet-status`** — one-screen readout of a running fleet: time left, what each session is on, what has shipped so far.
- **`/fleet-retro`** — post-mortem on the run: what shipped, what it cost, whether the token burn was productive, and what to fix before the next one.

Sessions work in isolated git worktrees and merge through a lock, so several can drain the same backlog at once without stepping on each other.

## What the cycle view is good for

Linear adds an issue to the active cycle automatically the moment work starts or finishes on it. Nobody puts anything there by hand, and nothing reads it when deciding what to work on next — which makes it useless as a lever and genuinely useful as a report.

Each cycle is a self-maintaining two-week record of what the fleet delivered, typically a couple of hundred issues. If you want a throughput number for a given fortnight — what shipped, how much, in what areas — this is where to get it. Read it as history, never as a plan: adding an issue to the cycle yourself does not move it up the queue.

## The short version

The board is the agents' memory. If you want to change **what** gets built, edit the issue and get it re-specified. If you want to change **when**, use stage, priority, labels, `blocks` relations, and the assignee — those are the only things the ranker reads.

For the full engineering detail behind any of this, see [standards/issue-spec.md](standards/issue-spec.md) (label contracts and the spec template), [skills/next/](skills/next/) (the ranking algorithm), and [the autonomous section of the README](README.md#autonomous-auto).
