# requester-facts.jq — where one issue stands on the `needs requester` hold. Shared by triage-cheap-pass.sh (the pool
# snapshot) and triage-apply.sh (the live re-read before a cancel), so both judge "did the requester answer" by one rule.
#
# Input: an issue node with labels{nodes{name}}, dueDate, comments{nodes{createdAt body url}} and, when the caller
# fetched it, history{nodes{createdAt updatedDescription}}. Argument: $today (YYYY-MM-DD).
#
# The ask is the newest comment whose first line is triage-apply.sh's `**Answer needed by <date>` line. A signal is
# anything the requester may have answered with: a later comment that is neither a marker nor another ask, or a later
# description edit. Whether a signal answers the questions is the deep pass's call, never this filter's.
def ask_prefix: "**Answer needed by ";
def is_ask: startswith(ask_prefix);
def is_marker: startswith("triage-revalidated:");

((.comments.nodes // []) | sort_by(.createdAt)) as $comments
| [$comments[] | select(.body | is_ask)] as $asks
| ($asks | last) as $ask
| (if $ask then ($ask.body | (capture("^\\*\\*Answer needed by (?<d>[0-9]{4}-[0-9]{2}-[0-9]{2})") // {d: null}) | .d) else null end) as $asked_due
| (.dueDate // $asked_due) as $due
| {
    hold: ([(.labels.nodes // [])[].name] | index("needs requester") != null),
    ask_at: ($ask.createdAt // null),
    ask_url: ($ask.url // null),
    due: $due,
    rounds: ($asks | length),
    replies: (if $ask then [$comments[] | select(.createdAt > $ask.createdAt) | select((.body | is_marker or is_ask) | not)] | length else 0 end),
    desc_edits: (if $ask then [(.history.nodes // [])[] | select(.updatedDescription == true and .createdAt > $ask.createdAt)] | length else 0 end),
    overdue: ($due != null and $today > $due)
  }
