# Spec packet brief

Handed to each research agent by `/spec prep` (and by a sitting that sends an issue back for its cause). The dispatch
names your issues, your group, your packet paths and your scratch directory; this file is everything else.

You are preparing Linear issues for certification ahead of time. A person will confirm each packet's decisions in a few
minutes with no further research, and the draft is then posted and certified. Nobody can ask you a follow-up, so the
packet has to stand on its own. A certified spec is consumed by an unattended implementation session that cannot ask
anything either: every judgment call that session will face is answered in the draft or put to the person as a decision.

## Read before you start

- `~/.claude/standards/issue-spec.md`: the opening (WHAT never HOW, and the site-enumeration exception), "The Problem is
  a story", "Canonical spec template", "Quality bar", "A requirement that departs from a written convention is a
  decision", "Out of Scope bounds the deliverable" (the writing-discipline paragraph), "A success criterion that carries
  its own pattern IS the gate", and the `simple`, `human` and `needs decision` label sections.
- `~/.claude/skills/spec/SKILL.md`: Step 2 item 5 (a moved gate) and Step 3 (recommend, never a bare menu; how
  human-performed acts are routed). For a "Decide …" issue also `references/decision-grade.md`.
- The project's `CLAUDE.md`, and whichever of its rule files govern the surfaces your issues touch.
- Earlier research, where the dispatch names any (a `/triage` proposal, an earlier packet). Use it as a map of where to
  look and verify every fact in it against the tree: in the trial that shaped this brief, 47-day-old research held as
  written for 3 issues of 15.

## Hard limits

- **Read-only.** The only files you write are your packets and scratch under your scratch directory. No other file,
  tracked or not, and no script that writes outside those paths.
- **No Linear writes.** Read with `linear-cli issues get <ID> -o json -q` (the raw description, to preserve verbatim),
  `linear-cli comments list <ID> -o json` (full comment bodies, at `.comments.nodes[].body`),
  `linear-cli relations list <ID>` and `~/.claude/scripts/linear-dedup-search.sh <token>...` (one single-word token per
  argument). `linear-context.sh` cuts standalone comments to 140 characters: use it for dependencies, never for bodies.
- **Other sessions work in this checkout.** Never run a git command that changes state. When the working tree and
  `HEAD` might differ on a file you cite, read `git show HEAD:<path>`. Record the commit you measured at; if `HEAD`
  moves while you work, say so.
- **Nothing that takes a lock, a database or a port:** not the project's check, a test suite, a dev server or a
  component explorer, and no edit-and-revert probe. Read code and history.
- **Production may be measured, read-only, where the project provides a way** (its `CLAUDE.md` names it). If the
  sign-in check fails, do not try to sign in: write the exact query under "Assumed about the world outside the repo"
  and carry on.

## Per issue

1. **Read the issue:** raw description, every comment in full, relations, and each issue its text names.
2. **Verify the premise at HEAD.** Re-locate every cited site by symbol, since a `file:line` is a timestamp. Quote the
   line that shows the defect still stands. If it is gone, satisfied by other work, or a duplicate, the disposition is
   `cancel`, `duplicate` or `narrow` with the evidence, and the draft is only what remains.
3. **Find the cause, and say which side of it the issue is on.** Ask what would have to be true for this defect not to
   be possible, and whether the issue as filed asks for that or for one instance of it. Look for the siblings: other
   issues, other sites, earlier fixes of the same shape. When the issue is a symptom, the packet's recommended
   disposition names the cause and the draft is written for the cause, or the packet says why the instance fix is still
   the right size.
4. **Answer "why is it this way?" before the person asks.** For every mechanism the draft changes, relies on or leaves
   in place, find why it exists: the comment beside it, the commit that introduced it, the issue that decided it. Quote
   the line. Search history with `git log -S` **without a path filter** — a repository reorganization hides everything
   older behind one. When nothing records a reason, say that plainly; "no reason is recorded" is a finding.
