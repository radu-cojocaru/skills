#!/usr/bin/env bash
# Tick tests: ship-tick.sh against fake gh, glab and claude, with GitHub and
# GitLab state side by side. Run by test.sh. Each test copies the factory
# into a temp dir with its own HOME, so state, clones and trust live there.
set -euo pipefail
cd "$(dirname "$0")"

fail() { echo "FAIL: $*" >&2; exit 1; }
has() { grep -qF -- "$2" <<<"$1" || fail "$3: no line '$2' in:
$1"; }
hasnt() { if grep -qF -- "$2" <<<"$1"; then fail "$3: unexpected '$2' in:
$1"; fi; }

FX=$PWD/fixtures/gitlab

# scratch: a factory copy, fake CLIs, a trusted REPOS_DIR, and set-up
# markers for a GitHub repo and two GitLab projects that share its last
# segment (owner/app, group/sub/app, other/app). Prints the temp dir.
scratch() {
  local tmp
  tmp=$(mktemp -d)
  mkdir -p "$tmp/factory" "$tmp/bin" "$tmp/repos" "$tmp/gh"
  cp lib.sh ship-tick.sh record.mjs stale.mjs render.mjs usage.jq "$tmp/factory/"
  local S="$tmp/factory/.local/state"
  mkdir -p "$S/setup/github.com/owner" "$S/setup/gitlab.example.com/group/sub" "$S/setup/gitlab.example.com/other"
  : >"$S/setup/github.com/owner/app"
  : >"$S/setup/gitlab.example.com/group/sub/app"
  : >"$S/setup/gitlab.example.com/other/app"
  mkdir -p "$tmp/repos/app" "$tmp/repos/gitlab.example.com/group/sub/app" "$tmp/repos/gitlab.example.com/other/app"
  jq -n --arg d "$tmp/repos" '{projects: {($d): {hasTrustDialogAccepted: true}}}' >"$tmp/.claude.json"

  # gh: answers from $tmp/gh/<label>.json for searches, [] for lists, an
  # open agent:ready issue for a view.
  cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
(IFS='|'; echo "gh|$*") >>"$CALLS"
case "$1 $2" in
  "api user") echo owner ;;
  "search issues")
    label=$(sed -n 's/.*--label|\([^|]*\).*/\1/p' <<<"$(IFS='|'; echo "$*")")
    if [[ -f "$GHDIR/$label.json" ]]; then cat "$GHDIR/$label.json"; else echo '[]'; fi ;;
  "issue list"|"pr list") echo '[]' ;;
  "issue view") echo '{"state":"OPEN","labels":[{"name":"agent:ready"}]}' ;;
  *) echo "fake gh: $*" >&2; exit 1 ;;
esac
GH
  # glab: routes as in lib.test.sh; anything unrouted is [].
  cat >"$tmp/bin/glab" <<'GLAB'
#!/usr/bin/env bash
(IFS='|'; echo "glab|$*") >>"$CALLS"
[[ "$1" == api ]] || exit 0
ep=$4
while IFS=$'\t' read -r glob file; do
  # shellcheck disable=SC2053
  if [[ "$ep" == $glob ]]; then cat "$FX/$file"; exit 0; fi
done <"$ROUTES"
echo '[]'
GLAB
  # claude: no agents, no usage (the gate reads closed; a dry run launches
  # nothing anyway).
  cat >"$tmp/bin/claude" <<'CL'
#!/usr/bin/env bash
(IFS='|'; echo "claude|$*") >>"$CALLS"
case "$1" in agents) echo '[]' ;; esac
CL
  chmod +x "$tmp/bin/"*
  # GitHub: owner/app has #3 ready. group/sub/app has #6 and #7 ready and
  # nothing in flight; other/app has #5 in flight.
  echo '[{"repository":{"name":"app","nameWithOwner":"owner/app"},"number":3,"title":"GitHub ready","labels":[{"name":"agent:ready"}],"createdAt":"2026-12-03T10:00:00Z","url":"https://github.com/owner/app/issues/3"}]' >"$tmp/gh/agent:ready.json"
  printf '%s\t%s\n' \
    'projects/group%2Fsub%2Fapp/issues/6' issue-6.json \
    'projects/group%2Fsub%2Fapp/issues?*labels=agent%3Aready' issues-ready.json \
    'projects/other%2Fapp/issues?*labels=agent%3Aworking' issues-working.json \
    'projects/other%2Fapp/issues/4' issue-4-closed.json \
    'projects/other%2Fapp/issues/5' issue-5.json >"$tmp/routes"
  echo "$tmp"
}

