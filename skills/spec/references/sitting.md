# The sitting

The attended half of `/spec` when packets were prepared ahead (`/spec prep`, then `/spec sit`). The person confirms each
packet's decisions; you present, ask, and write to Linear. Measured over the trial that shaped this file: about 5
attended minutes an issue against about 18 for an interview that researches while the person waits, with 51 of 53
answers the recommended option. The cost of that speed is that a packet aimed at the wrong altitude is confirmed just
as quickly, so the work here is making the premise visible before the first question.

## Per issue

Go family by family, so a decision several issues share is asked once.

1. **Live state and claim.** `linear-cli issues get <ID> -o json --no-cache` for state, priority, labels and assignee;
   claim as Step 2 of the skill does. An issue assigned to someone else is presented and never claimed.
2. **Check the packet, then read all of it.** `scripts/spec-packet.py check <packet>`. Spot-check the two or three facts
   the recommendation leans on with a grep or one production query: a packet reports what it did not read, and a
   recommendation that rests on an unread decision is yours to close before the person meets it.
3. **Present in chat, in this order.** The person answers from this, never from a Linear tab:
   - `<ID> — <title>` and where it sits in the batch;
   - **Brief**;
   - **Root cause or symptom?** with the siblings named, and the "why is it this way" answers that bear on it;
   - **For** and **Against**;
   - **Assumes about the world outside the repo**, each as a statement they can correct;
   - **Settled without asking**;
   - the **draft**: Desired Outcome in full, Must Have and Nice to Have, Success Criteria condensed, Out of Scope;
   - **Metadata**, and links to the packet and the extracted draft.
   Your recommendation may differ from the packet's. Say so above the dialog, with the reason.
4. **Ask.** One AskUserQuestion of at most four questions; a second when the packet holds more, and for any question
   that only arises under an earlier answer.
   - The first question is always whether to do it at all, joined with priority: proceed at the recommended priority,
     proceed at the other, cancel, park. Where the premise itself is in doubt, one option names the other premise.
   - Then the packet's decisions in order, the recommended option first, every other option carrying its cost.
   - Each question stands alone: the person may see only the dialog.
   - A Nice to Have line is always asked. So is a hold.
5. **The answers are the signoff** for what was shown. Anything they did not see is shown before it is certified: a
   companion issue's description, a Problem paragraph you rewrote, a recommendation you changed after their answer.
6. **Apply** (below), then say in one line what was written.

## When the person stops a dialog to ask something

It is almost always "why is this allowed at all?" or "isn't there a cleaner way?", and it is the most valuable thing
that happens in a sitting. Seven of the trial's fifteen issues drew one.

- **Answer it, measured.** Read the code and its history, quote the line or the commit, and measure production where the
  answer turns on what it holds. Lead with the direct answer, then what it does to the issue, then your recommendation.
  If you recommended the weaker option, say why you did and that the reason was weak.
- **Re-ask as one question** framed by what you found, with the cause-level option first when the evidence supports it.
- **If the issue turns out to be a symptom:** release the claim, write nothing to it, dispatch a packet for the cause in
  the background (`references/packet-brief.md`, with what the conversation established and the person's words), and go
  on to the next issue. Bring the new packet into the sitting when it returns. Expect about one issue in three to do
  this; a packet for a cause costs roughly three times a first-round packet.
- **If the answer belongs to a colleague:** post a comment written for that colleague (the conflict, the options, what
  was measured and what was not, so they do not redo the research), assign the issue to them, and leave it uncertified.

## Applying

Extract first: `scripts/spec-packet.py extract <packet>` writes the unwrapped draft and every marked block under
`tmp/spec-prep/post/`. Then edit the extracted files, never the packet:

- apply the "Draft changes" of every non-recommended answer, exactly as the packet lists them;
- mark each line that carries a decision `(decided: <name>, <date> — <what>)`, and fill a `Decided by:` line;
- replace a companion's title with its id once it exists.

| Disposition | Writes, in order |
| --- | --- |
| Certify | `scripts/spec-apply.sh` — it refuses when the live description no longer matches the packet's original, then posts the description, metadata and state, certifies, wires edges, comments and releases the claim |
| Rewrite another issue in place | the same script with `--title`; the original text stays under `## Original request` |
| Cancel | the evidence comment, then `~/.claude/scripts/linear-set-state.sh Canceled <ID>`. Work satisfied under another issue's id is a cancel, not a ship-close; the comment says how to reopen |
| New issue | `~/.claude/scripts/linear-create-child.sh` with parent `-`, companions first so their ids exist, then descriptions, edges, and `specified` last. A filing that waits on a person takes `needs decision` at create |
| Hand to a person | the summary comment, then `linear-cli issues assign <ID> <user>` |

**When one decision becomes a chain of issues** (a shared rule changed once, with the sweeps and removals around it):

1. Show every issue in the chain before filing any: its title, its Desired Outcome, its Must Have lines, and where it
   lands in the order. Then ask one question: file the chain as shown, file it uncertified, or hold.
2. Create every new issue first, so each has an id, and fill the ids into the descriptions that named a sibling by title.
3. Certify issue by issue, passing each issue's blockers from the blocked side (`--blocked-by`), so an edge is created
   once and always ahead of that issue's label.
4. A companion whose own packet is still being prepared gets a placeholder issue now (Problem, Evidence, Desired
   Outcome, and a Status line saying its specification is being prepared), so the certified descriptions can name it.
   It stays uncertified until its packet is confirmed in the same sitting; if the sitting ends first, it takes
   `needs decision`.

Rules that came out of getting them wrong:

- **A companion is a top-level issue with a `blocks` edge, never a sub-issue.** The ranking de-ranks a parent whose only
  child is blocked, which would bury the issue that has to ship first.
- **Never make an issue pickable before its blocker edge exists.** Create, wire, then certify.
- **A follow-up that starts after its blocker ships needs a Problem that is true then**, not the one copied from the
  issue it was split from.
- **Write nothing for an issue the person redirects or parks**, and release its claim.
- **Correct what you posted.** When a later measurement contradicts a comment you posted earlier in the sitting, say so
  on the issue.

## Ending

Report what was certified, canceled, filed, handed over and left waiting, each with its id, and what is still being
prepared. The claims are all released; an issue still assigned to you is a defect in the run.
