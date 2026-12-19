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

# ------------------------------------------------------------------ forge
#
# Every call to a forge goes through a dispatcher, forge_<op> <key> ...,
# which picks the backend from the key's host: github.com runs gh_<op>. Only
# the GitHub backend exists so far; any other host fails with a clear error.
# A key here is a repo key (<host>/<full-path>), or for the user and the
# cross-repo search an owner key (<host>/<owner>). Every backend prints the
# JSON its caller reads, in gh's shape.

# forge_backend <key>: the backend prefix for the key's host, or an error
# on stderr and exit 2.
forge_backend() {
  local host
  host=$(repo_host "$1")
  case "$host" in
    github.com) echo gh ;;
    *)
      log "error: $host ($1): only GitHub is supported so far; GitLab support is not built yet"
      return 2
      ;;
  esac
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

# gh_issue_list <key> <search> <json fields>: open issues matching <search>.
gh_issue_list() {
  gh issue list --repo "$(repo_path "$1")" --state open --search "$2" --json "$3" --limit 50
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

# migrate_state <owner>: rewrite state written before keys had hosts.
# Idempotent: it finds old entries by shape, so it runs at the start of every
# tick and --cleanup, before anything reads state, and changes nothing once
# done. Call it holding the tick's lock. events.jsonl is history and is left
# as written: render.mjs reads its old keys as GitHub ones.
#   setup/<repo>                   -> setup/github.com/<owner>/<repo>
#   launches.json .full/.repo      -> .repo = github.com/<owner>/<repo>, no .full
#   resumes.json, snapshot.json    keys <owner>/<repo>#n -> github.com/<owner>/<repo>#n
#   orphans.json                   the same, for its entries
#   alerted/<kind>:<owner>__<repo>[#n] -> alerted/<kind>:github.com__<owner>__<repo>[#n]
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

  # Alert markers for a repo or ticket: <kind>:<owner>__<repo>[#n]. An old
  # one has no dot before its first "__" (a login has none, a host has).
  if [[ -d "$STATE_DIR/alerted" ]]; then
    for f in "$STATE_DIR/alerted"/*; do
      [[ -f "$f" ]] || continue
      name=$(basename "$f"); kind=${name%%:*}; rest=${name#*:}
      case "$kind" in failed|held|orphan|needs_setup) ;; *) continue ;; esac
      [[ "$rest" == *__* && "${rest%%__*}" != *.* ]] || continue
      target="$STATE_DIR/alerted/$kind:github.com__$rest"
      if [[ -e "$target" ]]; then rm -f "$f"; else mv "$f" "$target"; fi
    done
  fi
  return 0
}

# alert <key> <title> <message> [url]: one Pushover alert per key, until the
# key's marker is removed (forget_run_alerts on a new run, --cleanup on a
# closed ticket). GitHub does not notify you about your own account's
# actions, so this is the only notification path. Without the keys, log only.
# A failed POST is logged and never fails the caller.
alert() {
  local key=$1 title=$2 message=$3 url=${4:-}
  local file="$STATE_DIR/alerted/${key//\//__}"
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
  local key=${1//\//__}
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
