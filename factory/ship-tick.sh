#!/usr/bin/env bash
# The factory tick, run by cron every 5 minutes:
#   find agent:ready tickets across the owner's private GitHub repos and the
#   set-up projects on GITLAB_HOST, and for each
#   set-up repo with nothing in flight launch one `/ship-bg` run on its oldest
#   ready ticket, behind the usage gate.
#
#   ship-tick.sh            the tick
#   ship-tick.sh --dry-run  run every check, launch nothing, record nothing
#   ship-tick.sh --cleanup  the daily mode: worktrees, old events, closed records
#
# Steps are functions called in order from main(): record, stale runs, find
# work, usage gate, launch, last tick + dashboard.

source "$(dirname "$0")/lib.sh"
require_tools claude gh node jq flock curl
# glab only with GitLab on: with GITLAB_HOST empty the tick never calls it.
[[ -n "$GITLAB_HOST" ]] && require_tools glab

DRY_RUN=false
CLEANUP=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --cleanup) CLEANUP=true ;;
    *) echo "usage: $0 [--dry-run] [--cleanup]" >&2; exit 1 ;;
  esac
done

mkdir -p "$STATE_DIR"
# Set again by migrate_step when --dry-run moves STATE_DIR to a scratch copy.
state_paths() {
  LAUNCHES="$STATE_DIR/launches.json"
  LAST_TICK="$STATE_DIR/last-tick.json"
  GATE_FILE="$STATE_DIR/gate.json"
  GATE_CLOSED_UNTIL="$STATE_DIR/gate-closed-until"
  TICK_ERROR="$STATE_DIR/tick-error"   # the TICK_TS of the last tick that failed
  SNAPSHOT="$STATE_DIR/snapshot.json"
  RESUMES="$STATE_DIR/resumes.json"
  ORPHANS="$STATE_DIR/orphans.json"
}
state_paths
TICK_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LAUNCH_GRACE_SECS=600

# Filled in by the steps below.
OWNER_LOGIN=""
OWNER_KEY=""        # github.com/<owner>: what the cross-repo search takes
READY="[]"          # GitHub search plus set-up GitLab projects, minus EXCLUDE_REPOS
AGENTS="[]"         # claude agents --json --all
GATE=""             # usage.jq output, once checked
CANDIDATES="[]"     # [{repo, issue, title, url, model, clone}], repo = the repo key
LAUNCHED=0
FAILED_REPOS=0

# ---------------------------------------------------------------- helpers

say() {
  # Human-readable progress. In --dry-run it is the report.
  echo "$*" >&2
}

# Every tick ends here, idle ones too, so the dashboard keeps its heartbeat.
save_last_tick() {
  $DRY_RUN && return 0
  jq -nc --arg ts "$TICK_TS" --arg outcome "$1" '{ts: $ts, outcome: $outcome}' | write_atomic "$LAST_TICK"
  # A tick that gets through ends the outage, so the next failure alerts again.
  if [[ "$1" != error* && -e "$STATE_DIR/alerted/error:tick" ]]; then
    rm -f "$STATE_DIR/alerted/error:tick"
    log "ticks get through again"
  fi
  render_dashboard
}

# A missing or unwritable WWW_DIR is logged and never fails the tick.
render_dashboard() {
  local err
  if [[ ! -d "$WWW_DIR" || ! -w "$WWW_DIR" ]]; then
    log "dashboard: $WWW_DIR is missing or not writable, page not rendered (see install.sh for the sudo steps)"
    return 0
  fi
  if ! err=$(node "$FACTORY_DIR/render.mjs" "$STATE_DIR" "$WWW_DIR/index.html" 2>&1); then
    log "dashboard: render failed: ${err//$'\n'/ | }"
  fi
  return 0
}

on_error() {
  local cmd=$1 code=$2
  local msg="error: '$cmd' failed (exit $code)"
  # A failure inside a command substitution fires this trap once per nesting
  # level; the innermost one has already reported, so the others just exit.
  if [[ "$(cat "$TICK_ERROR" 2>/dev/null)" == "$TICK_TS" ]]; then
    exit 1
  fi
  log "$msg"
  if ! $DRY_RUN; then
    echo "$TICK_TS" >"$TICK_ERROR" || true
    save_last_tick "$msg" || true
    event error "reason=$msg" || true
    # One alert per outage: failed ticks keep the key until one gets through.
    alert "error:tick" "ship-tick failed" "$msg" || true
  fi
  exit 1
}
# -E so the trap also fires inside functions and command substitutions.
set -E
trap 'on_error "$BASH_COMMAND" "$?"' ERR

take_lock() {
  exec 9>"$STATE_DIR/lock"
  if ! flock -n 9; then
    log "another tick holds the lock"
    exit 0
  fi
}

load_agents() {
  AGENTS=$(agents_json)
}

launches() {
  launches_json
}

open_launches() {
  launches | jq -c '[.[] | select(.closed_at == null)]'
}

