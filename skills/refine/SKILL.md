---
name: refine
description: Refine an issue (GitHub or GitLab). This skill should be triggered when the user wants to refine a GitHub or GitLab issue.
disable-model-invocation: true
---

The repo may be on GitHub or GitLab. `../forge/SKILL.md`, beside this skill's
folder, says which and holds the commands whose wording matters.

An issue ID is usually given when this skill is invoked. If no ID is given, fetch the first 5 open issues with the "draft" label and ask the user which one they want to refine.

Read the issue and look at the codebase to form an understanding of the task. Then use the `/grill-me` skill to refine the ticket and prepare an implementation plan.

Write the refined description and the implementation plan to a file, then replace the issue body with it. The issue is the single place the plan lives. Only if the plan is too large for a readable issue, save it as a `.md` file in the relevant `docs/` folder and link to it from the issue.

If the ticket needs anything once it is live — a backfill, a check, a config
apply, or any other follow-up — add an `## After merge` section to the ticket:
one line per step, what it does, and who runs it, `agent` or `human`. The
step can use a command the ticket itself will add.

Settle who runs each step while grilling. Recommend `human` for any step that
moves money, contacts anyone outside the team, raises spend, or cannot be
undone from a backup.

The issue description must be detailed enough that an AI agent can implement the ticket autonomously.

Once we are done, in one label edit, add the "agent:ready" label and remove the "draft" label.
