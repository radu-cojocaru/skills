#!/usr/bin/env bash
# Tests for lib.sh's repo keys and migrate_state. Run by test.sh. Each test
# runs in a subshell with its own HOME, so lib.sh finds its state under it.
set -euo pipefail
cd "$(dirname "$0")"

fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [[ "$1" == "$2" ]] || fail "$3: got '$1', want '$2'"; }

# A scratch factory: lib.sh puts STATE_DIR beside itself, so copy it into a
# temp dir and point HOME there too.
scratch() {
  local tmp
  tmp=$(mktemp -d)
  mkdir -p "$tmp/factory"
  cp lib.sh "$tmp/factory/"
  echo "$tmp"
}

# -------------------------------------------------- clone_dir and URLs
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  export HOME=$tmp REPOS_DIR=/srv/repos
  source "$tmp/factory/lib.sh"

  eq "$(clone_dir github.com/owner/app)" /srv/repos/app "clone_dir github"
  eq "$(clone_dir gitlab.example.com/group/sub/project)" /srv/repos/gitlab.example.com/group/sub/project "clone_dir nested"

  eq "$(ticket_url github.com/owner/app issue 5)" https://github.com/owner/app/issues/5 "ticket_url github issue"
  eq "$(ticket_url github.com/owner/app pr 7)" https://github.com/owner/app/pull/7 "ticket_url github pr"
  eq "$(ticket_url gitlab.example.com/group/sub/project issue 5)" https://gitlab.example.com/group/sub/project/-/issues/5 "ticket_url nested issue"
  eq "$(ticket_url gitlab.example.com/group/sub/project pr 7)" https://gitlab.example.com/group/sub/project/-/merge_requests/7 "ticket_url nested pr"
  eq "$(repo_url gitlab.example.com/group/sub/project)" https://gitlab.example.com/group/sub/project "repo_url"

  eq "$(repo_host gitlab.example.com/group/sub/project)" gitlab.example.com "repo_host"
  eq "$(repo_path gitlab.example.com/group/sub/project)" group/sub/project "repo_path nested"
  eq "$(repo_path github.com/owner/app)" owner/app "repo_path github"

  eq "$(normalize_key owner/app)" github.com/owner/app "normalize_key old"
  eq "$(normalize_key owner/app#5)" github.com/owner/app#5 "normalize_key old ticket"
  eq "$(normalize_key github.com/owner/app#5)" github.com/owner/app#5 "normalize_key new"
  eq "$(normalize_key gitlab/group/project)" gitlab/group/project "normalize_key dotless host"
  eq "$(jq -rn "$JQ_NORMALIZE_KEY"' "owner/app#5" | normalize_key')" github.com/owner/app#5 "jq normalize_key old"
  eq "$(jq -rn "$JQ_NORMALIZE_KEY"' "gitlab.example.com/g/p#5" | normalize_key')" gitlab.example.com/g/p#5 "jq normalize_key new"
)
echo "repo keys: ok"

# ------------------------------------------------------------ migration
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  export HOME=$tmp REPOS_DIR=$tmp/repos STALE_MINUTES=60
  source "$tmp/factory/lib.sh"
  S=$STATE_DIR
  mkdir -p "$S/setup" "$S/alerted" "$REPOS_DIR/app"

  # Old state: a launch in flight for owner/app#5, already resumed once.
  : >"$S/setup/app"
  : >"$S/setup/web"
  cat >"$S/launches.json" <<'EOF'