# event <type> <key=value>... : append one event (not in --dry-run). Values
# are strings; numbers and objects go through event_json.
event() {
  $DRY_RUN && return 0
  local type=$1; shift
  local json
  json=$(jq -nc --arg ts "$TICK_TS" --arg type "$type" '{ts: $ts, type: $type}')
  local kv
  for kv in "$@"; do
    json=$(jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" \
      '. + {($k): (if $k == "issue" then ($v | tonumber? // $v) else $v end)}' <<<"$json")
  done
  append_event "$json"
}

# with_keys: stdin, a list of issues; each gains repo_key and key
# (<repo_key>#<n>). Without a repo_key (a GitHub search result) it is
# github.com/<owner>/<repo>; gitlab_issues sets its own.
with_keys() {
  jq -c 'map(. + {repo_key: (.repo_key // "github.com/\(.repository.nameWithOwner)")} | . + {key: "\(.repo_key)#\(.number)"})'
}

# gitlab_issues <label>...: open issues on any of the labels in every set-up
# GitLab project, keyed. [] when GitLab is off, with no glab call. A failed
# call fails the tick, as a failed gh search does: an outage must not read
# as nothing in flight.
gitlab_issues() {
  local project found out='[]'
  while IFS= read -r project; do
    [[ -z "$project" ]] && continue
    found=$(forge_issue_list "$project" repository,number,title,labels,createdAt,url "$@")
    out=$(jq -c --arg k "$project" --argjson f "$found" '. + ($f | map(. + {repo_key: $k}))' <<<"$out")
  done < <(gitlab_projects)
  with_keys <<<"$out"
}

# issue_url <repo key> <n>: the url gh gave for an in-flight issue, else built.
issue_url() {
  local url
  url=$(jq -r --arg k "$1#$2" '[.[] | select(.key == $k) | .url] | first // empty' <<<"$ISSUES")
  [[ -n "$url" ]] && echo "$url" || ticket_url "$1" issue "$2"
}

# Old state (keys without a host) becomes new state before anything reads it.
# A --dry-run promises to write nothing, so it migrates a scratch copy of the
# state and reads that instead.
migrate_step() {
  if $DRY_RUN; then
    local scratch
    scratch=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$scratch'" EXIT
    cp -a "$STATE_DIR/." "$scratch/"
    STATE_DIR=$scratch
    state_paths
  fi
  migrate_state "$OWNER_LOGIN"
}

# ----------------------------------------------------------------- record

RECORD_EVENTS=0
IN_FLIGHT_COUNT=0
ISSUES="[]"
SESSIONS="{}"

# Step 2: compare GitHub's in-flight tickets with the last snapshot, append
# one event per change (record.mjs decides), alert on failed and held.
record_step() {
  local snapshot issues prs lookups live repos repo key n full look pr_json
  if [[ -f "$SNAPSHOT" ]]; then snapshot=$(cat "$SNAPSHOT"); else snapshot='{}'; fi
  # One search per label: gh search ANDs repeated --label flags.
  local label found
  issues='[]'
  for label in agent:working agent:review agent:done agent:failed; do
    found=$(forge_search_issues "$OWNER_KEY" "$label" repository,number,title,labels,url)
    issues=$(jq -c --argjson f "$(with_keys <<<"$found")" '. + $f | unique_by(.key)' <<<"$issues")
  done
  found=$(gitlab_issues agent:working agent:review agent:done agent:failed)
  issues=$(jq -c --argjson f "$found" '. + $f | unique_by(.key)' <<<"$issues")
  IN_FLIGHT_COUNT=$(jq 'length' <<<"$issues")

  # Open PRs per repo that has an in-flight ticket, asked of the repo
  # directly: search has no headRefName and trails changes.
  prs='{}'
  repos=$(jq -r '[.[].repo_key] | unique | .[]' <<<"$issues")
  for full in $repos; do
    pr_json=$(forge_pr_list "$full")
    prs=$(jq -c --arg r "$full" --argjson p "$pr_json" '. + {($r): $p}' <<<"$prs")
  done

  # Lookups: snapshot keys that left the search; failed tickets' last
  # comment; held candidates' PR comment.
  lookups='{}'
  for key in $(jq -r --argjson cur "$issues" \
      '($cur | map(.key)) as $seen
       | keys[] | select(. as $k | $seen | index($k) | not)' <<<"$snapshot"); do
    full=${key%#*}; n=${key#*#}
    look=$(forge_issue_view "$full" "$n" state,stateReason,labels,closedByPullRequestsReferences 2>/dev/null || echo '')
    [[ -n "$look" ]] && lookups=$(jq -c --arg k "$key" --argjson v "$look" '. + {($k): $v}' <<<"$lookups")
  done
  for key in $(jq -r --argjson snap "$snapshot" \
      '.[] | select(.labels | map(.name) | index("agent:failed"))
       | .key | select(($snap[.].failed // false) | not)' <<<"$issues"); do
    full=${key%#*}; n=${key#*#}
    look=$(forge_issue_view "$full" "$n" comments '.comments[-1].body // ""' 2>/dev/null || echo '')
    lookups=$(jq -c --arg k "$key" --arg v "$look" '.[$k] = ((.[$k] // {}) + {last_comment: $v})' <<<"$lookups")
  done

  # Sessions for every in-flight ticket and every open launch:
  # SESSIONS = {key: {session, live}}; live = the keys with a live session.
  local s is_live
  SESSIONS='{}'
  for key in $(jq -r '.[].key' <<<"$issues"; open_launches | jq -r '.[] | "\(.repo)#\(.issue)"'); do
    full=${key%#*}; n=${key#*#}
    s=$(ticket_session "$full" "$n")
    is_live=false
    session_is_live "$s" && is_live=true
    SESSIONS=$(jq -c --arg k "$key" --argjson s "${s:-null}" --argjson l "$is_live" '. + {($k): {session: $s, live: $l}}' <<<"$SESSIONS")
  done
  live=$(jq -c '[to_entries[] | select(.value.live) | .key]' <<<"$SESSIONS")
  ISSUES=$issues
  for key in $(jq -r --argjson snap "$snapshot" --argjson live "$live" \
      '.[] | select(.labels | map(.name) | index("agent:done"))
       | .key
       | select((($snap[.].held // false) | not) and (($live | index(.)) == null))' <<<"$issues"); do
    full=${key%#*}; n=${key#*#}
    pr=$(jq -r --arg r "$full" --argjson n "$n" --argjson snap "$snapshot" --arg k "$key" \
           '($snap[$k].pr.number // empty)' <<<"$prs")
    if [[ -z "$pr" ]]; then
      pr=$(node -e '
        import("'"$FACTORY_DIR"'/record.mjs").then(m => {
          const prs = JSON.parse(process.argv[1]); const p = m.prFor(prs, process.argv[2]);
          if (p) process.stdout.write(String(p.number));
        })' "$(jq -c --arg r "$full" '.[$r] // []' <<<"$prs")" "$n")
    fi
    [[ -z "$pr" ]] && continue
    look=$(forge_pr_view "$full" "$pr" comments \
             '[.comments[].body | select(test("gate"; "i"))] | last // ""' 2>/dev/null || echo '')
    [[ -z "$look" ]] && look=$(forge_pr_view "$full" "$pr" comments '.comments[-1].body // ""' 2>/dev/null || echo '')
    lookups=$(jq -c --arg k "$key" --arg v "$look" '.[$k] = ((.[$k] // {}) + {held_reason: $v})' <<<"$lookups")
  done

  local out events new_snapshot
  out=$(jq -nc --arg now "$TICK_TS" --argjson snapshot "$snapshot" --argjson issues "$issues" \
          --argjson prs "$prs" --argjson lookups "$lookups" --argjson launches "$(launches)" --argjson live "$live" \
          '{now: $now, snapshot: $snapshot, issues: $issues, prs: $prs, lookups: $lookups, launches: $launches, live: $live}' \
        | node "$FACTORY_DIR/record.mjs")
  events=$(jq -c '.events[]' <<<"$out")
  new_snapshot=$(jq -c '.snapshot' <<<"$out")
  RECORD_EVENTS=$(jq '.events | length' <<<"$out")
  LIVE_KEYS=$live

  if $DRY_RUN; then
    [[ -n "$events" ]] && say "record: would append $RECORD_EVENTS event(s): $(jq -r '"\(.type) \(.repo)#\(.issue)"' <<<"$events" | paste -sd, -)"
    return 0
  fi
  local ev type
  while IFS= read -r ev; do
    [[ -z "$ev" ]] && continue
    append_event "$ev"
    type=$(jq -r .type <<<"$ev")
    key="$(jq -r .repo <<<"$ev")#$(jq -r .issue <<<"$ev")"
    log "event: $type $key"
    case "$type" in
      claimed) forget_run_alerts "$key" ;;
      failed) alert "failed:$key" "Ticket failed: $key" "$(jq -r '"\(.title): \(.reason)"' <<<"$ev")" "$(jq -r .url <<<"$ev")" ;;
      held)   alert "held:$key" "PR held: $key" "$(jq -r '"\(.title): \(.reason). The repo is blocked until it is merged or closed."' <<<"$ev")" "$(jq -r '.pr.url // .url' <<<"$ev")" ;;
    esac
  done <<<"$events"
  # An idle tick changes only last-tick.json.
  if [[ "$(jq -S . <<<"$new_snapshot")" != "$(jq -S . <<<"$snapshot")" ]]; then
    write_atomic "$SNAPSHOT" <<<"$new_snapshot"
  fi
}

# -------------------------------------------------------------- find work

# GitHub: one search across the owner's repos. GitLab: each set-up project.
find_work() {
  local raw excluded
  local gitlab
  raw=$(forge_search_issues "$OWNER_KEY" agent:ready repository,number,title,labels,createdAt,url | with_keys)
  gitlab=$(gitlab_issues agent:ready)
  raw=$(jq -c --argjson gl "$gitlab" '. + $gl' <<<"$raw")
  excluded=$(printf '%s\n' $EXCLUDE_REPOS | jq -R . | jq -sc .)
  READY=$(jq -c --argjson ex "$excluded" '[.[] | select(.repository.name as $r | $ex | index($r) | not)]' <<<"$raw")
}

# True when launches.json has a launch in <repo key> whose session is still
# working or blocked, or that started under LAUNCH_GRACE_SECS ago.
launched_already() {
  local repo=$1 now
  now=$(date -u +%s)
  open_launches | jq -e --arg repo "$repo" --argjson now "$now" --argjson grace "$LAUNCH_GRACE_SECS" \
    --argjson agents "$AGENTS" '
      map(select(.repo == $repo))
      | map(
          (.session_id as $id | $agents | map(select(.id == $id and (.state == "working" or .state == "blocked"))) | length > 0)
          or ((.launched_at | sub("\\.[0-9]+"; "") | fromdateiso8601) > ($now - $grace))
        )
      | any' >/dev/null
}

# True when the repo has an open ticket on agent:working, agent:review or
# agent:done. Asked of the repo directly: search results trail label changes.
# A failed forge call counts as in flight: callers run it as an `if`
# condition, where errexit is off, and "nothing in flight" would let cleanup
# work under a ticket mid-merge.
in_flight() {
  local full=$1 hits
  if ! hits=$(forge_issue_list "$full" number agent:working agent:review agent:done \
           | jq -r '.[].number' | tr '\n' ' '); then
    IN_FLIGHT_TICKETS="unknown, the forge call failed "
    return 0
  fi
  IN_FLIGHT_TICKETS=$hits
  [[ -n "$hits" ]]
}

model_for_labels() {
  # stdin: the issue's labels as a JSON array of {name}
  jq -r --arg default "$DEFAULT_MODEL" '
    map(.name) as $l
    | if ($l | index("model:fable")) then "fable"
      elif ($l | index("model:opus")) then "opus"
      else $default end'
}

# The ticket is still open, still agent:ready, and not a draft.
still_ready() {
  local full=$1 issue=$2
  forge_issue_view "$full" "$issue" state,labels \
    | jq -e '.state == "OPEN"
             and ((.labels | map(.name) | index("agent:ready")) != null)
             and ((.labels | map(.name) | index("draft")) == null)' >/dev/null
}

pick_candidates() {
  local repos full clone count ticket issue title url model
  repos=$(jq -r '[.[].repo_key] | unique | .[]' <<<"$READY")
  for full in $repos; do
    clone=$(clone_dir "$full")
    count=$(jq --arg r "$full" '[.[] | select(.repo_key == $r)] | length' <<<"$READY")
    say "$full: $count ready"

    if [[ ! -f "$STATE_DIR/setup/$full" ]] || ! repo_is_trusted "$clone"; then
      say "  needs setup: run factory/setup-repo.sh $(setup_arg "$full")"
      if ! $DRY_RUN && [[ ! -e "$STATE_DIR/alerted/$(marker_name "needs_setup:$full")" ]]; then
        event needs_setup "repo=$full" "reason=run factory/setup-repo.sh $(setup_arg "$full")"
        alert "needs_setup:$full" "Repo needs setup: $full" \
          "Ready work in $full, but setup-repo.sh has not marked it set up (or the clone at $clone is not trusted)." \
          "$(ready_issues_url "$full")"
      fi
      continue
    fi

    if in_flight "$full"; then
      say "  in flight: #${IN_FLIGHT_TICKETS% }"
      continue
    fi

    if launched_already "$full"; then
      say "  launched already: $(open_launches | jq -r --arg r "$full" '[.[] | select(.repo == $r)] | last | "#\(.issue) \(.name) at \(.launched_at)"')"
      continue
    fi

    ticket=$(jq -c --arg r "$full" '[.[] | select(.repo_key == $r)] | sort_by(.createdAt) | first' <<<"$READY")
    issue=$(jq -r '.number' <<<"$ticket")
    title=$(jq -r '.title' <<<"$ticket")
    url=$(jq -r '.url // empty' <<<"$ticket")
    [[ -n "$url" ]] || url=$(ticket_url "$full" issue "$issue")
    model=$(jq -c '.labels' <<<"$ticket" | model_for_labels)

    if ! still_ready "$full" "$issue"; then
      say "  #$issue no longer ready, skipped"
      continue
    fi

    say "  would launch #$issue ($title) on $model"
    CANDIDATES=$(jq -c --arg repo "$full" --argjson issue "$issue" \
      --arg title "$title" --arg url "$url" --arg model "$model" --arg clone "$clone" \
      '. + [{repo: $repo, issue: $issue, title: $title, url: $url, model: $model, clone: $clone}]' <<<"$CANDIDATES")
  done
}

# ------------------------------------------------------- stale runs

STALE_ACTED=0

json_file_or() { if [[ -f "$1" ]]; then cat "$1"; else echo "$2"; fi; }

# The last lines of a session's output: the transcript's last assistant text
# when it exists (claude logs is a terminal dump, unreadable in a comment).
logs_tail() {
  local s=$1 n=${2:-20} path text
  path=$(transcript_path "$s")
  # `|| true` on both: pipefail is on, and a torn transcript line (jq exits 2)
  # or an empty dump (grep -v exits 1) would fire the ERR trap from inside
  # the caller's command substitution.
  if [[ -f "$path" ]]; then
    text=$(jq -r 'select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text' "$path" 2>/dev/null | tail -n "$n" || true)
  fi
  if [[ -z "${text:-}" ]]; then
    text=$(claude logs "$(jq -r .id <<<"$s")" 2>/dev/null \
      | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\x1b\][^\x07]*\x07//g' | tr -d '\r' | grep -v '^[[:space:]]*$' | tail -n "$n" || true)
  fi
  echo "$text"
}

# Mark a launch record closed.
close_launch() {
  local key=$1 reason=$2
  launches | jq -c --arg repo "${key%#*}" --argjson issue "${key#*#}" --arg ts "$TICK_TS" --arg why "$reason" \
    'map(if .repo == $repo and .issue == $issue and .closed_at == null then . + {closed_at: $ts, closed_reason: $why} else . end)' \
    | write_atomic "$LAUNCHES"
}

# end_closed_run <repo key#n>: a launched ticket closed without the record
# step seeing it leave the in-flight search (it closed between two ticks, or
# while no tick ran). Append the merged or closed event that ends its run on
# the dashboard, unless the run already has an ending. Events written before
# keys had hosts name the repo <owner>/<repo>, so they are normalized here.
end_closed_run() {
  local key=$1 full=${1%#*} n=${1#*#} last look json
  last=$(json_file_or "$STATE_DIR/events.jsonl" '' \
    | jq -rs --arg r "$full" --argjson n "$n" "$JQ_NORMALIZE_KEY"'
        [.[] | select(((.repo // "") | normalize_key) == $r and .issue == $n)] | last | .type // ""')
  case "$last" in merged|closed|held|failed) return 0 ;; esac
  look=$(forge_issue_view "$full" "$n" state,stateReason,title,url,closedByPullRequestsReferences 2>/dev/null) || return 0
  json=$(jq -c --arg ts "$TICK_TS" --arg r "$full" --argjson n "$n" '
    (.closedByPullRequestsReferences // [] | map(select(.merged != false)) | first) as $pr
    | {ts: $ts, repo: $r, issue: $n, title, url}
      + if $pr then {pr: {number: $pr.number, url: $pr.url}, type: "merged"}
        else {type: "closed", reason: ((.stateReason // "closed") | ascii_downcase)} end' <<<"$look")
  say "$key: event $(jq -r .type <<<"$json") (closed between ticks)"
  append_event "$json"
}

# Step 2b, every tick: resume runs that stopped, fail those that stopped
# twice, flag tickets with no agent, and fail launches /ship-bg declined.
stale_step() {
  local resumes orphans tickets launches_in l key full n s look
  resumes=$(json_file_or "$RESUMES" '{}')
  orphans=$(json_file_or "$ORPHANS" '[]')

  tickets=$(jq -c --argjson sessions "$SESSIONS" --argjson resumes "$resumes" --argjson orphans "$orphans" '
    [.[] | .key as $k
     | {key: $k, labels: (.labels | map(.name)), session: $sessions[$k].session, live: ($sessions[$k].live // false),
        resume: $resumes[$k], orphaned: (($orphans | index($k)) != null)}]' <<<"$ISSUES")

  launches_in='[]'
  while IFS= read -r l; do
    [[ -z "$l" ]] && continue
    key=$(jq -r '"\(.repo)#\(.issue)"' <<<"$l"); full=${key%#*}; n=${key#*#}
    look=$(forge_issue_view "$full" "$n" state,labels 2>/dev/null || echo '{"state":"OPEN","labels":[]}')
    launches_in=$(jq -c --argjson l "$l" --arg k "$key" --argjson look "$look" --argjson sessions "$SESSIONS" \
      '. + [$l + {key: $k, live: ($sessions[$k].live // false), ticket_state: $look.state, ticket_labels: ($look.labels | map(.name))}]' <<<"$launches_in")
  done < <(open_launches | jq -c '.[]')

  local out gate_is_open=false
  # A resume needs the gate; check it only when a stale ticket needs one.
  if jq -e --argjson sessions "$SESSIONS" --argjson resumes "$resumes" '
       any(.[]; (.labels | index("agent:working") or index("agent:review")) and (.live | not) and .session != null and .resume == null)' <<<"$tickets" >/dev/null; then
    check_gate
    gate_open && gate_is_open=true
  fi
  out=$(jq -nc --arg now "$TICK_TS" --argjson gate "$gate_is_open" --argjson grace "$LAUNCH_GRACE_SECS" \
          --argjson tickets "$tickets" --argjson launches "$launches_in" \
          '{now: $now, gate_open: $gate, grace_secs: $grace, tickets: $tickets, launches: $launches}' \
        | node "$FACTORY_DIR/stale.mjs")

  local a action reason
  while IFS= read -r a; do
    [[ -z "$a" ]] && continue
    action=$(jq -r .action <<<"$a"); key=$(jq -r .key <<<"$a"); full=${key%#*}; n=${key#*#}
    reason=$(jq -r '.reason // ""' <<<"$a")
    s=$(jq -c '.session // empty' <<<"$a")
    say "$key: $action${reason:+ ($reason)}${s:+, session $(jq -r .id <<<"$s") $(jq -r .state <<<"$s")}"
    $DRY_RUN && continue
    STALE_ACTED=$((STALE_ACTED + 1))
    case "$action" in
      defer)
        log "$key: resume deferred, gate closed"
        ;;
      resume)
        do_resume "$key" "$s"
        ;;
      fail)
        local labels_off
        labels_off=$(jq -r '.labels[]' <<<"$a")
        # shellcheck disable=SC2086
        forge_issue_edit_labels "$full" "$n" agent:failed $labels_off
        forge_issue_comment "$full" "$n" "$reason; last lines:

\`\`\`
$(logs_tail "$s")
\`\`\`"
        log "$key: marked agent:failed (stale after a resume)"
        resumes=$(jq -c --arg k "$key" 'del(.[$k])' <<<"$resumes")
        close_launch "$key" "stale after a resume"
        ;;
      orphan)
        orphans=$(jq -c --arg k "$key" '. + [$k] | unique' <<<"$orphans")
        event orphan "repo=$full" "issue=$n" "reason=$reason" "url=$(issue_url "$full" "$n")" \
          "title=$(jq -r --arg k "$key" '.[] | select(.key == $k) | .title' <<<"$ISSUES")"
        alert "orphan:$key" "In flight, no agent found: $key" \
          "$key is on agent:working or agent:review but no ship-$n session runs from its clone. The repo is blocked until it is dealt with." \
          "$(issue_url "$full" "$n")"
        ;;
      decline)
        local sid name
        sid=$(jq -r .session_id <<<"$a"); name=$(jq -r .name <<<"$a")
        s=$(agents_json | jq -c --arg id "$sid" '[.[] | select(.id == $id)] | first // empty')
        forge_issue_edit_labels "$full" "$n" agent:failed agent:ready
        forge_issue_comment "$full" "$n" "$reason (run \`$name\`, session \`$sid\`); last lines:

\`\`\`
$([[ -n "$s" ]] && logs_tail "$s" || echo "(session $sid not found)")
\`\`\`"
        log "$key: marked agent:failed (launch declined)"
        close_launch "$key" "declined"
        ;;
      close)
        [[ "$reason" == "ticket closed" ]] && end_closed_run "$key"
        close_launch "$key" "$reason"
        ;;
    esac
  done < <(jq -c '.actions[]' <<<"$out")

  $DRY_RUN && return 0
  # Forget resumes and orphans of tickets no longer in flight.
  local inflight
  inflight=$(jq -c '[.[].key]' <<<"$ISSUES")
  resumes=$(jq -c --argjson k "$inflight" 'with_entries(select(.key as $x | $k | index($x)))' <<<"$resumes")
  orphans=$(jq -c --argjson k "$inflight" 'map(select(. as $x | $k | index($x)))' <<<"$orphans")
  [[ "$resumes" != "$(json_file_or "$RESUMES" '{}')" ]] && write_atomic "$RESUMES" <<<"$resumes"
  [[ "$orphans" != "$(json_file_or "$ORPHANS" '[]')" ]] && write_atomic "$ORPHANS" <<<"$orphans"
  return 0
}

do_resume() {
  local key=$1 s=$2 full=${1%#*} n=${1#*#}
  local id sid state name out nid launch
  id=$(jq -r .id <<<"$s"); sid=$(jq -r .sessionId <<<"$s"); state=$(jq -r .state <<<"$s")
  name=$(jq -r '.name // empty' <<<"$s"); [[ "$name" == ship-* ]] || name="ship-$n"
  [[ "$state" == "working" ]] && { claude stop "$id" >/dev/null 2>&1 || true; }
  # --name, or the copy is listed under its prompt once it stops.
  if ! out=$(cd "$(clone_dir "$full")" && claude --bg --resume "$sid" --name "$name" "continue" 2>&1); then
    log "error: resume of $key ($sid) refused: ${out//$'\n'/ | }"
    event error "repo=$full" "issue=$n" "reason=resume refused: ${out:0:400}"
    alert "error:$TICK_TS:$key" "ship-tick: resume refused" "$key: ${out:0:400}" "$(issue_url "$full" "$n")"
    return 0
  fi
  nid=$(awk -F' · ' '/^backgrounded · /{print $2; exit}' <<<"$out")
  launch=$(launches | jq -c --arg repo "$full" --argjson issue "$n" '[.[] | select(.repo == $repo and .issue == $issue)] | last // {}')
  log "$key: resumed $id as ${nid:-?}"
  event resume "repo=$full" "issue=$n" "agent=$(jq -r '.name // ""' <<<"$launch")" "model=$(jq -r '.model // ""' <<<"$launch")" \
    "url=$(issue_url "$full" "$n")" "title=$(jq -r '.title // ""' <<<"$launch")"
  json_file_or "$RESUMES" '{}' | jq -c --arg k "$key" --arg id "${nid:-$id}" --arg ts "$TICK_TS" '. + {($k): {session_id: $id, resumed_at: $ts}}' \
    | write_atomic "$RESUMES"
  resumes=$(cat "$RESUMES")
  if [[ -n "$nid" ]]; then
    launches | jq -c --arg repo "$full" --argjson issue "$n" --arg id "$nid" \
      'map(if .repo == $repo and .issue == $issue and .closed_at == null then . + {session_id: $id} else . end)' | write_atomic "$LAUNCHES"
  fi
}

# ------------------------------------------------------------- usage gate

# Sets GATE. Writes gate.json and gate-closed-until unless --dry-run.
check_gate() {
  local until now
  [[ -n "$GATE" ]] && return 0   # once per tick
  if [[ -f "$GATE_CLOSED_UNTIL" ]]; then
    until=$(cat "$GATE_CLOSED_UNTIL")
    now=$(date -u +%s)
    if [[ -n "$until" ]] && (( $(date -u -d "$until" +%s 2>/dev/null || echo 0) > now )); then
      say "gate: closed until $until (not re-checked)"
      GATE=$(jq -nc --arg u "$until" '{open: false, resets_at: $u, cached: true}')
      return 0
    fi
  fi

  local raw
  raw=$(timeout 120 claude -p "/usage" --output-format stream-json --verbose 2>/dev/null || true)
  GATE=$(jq -s --arg session_max "$SESSION_MAX_PCT" --arg weekly_max "$WEEKLY_MAX_PCT" \
           -f "$FACTORY_DIR/usage.jq" <<<"$raw" 2>/dev/null \
         || jq -nc '{open: false, error: "unparseable /usage output"}')
  GATE=$(jq -c --arg ts "$TICK_TS" '. + {checked_at: $ts}' <<<"$GATE")

  local open err resets
  open=$(jq -r '.open' <<<"$GATE")
  err=$(jq -r '.error // empty' <<<"$GATE")
  resets=$(jq -r '.resets_at // empty' <<<"$GATE")
  if [[ "$open" == "true" ]]; then
    say "gate: open (session $(jq -r .session_pct <<<"$GATE")%, weekly $(jq -r .weekly_pct <<<"$GATE")%)"
  elif [[ -n "$err" ]]; then
    say "gate: closed ($err)"
  else
    say "gate: closed (session $(jq -r .session_pct <<<"$GATE")%, weekly $(jq -r .weekly_pct <<<"$GATE")%), resets $resets"
  fi

  $DRY_RUN && return 0
  local was_open=true
  [[ -f "$GATE_FILE" ]] && was_open=$(jq -r '.open' "$GATE_FILE")
  if [[ "$open" == "true" && "$was_open" != "true" ]]; then
    event gate_opened
  elif [[ "$open" != "true" && "$was_open" == "true" ]]; then
    event gate_closed "resets_at=$resets" "reason=${err:-session $(jq -r .session_pct <<<"$GATE")%, weekly $(jq -r .weekly_pct <<<"$GATE")%}"
  fi
  write_atomic "$GATE_FILE" <<<"$GATE"
  if [[ "$open" != "true" && -n "$resets" ]]; then
    write_atomic "$GATE_CLOSED_UNTIL" <<<"$resets"
  else
    rm -f "$GATE_CLOSED_UNTIL"
  fi
}

gate_open() {
  [[ "$(jq -r '.open' <<<"$GATE")" == "true" ]]
}

model_over_weekly() {
  local model=$1
  jq -e --arg m "$model" '(.scoped_over // []) | index($m) != null' <<<"$GATE" >/dev/null
}

# ----------------------------------------------------------------- launch

slug_for() {
  printf '%s' "$1" | cut -d' ' -f1,2 | tr '[:upper:]' '[:lower:]' \
    | sed 's/[^a-z0-9]\+/-/g; s/^-//; s/-$//' | cut -c1-24
}

session_id_for_name() {
  # Fallback when the `backgrounded · <id> · <name>` line was not seen.
  local name=$1 clone=$2
  claude agents --json --all 2>/dev/null \
    | jq -r --arg n "$name" --arg c "$clone" \
        '[.[] | select(.kind == "background" and .name == $n and (.cwd == $c or (.cwd | startswith($c + "/"))))]
         | sort_by(.startedAt) | last | .id // empty'
}

launch_one() {
  local full=$1 issue=$2 title=$3 url=$4 model=$5 clone=$6
  local slug name out id
  slug=$(slug_for "$title")
  name="ship-${issue}${slug:+-$slug}"

  if ! out=$(cd "$clone" && claude --bg --name "$name" --model "$model" \
      --permission-mode bypassPermissions --remote-control "$name" "/ship-bg $issue" 2>&1); then
    log "error: launch of $full#$issue refused: ${out//$'\n'/ | }"
    event error "repo=$full" "issue=$issue" "reason=launch refused: ${out:0:400}"
    alert "error:$TICK_TS:$full:$issue" "ship-tick: launch refused" "$full#$issue: ${out:0:400}" "$url"
    FAILED_REPOS=$((FAILED_REPOS + 1))
    return 0
  fi
  id=$(awk -F' · ' '/^backgrounded · /{print $2; exit}' <<<"$out")
  [[ -z "$id" ]] && id=$(session_id_for_name "$name" "$clone" || true)
  if [[ -z "$id" ]]; then
    log "error: launch of $full#$issue printed no session id: ${out//$'\n'/ | }"
    event error "repo=$full" "issue=$issue" "reason=launch printed no session id: ${out:0:400}"
    alert "error:$TICK_TS:$full:$issue" "ship-tick: launch without id" "$full#$issue: ${out:0:400}" "$url"
    FAILED_REPOS=$((FAILED_REPOS + 1))
    return 0
  fi

  log "launched $full#$issue as $name ($id) on $model"
  forget_run_alerts "$full#$issue"
  event launch "repo=$full" "issue=$issue" "title=$title" "agent=$name" "model=$model" "url=$url"
  launches | jq -c --arg repo "$full" --argjson issue "$issue" --arg title "$title" \
      --arg name "$name" --arg model "$model" --arg id "$id" --arg ts "$TICK_TS" \
      '. + [{repo: $repo, issue: $issue, title: $title, name: $name, model: $model,
             session_id: $id, launched_at: $ts, closed_at: null}]' \
    | write_atomic "$LAUNCHES"
  LAUNCHED=$((LAUNCHED + 1))
}

launch_candidates() {
  local n i c
  n=$(jq 'length' <<<"$CANDIDATES")
  for ((i = 0; i < n; i++)); do
    c=$(jq -c ".[$i]" <<<"$CANDIDATES")
    local full issue title url model clone
    full=$(jq -r .repo <<<"$c"); issue=$(jq -r .issue <<<"$c")
    title=$(jq -r .title <<<"$c"); url=$(jq -r .url <<<"$c"); model=$(jq -r .model <<<"$c"); clone=$(jq -r .clone <<<"$c")
    if model_over_weekly "$model"; then
      say "$full: #$issue skipped, weekly limit for $model is at or above $WEEKLY_MAX_PCT%"
      log "skipped $full#$issue: weekly limit for $model reached"
      continue
    fi
    if $DRY_RUN; then
      say "$full: dry run, would launch #$issue on $model"
      continue
    fi
    launch_one "$full" "$issue" "$title" "$url" "$model" "$clone"
  done
}

# ---------------------------------------------------------------- cleanup

EVENTS_KEEP_DAYS=90

# The daily mode. Same lock as the tick, waiting for it: it rewrites
# events.jsonl, and ship-cleanup.mjs --apply stops the daemon when it sees
# no live agent, which would kill an agent a tick launched at that moment.
take_lock_wait() {
  exec 9>"$STATE_DIR/lock"
  if ! flock -w 600 9; then
    log "cleanup: the tick still holds the lock after 10 minutes, giving up"
    exit 0
  fi
}

# True when any background session is live from inside <clone>.
clone_has_live_session() {
  local clone=$1 s
  while IFS= read -r s; do
    [[ -z "$s" ]] && continue
    session_is_live "$s" && return 0
  done < <(agents_json | jq -c --arg c "$clone" '.[] | select(.kind == "background" and (.cwd == $c or (.cwd | startswith($c + "/"))))')
  return 1
}

cleanup_step() {
  local script="$FACTORY_DIR/../claude/skills/ship-cleanup/ship-cleanup.mjs"
  local repos=() repo full clone todo=() skipped_live=false

  # 1. ship-cleanup.mjs in every set-up repo with nothing in flight and no
  #    live session; the worktree's copy, which updates with the factory.
  #    A marker is the file setup/<repo key>.
  if [[ -d "$STATE_DIR/setup" ]]; then
    while IFS= read -r repo; do
      [[ -n "$repo" ]] && repos+=("${repo#"$STATE_DIR/setup/"}")
    done < <(find "$STATE_DIR/setup" -type f | sort)
  fi
  for full in "${repos[@]}"; do
    clone=$(clone_dir "$full")
    if ! forge_backend "$full" >/dev/null 2>&1; then
      say "cleanup: $full: skipped, its forge is off (GITLAB_HOST)"
      continue
    fi
    if [[ ! -d "$clone/.git" ]]; then
      say "cleanup: $full: no clone at $clone, skipped"
      continue
    fi
    if in_flight "$full"; then
      say "cleanup: $full: skipped, in flight: #${IN_FLIGHT_TICKETS% }"
      continue
    fi
    if clone_has_live_session "$clone"; then
      say "cleanup: $full: skipped, a live session runs from its clone"
      skipped_live=true
      continue
    fi
    todo+=("$full")
  done
  # The daemon. Deleting a job record sticks only while the daemon is down
  # (it rewrites records it holds), and stopping it ends every background
  # agent on the machine. So decide once, before any repo deletes anything:
  # dry-run every repo, and stop the daemon when some repo will remove a job
  # record and no agent anywhere is live, apart from the ones the dry runs
  # found dead (a closed ticket). Every repo then runs with --keep-daemon.
  local repo_out dry_outs=() removing='[]' live
  for full in "${todo[@]}"; do
    repo_out=$(cd "$(clone_dir "$full")" && node "$script" --json --keep-daemon 2>/dev/null) || repo_out='{}'
    dry_outs+=("$repo_out")
    removing=$(jq -c --argjson acc "$removing" \
      '$acc + [(.removed // [])[] | select(.kind == "job") | .item | sub("^~/.claude/jobs/"; "")]' <<<"$repo_out" 2>/dev/null || echo "$removing")
  done
  if (( ${#todo[@]} > 0 )) && [[ "$removing" != '[]' ]] && ! $skipped_live; then
    if ! live=$(claude agents --json --all 2>/dev/null | jq -c --argjson gone "$removing" \
        '[.[] | select(.kind == "background" and (.state == "working" or .state == "blocked")) | .id
          | select(. as $id | $gone | index($id) | not)]'); then
      say "cleanup: daemon: left up, \`claude agents\` did not answer"
    elif [[ "$live" != '[]' ]]; then
      say "cleanup: daemon: left up, live agent(s) $(jq -r 'join(", ")' <<<"$live")"
    elif $DRY_RUN; then
      say "cleanup: daemon: would stop it first, so removed job records stay removed"
    else
      claude daemon stop --any >/dev/null 2>&1 || true
      say "cleanup: daemon: stopped, so removed job records stay removed"
    fi
  elif $skipped_live; then
    say "cleanup: daemon: left up, a repo was skipped for a live session"
  fi

  local i n=${#todo[@]} flags out
  for ((i = 0; i < n; i++)); do
    full=${todo[$i]}; clone=$(clone_dir "$full")
    if $DRY_RUN; then
      out=${dry_outs[$i]}
    else
      out=$(cd "$clone" && node "$script" --json --apply --keep-daemon 2>&1) || {
        log "cleanup: $full: ship-cleanup.mjs failed: ${out//$'\n'/ | }"
        continue
      }
    fi
    say "cleanup: $full: $(jq -r '
      (if .applied then "removed" else "would remove" end) as $v
      | ([.removed[] | "\($v) \(.item)"] + [.skipped[] | "kept \(.item): \(.reason)"]) | if length == 0 then "nothing to clean up" else join("; ") end' <<<"$out" 2>/dev/null || echo "$out")"
  done

  # 2. Events older than EVENTS_KEEP_DAYS days.
  local events="$STATE_DIR/events.jsonl" cutoff before after
  if [[ -f "$events" ]]; then
    cutoff=$(date -u -d "-$EVENTS_KEEP_DAYS days" +%Y-%m-%dT%H:%M:%SZ)
    before=$(grep -c . "$events" || true)
    after=$(jq -c --arg c "$cutoff" 'select(.ts >= $c)' "$events" | grep -c . || true)
    if (( before != after )); then
      say "cleanup: events: dropping $((before - after)) of $before older than $cutoff"
      $DRY_RUN || jq -c --arg c "$cutoff" 'select(.ts >= $c)' "$events" | write_atomic "$events"
    else
      say "cleanup: events: $before kept, none older than $EVENTS_KEEP_DAYS days"
    fi
  fi

  # 3. Records of closed tickets: launches (closed or ticket closed), resumes,
  #    orphans and alert markers.
  local keys key closed='[]' state
  keys=$( { launches | jq -r '.[] | "\(.repo)#\(.issue)"'
            json_file_or "$RESUMES" '{}' | jq -r 'keys[]'
            json_file_or "$ORPHANS" '[]' | jq -r '.[]'
            if [[ -d "$STATE_DIR/alerted" ]]; then
              # `|| true`: no ticket markers (only error:/needs_setup: ones) is not an error under pipefail.
              # A marker spells each "/" of the key %2F (marker_name).
              find "$STATE_DIR/alerted" -type f -printf '%f\n' | sed -n 's/^[a-z_]*://p' | { grep '#' || true; } | sed 's|%2F|/|g'
            fi; } | sort -u)
  for key in $keys; do
    full=${key%#*}; n=${key#*#}
    forge_backend "$full" >/dev/null 2>&1 || continue
    state=$(forge_issue_view "$full" "$n" state .state 2>/dev/null || echo "")
    [[ "$state" == "CLOSED" ]] && closed=$(jq -c --arg k "$key" '. + [$k]' <<<"$closed")
  done
  local drop
  drop=$(launches | jq --argjson closed "$closed" '[.[] | ("\(.repo)#\(.issue)") as $k | select(.closed_at != null or (($closed | index($k)) != null))] | length')
  say "cleanup: launches: dropping $drop closed record(s); $(jq -r 'length' <<<"$closed") closed ticket(s) forgotten in resumes, orphans and alerts"
  $DRY_RUN && return 0
  launches | jq -c --argjson closed "$closed" '[.[] | ("\(.repo)#\(.issue)") as $k | select(.closed_at == null and (($closed | index($k)) == null))]' | write_atomic "$LAUNCHES"
  json_file_or "$RESUMES" '{}' | jq -c --argjson closed "$closed" 'with_entries(select(.key as $k | $closed | index($k) | not))' | write_atomic "$RESUMES"
  json_file_or "$ORPHANS" '[]' | jq -c --argjson closed "$closed" 'map(select(. as $k | $closed | index($k) | not))' | write_atomic "$ORPHANS"
  for key in $(jq -r '.[]' <<<"$closed"); do
    rm -f "$STATE_DIR/alerted/"*":$(marker_name "$key")"
  done
  # 4. The page.
  render_dashboard
}

# ------------------------------------------------------------------- main

main() {
  if $CLEANUP; then
    take_lock_wait
    OWNER_LOGIN=$(owner)
    migrate_step
    cleanup_step
    $DRY_RUN && say "dry run: nothing changed"
    return 0
  fi
  take_lock
  OWNER_LOGIN=$(owner)
  OWNER_KEY="github.com/$OWNER_LOGIN"
  migrate_step
  load_agents
  record_step
  find_work

  local ready_count open_count
  ready_count=$(jq 'length' <<<"$READY")
  open_count=$(open_launches | jq 'length')
  if (( ready_count == 0 && open_count == 0 && RECORD_EVENTS == 0 && IN_FLIGHT_COUNT == 0 )); then
    say "nothing ready, nothing changed"
    save_last_tick idle
    return 0
  fi

  # A run can die while nothing on GitHub changes, so this runs even with
  # nothing ready.
  stale_step

  if (( ready_count == 0 )); then
    say "nothing ready ($IN_FLIGHT_COUNT in flight, $RECORD_EVENTS event(s), $STALE_ACTED stale action(s))"
    save_last_tick idle
    return 0
  fi

  pick_candidates
  if [[ "$(jq 'length' <<<"$CANDIDATES")" == "0" ]]; then
    save_last_tick idle
    return 0
  fi

  check_gate
  if ! gate_open; then
    save_last_tick "gate closed"
    return 0
  fi

  launch_candidates
  if (( FAILED_REPOS > 0 )); then
    save_last_tick "error: $FAILED_REPOS launch(es) failed, $LAUNCHED launched"
    # exit, not return: a failing main would re-enter the ERR trap, which
    # would overwrite last-tick.json and alert a second time.
    exit 1
  fi
  if $DRY_RUN; then
    say "dry run: nothing launched, nothing recorded"
  elif (( LAUNCHED > 0 )); then
    save_last_tick "launched $LAUNCHED"
  else
    save_last_tick idle
  fi
}

# Not `main || …`: that turns off errexit and the ERR trap for the whole tick,
# so a failed forge call runs on with empty JSON instead of stopping it.
main
