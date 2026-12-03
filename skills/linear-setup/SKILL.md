---
name: linear-setup
description: Bring a Linear team's statuses, labels and saved views to the house model (assets/model.json) — `check` for gaps, `apply` the missing pieces idempotently (deleting only views the model team dropped), `rename` Linear's `Todo` to `Planned`, wire `LINEAR_TEAM`/`LINEAR_CLI_PROFILE`, `export` when the model team changes. Use when the user says 'linear setup', 'set up Linear for this team', 'check the Linear config', 'bootstrap a Linear team', or invokes /linear-setup.
---

# Linear Setup

The Linear board is the control plane the skills read from, and they match on **exact names**: `/spec`, `/start`, and
`/auto` write the states `Planned` and `Ready for Release`; `next-candidates.sh` gates on `specified`, hides
`needs decision` / `human` / `solo` / `hold` / `keeper` / `deploy-gated`, and boosts `security` / `bug`; `/triage` keys its requester hold on `needs requester`; the saved views are how a stakeholder sees
the board without the fleet's own technical issues. A team missing any of it fails quietly. This skill makes a team match
the model in one converging pass instead of a hand-edited checklist.

**The model** is [assets/model.json](assets/model.json), exported from the model team `BF` (team name `Product`). It is
portable: the source team's id is stored as `${TEAM_ID}` and its name as `${TEAM_NAME}`, both substituted for the
target at check/apply time — so BF's `Product: Simple` becomes `Ops: Simple` on a team named `Ops`. The model covers:

| Kind | What is synced | Not synced (report only, or out of scope) |
| --- | --- | --- |
| Statuses | every workflow state (name, type, color, position, description), the team's triage toggle, its default issue state | extra states the target has (never deleted — `rename` or archive by hand); a state whose **type** differs (immutable — archive and re-run) |
| Labels | every workspace-level issue label (name, color, description, groups + parents); `required: true` marks the load-bearing ones | team-scoped labels (BF has none; a same-named one on the target is reported as a conflict) |
| Views | every **shared** Issue view about the team — owned by it, or workspace-level with a filter naming it — whose filter references only the team and label names; each with its shared display preferences (layout, grouping, ordering, shown fields) and whether the exporting user has it favorited. Applied as **workspace-level** shared views (a team-scoped match is moved there) and favorited for the authenticated user. A view BF drops is **retired** (`retired.views`) and deleted from every target | views filtering on assignees, projects, or other teams (workspace-specific ids — skipped at export); a target's own views the model never carried (reported `extra`, never deleted); personal/unshared views; workspace views whose filter does not name the team; Project views; per-user display preferences; id-bearing preference keys (hidden columns, column order, label-group grouping); favorite ordering |
| Team | `triageEnabled`, `defaultIssueState` | cycles, estimates, templates, members, auto-archive |

All logic lives in [scripts/linear-setup.sh](scripts/linear-setup.sh) (the diff itself in [scripts/plan.jq](scripts/plan.jq)); this
skill dispatches to it and narrates. Every mutation is raw GraphQL through `linear-cli api mutate` — the dedicated
`views create` / `labels create` commands cannot carry `filterData`, icons, or descriptions, and there is no
`statuses create` at all.

## Arguments

`/linear-setup [check | apply | rename FROM TO | export] [TEAM] [--profile P]`

- **(none)** or `check` — read-only diff of the team against the model. Default.
- `apply` — create/update the gaps, delete retired views, then re-check. Converges: a second run plans zero mutations.
- `rename FROM TO` — rename one workflow state. Made for Linear's default `Todo` → `Planned`.
- `export` — refresh the model from a live team. Only meaningful against the model team (see *Refreshing the model*).

`TEAM` defaults to `LINEAR_TEAM`; `--profile` selects a `linear-cli` workspace profile and defaults to linear-cli's own
selection (`LINEAR_CLI_PROFILE`, then the config's `current`).

## Workflow

1. **Resolve the target.** Team key from the argument or `LINEAR_TEAM`; profile from the project's
   `.claude/settings.local.json` (`env.LINEAR_CLI_PROFILE`) when the project is not in the default workspace. Confirm
   the key reaches the right workspace before anything else:

   ```bash
   linear-cli --profile <P> whoami -o json | jq -c '{name, email, admin, url}'
   ```

   `Account disabled` (HTTP 400, `FORBIDDEN`) means the stored key belongs to a suspended account, not a CLI fault —
   the user mints a new personal API key while logged into **that** workspace, then
   `linear-cli --profile <P> auth login --key <key>`. Stop here until it answers; nothing below can run.

2. **Check.** Run it and show the table verbatim — every row is `KIND op [*] name — detail`, `*` marking a load-bearing
   item:

   ```bash
   ~/.claude/skills/linear-setup/scripts/linear-setup.sh check --team <KEY> --profile <P>
   ```

   Exit 0 is converged; 1 means gaps; 2 is an error. Read the **header line** — it prints the workspace the API actually
   answered for and the user whose favorites are being checked (`favorites for <email>`; favorites are per user, so a
   teammate running the same check sees their own `FAVORITE` gaps). On a triage-off team expect both `TEAM update triageEnabled` and `STATE create Triage`: apply flips
   the toggle first and Linear mints the state, so the create resolves to an update on the re-plan.

3. **Resolve what apply will not do for you**, before applying:
   - `STATE extra Todo` on a fresh team → `rename --team <KEY> Todo Planned` first. Applying first creates `Planned`
     beside `Todo`, and then `Todo` has to be archived by hand in Linear with any issues moved.
   - `conflict` rows — a state whose type differs, a team-scoped label with a model name — are fixed in the Linear UI;
     the detail column says how. Apply proceeds around them and exits 1 until they are gone.
   - `VIEW delete` rows are shared views the model has retired: BF no longer has them, so apply deletes them for
     everyone in the workspace, favorites included.
   - `extra` rows are informational and never deleted: a state, a label or a view the model never carried, a personal
     view under a retired name, and duplicate-named views (flagged with their owner).

4. **Confirm the header's workspace/team with the user, naming any `VIEW delete` rows, then apply** (`--dry-run` shows
   the plan and runs nothing). Applying BF's model to the wrong workspace is noisy — labels and views appear for
   everyone there — and its deletes are not undone by re-running.

   ```bash
   ~/.claude/skills/linear-setup/scripts/linear-setup.sh apply --team <KEY> --profile <P>
   ```

   It re-snapshots between phases (triage → states → default state → label groups → labels + views, retired views
   deleted last → favorites), prints each
   mutation, clears linear-cli's statuses cache (linear skill gotcha #23: a state minted seconds ago is otherwise
   invisible to `mark-ready-for-release.sh` and friends), and ends with the post-apply table. Exit 0 = converged.

