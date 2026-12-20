# GitLab notes (`glab`)

Read `SKILL.md` beside this file first: it says when a repo is on GitLab.

These notes come from glab's documentation (docs.gitlab.com/cli), not from
runs against a GitLab instance. Where the docs are silent, a line says so.

## Terms and host

- A merge request (MR), referred to by its iid: the number inside its project,
  written `!<n>`. Issues have their own iids, written `#<n>`. An MR and an
  issue can share a number; they are different things.
- Closing keyword: `Closes #<n>` in the MR description closes the issue when
  the MR merges into the default branch.
- glab reads the host and project from the clone's git remote. Outside a clone,
  pass `-R <full project URL>` (OWNER/REPO and GROUP/NAMESPACE/REPO forms
  also work on the default host), or `--hostname <host>` for `glab api`.

## Issues

- Labels, in one call: `glab issue update <n> --label "<add>" --unlabel "<remove>"`.
  Several labels go comma-separated.
- Body from a file: `glab issue update <n> --description-file <file>`.
- Comment: `glab issue note <n> --message "<text>"`, or from a file
  `glab issue note <n> < <file>`. There is no file flag.
- New issue: `glab issue create --title "<title>" --description-file <file> --label <label> --yes`.
- List: `glab issue list --label <label> -O json`. Here JSON is `-O`/`--output`;
  `-F` is `--output-format` (details, ids, urls). `glab mr list` is the other
  way round. Whether several labels AND or OR is not documented: list once
  per label and merge.
- One issue: `glab issue view <n> -F json`; `--comments` adds the comments.
- Title only: `glab issue view <n> -F json | jq -r .title`.
- Last comment: `glab issue view <n> --comments` and read the last one; JSON
  with comments is not documented.
- Standalone ticket: no child tasks. Epics are ignored: an issue in an epic is
  still standalone. glab's docs give no command that lists child tasks; read
  the issue page.

## Opening an MR

```
glab mr create --title "<title>" --description-file <body-file> --yes
```

Push the branch first. Leave out `--target-branch`: glab then targets the
project's default branch, the only one `Closes #<n>` works on. Do not use `--fill`: it takes the title and
description from the commits and pushes on its own. Leave out `--auto-merge`;
the merge gates decide when to merge.

What `glab mr create` prints is not documented. Take the iid from the
`.../-/merge_requests/<iid>` URL if it prints one; otherwise read it back with
`glab mr view <branch> -F json` (`.iid`).

Comment on an MR: `glab mr note create <iid> < <file>` (marked experimental),
or `--message "<text>"`.

## CI

The pipeline that counts is the MR's, on its head SHA:

```
glab ci get --merge-request <iid> -F json
```

Check its `sha` is the MR's head commit, then read its `status`.
`glab ci status --live --branch <branch>` follows it until it ends, but cannot
print JSON while live. The rules match GitHub's:

- **No pipeline, straight after the MR opens.** Wait about a minute and ask
  again.
- **No pipeline a second time.** Nothing in `.gitlab-ci.yml` matched this
  branch, so the CI gate passes.
- Still pending or running after 30 minutes fails the gate.
- `failed` is red. `canceled` is neither red nor green, like a cancelled
  check on GitHub: it does not pass the gate.
- `glab ci get --merge-request <iid> --with-job-details` lists the jobs; read
  the failed job's log on its page.

## An MR's state

```
glab mr view <iid> -F json
```

Read `state` (`opened`, `merged`, `closed`), `source_branch`,
`target_branch`, and `detailed_merge_status` before `has_conflicts`.
Unresolved threads: `glab mr view <iid> --unresolved`. Check out its branch:
`git fetch origin <source_branch> && git switch <source_branch>`.

## Merging

```
glab mr merge <iid> --squash --remove-source-branch --auto-merge=false --sha <head-sha> --yes
```

- `--auto-merge=false`: by default, glab queues the merge while a pipeline
  runs and returns as if done. Merge now, or fail.
- `--sha`: merge only the commit CI passed on.
- Note `-d` here means `--remove-source-branch`, not a description.

If it fails, report what `glab` said. Never retry blind. Afterwards confirm
`state` is `merged` with `glab mr view`.

## A branch's MR, and whether it merged

```
glab mr list --source-branch <branch> --merged -F json
glab mr list --source-branch <branch> --all -F json
```

`--source-branch` takes the branch name as pushed. `state` is `opened`,
`closed` or `merged`.

## Confirming a deploy

Not supported on GitLab yet. Every `agent` after-merge step becomes `human`,
and the deploy is reported unverified.

## Across projects

glab has no cross-project search, and an instance-wide one (`issues?scope=all`)
would pick up other people's tickets on a shared instance, which use the same
labels. Ask each project by name instead, through `glab api` against the REST
API (`--paginate` for every page). The project id is its full path,
URL-encoded (`group%2Fsub%2Fproject`):

- Which hosts: `glab auth status` lists the hosts you are logged in to.
- The logged-in user: `glab api --hostname <host> user` (`.username`).
- Open issues on a label in one project:
  `glab api --hostname <host> --paginate "projects/<id>/issues?state=opened&labels=<label>"`.
  `labels=a,b` ANDs, so ask once per label.
- Open MRs in one project:
  `glab api --hostname <host> --paginate "projects/<id>/merge_requests?state=opened"`.
  Each has `iid`, `source_branch`, `references.full` and `web_url`; CI and
  merge state come from `glab mr view <iid> -R <project URL> -F json`.

Which projects is the caller's to say: the factory lists the ones
`setup-repo.sh` has set up, under `state/setup/<host>/`.
