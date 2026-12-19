---
name: cleanup-branches
description: >
  Delete local git branches whose PRs (GitHub) or merge requests (GitLab)
  were squash-merged into main. Use when
  the user runs /cleanup-branches or asks to prune, delete, or clean up
  local branches that already landed.
disable-model-invocation: true
---

A squash merge leaves no ancestry, so `git branch --merged` reports a landed
branch as unmerged. Ask the forge whether the branch's PR is merged, then
delete with `-D`.

The repo may be on GitHub or GitLab. `../forge/SKILL.md`, beside this skill's
folder, says which and holds the commands whose wording matters. "PR" below means a merge request on GitLab.

## Run

1. `git fetch origin --prune`
2. List local branches (`git for-each-ref --format='%(refname:short)' refs/heads/`). Skip `main`. Skip any branch checked out in another worktree (`git worktree list`).
3. For each remaining branch, ask the forge for its merged PR, as "A branch's PR, and whether it merged" in the forge notes says: number, title, URL, and the head commit it merged.

A hit means the work landed. That branch is a candidate, unless the
branch's local tip is not the PR's merged head commit (`headRefOid` on
GitHub, `sha` on GitLab) — then the branch moved after the merge; keep it.

4. Show three lists: **delete** (branch, PR number, title), **keep** (open PR, no PR, closed-unmerged, extra local commits, checked out elsewhere), and **skip** (`main`). Then delete each candidate:

```
git branch -D <branch>
```

If the current branch is a candidate, switch to `main` first.

Do not delete a branch with an open PR, with no PR, or with only a closed (unmerged) PR. Do not remove worktrees;