# run <tmp> [args...]: the tick's report (stderr), with the fakes first on PATH.
run() {
  local tmp=$1
  shift
  HOME=$tmp CALLS=$tmp/calls GHDIR=$tmp/gh ROUTES=$tmp/routes FX=$FX \
    REPOS_DIR=$tmp/repos WWW_DIR=$tmp/www NODE_BIN_DIR=$tmp/bin OWNER=owner \
    AGENTS_JSON='[]' PATH="$tmp/bin:$PATH" \
    bash "$tmp/factory/ship-tick.sh" "$@" 2>&1 >/dev/null
}

# ---------------------------------------------- GitLab on, mixed state
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  out=$(GITLAB_HOST=gitlab.example.com run "$tmp" --dry-run)
  # One run per repo: each of the three keys is its own repo, though all
  # three end in "app"; the oldest ready ticket in each.
  has "$out" "github.com/owner/app: 1 ready" "github repo"
  has "$out" "  would launch #3 (GitHub ready) on sonnet" "github launch"
  has "$out" "gitlab.example.com/group/sub/app: 2 ready" "gitlab project"
  has "$out" "  would launch #6 (Older ready) on opus" "gitlab launch, oldest first"
  hasnt "$out" "would launch #7" "one run per repo"
  hasnt "$out" "gitlab.example.com/other/app: " "a project with nothing ready is not a candidate"
  has "$out" "record: would append 1 event(s): claimed gitlab.example.com/other/app#5" "gitlab in-flight ticket recorded"
  # glab asked only about set-up projects, by their encoded paths.
  projects=$(grep '^glab|api' "$tmp/calls" | cut -d'|' -f5 | cut -d/ -f2 | sort -u | paste -sd' ')
  [[ "$projects" == "group%2Fsub%2Fapp other%2Fapp" ]] || fail "glab asked about '$projects'"
  [[ -z "$(find "$tmp/factory/.local/state" -newer "$tmp/routes" -type f ! -name lock)" ]] || fail "a dry run wrote state"
)
echo "tick, GitLab on: ok"

# ------------------------------- a GitLab outage fails the tick, as on GitHub
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  printf '#!/usr/bin/env bash\necho "glab|$*" >>"$CALLS"\nexit 1\n' >"$tmp/bin/glab"
  if out=$(GITLAB_HOST=gitlab.example.com run "$tmp" --dry-run); then fail "the tick went on through a GitLab outage:
$out"; fi
  hasnt "$out" "would launch" "nothing is launched through an outage"
)
echo "tick, GitLab outage: ok"

# --------------------------------------------- GitLab off: no glab at all
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  out=$(GITLAB_HOST= run "$tmp" --dry-run)
  has "$out" "  would launch #3 (GitHub ready) on sonnet" "github launch"
  hasnt "$out" "gitlab.example.com" "GitLab is not looked at"
  if grep -q '^glab' "$tmp/calls"; then fail "glab called with GitLab off: $(grep '^glab' "$tmp/calls")"; fi
  # Without glab on PATH at all, the tick still runs.
  rm "$tmp/bin/glab"
  out=$(GITLAB_HOST= run "$tmp" --dry-run)
  has "$out" "  would launch #3 (GitHub ready) on sonnet" "github launch without glab installed"
)
echo "tick, GitLab off: ok"

# -------------------------- cleanup: nested GitLab keys in alert markers
(
  tmp=$(scratch); trap 'rm -rf "$tmp"' EXIT
  A="$tmp/factory/.local/state/alerted"
  mkdir -p "$A"
  : >"$A/failed:gitlab.example.com%2Fother%2Fapp#4"     # closed
  : >"$A/held:gitlab.example.com%2Fother%2Fapp#5"       # open
  : >"$A/failed:gitlab.example.com%2Fgroup%2Fsub%2Fapp#6" # open
  out=$(GITLAB_HOST=gitlab.example.com run "$tmp" --cleanup)
  has "$out" "1 closed ticket(s) forgotten" "cleanup finds the one closed ticket"
  [[ "$(cd "$A" && ls | sort | paste -sd' ')" == "failed:gitlab.example.com%2Fgroup%2Fsub%2Fapp#6 held:gitlab.example.com%2Fother%2Fapp#5" ]] \
    || fail "markers after cleanup: $(ls "$A")"
  grep -q 'glab|api|--hostname|gitlab.example.com|projects/group%2Fsub%2Fapp/issues/6' "$tmp/calls" || fail "the nested key was not decoded whole"
  # GitLab off: its markers are left alone and glab is never called.
  : >"$tmp/calls"
  out=$(GITLAB_HOST= run "$tmp" --cleanup)
  if grep -q '^glab' "$tmp/calls"; then fail "glab called in cleanup with GitLab off"; fi
  has "$out" "cleanup: gitlab.example.com/other/app: skipped, its forge is off" "cleanup skips GitLab while off"
)
echo "tick cleanup, GitLab keys: ok"
