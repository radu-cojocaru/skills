#!/usr/bin/env bash
# Shared by every factory script: source "$(dirname "$0")/lib.sh".
# Sets HOME and PATH (cron's environment is minimal), locates the factory
# folders, loads config.env with defaults, and provides the helpers below.

set -euo pipefail

# Cron runs without HOME on some systems.
if [[ -z "${HOME:-}" ]]; then
  HOME=$(getent passwd "$(id -u)" | cut -d: -f6)
  export HOME
fi

# shellcheck disable=SC2155
FACTORY_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOCAL_DIR="$FACTORY_DIR/.local"
STATE_DIR="$LOCAL_DIR/state"
CONFIG="$LOCAL_DIR/config.env"

if [[ -f "$CONFIG" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG"
fi

# Defaults for every missing key. OWNER defaults lazily, see owner().
: "${SESSION_MAX_PCT:=70}"
: "${WEEKLY_MAX_PCT:=90}"
: "${DEFAULT_MODEL:=sonnet}"
: "${REPOS_DIR:=$HOME}"
: "${EXCLUDE_REPOS:=}"
: "${WWW_DIR:=/srv/ship-factory/www}"
: "${PUSHOVER_TOKEN:=}"
: "${PUSHOVER_USER:=}"
: "${STALE_MINUTES:=60}"
: "${NODE_BIN_DIR:=$HOME/.local/share/fnm/aliases/default/bin}"
# The one GitLab instance the factory ships from; empty turns GitLab off.
# glab uses its own login for it (glab auth login --hostname <host>).
: "${GITLAB_HOST:=}"

# node comes from fnm, whose shell hook cron never runs; claude is in ~/.local/bin.
# Prepended, not replaced: install.sh and setup-repo.sh run interactively,
# where gh or git may live elsewhere. Cron's PATH is the fallback.
export PATH="$NODE_BIN_DIR:$HOME/.local/bin:${PATH:-/usr/local/bin:/usr/bin:/bin}"

log() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >&2
}

# Exit 2 naming the first tool that is not on PATH.
require_tools() {
  local tool
  for tool in "$@"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      log "error: $tool is not on PATH ($PATH)"
      exit 2
    fi
  done
}

# write_atomic <path>: stdin -> <path>.tmp.$$ -> mv over <path>.
write_atomic() {
  local path=$1 tmp
  tmp="$path.tmp.$$"
  mkdir -p "$(dirname "$path")"
  cat >"$tmp"
  mv -f "$tmp" "$path"
}

# OWNER from config, else the logged-in GitHub user. Cached for the process.
owner() {
  if [[ -z "${OWNER:-}" ]]; then
    OWNER=$(forge_current_user github.com)
  fi
  echo "$OWNER"
}

# ------------------------------------------------------------ repo keys
#
# Every repo is keyed <host>/<full-path>: github.com/<owner>/<repo>, or
# gitlab.example.com/group/sub/project. Ticket keys are <repo key>#<n>.
# Keys written before this scheme were <owner>/<repo>; migrate_state rewrites
# them, and normalize_key reads one that slipped through.

# repo_host <key>: the host segment. repo_path <key>: the rest, the forge's
# full path (owner/repo on GitHub, what gh's --repo takes).
repo_host() { echo "${1%%/*}"; }
repo_path() { echo "${1#*/}"; }

# normalize_key <key>: an old <owner>/<repo>[#n] key as github.com/<owner>/<repo>[#n];
# a key that has a host already, unchanged. Old by shape: exactly two
# segments, and no dot in the first (GitHub logins cannot hold one; a host
# without a dot still has three or more segments).
normalize_key() {
  local k=$1 rest=${1#*/}
  if [[ "$k" == */* && "$rest" != */* && "${k%%/*}" != *.* ]]; then
    echo "github.com/$k"
  else
    echo "$k"
  fi
}

# The same rule in jq, for keys inside state files: `"$JQ_NORMALIZE_KEY ..."`.
# shellcheck disable=SC2016
JQ_NORMALIZE_KEY='def normalize_key: if (split("/") | length) == 2 and ((split("/")[0]) | contains(".") | not) then "github.com/" + . else . end;'

# clone_dir <key>: where the repo is cloned. A GitHub repo stays at
# $REPOS_DIR/<repo>, where clones lived before keys had hosts; any other
# forge at $REPOS_DIR/<host>/<full-path>.
clone_dir() {
  local key=$1
  if [[ "$(repo_host "$key")" == "github.com" ]]; then
    echo "$REPOS_DIR/${key##*/}"
  else
    echo "$REPOS_DIR/$key"
  fi
}

# repo_url <key>: the repo's web page.
repo_url() {
  echo "https://$1"
}

# ticket_url <key> issue|pr <n>: an issue's or a PR's web page. Prefer the
# url gh returned where there is one. GitLab spells them /-/issues/<n> and
# /-/merge_requests/<n>.
ticket_url() {
  local key=$1 kind=$2 n=$3
  if [[ "$(repo_host "$key")" == "github.com" ]]; then
    case "$kind" in
      pr) echo "https://$key/pull/$n" ;;
      *) echo "https://$key/issues/$n" ;;
    esac
  else
    case "$kind" in
      pr) echo "https://$key/-/merge_requests/$n" ;;
      *) echo "https://$key/-/issues/$n" ;;
    esac
  fi
}