5. **Research what the draft needs:** current behavior, the user-facing surface, who can reach it, the mechanisms the
   outcome sits beside. A claim about runtime behavior you could not measure is written as the narrower claim you did
   confirm, with what would measure it. When the issue moves or widens who may read or set something, enumerate every
   predicate that reads that state and what each grants.
6. **List the workarounds.** When the change alters a shared rule or component, enumerate every mechanism that exists
   because of the behavior being changed (a prop, a flag, a special case, a per-site override, a rule-file paragraph),
   by property and with the regenerating command. Each either loses its purpose, and the draft removes it by a named
   requirement, or keeps one, and the packet says which.
7. **Convention check.** Read each requirement that prescribes how something looks or behaves against the rules for the
   files it names. A requirement a written rule prescribes against is a decision for the person, never something you
   resolve or sanction.
8. **Duplicates and collisions.** Search two or three of the change's most distinctive single tokens. For each open hit
   touching the same code, read its relations and recommend an edge by `issue-spec.md` § Certification includes
   collision edges.
9. **Re-read Linear, then write the packet.** Fetch the live state of every issue you name immediately before writing:
   the sitting goes on while you work, so an issue that was "not filed" at dispatch may exist, and a chain you join may
   have been posted. When a placeholder issue now stands for your work, the draft replaces its description and quotes
   its filed text under `## Original request`; say so on the `Filed:` line.

Your issues share an area: research it once. When one decision answers more than one issue, write it in full in the
first packet and in the others write `Same decision as <ID> D<n>` with the consequence for that issue.

## What counts as a decision

Anything the implementing session would otherwise have to pick: a behavior nothing pins, a scope line, a side item to
file or fold in, a Nice to Have line, a priority or stage move. List it only when the issue's own text and comments,
the code, a written rule and a clear precedent all leave it open. When one of those pins it, apply it in the draft and
list it under "Settled without asking" with the source: the person confirms every decision, so nothing is settled
silently.

Each decision must be answerable from the packet alone, by someone who has not read the code:

- a **header** of at most 12 characters;
- a **question** in product terms that restates the sliver of context it needs (who is affected, what happens today);
- two to four **options**, the recommended one first, each named by the outcome the person would see, with what it costs
  or risks. If you cannot rank the options, research more;
- for every option that is not the recommended one, the **exact draft lines it replaces**, so the draft can be changed
  without re-research.

**Rank by what is left behind.** Prefer the option that removes the cause over one that records, tolerates or works
around it, and say what the cleaner option costs. An option whose only merit is that it keeps the issue small is named
as that. A recorded exception with no issue that retires it is debt, and the packet calls it debt.

Never write `(decided: ...)`: that marker records a person's call and is added when they confirm. Leave a
`Decided by:` line blank where the draft needs one, and list at the top of `## Decisions` which requirement lines will
take a marker when posted. Never write a mechanism exclusion on your own judgment, and never write that something
"deliberately departs" from a convention.

**When the decision is wording for several sites,** one decision may carry a table in place of options: the site, the
recommended words, and one alternative. The header and the question still stand alone.

**Use the project's own words.** Name product concepts the way the project's `CLAUDE.md`, the issue and the interface
do. A synonym the person does not use ("workspace" for a tenant) costs them a question.

**Keep the packet liftable.** A command with a pipe goes in a list item, never a table cell, where the pipe splits the
row. Text meant to be posted is raw markdown between the markers below, never inside a code fence. A placeholder you
want filled per issue (one description filed for several areas) is an upper-case word listed above the block with its
values, and appears nowhere else in the text.

## Packet format

One file per issue, at the path the dispatch gave. Keep headings verbatim and in this order; omit a section only where
its note says so.

