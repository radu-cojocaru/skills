---
name: forge
description: Which forge a repo is on, GitHub or GitLab, and the gh and glab commands whose exact wording matters. Read by the ticket skills before they touch issues, PRs or merge requests.
user-invocable: false
---

The ticket skills say what to do: label the issue, open the PR, comment, merge.
They leave the command to you. This folder holds only the parts where the
exact command matters or is easy to get wrong.

## Which forge

Decide once per repo, from the clone you work in:

1. If the repo's `CLAUDE.md` has a line `Forge: github` or `Forge: gitlab`,
   that wins. It is for odd setups, such as a mirror.
2. Otherwise read `git remote get-url origin`. A `github.com` host means
   GitHub, and the CLI is `gh`. Any other host means GitLab, and the CLI is
   `glab`, which reads the host from that remote itself. A GitHub repo
   behind an SSH host alias (`git@github-work:…`), on GitHub Enterprise, or
   cloned from a local mirror needs the `Forge: github` line.

Then read the notes for that forge, beside this file:

- GitHub: `forge-github.md`
- GitLab: `forge-gitlab.md`

## Same on both

- Label names are the same on both forges: `draft`, `agent:ready`,
  `agent:working`, `agent:review`, `agent:implemented`, `agent:done`,
  `agent:failed`, `no-automerge`, `human`, `model:*`. On GitLab they are plain
  labels, not scoped `agent::` ones.
- `Closes #<n>` in a PR or MR description closes issue `<n>` when it merges
  into the default branch, on both.
- The skills say "PR". On GitLab read "merge request" (MR) wherever they do.
