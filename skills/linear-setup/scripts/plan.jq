# Diff a live team snapshot (stdin) against the portable model ($model[0]) and emit the action list
# linear-setup.sh executes. Pure: no side effects, deterministic order (team → states → labels → views → favorites).
#
# Inputs:  --slurpfile model <model.json>   --arg team_id <uuid>   --arg team_name <name>
# Output:  array of {kind, op, name, ...}
#   op: ok | create | update | delete | conflict | extra
#   create/update carry `input` (the GraphQL input object, placeholders already substituted);
#   update and delete also carry `id`; delete is emitted only for a shared view the model lists under `retired.views`;
#   conflict/extra carry `detail` and are never executed.
#   view actions also carry `prefs` (the shared display preferences to write) and, on update, `drift` + `prefsId`.

def lc: ascii_downcase;
def norm: (. // "");
def normcolor: (. // "" | lc);
def sub_ph: gsub("\\$\\{TEAM_ID\\}"; $team_id) | gsub("\\$\\{TEAM_NAME\\}"; $team_name);
def sub_json: tojson | sub_ph | fromjson;
def sorted: walk(if type == "object" then to_entries | sort_by(.key) | from_entries else . end);
def same_json(a; b): (a | sorted | tojson) == (b | sorted | tojson);
# Linear stamps a `timezone` onto a relative-date comparator written through the API (measured 2026-12-03 on bfpnext:
# `{"createdAt":{"gte":"-P1D"}}` read back with `"timezone":"America/Chicago"`; BF's UI-made copy has none), so a
# `timezone` the model does not name at the same place is not drift — re-sending the filter would only be re-stamped.
def drop_added_tz($m):
  if type == "object" and ($m | type) == "object" then
    with_entries(select(.key != "timezone" or ($m | has("timezone"))) | .key as $k | .value |= drop_added_tz($m[$k]))
  elif type == "array" and ($m | type) == "array" then
    [ range(0; length) as $i | .[$i] | drop_added_tz($m[$i]) ]
  else . end;

$model[0] as $m | . as $t |

# ---- team: triage must be on before a `triage`-type state can exist ----
( if ($m.team.triageEnabled == true) and ($t.team.triageEnabled != true)
  then [{kind: "team", op: "update", name: "triageEnabled", detail: "false → true", input: {triageEnabled: true}}]
  else [] end ) as $team_triage |

# ---- states: match by case-insensitive name ----
# Linear can renumber state positions on an API write (measured 2026-12-03: Ready for Release sent 2.5 beside Done at 3
# read back as 0 and 1000, and re-sending both read back the same), so a position is never compared as a number. What Linear
# displays is the order within a type, compared here among the states both sides carry; when a type's order differs,
# every paired state of that type is sent its model position, so one pass sets the whole order instead of placing one
# state against numbers Linear has already rewritten. An update for other drift sends no position for the same reason.
( [ $m.states[] | . as $s
    | ([$t.team.states[] | select((.name | lc) == ($s.name | lc))] | first) as $cur
    | select($cur != null and $cur.type == $s.type)
    | {name: ($s.name | lc), type: $s.type, mpos: $s.position, tpos: $cur.position} ] ) as $paired |
( [ $paired | group_by(.type)[]
    | select((sort_by(.mpos, .name) | map(.name)) != (sort_by(.tpos, .name) | map(.name)))
    | .[0].type ] ) as $reordered_types |
( [ $m.states[] | . as $s
    | ([$t.team.states[] | select((.name | lc) == ($s.name | lc))] | first) as $cur
    | if $cur == null then
        {kind: "state", op: "create", name: $s.name, required: ($s.required // false),
         input: {name: $s.name, type: $s.type, color: $s.color, position: $s.position, description: ($s.description // null)}}
      elif $cur.type != $s.type then
        {kind: "state", op: "conflict", name: $s.name,
         detail: "type is \($cur.type), model wants \($s.type) — type is immutable; archive the state in Linear and re-run"}
      else
        ( [ (if ($cur.color | normcolor) != ($s.color | normcolor) then "color" else empty end),
            (if ($cur.description | norm) != ($s.description | norm) then "description" else empty end),
            (if any($reordered_types[]; . == $s.type) then "position" else empty end) ] ) as $drift
        | if ($drift | length) > 0 then
            {kind: "state", op: "update", id: $cur.id, name: $s.name, required: ($s.required // false), detail: ($drift | join(",")),
             input: ({color: $s.color, description: ($s.description // "")}
                     + (if any($drift[]; . == "position") then {position: $s.position} else {} end))}
          else {kind: "state", op: "ok", name: $s.name, required: ($s.required // false)} end
      end ] ) as $states |
( [ $t.team.states[] | . as $cur
    | select(any($m.states[]; (.name | lc) == ($cur.name | lc)) | not)
    | {kind: "state", op: "extra", name: $cur.name, detail: "type \($cur.type) — not in the model (left as is; `rename` it if it is a misnamed model state)"} ] ) as $extra_states |

# ---- team default state: by name, resolved to an id at execution time (states may have just been created) ----
( if ($m.team.defaultIssueState != null) and ((($t.team.defaultIssueState.name // "") | lc) != ($m.team.defaultIssueState | lc))
  then [{kind: "team", op: "update", name: "defaultIssueState", detail: "\($t.team.defaultIssueState.name // "none") → \($m.team.defaultIssueState)",
         input: {defaultIssueStateName: $m.team.defaultIssueState}}]
  else [] end ) as $team_default |

# ---- labels: the model carries WORKSPACE labels; a same-named team-scoped label in the target is a conflict ----
( [ $m.labels[] | . as $l
    | ([$t.labels[] | select(.team == null and ((.name | lc) == ($l.name | lc)))] | first) as $cur
    | ([$t.labels[] | select(.team != null and ((.name | lc) == ($l.name | lc)))] | first) as $scoped
    | if $cur == null and $scoped != null then
        {kind: "label", op: "conflict", name: $l.name, required: ($l.required // false),
         detail: "exists as a TEAM-scoped label on \($scoped.team.key); the model wants a workspace label — convert it in Linear (label settings → move to workspace)"}
      elif $cur == null then
        {kind: "label", op: "create", name: $l.name, required: ($l.required // false), parent: ($l.parent // null),
         input: {name: $l.name, color: $l.color, description: ($l.description // null), isGroup: ($l.isGroup // false)}}
      elif ($cur.isGroup // false) != ($l.isGroup // false) then
        {kind: "label", op: "conflict", name: $l.name, required: ($l.required // false), detail: "isGroup differs (\($cur.isGroup // false) vs model \($l.isGroup // false)) — fix in Linear"}
      else
        ( [ (if ($cur.color | normcolor) != ($l.color | normcolor) then "color" else empty end),
            (if ($cur.description | norm) != ($l.description | norm) then "description" else empty end),
            (if (($cur.parent.name // "") | lc) != (($l.parent // "") | lc) then "parent" else empty end) ] ) as $drift
        | if ($drift | length) > 0 then
            {kind: "label", op: "update", id: $cur.id, name: $l.name, required: ($l.required // false), detail: ($drift | join(",")), parent: ($l.parent // null),
             input: {color: $l.color, description: ($l.description // "")}}
          else {kind: "label", op: "ok", name: $l.name, required: ($l.required // false)} end
      end ] ) as $labels |

# ---- views: model names/descriptions/filters carry ${TEAM_NAME}/${TEAM_ID}; substitute, then match by exact name in
# either scope. Every model view lives at the WORKSPACE level, so a team-scoped match is `scope` drift. Display
# preferences are the shared (organization) set: the comparison covers only the keys the model names, so a key Linear
# adds on its own is not drift — but a preferences write replaces the whole object, so the model object is what is sent.
# Several target views can share a name (Linear allows it); pair the model view with the least-drifted one and flag the rest.
def cur_prefs($cur): ($cur.organizationViewPreferences.preferences // {}) | with_entries(select(.value != null));
def view_drift($cur; $v):
  [ (if ($cur.description | norm) != ($v.description | norm) then "description" else empty end),
    (if ($cur.icon | norm) != ($v.icon | norm) then "icon" else empty end),
    (if ($cur.color | normcolor) != ($v.color | normcolor) then "color" else empty end),
    (if ($cur.shared // false) != true then "shared" else empty end),
    (if $cur.team != null then "scope" else empty end),
    (if same_json($cur.filterData // {} | drop_added_tz($v.filterData // {}); $v.filterData // {}) | not then "filterData" else empty end),
    (if any(($v.preferences // {}) | to_entries[]; . as $e | cur_prefs($cur)[$e.key] != $e.value) then "preferences" else empty end) ];
( [ $m.views[] | sub_json | . as $v
    | ([$t.views[] | select(.name == $v.name)] | sort_by(view_drift(.; $v) | length)) as $cands
    | ($cands | first) as $cur
    | if $cur == null then
        {kind: "view", op: "create", name: $v.name, prefs: ($v.preferences // {}),
         input: {name: $v.name, description: ($v.description // null), icon: ($v.icon // null), color: ($v.color // null),
                 filterData: $v.filterData, shared: true}}
      else
        view_drift($cur; $v) as $drift
        | if ($drift | length) > 0 then
            {kind: "view", op: "update", id: $cur.id, name: $v.name, detail: ($drift | join(",")), drift: $drift,
             prefs: ($v.preferences // {}), prefsId: ($cur.organizationViewPreferences.id // null),
             input: {description: ($v.description // ""), icon: ($v.icon // null), color: ($v.color // null), filterData: $v.filterData, shared: true, teamId: null}}
          else {kind: "view", op: "ok", name: $v.name} end
      end,
      ( $cands[1:][] | {kind: "view", op: "extra", name: .name, detail: "duplicate of the model view above (owner \(.owner.name // "?")) — delete it in Linear"} )
  ] ) as $views |
( [ $t.views[] | . as $cur
    | select(any($m.views[] | sub_json; .name == $cur.name) | not)
    | if any(($m.retired.views // [])[] | sub_ph; . == $cur.name) | not then
        {kind: "view", op: "extra", name: $cur.name, detail: "not in the model (left as is)"}
      elif ($cur.shared // false) then
        {kind: "view", op: "delete", id: $cur.id, name: $cur.name, detail: "retired: the model's source team no longer has it (owner \($cur.owner.name // "?"))"}
      else
        {kind: "view", op: "extra", name: $cur.name, detail: "retired from the model, but a personal view of \($cur.owner.name // "?") — left as is"}
      end ] ) as $extra_views |

# ---- favorites: per authenticated user. A model view the exporting user had favorited is favorited here too, resolved
# by name at execution time (the view may be created in the same run). A favorite on ANY same-named view counts — with a
# duplicate pair (flagged extra above) the user's favorite may sit on the one the model did not pair with, and a second
# favorite would only add noise. Never removed; sidebar order is not managed.
( [ $m.views[] | sub_json | select(.favorite == true) | . as $v
    | ([$t.views[] | select(.name == $v.name) | .id]) as $ids
    | if any($ids[]; . as $id | any(($t.favorites // [])[]; . == $id)) then {kind: "favorite", op: "ok", name: $v.name}
      else {kind: "favorite", op: "create", name: $v.name} end ] ) as $favorites |

$team_triage + $states + $extra_states + $team_default + $labels + $views + $extra_views + $favorites