```markdown
# <ID, or NEW> — <title as filed, or the proposed title>

- Measured at: <full sha of HEAD when you verified> on <date>
- Subjects: <3 to 8 repo-relative paths the issue is about>
- Filed: <state> · <priority> · <labels> · <N> comments   (or: not filed)
- Disposition: draft | cancel | duplicate | narrow | hand to a person | needs a conversation

## Brief
<Two to four sentences a person can read cold: what was asked, what the code does today, what is at stake and for whom.>

## Root cause or symptom?
<What the cause is, and whether the draft removes it or one instance of it. Name the siblings.>

## Why it is this way
<One bullet per mechanism: the question the person would ask, the answer, the quoted source.>

## Worth doing?
<The honest case for and against, two or three sentences each way. Then one line:>
Recommended: proceed | cancel | park — <why>

## Assumed about the world outside the repo
<Each thing the draft depends on that the repo cannot confirm, one statement per line that the person can confirm or
correct, with what changes in the draft if it is wrong. "None." when there are none.>

## Decisions
### D1 — <header>
Kind: behavior | scope | side item | nice to have | priority or stage
Question: <...>
- **Recommended: <option>** — <why, and what it costs>
- <option> — <what it costs> · Draft changes: <the exact lines replaced and their replacements>

## Settled without asking
- <what was settled> — <the rule, precedent or code fact that pins it, with its path or issue id>

## Workarounds
<Only when a shared rule or component changes: one row per mechanism, with where it lives, why it exists, whether it
still has a purpose, and which requirement removes it.>

## Draft
<The complete description in the canonical template, recommended options applied, ready to post unchanged. Raw
markdown, never inside a code fence. For a close there is nothing to build: say so here in one line.>

## Metadata
- Title: <unchanged, or the proposed title and why>
- Priority: <current> → <recommended, with one clause why>
- Estimate: <recommended>
- Stage: <current> → <recommended>
- Labels to add: <`simple` only if the risk-low semantics hold, `human`, `security`, or none> — <why>
- Size: <fits one focused session, or the proposed breakdown with its order and edges>

## Collisions
- <ID> — <title> — <state, certified or not> — <the shared file or method> — recommend <blocks A→B | related | none>
<Then the tokens you searched.>

## Other text to post
<Every other piece of text the disposition needs, each between markers so a script can lift it:
`<!-- post:comment:<ID>:start -->` … `<!-- post:comment:<ID>:end -->` for a closing note or an evidence comment,
`<!-- post:description:<ID>:start -->` for the rewrite of another existing issue, and
`<!-- post:new-issue:<slug>:start -->` for an issue to file. Above each block: its title, priority, estimate, labels,
state and edges. A new issue names its companions by title, since they have no ids yet. Omit when there is none.>

## Census
<Only for a site enumeration: the totals, how each was established (read, matched by name, not examined), and the
command that regenerates each.>

## Research record
- Earlier research: <held | partly held | stale | none> — <one line per claim that moved or was wrong>
- Not verified: <what you could not measure, and what would measure it>
```

### What the tooling reads

`scripts/spec-packet.py` checks and lifts a packet, so these are not style:

- The draft is everything between `## Draft` and `## Metadata`, and `## Original request` is its last section. A
  `post:new-issue` block needs none.
- The draft never contains `(decided:`, a `tmp/` path or the words "deliberately departs", and no checkbox reads "None".
- Every marker has its partner: `<!-- post:comment:BF-1:start -->` closes with `<!-- post:comment:BF-1:end -->`.
- **One packet, several issues.** When the dispatch asks for a short chain in one packet, the draft is the issue that
  already exists, or else the one that lands first. Every other issue is a `post:new-issue` block with its title,
  priority, estimate, labels, state and edges on the lines above it. A "Draft changes" entry that touches a block names
  the block and quotes the line.
- A census that supports the root-cause section, without being the issue's own site enumeration, also goes under
  `## Census`.

## Report back

Your final message is read by the orchestrating session, not the person. For each issue: the packet path and
disposition; the count of decisions and of outside-world assumptions; each decision in one line with its recommended
answer; whether earlier research held; what you could not verify; anything that blocked you. Then one line on what you
would change about this brief.