[{"repo":"app","full":"owner/app","issue":5,"title":"T","name":"ship-5-t","model":"opus","session_id":"bg-launch","launched_at":"2026-12-19T10:00:00Z","closed_at":null}]
EOF
  echo '{"owner/app#5":{"session_id":"bg-resumed","resumed_at":"2026-12-19T11:00:00Z"}}' >"$S/resumes.json"
  echo '["owner/web#9"]' >"$S/orphans.json"
  echo '{"owner/app#5":{"labels":["agent:working"],"title":"T","url":"u"}}' >"$S/snapshot.json"
  : >"$S/alerted/failed:owner__app#5"
  : >"$S/alerted/needs_setup:owner__new"
  : >"$S/alerted/error:tick"
  : >"$S/alerted/error:2026-10-21T10:32:17Z"
  echo '{"ts":"2026-12-19T10:00:00Z","type":"launch","repo":"owner/app","issue":5}' >"$S/events.jsonl"
  events_before=$(cat "$S/events.jsonl")

  migrate_state owner 2>/dev/null

  [[ -f "$S/setup/github.com/owner/app" && -f "$S/setup/github.com/owner/web" ]] || fail "setup markers not moved"
  [[ ! -e "$S/setup/app" && ! -e "$S/setup/web" ]] || fail "old setup markers left behind"
  eq "$(jq -c '.[0] | [.repo, has("full"), .session_id]' "$S/launches.json")" '["github.com/owner/app",false,"bg-launch"]' "launches.json"
  eq "$(jq -c 'keys' "$S/resumes.json")" '["github.com/owner/app#5"]' "resumes.json"
  eq "$(jq -c . "$S/orphans.json")" '["github.com/owner/web#9"]' "orphans.json"
  eq "$(jq -c 'keys' "$S/snapshot.json")" '["github.com/owner/app#5"]' "snapshot.json"
  eq "$(cd "$S/alerted" && ls | sort | paste -sd' ')" \
    'error:2026-10-21T10:32:17Z error:tick failed:github.com__owner__app#5 needs_setup:github.com__owner__new' "alerted/"
  eq "$(cat "$S/events.jsonl")" "$events_before" "events.jsonl is left as written"

  # Again: nothing changes, not even a file's mtime.
  before=$(cd "$S" && find . -type f ! -name lock -printf '%p %T@\n' | sort; cat "$S"/*.json)
  sleep 0.01
  migrate_state owner 2>/dev/null
  after=$(cd "$S" && find . -type f ! -name lock -printf '%p %T@\n' | sort; cat "$S"/*.json)
  eq "$after" "$before" "second migration changes nothing"

  # The in-flight run still resolves to its session. resumes.json wins over
  # launches.json; without it, the launch's session id; without either, the
  # name and the clone.
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$HOME/.claude/projects/p"
  : >"$HOME/.claude/projects/p/sid-resumed.jsonl"
  export AGENTS_JSON='[
    {"kind":"background","id":"bg-launch","sessionId":"sid-launch","name":"ship-5-t","cwd":"'"$REPOS_DIR"'/app","state":"done","startedAt":"2026-12-19T10:00:00Z"},
    {"kind":"background","id":"bg-resumed","sessionId":"sid-resumed","name":"continue","cwd":"'"$REPOS_DIR"'/app/.claude/worktrees/issue-5","state":"working","startedAt":"'"$now"'"}
  ]'
  eq "$(ticket_session github.com/owner/app 5 | jq -r .id)" bg-resumed "ticket_session after migration"
  eq "$(live_session github.com/owner/app 5)" bg-resumed "live_session after migration"
  echo '{}' >"$S/resumes.json"
  eq "$(ticket_session github.com/owner/app 5 | jq -r .id)" bg-launch "ticket_session from launches.json"
  echo '[]' >"$S/launches.json"
  AGENTS_JSON=$(jq -c 'map(select(.id == "bg-launch"))' <<<"$AGENTS_JSON")
  eq "$(ticket_session github.com/owner/app 5 | jq -r .id)" bg-launch "ticket_session by name and clone"
  eq "$(ticket_session github.com/other/app2 5)" "" "ticket_session in another repo's clone"
)
echo "migrate_state: ok"

# A marker written by the new setup-repo.sh beside an old one for the same
# repo: the old one goes, the new one stays.
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  export HOME=$tmp
  source "$tmp/factory/lib.sh"
  mkdir -p "$STATE_DIR/setup/github.com/owner"
  : >"$STATE_DIR/setup/app"; : >"$STATE_DIR/setup/github.com/owner/app"
  migrate_state owner 2>/dev/null
  eq "$(cd "$STATE_DIR/setup" && find . -type f | sort | paste -sd' ')" ./github.com/owner/app "markers after a double write"
  # No state at all: nothing to do, nothing created.
  rm -rf "$STATE_DIR"; mkdir -p "$STATE_DIR"
  migrate_state owner 2>/dev/null
  eq "$(ls -A "$STATE_DIR")" "" "empty state stays empty"
)
echo "migrate_state edge cases: ok"

# ------------------------------------------------------------- forge dispatch
# A fake gh on PATH prints its arguments joined by "|" and logs them to
# $tmp/calls, so each test sees the exact call the GitHub backend makes,
# even one whose output the backend discards.
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  export HOME=$tmp CALLS=$tmp/calls
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
line=$(IFS='|'; echo "$*")
echo "$line" >>"$CALLS"
echo "$line"
GH
  chmod +x "$tmp/bin/gh"
  source "$tmp/factory/lib.sh"
  PATH="$tmp/bin:$PATH"

  eq "$(forge_backend github.com/owner/app)" gh "backend for github.com"
  eq "$(forge_issue_view github.com/owner/app 5 state,labels)" \
    'issue|view|5|--repo|owner/app|--json|state,labels' "issue_view"
  eq "$(forge_issue_view github.com/owner/app 5 comments '.comments[-1].body // ""')" \
    'issue|view|5|--repo|owner/app|--json|comments|-q|.comments[-1].body // ""' "issue_view with a jq filter"
  eq "$(forge_search_issues github.com/owner agent:ready number,url)" \
    'search|issues|--owner|owner|--label|agent:ready|--state|open|--visibility|private|--archived=false|--json|number,url|--limit|200' "search_issues"
  eq "$(forge_pr_view github.com/owner/app 7 comments)" 'pr|view|7|--repo|owner/app|--json|comments' "pr_view"

  # Edits and comments print nothing, as the inline gh calls did.
  : >"$CALLS"
  eq "$(forge_issue_edit_labels github.com/owner/app 5 agent:failed agent:working agent:review)" "" "issue_edit_labels is quiet"
  eq "$(cat "$CALLS")" 'issue|edit|5|--repo|owner/app|--add-label|agent:failed|--remove-label|agent:working|--remove-label|agent:review' "issue_edit_labels"
  : >"$CALLS"
  forge_issue_edit_labels github.com/owner/app 5 agent:failed
  eq "$(cat "$CALLS")" 'issue|edit|5|--repo|owner/app|--add-label|agent:failed' "issue_edit_labels, nothing to remove"
  : >"$CALLS"
  eq "$(forge_issue_comment github.com/owner/app 5 'two
lines')" "" "issue_comment is quiet"
  eq "$(cat "$CALLS")" 'issue|comment|5|--repo|owner/app|--body|two
lines' "issue_comment"

  # Any host but github.com fails clearly, with exit 2, and never reaches gh.
  : >"$CALLS"
  for op in forge_issue_view forge_search_issues forge_issue_edit_labels forge_issue_comment forge_pr_list forge_clone; do
    if out=$($op gitlab.example.com/group/sub/project 5 x 2>&1); then fail "$op on gitlab: expected an error"; fi
    [[ "$out" == *"gitlab.example.com"*"only GitHub is supported so far"* ]] || fail "$op on gitlab: unclear error '$out'"
  done
  eq "$(cat "$CALLS")" "" "gh is never called for another host"
  set +e; forge_issue_view gitlab.example.com/g/p 5 state >/dev/null 2>&1; code=$?; set -e
  eq "$code" 2 "exit code for an unsupported host"
)
echo "forge dispatch: ok"
