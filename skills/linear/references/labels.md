# Labels

Read this before any label read or write. What each label means and who applies it is
[standards/issue-spec.md](../../../standards/issue-spec.md) (`specified`, `needs decision`, `human`, `solo`,
`deploy-gated`, `hold`, `simple`, `keeper`, and § An agent filing never lands unrouted). The flag shape on `issues create`
(`-l` once per label, never comma-joined) is [create.md](create.md) gotcha #21.

## Gotcha 7 — labels are typed, can be team-scoped, and `-l` REPLACES

- **Typed.** `labels list` and `labels create` default to `--type project`; pass `-t issue` for issue labels (a project
  label cannot be attached to an issue; probe with `linear-cli labels list -t issue -o json`).
- **`-l` replaces.** `issues update -l` sets the entire label set (there is no add/remove subcommand), so it is never
  used on an existing issue. To add one label use `~/.claude/scripts/linear-add-label.sh <ID> <label>`; to remove one,
  `linear-remove-label.sh <ID> <label>`. Each sends Linear's single-label mutation (`issueAddLabel`,
  `issueRemoveLabel`) and never a set (gotcha #17). `issues list -l <name>` filters by label name.
- **Team-scoped.** Issue labels can be team-scoped: attaching one to an issue in another team fails with GraphQL
  `labelIds for incorrect team`, and `labels create` has no `--team` flag, so it provisions workspace-level labels only
  (team-scoped ones are created in the Linear UI). The `specified` certification label is deliberately workspace-level
  so it attaches across all teams; `scripts/linear-file-improvement.sh` keeps a best-effort attach (exit 2 + WARN) for
  the day a conflicting team-scoped label appears.
- **Never minted by a helper.** `linear-add-label.sh` and `linear-create-child.sh` heal a near-miss name to the existing
  label after normalization (case, space/`-`/`_`; multi-word names keep their spacing) and refuse a label that does not
  exist (exit 2) rather than creating it — a freehand `needsdecision` once minted a permanent near-miss that leaked its
  issue past the `needs decision` park gate, and a reply token passed as a label once minted one that fourteen filings
  then carried unrouted. An ambiguous near-miss (several labels normalize to the request) also exits 2. New labels are
  a `/linear-setup` decision.

## Gotcha 17 — label reads lag behind writes; the helpers confirm from the write's own answer

Label reads are eventually consistent and flap in both directions across reads seconds apart (observed: `specified`
alone, then both labels, then `specified` alone, then both, over ~20s, for a write that had landed on the first
attempt). An `issues get` right after a label write therefore proves nothing either way, and a label set rebuilt from
one can drop a label another actor just added.

**The helpers never read the issue.** `linear-add-label.sh` and `linear-remove-label.sh` resolve the label's id from
the workspace list and send Linear's single-label mutation, whose answer carries the issue's resulting label set; that
answer is the confirmation. Measured 2026-11-30: an add issued right after another answered with both labels, an add
of a label already on the issue answered success with the set unchanged, and a remove of a label the issue does not
carry answered `Label not on issue`, which the remove helper reads as done. Until then each helper read the set,
re-sent it whole and re-read to check: a landed write exited 2 on a lagging re-read (2 of 10 removals in one session),
and a stale first read could re-send a set missing a label.

**Exit 2 names its case on stderr by its leading words, and re-running the helper is safe in each**, because the write
adds or removes one label and touches no other:

- `could not attach` (add only): no issue label by that name exists. The message carries the create command; labels
  are never minted by the helper (gotcha #7).
- `write failed`: `linear-cli`'s mutation failed, and its own error line is quoted (`Entity not found: Issue` for an
  unknown issue). The label exists, so do not create it.
- `could not confirm`: the mutation exited 0 but its answer does not show the change. Re-run and the answer settles
  it.

**This is not gotcha #8** ([states.md](states.md)), and #8's remedy does not transfer. There the write did not take
and a `--no-cache` re-check plus raw-mutation fallback is right; here the write took and the read is what lies.
`--no-cache` cannot help: `linear-cli`'s cache stores only teams, statuses, projects, users, labels and views
(`linear-cli cache status`; on disk `~/Library/Application Support/linear-cli/cache/`) — there is no issue cache, so
the staleness is server-side and re-reading settles nothing.

**Check a label through whatever consumes it.** For the pickup gates that is `~/.claude/scripts/next-candidates.sh`,
which re-fetches every issue per invocation and answers the question that matters — is the label *effective* — rather
than whether a string is present on one read. It hard-hides `needs decision`, `solo`, `hold` and `keeper`, each with a
trailing hidden-count note, so a count moving plus the issue leaving the ranking is the proof; `specified` has no hidden count
and is checked by ranking membership under `--label specified`. (It also gates ordering, not visibility, on
`specified`+`reflection` together for tier 0 and on `security`/`bug` for class rank.) Counts are computed client-side
by `jq` from that fresh fetch — the value is the consumer's semantics, not a fresher read path.

**Helper writes to one issue do not race each other; a bare `-l` still does.** Each helper sends one label and no set,
so two in flight have nothing of each other's to overwrite. Measured 2026-11-30: seven batches of two adds and two
removes issued in parallel on one issue, every write landed and a fifth label no batch touched stayed on. The earlier
whole-set helpers lost writes on the same shape (add `specified`, remove `needs decision`, remove `bug` and add
`simple` in parallel all exited 0 and left `bug, needs decision, simple`), and `issues update -l` on an existing issue
still replaces the set with whatever it is given.
