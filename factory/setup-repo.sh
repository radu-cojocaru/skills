#!/usr/bin/env bash
# setup-repo.sh <owner/repo> | <host>/<full-path>: prepare one repo for the
# factory. Idempotent. Clones it, creates missing labels, notes a CLAUDE.md
# without a Shipping section, checks the clone is trusted, and writes the
# marker state/setup/<host>/<full-path> only when everything the tick needs
# is in place. Never writes ~/.claude.json.
#
# GitHub: <owner/repo> (or github.com/<owner>/<repo>). GitLab: the project
# on GITLAB_HOST as <host>/<group>/.../<project>. On GitLab the marker is
# what puts the project in front of the tick: it lists set-up projects only.

source "$(dirname "$0")/lib.sh"
require_tools git jq

if [[ $# -ne 1 || "$1" != */* ]]; then
  echo "usage: $0 <owner/repo> | <host>/<full-path>" >&2
  exit 1
fi

# owner/repo has exactly two segments and no dot in the owner; anything else
# names a host (gitlab.example.com/group/project, github.com/owner/repo).
KEY=$(normalize_key "${1%/}")
HOST=$(repo_host "$KEY")
if [[ "$HOST" == github.com ]]; then
  require_tools gh
elif [[ -z "$GITLAB_HOST" ]]; then
  echo "error: $HOST is not github.com, and GitLab is off. Set GITLAB_HOST=$HOST in $CONFIG and run glab auth login --hostname $HOST." >&2
  exit 1
elif [[ "$HOST" != "$GITLAB_HOST" ]]; then
  echo "error: $HOST is neither github.com nor GITLAB_HOST ($GITLAB_HOST)." >&2
  exit 1
else
  require_tools glab
  if ! glab auth status --hostname "$HOST" >/dev/null 2>&1; then
    echo "error: glab is not logged in to $HOST. Run: glab auth login --hostname $HOST" >&2
    exit 1
  fi
fi
if [[ "$(repo_path "$KEY")" != */* ]]; then
  echo "error: $1: give the whole path, <owner/repo> or <host>/<group>/<project>." >&2
  exit 1
fi

CLONE=$(clone_dir "$KEY")
MARKER="$STATE_DIR/setup/$KEY"
# Before keys had hosts a GitHub marker was setup/<repo>; the tick migrates it.
OLD_MARKER=""
[[ "$HOST" == github.com ]] && OLD_MARKER="$STATE_DIR/setup/${KEY##*/}"
ok=true

LABELS=(draft agent:ready agent:working agent:review agent:implemented agent:done agent:failed no-automerge model:opus model:fable human)

# 1. Clone.
if [[ -d "$CLONE/.git" ]]; then
  echo "clone:   found    $CLONE"
else
  mkdir -p "$(dirname "$CLONE")"
  forge_clone "$KEY" "$CLONE"
  echo "clone:   created  $CLONE"
fi

# 2. Labels.
existing=$(forge_label_list "$KEY")
printf '\n%-20s %s\n' LABEL STATUS
labels_ok=true
for label in "${LABELS[@]}"; do
  if grep -qxF "$label" <<<"$existing"; then
    printf '%-20s found\n' "$label"
  elif err=$(forge_label_create "$KEY" "$label" 2>&1); then
    printf '%-20s created\n' "$label"
  else
    printf '%-20s NOT CREATED  %s\n' "$label" "${err//$'\n'/ }"
    labels_ok=false
  fi
done
if ! $labels_ok; then
  ok=false
  if [[ "$HOST" == github.com ]]; then
    echo "labels:  MISSING  some labels could not be created; create them, or get write access, and run this script again."
  else
    echo "labels:  MISSING  creating project labels on GitLab needs the Maintainer role. Ask a"
    echo "         Maintainer to run this script, or to add the labels (here or on a group above), then run it again."
  fi
fi
echo

# 3. CLAUDE.md Shipping section (a note; never blocks setup). Ship groups is
#    not checked: only /ship-fleet reads it, and the factory runs one ticket
#    per repo at a time.
claude_md="$CLONE/CLAUDE.md"
if [[ -f "$claude_md" ]] && grep -qE "^#+ +Shipping\b" "$claude_md"; then
  echo "CLAUDE.md: has '## Shipping'"
else
  cat <<'EOF'
CLAUDE.md: no '## Shipping' section. Tickets still ship and merge. A ticket's
           after-merge steps (migrations, backfills, config) go to a human in
           a hand-off issue, and deploys are reported unverified. Add the
           section when the agent should back up, run those steps and check
           the deploy itself.
EOF
fi

# 4. Trust.
if repo_is_trusted "$CLONE"; then
  echo "trust:   ok       $CLONE"
else
  ok=false
  cat <<EOF
trust:   MISSING  $CLONE
         claude --bg refuses an untrusted directory. Trust it once, by hand:

           cd $CLONE && claude

         accept the prompt, then /exit, and run this script again.
EOF
fi

# 5. Marker.
if $ok; then
  mkdir -p "$(dirname "$MARKER")"
  : >"$MARKER"
  echo "marker:  written  $MARKER"
else
  rm -f "$MARKER"
  # Or the next tick would migrate it into the marker just removed.
  [[ -n "$OLD_MARKER" && -f "$OLD_MARKER" ]] && rm -f "$OLD_MARKER"
  echo "marker:  not written"
  exit 1
fi