# ready_issues_url <key>: the repo's open agent:ready issues, on its forge.
ready_issues_url() {
  if [[ "$(repo_host "$1")" == "github.com" ]]; then
    echo "https://$1/issues?q=is%3Aopen+label%3Aagent%3Aready"
  else
    echo "https://$1/-/issues?state=opened&label_name%5B%5D=agent%3Aready"
  fi
}

# setup_arg <key>: what setup-repo.sh takes for the repo: <owner>/<repo> on
# GitHub, the whole key (<host>/<full-path>) anywhere else.
setup_arg() {
  if [[ "$(repo_host "$1")" == "github.com" ]]; then repo_path "$1"; else echo "$1"; fi
}

# gitlab_projects: the repo keys of the set-up GitLab projects, one per
# line: every marker under state/setup/<GITLAB_HOST>/. The factory looks at
# these projects and no others on GitLab; it never searches the instance,
# where other people may use the same labels. Nothing when GitLab is off.
gitlab_projects() {
  [[ -n "$GITLAB_HOST" && -d "$STATE_DIR/setup/$GITLAB_HOST" ]] || return 0
  find "$STATE_DIR/setup/$GITLAB_HOST" -type f -printf "$GITLAB_HOST/%P\n" | sort
}

# ------------------------------------------------------------------ forge
#
# Every call to a forge goes through a dispatcher, forge_<op> <key> ...,
# which picks the backend from the key's host: github.com runs gh_<op>,
# GITLAB_HOST runs glab_<op>. Any other host, and GitLab while GITLAB_HOST is
# empty, fails with a clear error and calls no CLI.
# A key here is a repo key (<host>/<full-path>), or for the user and the
# cross-repo search an owner key (<host>/<owner>). Every backend prints the
# JSON its caller reads, in gh's shape.

# forge_backend <key>: the backend prefix for the key's host, or an error
# on stderr and exit 2.
forge_backend() {
  local host
  host=$(repo_host "$1")
  if [[ "$host" == github.com ]]; then
    echo gh
  elif [[ -n "$GITLAB_HOST" && "$host" == "$GITLAB_HOST" ]]; then
    echo glab
  elif [[ -z "$GITLAB_HOST" ]]; then
    log "error: $host ($1): not github.com, and GitLab is off (GITLAB_HOST is empty in config.env)"
    return 2
  else
    log "error: $host ($1): not github.com or GITLAB_HOST ($GITLAB_HOST)"
    return 2
  fi
}

# _forge <op> <key> [args...]: run <backend>_<op> <key> [args...].
_forge() {
  local op=$1 backend
  backend=$(forge_backend "$2") || return 2
  "${backend}_$op" "${@:2}"
}

forge_current_user()   { _forge current_user "$@"; }
forge_search_issues()  { _forge search_issues "$@"; }
forge_issue_view()     { _forge issue_view "$@"; }
forge_issue_list()     { _forge issue_list "$@"; }
forge_issue_edit_labels() { _forge issue_edit_labels "$@"; }
forge_issue_comment()  { _forge issue_comment "$@"; }
forge_pr_list()        { _forge pr_list "$@"; }
forge_pr_view()        { _forge pr_view "$@"; }
forge_label_list()     { _forge label_list "$@"; }
forge_label_create()   { _forge label_create "$@"; }
forge_clone()          { _forge clone "$@"; }

