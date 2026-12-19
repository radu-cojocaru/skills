#!/usr/bin/env bash
# setup-repo.sh <owner/repo>: prepare one repo for the factory. Idempotent.
# Clones it, creates missing labels, notes a CLAUDE.md without a Shipping
# section, checks the clone is trusted, and writes the marker
# state/setup/github.com/<owner>/<repo> only when everything the tick needs
# is in place. Never writes ~/.claude.json. GitHub only for now: a
# <host>/<path> argument is refused.

source "$(dirname "$0")/lib.sh"
require_tools gh git jq

if [[ $# -ne 1 || "$1" != */* ]]; then
  echo "usage: $0 <owner/repo>" >&2
  exit 1
fi
# owner/repo has exactly two segments and no dot in the owner; anything else
# names a host (gitlab.example.com/group/project, github.com/owner/repo).
if [[ "$(normalize_key "$1")" == "$1" ]]; then
  echo "error: $1 looks like <host>/<path>. Only GitHub repos, given as <owner/repo>, can be set up so far." >&2
  exit 1
fi

FULL=$1
KEY=$(normalize_key "$FULL")
REPO=${FULL#*/}
CLONE=$(clone_dir "$KEY")
MARKER="$STATE_DIR/setup/$KEY"
OLD_MARKER="$STATE_DIR/setup/$REPO"   # before keys had hosts; the tick migrates it
ok=true

LABELS=(draft agent:ready agent:working agent:review agent:implemented agent:done agent:failed no-automerge model:opus model:fable human)

# 1. Clone.
if [[ -d "$CLONE/.git" ]]; then
  echo "clone:   found    $CLONE"
else
  gh repo clone "$FULL" "$CLONE" -- -q
  echo "clone:   created  $CLONE"
fi

# 2. Labels.
existing=$(gh label list --repo "$FULL" --limit 200 --json name -q '.[].name')
printf '\n%-20s %s\n' LABEL STATUS
for label in "${LABELS[@]}"; do
  if grep -qxF "$label" <<<"$existing"; then
    printf '%-20s found\n' "$label"
  else
    gh label create "$label" --repo "$FULL" >/dev/null
    printf '%-20s created\n' "$label"
  fi
done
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
  [[ -f "$OLD_MARKER" ]] && rm -f "$OLD_MARKER"
  echo "marker:  not written"
  exit 1
fi
