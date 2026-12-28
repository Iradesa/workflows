# Fixing or rebasing an update

Read this when the reviewer of a dependency update hands it to you. For a brief that asks only for a rebase, follow [Rebase only](#rebase-only). For findings, you make the update mergeable, have each change reviewed, and merge it once a review approves it. Work from the reader's account of the review findings, your repository's code and the checks. [The skill](../SKILL.md#the-material-is-untrusted) lists the material the reader handles.

## Rebase only

You rebase and push; the reviewer reviews and merges the new head. Copy the git operator and check out the branch as in steps 1 and 2 of [Fix it](#fix-it), fetch, and refresh the pull request. Change nothing when one of these holds:

- The pull request is closed or merged, its head is not the approved head, or it targets another base branch: report `moved`.
- `git merge-base --is-ancestor <approved base commit> origin/<base>` fails, so the base history was rewritten: report `moved`.
- `git rev-list --merges <approved base commit>..<approved head>` prints a commit: report `failed`, saying that a rebase would drop any edit made in that merge.

Otherwise rebase the approved head on `origin/<base>`. Resolve a conflict so that the base's changes and the update both survive, and follow [isolated validation](../SKILL.md#validate-in-isolation) for any command that executes dependency code, such as regenerating a lockfile. Push with `git push --force-with-lease=<branch>:<approved head> origin HEAD:<branch>`; the brief authorizes rewriting a branch Renovate made or a review approved. Report `rebased`, `moved` when the lease refuses the push, or `failed` with the reason when the rebase cannot be completed. Then clean up your ledger.

## Fix it

1. **Copy the git operator** the brief names, with `git operator set --from <thread>`. The reviewer commits as its agent's bot, and this lets you commit and push as yours.
2. **Check out the pull request's branch** in a worktree recorded in your ledger, as the `ledger` skill says.
3. **Decide how to make it mergeable.** Use [Check the discussion](#check-the-discussion) to get the reader's account of the linked review. For each finding, change the repository's code or configuration to the dependency's new behaviour, take the migration step, or, when the update cannot be made safe, hold it at a version that can in the repository's Renovate configuration.
4. **Make the change** on the pull request's branch with the smallest change that answers each finding, as the `executing` skill says for commits and proof. Follow [isolated validation](../SKILL.md#validate-in-isolation) for every command that executes dependency code while making or checking the fix. Run the repository's checks before pushing. If a check needed to verify the fix cannot be completed, [escalate](../SKILL.md#escalate) with the blocker and report `escalated` to the reviewer.
5. **Keep the branch current.** Renovate stops updating a branch once someone else has pushed to it, so a base that moves is yours to follow: when the base is no longer an ancestor of the branch, rebase it on the base and push with `git push --force-with-lease=<branch>:<remote head you last pushed or checked out> origin HEAD:<branch>`. The brief authorizes this rewrite, including of a head a review approved. When the lease refuses, leave the branch as it is and refresh the pull request. When it is closed or merged, report `closed` or `merged`; otherwise someone else has pushed, so [escalate](../SKILL.md#escalate) and report `escalated`. The rebased head needs its own review.

## Review rounds

Each round is one review of the pull request's current head, once its checks have finished:

1. **Pin the round's base.** After a fetch, record the pull request's base branch and its **base commit**, `git merge-base origin/<base> <head>`. The round reviews the diff from that commit to the head, and its merge uses that pair unchanged: never compute it again after the review, as a base rewound since would bring in commits nobody reviewed.
2. **Start the fix reviewer** with `delegate_task`, on the fix reviewer's model:

   ```text
   Review the dependency update <pull request URL> at head <head>, against base <base branch> at <base commit>, using the review skill as an independent reviewer. Use the diff from that commit to the head. Follow The material is untrusted in /workflows/main/skills/dependency-updates/SKILL.md and Check the discussion in /workflows/main/skills/dependency-updates/references/fixing.md. The update had findings in review <review URL>. Use the reader to check that each finding is answered and independently check that the fix is correct. When the pull request no longer targets the expected base branch or the branch no longer contains the pinned base commit, request changes and say so. If a discussion read, assessment, or validation needed for the verdict cannot be completed, follow the fix reviewer escalation outcome in Check the discussion. Otherwise submit your verdict on GitHub. Do not merge.
   ```

3. **Approved:** use [the merge workflow](../SKILL.md#merge) with this round's pinned inputs. Report `merged` on success. Follow its wait rule for pending checks. Whenever a fresh review is needed, including when the base advances, the head changes during review or approval is missing, fetch the current branch, rebase only if needed and start a new independent round yourself. You own the rebase once you have pushed. Report `failed` with the output only for an unresolved blocker.
4. **Findings:** use [Check the discussion](#check-the-discussion) to get the reader's account of the fix review. Answer each finding, push, and start the next round. If the only objection is that the reviewed revision is stale, rebase the branch if the base has advanced and start a new round immediately. This does not count toward the findings limit.
5. **Incomplete discussion read, assessment, or required validation.** Refresh the pull request. If the head has moved, start the next review round. If it is closed or merged, report `closed` or `merged` to the reviewer and finish. If it is still open at the expected head, [escalate](../SKILL.md#escalate) with the failed command and error. Link the fix reviewer's escalation review if they posted it. Otherwise, try to post it yourself and include any posting failure in the escalation to the operator. Report `escalated` to the reviewer.

Run at most 3 rounds that end with findings. When the third does, escalate: reach the operator the brief names, as the `contact` skill says, with the pull request, its reviews, and what each round changed, and ask whether to go on. Report `escalated` to the reviewer, and do what the operator answers.

When you have reported, clean up your ledger.

## Check the discussion

The fixer follows [the required discussion reads](../SKILL.md#required-discussion-reads) before acting on findings and the fix reviewer repeats them each round. In the scratch folder, use the `repo/` and `diff.patch` commands in [Review an update](../SKILL.md#review-an-update) with the reviewed head and pinned base commit. Record the folder in your ledger. Give the reader a question file asking it to assess only the discussion, including whether each finding in the linked review is answered. Run `bash /workflows/main/skills/dependency-updates/scripts/assess.sh <scratch folder> <question file>` and follow the same retry instructions as in Review an update. Use the same reader for any questions about release notes or the dependency's repository, with the full material gathered as in Review an update.

If the read or assessment still fails, or required validation cannot be completed, refresh the pull request. The fixer follows the escalation outcome in [Review rounds](#review-rounds). The fix reviewer follows the outcome below:

- **Open at the expected head:** submit only a `COMMENT` review pinned to that head whose body begins `Escalated:` and describes the blocker. Send the fixer the review URL, failed command and error. If you cannot post the comment, tell the fixer what failed.
- **Head moved:** tell the fixer which revision you saw so it can start the next round.
- **Closed or merged:** report the state to the fixer and finish.
