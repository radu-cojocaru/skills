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
    'error:2026-10-21T10:32:17Z error:tick failed:github.com%2Fowner%2Fapp#5 needs_setup:github.com%2Fowner%2Fnew' "alerted/"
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
  eq "$(forge_issue_list github.com/owner/app number agent:working agent:review agent:done)" \
    'issue|list|--repo|owner/app|--state|open|--search|label:"agent:working","agent:review","agent:done"|--json|number|--limit|50' "issue_list ORs its labels"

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

  # With GITLAB_HOST empty, any host but github.com fails clearly, with exit
  # 2, and reaches neither gh nor glab.
  cp "$tmp/bin/gh" "$tmp/bin/glab"
  : >"$CALLS"
  for op in forge_issue_view forge_search_issues forge_issue_list forge_issue_edit_labels forge_issue_comment forge_pr_list forge_label_create forge_clone; do
    if out=$($op gitlab.example.com/group/sub/project 5 x 2>&1); then fail "$op on gitlab: expected an error"; fi
    [[ "$out" == *"gitlab.example.com"*"GitLab is off"* ]] || fail "$op on gitlab: unclear error '$out'"
  done
  eq "$(cat "$CALLS")" "" "no CLI is called for GitLab while it is off"
  eq "$(gitlab_projects)" "" "no GitLab projects while it is off"
  # On, it serves its own host only.
  GITLAB_HOST=gitlab.example.com
  eq "$(forge_backend gitlab.example.com/group/sub/project)" glab "backend for GITLAB_HOST"
  if out=$(forge_issue_view gitlab.other.example/g/p 5 state 2>&1); then fail "another GitLab host: expected an error"; fi
  [[ "$out" == *"gitlab.other.example"*"not github.com or GITLAB_HOST"* ]] || fail "another host: unclear error '$out'"
  eq "$(cat "$CALLS")" "" "nothing is called for a host that is neither"
  GITLAB_HOST=
  set +e; forge_issue_view gitlab.example.com/g/p 5 state >/dev/null 2>&1; code=$?; set -e
  eq "$code" 2 "exit code for an unsupported host"
)
echo "forge dispatch: ok"

# ----------------------------------------------------------- alert markers
# A marker spells "/" as %2F, so a nested GitLab path and a GitHub repo
# whose name holds "__" both decode back to their key.
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  export HOME=$tmp
  source "$tmp/factory/lib.sh"
  for key in "gitlab.example.com/group/sub/project#4" "github.com/owner/my__repo#5" "github.com/owner/app"; do
    eq "$(marker_key "$(marker_name "$key")")" "$key" "marker round trip for $key"
  done
  alert "failed:gitlab.example.com/group/sub/project#4" "t" "m" 2>/dev/null
  [[ -f "$STATE_DIR/alerted/failed:gitlab.example.com%2Fgroup%2Fsub%2Fproject#4" ]] || fail "alert marker for a nested path"
  forget_run_alerts "gitlab.example.com/group/sub/project#4"
  [[ ! -e "$STATE_DIR/alerted/failed:gitlab.example.com%2Fgroup%2Fsub%2Fproject#4" ]] || fail "forget_run_alerts for a nested path"

  # Markers written with "__" move to %2F; a repo name's own "__" stays.
  : >"$STATE_DIR/alerted/failed:github.com__owner__my__repo#5"
  : >"$STATE_DIR/alerted/held:owner__app#6"
  : >"$STATE_DIR/alerted/held:github.com%2Fowner%2Fdone#7"
  migrate_state owner 2>/dev/null
  eq "$(cd "$STATE_DIR/alerted" && ls | sort | paste -sd' ')" \
    'failed:github.com%2Fowner%2Fmy__repo#5 held:github.com%2Fowner%2Fapp#6 held:github.com%2Fowner%2Fdone#7' "markers migrated to %2F"
)
echo "alert markers: ok"