# --- GitHub backend. The key's path is what gh's --repo takes.

# gh_current_user <host>: the logged-in login.
gh_current_user() { gh api user -q .login; }

# gh_search_issues <owner key> <label> <json fields>: open issues on <label>
# across the owner's private, unarchived repos. gh search ANDs repeated
# --label flags, so one label per call.
gh_search_issues() {
  gh search issues --owner "$(repo_path "$1")" --label "$2" --state open \
    --visibility private --archived=false --json "$3" --limit 200
}

# gh_issue_view <key> <n> <json fields> [jq filter]
gh_issue_view() {
  gh issue view "$2" --repo "$(repo_path "$1")" --json "$3" ${4:+-q "$4"}
}

# gh_issue_list <key> <json fields> <label>...: open issues on any of the
# labels. One search ORs comma-separated label values.
gh_issue_list() {
  local key=$1 fields=$2 search
  shift 2
  search="label:$(printf '"%s",' "$@")"
  gh issue list --repo "$(repo_path "$key")" --state open --search "${search%,}" --json "$fields" --limit 50
}

# gh_issue_edit_labels <key> <n> <add> [remove...]: add one label, remove the rest.
gh_issue_edit_labels() {
  local key=$1 n=$2 add=$3 label args=()
  shift 3
  for label in "$@"; do args+=(--remove-label "$label"); done
  gh issue edit "$n" --repo "$(repo_path "$key")" --add-label "$add" "${args[@]}" >/dev/null
}

# gh_issue_comment <key> <n> <body>
gh_issue_comment() {
  gh issue comment "$2" --repo "$(repo_path "$1")" --body "$3" >/dev/null
}

# gh_pr_list <key>: open PRs, with the fields record.mjs reads.
gh_pr_list() {
  gh pr list --repo "$(repo_path "$1")" --state open --json number,title,body,url,headRefName --limit 50
}

# gh_pr_view <key> <n> <json fields> [jq filter]
gh_pr_view() {
  gh pr view "$2" --repo "$(repo_path "$1")" --json "$3" ${4:+-q "$4"}
}

# gh_label_list <key>: label names, one per line.
gh_label_list() {
  gh label list --repo "$(repo_path "$1")" --limit 200 --json name -q '.[].name'
}

# gh_label_create <key> <label>
gh_label_create() {
  gh label create "$2" --repo "$(repo_path "$1")" >/dev/null
}

# gh_clone <key> <dir>
gh_clone() {
  gh repo clone "$(repo_path "$1")" "$2" -- -q
}

# --- GitLab backend, for GITLAB_HOST. Every call is `glab api` against the
# REST API (glab's own subcommands do not promise stable JSON), with the
# project's full path URL-encoded as its id, and every result is mapped to
# the shape the gh_ function of the same op prints: number is the iid, state
# OPEN/CLOSED (MERGED for an MR), labels [{name}], url the web_url, and
# repository.nameWithOwner the key's path. Where gh takes a --json field
# list, these print exactly those fields, as gh does.

