---
name: implement
description: Implement one named issue (GitHub or GitLab) end to end — claim its agent:ready label, branch from origin/main, and open a PR or merge request. Only for an issue the user or an orchestrating skill names.
disable-model-invocation: true
---

The repo may be on GitHub or GitLab. `../forge/SKILL.md`, beside this skill's
folder, says which and holds the commands whose wording matters. "PR" below means a merge request on GitLab.

An issue ID is usually given when this skill is invoked. If none is given, list up to 20 open `agent:ready` issues, keep only standalone ones (the forge notes say what counts; a related-issue link in the body never makes a parent), and ask which one to implement.

Read the issue. Implement **this ticket only**.

- If it still has the `draft` label, or it lacks `agent:ready` and the current branch does not already track this issue, stop and point at `/refine`.
- If it is a parent spec with sub-issues or child tasks, stop.
- If the body lists blockers that are not done, stop.
- If it already has `agent:working` and the current branch does not track this issue, stop — another agent has it.

Claim the ticket **before** editing: in one label edit, remove `agent:ready` and add `agent:working`. If `agent:ready` is already gone, stop.

Follow the ticket's acceptance criteria and testing decisions. Use TDD at the seams named in the ticket.

Fetch `origin`, then open a new branch from `origin/main`.

If you abort after claiming, restore `agent:ready` and remove `agent:working`.

Commit on that branch.

Run the project's checks: lint, tests, and `format:check`.

Open a PR that references the issue (`Closes #<id>`), with an explicit title and body as "Opening a PR" in the forge notes says. Do not merge.

Once the PR is open, remove `agent:working` and add `agent:implemented`.

Not `agent:done` — the code is written, but nothing has reviewed it yet. A
ticket implemented this way rests on `agent:implemented` until someone reviews
it.