# ----------------------------------------------------------- GitLab backend
# A fake glab logs its arguments joined by "|" to $CALLS and answers `glab
# api` from GitLab-shaped fixtures: the first line of $ROUTES whose glob
# matches the endpoint names the file ("?" in a glob matches any one
# character, so the longer routes go first). Each glab_ function must print what
# the gh_ function of the same op prints for the same ticket.
SRC=$PWD
FX=$SRC/fixtures/gitlab
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  export HOME=$tmp CALLS=$tmp/calls ROUTES=$tmp/routes FX GITLAB_HOST=gitlab.example.com
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/glab" <<'GLAB'
#!/usr/bin/env bash
(IFS='|'; echo "$*") >>"$CALLS"
[[ "$1" == api ]] || exit 0
[[ "$2" == --hostname ]] || { echo "glab api without --hostname" >&2; exit 1; }
ep=$4
while IFS=$'\t' read -r glob file; do
  # shellcheck disable=SC2053
  [[ "$file" == /* ]] || file=$FX/$file
  if [[ "$ep" == $glob ]]; then cat "$file"; exit 0; fi
done <"$ROUTES"
echo "fake glab: no route for $ep" >&2
exit 1
GLAB
  chmod +x "$tmp/bin/glab"
  P='projects/group%2Fsub%2Fapp'
  printf '%s\t%s\n' \
    "$P/issues/5/notes?*" notes.json \
    "$P/issues/4/closed_by?*" closed-by.json \
    "$P/issues/5" issue-5.json \
    "$P/issues/4" issue-4-closed.json \
    "$P/issues?*labels=agent%3Aready" issues-ready.json \
    "$P/issues?*labels=agent%3Aworking" issues-working.json \
    "$P/issues?*labels=agent%3Areview" issues-working.json \
    "$P/merge_requests/10/notes?*" notes.json \
    "$P/merge_requests/10" mr-10.json \
    "$P/merge_requests?*" mrs.json \
    "$P/labels?*" labels.json \
    "$P/labels" labels.json \
    "user" user.json >"$ROUTES"
  source "$tmp/factory/lib.sh"
  PATH="$tmp/bin:$PATH"
  K=gitlab.example.com/group/sub/app
  same() { eq "$(jq -cS . <<<"$1")" "$(jq -cS . <<<"$2")" "$3"; }

  eq "$(glab_current_user gitlab.example.com)" dev "current_user"

  # Search shape (what gh search issues prints), one query per label, an
  # issue under two labels once, oldest number first.
  same "$(forge_issue_list $K repository,number,title,labels,createdAt,url agent:working agent:review agent:ready)" '[
    {"repository":{"name":"app","nameWithOwner":"group/sub/app"},"number":5,"title":"Add the export","labels":[{"name":"agent:working"},{"name":"model:opus"}],"createdAt":"2026-12-01T10:00:00.000Z","url":"https://gitlab.example.com/group/sub/app/-/issues/5"},
    {"repository":{"name":"app","nameWithOwner":"group/sub/app"},"number":6,"title":"Older ready","labels":[{"name":"agent:ready"},{"name":"model:opus"}],"createdAt":"2026-12-04T10:00:00.000Z","url":"https://gitlab.example.com/group/sub/app/-/issues/6"},
    {"repository":{"name":"app","nameWithOwner":"group/sub/app"},"number":7,"title":"Newer ready","labels":[{"name":"agent:ready"}],"createdAt":"2026-12-05T10:00:00.000Z","url":"https://gitlab.example.com/group/sub/app/-/issues/7"}]' "issue_list"
  same "$(forge_issue_list $K number agent:working)" '[{"number":5}]' "issue_list, number only"
  eq "$(grep -c 'issues?' "$CALLS")" 4 "one query per label"

  same "$(forge_issue_view $K 5 state,labels)" '{"state":"OPEN","labels":[{"name":"agent:working"},{"name":"model:opus"}]}' "issue_view state,labels"
  eq "$(forge_issue_view $K 5 comments '.comments[-1].body // ""')" "Run stopped: tests failed.
Details below." "issue_view last comment skips system notes"
  : >"$CALLS"
  same "$(forge_issue_view $K 4 state,stateReason,title,url,closedByPullRequestsReferences)" '{
    "state":"CLOSED","stateReason":null,"title":"Fix the import","url":"https://gitlab.example.com/group/sub/app/-/issues/4",
    "closedByPullRequestsReferences":[
      {"number":8,"url":"https://gitlab.example.com/group/sub/app/-/merge_requests/8","merged":false},
      {"number":9,"url":"https://gitlab.example.com/group/sub/app/-/merge_requests/9","merged":true}]}' "issue_view closed, with closers"
  eq "$(cut -d'|' -f4 "$CALLS" | paste -sd' ')" "projects/group%2Fsub%2Fapp/issues/4 projects/group%2Fsub%2Fapp/issues/4/closed_by?per_page=100" "issue_view asks for closers only when named"

  # The issue view feeds record.mjs, which must read the merged MR.
  look=$(forge_issue_view $K 4 state,stateReason,labels,closedByPullRequestsReferences)
  eq "$(jq -nc --argjson look "$look" --arg k "$K#4" \
          '{now: "2026-12-20T00:00:00Z", snapshot: {($k): {labels: ["agent:done"], title: "Fix the import", url: "u"}}, issues: [], prs: {}, lookups: {($k): $look}, launches: [], live: []}' \
        | node "$SRC/record.mjs" | jq -c '.events[0] | [.type, .pr.number]')" '["merged",9]' "record.mjs reads a merged GitLab issue"

  prs=$(forge_pr_list $K)
  same "$prs" '[{"number":10,"title":"Add the export","body":"Closes #5\n\nMore.","url":"https://gitlab.example.com/group/sub/app/-/merge_requests/10","headRefName":"issue-5-export"}]' "pr_list"
  # The path goes second: record.mjs runs its main when argv[1] names it.
  eq "$(node -e 'import(process.argv[2]).then(m => process.stdout.write(String(m.prFor(JSON.parse(process.argv[1]), 5).number)))' "$prs" "$SRC/record.mjs" </dev/null)" 10 "record.mjs finds the MR for #5"
  same "$(forge_pr_view $K 10 state,headRefName,labels)" '{"state":"OPEN","headRefName":"issue-5-export","labels":[{"name":"no-automerge"}]}' "pr_view"
  eq "$(forge_pr_view $K 10 comments '[.comments[].body | select(test("stopped"; "i"))] | last // ""')" "Run stopped: tests failed.
Details below." "pr_view comments"

  eq "$(forge_label_list $K | paste -sd' ')" "agent:ready draft" "label_list, group labels included"

  # Writes print nothing; each is one call.
  : >"$CALLS"
  eq "$(forge_issue_edit_labels $K 5 agent:failed agent:working agent:review)" "" "issue_edit_labels is quiet"
  eq "$(cat "$CALLS")" "api|--hostname|gitlab.example.com|$P/issues/5|-X|PUT|-f|add_labels=agent:failed|-f|remove_labels=agent:working,agent:review" "issue_edit_labels"
  : >"$CALLS"
  forge_issue_edit_labels $K 5 agent:working
  eq "$(cat "$CALLS")" "api|--hostname|gitlab.example.com|$P/issues/5|-X|PUT|-f|add_labels=agent:working" "issue_edit_labels, nothing to remove"
  : >"$CALLS"
  printf '%s\t%s\n' "$P/issues/5/notes" notes.json "$P/labels" labels.json >>"$ROUTES"
  eq "$(forge_issue_comment $K 5 'two
lines')" "" "issue_comment is quiet"
  eq "$(cat "$CALLS")" "api|--hostname|gitlab.example.com|$P/issues/5/notes|-X|POST|-f|body=two
lines" "issue_comment"
  : >"$CALLS"
  forge_label_create $K agent:ready
  eq "$(cat "$CALLS")" "api|--hostname|gitlab.example.com|$P/labels|-X|POST|-f|name=agent:ready|-f|color=#428BCA" "label_create"
  : >"$CALLS"
  forge_clone $K /srv/repos/x
  eq "$(cat "$CALLS")" "repo|clone|$K|/srv/repos/x|--|-q" "clone"

  # A failed call fails the list, never reads as fewer issues: an HTTP
  # error body (glab prints it) and no body at all (a network error).
  echo '{"message":"403 Forbidden"}' >"$tmp/forbidden.json"
  printf '%s\t%s\n' "$P/issues?*labels=agent%3Adone" "$tmp/forbidden.json" >"$ROUTES.err"
  cat "$ROUTES" >>"$ROUTES.err"
  if out=$(ROUTES=$ROUTES.err forge_issue_list $K number agent:working agent:done 2>/dev/null); then fail "an HTTP error body read as a list: '$out'"; fi
  if out=$(forge_issue_list $K number agent:failed 2>/dev/null); then fail "no body read as a list: '$out'"; fi

  # No instance-wide search, ever.
  : >"$CALLS"
  if forge_search_issues gitlab.example.com/dev agent:ready number 2>/dev/null; then fail "search_issues on GitLab: expected an error"; fi
  eq "$(cat "$CALLS")" "" "search_issues never calls glab"

  # The set-up projects: every marker under setup/<GITLAB_HOST>/, nested
  # paths whole; another host's markers are not GitLab's.
  mkdir -p "$STATE_DIR/setup/gitlab.example.com/group/sub" "$STATE_DIR/setup/gitlab.example.com/top" "$STATE_DIR/setup/github.com/owner"
  : >"$STATE_DIR/setup/gitlab.example.com/group/sub/app"
  : >"$STATE_DIR/setup/gitlab.example.com/top/app"
  : >"$STATE_DIR/setup/github.com/owner/app"
  eq "$(gitlab_projects | paste -sd' ')" "gitlab.example.com/group/sub/app gitlab.example.com/top/app" "gitlab_projects"
)
echo "GitLab backend: ok"
