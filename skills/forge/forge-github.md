# GitHub notes (`gh`)

Read `SKILL.md` beside this file first: it says when a repo is on GitHub.

## Terms

- A pull request (PR), referred to by its number: `#<n>`. Issues and PRs share
  one number sequence per repo, so `gh issue view` answers for a PR number too.
- Closing keyword: `Closes #<n>` in the PR body (`Fixes #<n>` works too).

## Issues

- Labels, in one call: `gh issue edit <n> --add-label "<add>" --remove-label "<remove>"`.
- Body from a file: `gh issue edit <n> --body-file <file>`.
- Comment: `gh issue comment <n> --body-file <file>` (or `--body "<text>"`).
- New issue: `gh issue create --title "<title>" --body-file <file> --label <label>`.
  It prints the issue's URL.
- One label: `gh issue list --label <label> --state open --json number,title,body,labels,createdAt`.
- Any of several labels: repeated `--label` flags AND together, so search
  instead: `gh issue list --state open --search 'label:"agent:working","agent:review","agent:done"' --json number,title,body,labels`.
- Title only: `gh issue view <n> --json title -q .title`.
- Last comment: `gh issue view <n> --json comments -q '.comments[-1].body'`.
- Standalone ticket: no parent issue and no sub-issues. A related-issue link in
  the body is not a parent.

## Opening a PR

```
gh pr create --title "<title>" --body-file <body-file>
```

Do **not** use `--fill`. It lifts the title from a commit message only when the
branch holds exactly one commit; from two commits up gh falls back to
humanising the branch name, so a PR lands titled `Worktree issue 592`.
`--body-file` already replaces the autofilled body, so `--fill` would add
nothing but that wrong title.

`gh pr create` prints the PR's URL. The number is its last path segment,
`.../pull/<n>`. Keep it: every later command needs it.

Comment on a PR: `gh pr comment <n> --body-file <file>`.

## CI

```
gh pr checks <n> --watch
```

- **"no checks reported", exit 1, straight after the PR opens.** GitHub needs a
  few seconds to register the runs. Wait about a minute and run it again.
- **"no checks reported" a second time.** No workflow matched this branch. The
  repo chose not to run CI on these paths, so the CI gate passes.
- Still pending after 30 minutes fails the gate.
- A check that ends `FAILURE` or `ERROR` is red. Its logs:
  `gh run view <run-id> --log-failed`.

## A PR's state

```
gh pr view <n> --json number,url,title,state,headRefName,baseRefName,mergeable,mergeStateStatus,reviewDecision,statusCheckRollup
```

Conflicts: `mergeable` is `CONFLICTING` or `mergeStateStatus` is `DIRTY`.
Check out its branch: `gh pr checkout <n>`.

## Merging

```
gh pr merge <n> --squash --delete-branch
```

If it fails, report what `gh` said. Never retry blind.

## A branch's PR, and whether it merged

A squash merge leaves no ancestry, so ask GitHub, not git:

```
gh pr list --head <branch> --state merged --limit 1 --json number,title,url,headRefOid,mergedAt
gh pr list --head <branch> --state all --limit 1 --json number,state
```

`--head` takes the branch name as pushed, which can differ from the local one.
`state` is `OPEN`, `CLOSED` or `MERGED`.

## Confirming a deploy

```
gh run list --workflow <file> --commit <sha>
gh run watch <run-id> --exit-status
```

An empty list right after the merge is normal; retry for two minutes.

## Across repos

- Logged in at all: `gh auth status` succeeds.
- The logged-in user: `gh api user -q .login`.
- Open issues on a label across the owner's private repos, one search per
  label (repeated `--label` flags AND together, so one call with four labels
  finds nothing):

  ```
  gh search issues --owner "<owner>" --visibility private --archived=false --state open \
    --label "<label>" --json repository,number,title,updatedAt,labels,url
  ```

- Open PRs: `gh search prs --owner "<owner>" --visibility private --archived=false --state open --json repository,number,title,url`.
  Search returns no branch name, CI or merge state. Per PR:
  `gh pr view <n> --repo <owner/repo> --json headRefName,statusCheckRollup,reviewDecision,mergeable`.