5. **Wire the project.** In the project repo, `.claude/settings.json` sets `env.LINEAR_TEAM` to the key (committed —
   every team-resolving skill reads it). If the workspace is not the machine's default profile, `.claude/settings.local.json`
   sets `env.LINEAR_CLI_PROFILE` to the profile name (gitignored, machine-local; an unknown profile fails closed rather
   than falling back to the default workspace). Add a one-line note to the project's `CLAUDE.md` naming the workspace
   and the profile variable.

6. **Report**: the final table, what was created, what remains manual (extras, conflicts), and the wiring written.

## Refreshing the model

BF is the model. When its statuses, labels, or views change deliberately, re-export **from BF** and review the diff —
the check against BF itself doubles as a drift detector (the header says `this team IS the model's source`):

```bash
~/.claude/skills/linear-setup/scripts/linear-setup.sh export --team BF --profile <model workspace's profile>
git -C ~/.claude diff -- skills/linear-setup/assets/model.json
```

Export rules: shared Issue views about the team only — owned by it, or workspace-level with a filter naming it (the
base `${TEAM_NAME}` board is the latter) — each with its shared display preferences and a `favorite` flag saying whether
the exporting user had it favorited; a view whose filter still contains any UUID after the team-id
substitution is skipped and listed under `skipped.views` with its reason; two views sharing a name keep the oldest;
labels are the workspace-level set with `required` stamped from the roster in the script (`REQUIRED_LABELS` — the
names `linear-for-stakeholders.md` says never to rename, plus `epic`). Team-name substitution is a literal replace of
the source team's name in view names and descriptions (skipped for names under three characters), so a team whose name
is an ordinary word will see that word templated wherever it appears in a view description. Commit the refreshed model
through the keeper flow like any other `~/.claude` change; other machines pick it up on `/update`.

Retirement: export reads the previous model (`--model`, the asset by default, so an `--out` export to a scratch path
computes the same list) and, when it came from the same source team, writes `retired.views`: every view name that model
carried or had already retired that BF no longer has as a shared view at all. A view still on BF but skipped as
unportable is not retired, and a view BF brings back leaves the list. The list is what lets apply tell a view BF dropped
from one a target team made for itself, so it must only ever come from export; a hand-edited model has no history to
retire from, and the export after it retires whatever the hand edit added that BF lacks.

## Gotchas

- **Order matters once: rename before apply.** Everything else converges in any order.
- **Triage may need a paid plan.** If `teamUpdate {triageEnabled}` is refused, the `Triage` state cannot exist either;
  apply reports the error and stops — tell the user, do not retry.
- **Every model view is a workspace-level view.** A team-scoped view carrying a model name is `scope` drift, and apply
  moves it — `customViewUpdate` with `teamId: null`. That puts the base `${TEAM_NAME}` board and the label views in
  everyone's workspace Views, not under one team.
- **A preferences write replaces the whole object.** A `viewPreferencesUpdate` carrying only `layout` nulls
  `showTriageIssues`. The script always sends the full model object; the check compares only the
  keys the model names, so a key Linear adds on its own is not drift.
- **Favorites are per user.** Apply favorites for whoever the profile's API key belongs to — the header names them.
  Nothing un-favorites, and sidebar order is not managed.
- **View match is by exact substituted name.** Renaming a view on a target makes the model re-create it under the model
  name and flag the renamed one as `extra`; rename it back or delete the extra. Renaming a view on BF retires the old
  name at the next export, so apply deletes the old-named view on every target and creates the new one.
- **`filterData` is stored verbatim** (byte-identical round-trip, measured), so a `filterData` drift row is a real
  difference, not API normalization. The one exception: Linear stamps a `timezone` (the API user's) onto a
  relative-date comparator such as `createdAt gte -P1D` written through the API, which a UI-made view on BF lacks; the
  check ignores a `timezone` the model does not name.
- **A state's position is checked as its order within its type, never as a number.** Linear can renumber positions on an
  API write (a model's `2.5` and `3` read back as `0` and `1000`), so a team in the model's order is converged whatever its
  numbers; a type whose order differs gets every one of its states re-sent with the model's position.
- **This is provisioning, not migration.** It never moves issues, deletes a state or a label, or touches members,
  cycles, or templates; its one deletion is a retired view. A team that already has issues in `Todo` needs the `rename`, not a new `Planned`.
- **Tests**: `scripts/linear-setup.test.sh` runs the script against a stateful `linear-cli` shim and is wired into
  `~/.claude`'s `pnpm test`; run it after editing the script or `plan.jq`.