# The mappings, as jq definitions to prefix a filter with.
# shellcheck disable=SC2016
JQ_GITLAB='
  def gl_labels: [(.labels // [])[] | {name: (if type == "object" then .name else . end)}];
  def gl_issue($path): {
    repository: {nameWithOwner: $path, name: ($path | split("/") | last)},
    number: .iid, title, body: (.description // ""), labels: gl_labels,
    url: .web_url, createdAt: .created_at, updatedAt: .updated_at,
    state: (if .state == "opened" then "OPEN" else "CLOSED" end),
    stateReason: null};
  def gl_mr: {
    number: .iid, title, body: (.description // ""), url: .web_url,
    headRefName: .source_branch, baseRefName: .target_branch, labels: gl_labels,
    state: ({opened: "OPEN", locked: "OPEN", closed: "CLOSED", merged: "MERGED"}[.state] // "UNKNOWN")};
  def gl_comments: map(select(.system | not) | {body, createdAt: .created_at, author: {login: .author.username}});
  def only($fields): with_entries(select(.key as $k | $fields | split(",") | index($k)));
'

# _uri <text>: <text> percent-encoded, "/" included.
_uri() { jq -rn --arg s "$1" '$s | @uri'; }

# _glab_api <key> <endpoint> [glab api flags...]: the response body of
# <endpoint> under the key's project.
_glab_api() {
  glab api --hostname "$(repo_host "$1")" "projects/$(_uri "$(repo_path "$1")")/$2" "${@:3}"
}

# _glab_pages <key> <endpoint>: every page of a list, as one JSON array.
# Fails when glab does, or when any page is not an array: glab prints an
# HTTP error's body ({"message": ...}), which must not read as an item.
# No `|| return` on the call: under the tick's errexit its ERR trap then
# names the glab command that failed, and elsewhere the empty body fails jq.
_glab_pages() {
  local body
  body=$(_glab_api "$1" "$2" --paginate)
  jq -sce 'if length > 0 and all(.[]; type == "array") then add else error("not a list: \(.)") end' <<<"$body"
}

# glab_current_user <host>: the logged-in username.
glab_current_user() { glab api --hostname "$1" user | jq -r .username; }

# No instance-wide search on GitLab, by design: a shared instance may have
# other people on the same labels. The tick lists each set-up project
# (gitlab_projects) with forge_issue_list instead.
glab_search_issues() {
  log "error: $1: no instance-wide search on GitLab; list each set-up project instead"
  return 2
}

# glab_issue_list <key> <json fields> <label>...: open issues on any of the
# labels, one query per label (labels= ANDs), merged.
glab_issue_list() {
  local key=$1 fields=$2 label page all='[]'
  shift 2
  # Each page into a variable first: a failure inside a substitution that
  # is only an argument would be lost, and an outage would read as no issues.
  for label in "$@"; do
    page=$(_glab_pages "$key" "issues?state=opened&per_page=100&labels=$(_uri "$label")")
    [[ -n "$page" ]] || { log "error: $key: listing open $label issues failed"; return 1; }
    all=$(jq -c --argjson p "$page" '. + $p' <<<"$all")
  done
  jq -c --arg path "$(repo_path "$key")" --arg f "$fields" \
    "$JQ_GITLAB"' map(gl_issue($path)) | unique_by(.number) | map(only($f))' <<<"$all"
}

# glab_issue_view <key> <n> <json fields> [jq filter]. comments are the
# human notes, oldest first; closedByPullRequestsReferences the MRs that
# close it (closed_by), each with merged true or false.
glab_issue_view() {
  local key=$1 n=$2 fields=$3 filter=${4:-} issue comments='[]' closers='[]' out
  issue=$(_glab_api "$key" "issues/$n")
  if [[ ",$fields," == *,comments,* ]]; then
    comments=$(_glab_pages "$key" "issues/$n/notes?sort=asc&order_by=created_at&per_page=100" | jq -c "$JQ_GITLAB gl_comments")
  fi
  if [[ ",$fields," == *,closedByPullRequestsReferences,* ]]; then
    closers=$(_glab_pages "$key" "issues/$n/closed_by?per_page=100" \
      | jq -c 'map({number: .iid, url: .web_url, merged: (.state == "merged")})')
  fi
  out=$(jq -c --arg path "$(repo_path "$key")" --arg f "$fields" \
          --argjson comments "$comments" --argjson closers "$closers" \
          "$JQ_GITLAB"' gl_issue($path) + {comments: $comments, closedByPullRequestsReferences: $closers} | only($f)' <<<"$issue")
  if [[ -n "$filter" ]]; then jq -r "$filter" <<<"$out"; else echo "$out"; fi
}

# glab_issue_edit_labels <key> <n> <add> [remove...]: one edit.
glab_issue_edit_labels() {
  local key=$1 n=$2 add=$3 remove
  shift 3
  remove=$(IFS=,; echo "$*")
  _glab_api "$key" "issues/$n" -X PUT -f "add_labels=$add" ${remove:+-f "remove_labels=$remove"} >/dev/null
}

# glab_issue_comment <key> <n> <body>
glab_issue_comment() {
  _glab_api "$1" "issues/$2/notes" -X POST -f "body=$3" >/dev/null
}

# glab_pr_list <key>: open MRs, in the shape gh_pr_list prints.
glab_pr_list() {
  _glab_pages "$1" "merge_requests?state=opened&per_page=100" \
    | jq -c "$JQ_GITLAB"' map(gl_mr | {number, title, body, url, headRefName})'
}

# glab_pr_view <key> <n> <json fields> [jq filter]
glab_pr_view() {
  local key=$1 n=$2 fields=$3 filter=${4:-} mr comments='[]' out
  mr=$(_glab_api "$key" "merge_requests/$n")
  if [[ ",$fields," == *,comments,* ]]; then
    comments=$(_glab_pages "$key" "merge_requests/$n/notes?sort=asc&order_by=created_at&per_page=100" | jq -c "$JQ_GITLAB gl_comments")
  fi
  out=$(jq -c --arg f "$fields" --argjson comments "$comments" \
          "$JQ_GITLAB"' gl_mr + {comments: $comments} | only($f)' <<<"$mr")
  if [[ -n "$filter" ]]; then jq -r "$filter" <<<"$out"; else echo "$out"; fi
}

# glab_label_list <key>: label names, one per line, the project's and its
# groups' (a group label counts as present).
glab_label_list() {
  _glab_pages "$1" "labels?include_ancestor_groups=true&per_page=100" | jq -r '.[].name'
}

# glab_label_create <key> <label>: needs the Maintainer role. GitLab requires
# a color; gh picks one at random, this one is GitLab's default blue.
glab_label_create() {
  _glab_api "$1" labels -X POST -f "name=$2" -f "color=#428BCA" >/dev/null
}

# glab_clone <key> <dir>: glab clones <host>/<path> from its configured host,
# over the protocol set there.
glab_clone() {
  glab repo clone "$1" "$2" -- -q
}

# migrate_state <owner>: rewrite state written before keys had hosts.
# Idempotent: it finds old entries by shape, so it runs at the start of every
# tick and --cleanup, before anything reads state, and changes nothing once
# done. Call it holding the tick's lock. events.jsonl is history and is left
# as written: render.mjs reads its old keys as GitHub ones.
#   setup/<repo>                   -> setup/github.com/<owner>/<repo>
#   launches.json .full/.repo      -> .repo = github.com/<owner>/<repo>, no .full
#   resumes.json, snapshot.json    keys <owner>/<repo>#n -> github.com/<owner>/<repo>#n
#   orphans.json                   the same, for its entries
#   alerted/<kind>:<owner>__<repo>[#n]            -> alerted/<kind>:github.com%2F<owner>%2F<repo>[#n]
#   alerted/<kind>:github.com__<owner>__<repo>[#n] -> the same (see marker_name)
migrate_state() {
  local owner=$1 f name kind rest target old new
  # Setup markers: an old one is a plain file directly under setup/; new ones
  # sit under setup/<host>/, a directory.
  if [[ -d "$STATE_DIR/setup" ]]; then
    for f in "$STATE_DIR/setup"/*; do
      [[ -f "$f" ]] || continue
      target="$STATE_DIR/setup/github.com/$owner/$(basename "$f")"
      if [[ -e "$target" ]]; then
        rm -f "$f"
      else
        mkdir -p "$(dirname "$target")"
        mv "$f" "$target"
      fi
      log "migrate: setup/$(basename "$f") -> setup/github.com/$owner/$(basename "$f")"
    done
  fi

  _migrate_json() {
    local file="$STATE_DIR/$1" filter=$2
    [[ -f "$file" ]] || return 0
    old=$(jq -cS . "$file")
    new=$(jq -cS --arg owner "$owner" "$JQ_NORMALIZE_KEY $filter" <<<"$old")
    if [[ "$new" != "$old" ]]; then
      jq . <<<"$new" >/dev/null   # never write what does not parse
      write_atomic "$file" <<<"$new"
      log "migrate: $1 rewritten with host keys"
    fi
  }
  _migrate_json launches.json 'map(
      (if .full then (.full | normalize_key)
       elif ((.repo // "") | contains("/")) then (.repo | normalize_key)
       else "github.com/\($owner)/\(.repo)" end) as $k
      | .repo = $k | del(.full))'
  _migrate_json resumes.json 'with_entries(.key |= normalize_key)'
  _migrate_json snapshot.json 'with_entries(.key |= normalize_key)'
  _migrate_json orphans.json 'map(normalize_key) | unique'
  unset -f _migrate_json

  # Alert markers for a repo or ticket spelled "/" as "__", and before hosts
  # had no host: <kind>:<owner>__<repo>[#n] (no dot before the first "__": a
  # login has none, a host has) or <kind>:github.com__<owner>__<repo>[#n].
  # Both become <kind>:github.com%2F<owner>%2F<repo>[#n]. Only the first one
  # or two "__" are separators: a repo name may hold "__" itself. Nothing
  # but GitHub had markers then.
  if [[ -d "$STATE_DIR/alerted" ]]; then
    for f in "$STATE_DIR/alerted"/*; do
      [[ -f "$f" ]] || continue
      name=$(basename "$f"); kind=${name%%:*}; rest=${name#*:}
      case "$kind" in failed|held|orphan|needs_setup) ;; *) continue ;; esac
      [[ "$rest" == *__* && "$rest" != *%2F* ]] || continue
      [[ "$rest" == github.com__* ]] && rest=${rest#github.com__}
      [[ "${rest%%__*}" != *.* ]] || continue
      target="$STATE_DIR/alerted/$kind:github.com%2F${rest%%__*}%2F${rest#*__}"
      if [[ -e "$target" ]]; then rm -f "$f"; else mv "$f" "$target"; fi
    done
  fi
  return 0
}

# marker_name <key>: an alert marker's file name for <key>, each "/" spelled
# %2F. Unambiguous both ways: no host, owner, repo or GitLab path holds a
# "%". (Markers once spelled "/" as "__", which a nested GitLab path or a
# GitHub repo named a__b made lossy; migrate_state rewrites them.)
marker_name() { echo "${1//\//%2F}"; }

# marker_key <name>: the key a marker name spells.
marker_key() { echo "${1//%2F//}"; }

# alert <key> <title> <message> [url]: one Pushover alert per key, until the
# key's marker is removed (forget_run_alerts on a new run, --cleanup on a
# closed ticket). GitHub does not notify you about your own account's
# actions, so this is the only notification path. Without the keys, log only.
# A failed POST is logged and never fails the caller.
alert() {
  local key=$1 title=$2 message=$3 url=${4:-}
  local file
  file="$STATE_DIR/alerted/$(marker_name "$key")"
  if [[ -e "$file" ]]; then
    return 0
  fi
  log "alert [$key] $title: $message ${url:+($url)}"
  if [[ -n "$PUSHOVER_TOKEN" && -n "$PUSHOVER_USER" ]]; then
    if ! curl -s -m 10 -o /dev/null -X POST https://api.pushover.net/1/messages.json \
        --data-urlencode "token=$PUSHOVER_TOKEN" \
        --data-urlencode "user=$PUSHOVER_USER" \
        --data-urlencode "title=$title" \
        --data-urlencode "message=$message" \
        --data-urlencode "url=$url"; then
      log "alert [$key]: pushover POST failed"
    fi
  fi
  mkdir -p "$(dirname "$file")"
  : >"$file"
}

# forget_run_alerts <repo key#n>: drop the ticket's failed: and held:
# markers so a new run (a relabel to agent:ready, a launch) can alert once
# more. Markers for other keys are kept.
forget_run_alerts() {
  local key
  key=$(marker_name "$1")
  rm -f "$STATE_DIR/alerted/failed:$key" "$STATE_DIR/alerted/held:$key"
}

# append_event <json>: one line onto state/events.jsonl, through a temp file.
# Call it only while holding the tick's lock.
append_event() {
  local events="$STATE_DIR/events.jsonl" line
  line=$(jq -c . <<<"$1")
  { if [[ -f "$events" ]]; then cat "$events"; fi; echo "$line"; } | write_atomic "$events"
}

# launches_json: launches.json, or [] when there is none.
launches_json() {
  if [[ -f "$STATE_DIR/launches.json" ]]; then cat "$STATE_DIR/launches.json"; else echo '[]'; fi
}

# agents_json: `claude agents --json --all`, fetched once per process. A local
# call that starts no session. Set AGENTS_JSON to override.
agents_json() {
  if [[ -z "${AGENTS_JSON:-}" ]]; then
    AGENTS_JSON=$(claude agents --json --all 2>/dev/null || true)
    [[ -z "$AGENTS_JSON" ]] && AGENTS_JSON='[]'
  fi
  echo "$AGENTS_JSON"
}

# ticket_session <repo key> <issue>: the background session for a ticket,
# as one JSON object, or nothing. Its name is ship-<n> or ship-<n>-… AND its
# cwd is the repo's clone (clone_dir) or inside it: issue numbers repeat
# across repos.
# The one recorded in resumes.json wins, then the one in launches.json, else
# the newest startedAt.
ticket_session() {
  local key=$1 issue=$2 clone preferred
  clone=$(clone_dir "$key")
  preferred=""
  if [[ -f "$STATE_DIR/resumes.json" ]]; then
    preferred=$(jq -r --arg k "$key#$issue" '.[$k].session_id // empty' "$STATE_DIR/resumes.json")
  fi
  [[ -z "$preferred" ]] && preferred=$(launches_json | jq -r --arg key "$key" --argjson issue "$issue" \
    '[.[] | select(.repo == $key and .issue == $issue)] | last | .session_id // empty')
  # The recorded id matches whatever its name: a resumed copy is listed under
  # its prompt ("continue") once it stops.
  agents_json | jq -c --arg n "$issue" --arg c "$clone" --arg pref "$preferred" '
    [.[] | select(.kind == "background"
                  and (($pref != "" and .id == $pref)
                       or (((.name == "ship-" + $n) or (.name | startswith("ship-" + $n + "-")))
                           and (.cwd == $c or (.cwd | startswith($c + "/"))))))]
    | ((map(select($pref != "" and .id == $pref)) | first) // (sort_by(.startedAt) | last) // empty)'
}

# transcript_path <session json>: the session's transcript,
# ~/.claude/projects/<project folder>/<sessionId>.jsonl, or nothing.
# Found by session id, not built from .cwd: /ship-bg moves into a worktree,
# so the transcript lands in the worktree's project folder while .cwd still
# names the clone. Claude Code also turns every non-alphanumeric character
# into "-" in the folder name, not only "/". The newest match wins.
transcript_path() {
  local sid path best=""
  sid=$(jq -r '.sessionId // empty' <<<"$1")
  [[ -z "$sid" ]] && return 0
  for path in "$HOME"/.claude/projects/*/"$sid".jsonl; do
    [[ -f "$path" ]] || continue
    if [[ -z "$best" || "$path" -nt "$best" ]]; then best=$path; fi
  done
  [[ -n "$best" ]] && echo "$best"
  return 0
}

# session_is_live <session json>: state working or blocked AND the transcript
# changed in the last STALE_MINUTES. A session that dies mid-step keeps
# reading `working` forever, and the daemon restores that state on restart
# (see ticketIsClosed() in claude/skills/ship-cleanup/ship-cleanup.mjs).
session_is_live() {
  local s=$1 state path
  [[ -z "$s" ]] && return 1
  state=$(jq -r '.state // ""' <<<"$s")
  [[ "$state" == "working" || "$state" == "blocked" ]] || return 1
  path=$(transcript_path "$s")
  [[ -f "$path" ]] || return 1
  [[ -n "$(find "$path" -mmin "-$STALE_MINUTES" 2>/dev/null)" ]]
}

# live_session <repo key> <issue>: prints the id of the ticket's live
# session, or nothing.
live_session() {
  local s
  s=$(ticket_session "$1" "$2")
  if session_is_live "$s"; then
    jq -r '.id' <<<"$s"
  fi
}

# repo_is_trusted <dir>: true when <dir> or any ancestor has accepted the
# trust dialog in ~/.claude.json. Trust is inherited, so a clone inside a
# trusted folder passes. Reads the file only; never writes it.
repo_is_trusted() {
  local dir=$1 claude_json="$HOME/.claude.json"
  [[ -f "$claude_json" ]] || return 1
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  while :; do
    if [[ "$(jq -r --arg d "$dir" '.projects[$d].hasTrustDialogAccepted // false' "$claude_json")" == "true" ]]; then
      return 0
    fi
    [[ "$dir" == "/" ]] && return 1
    dir=$(dirname "$dir")
  done
}
