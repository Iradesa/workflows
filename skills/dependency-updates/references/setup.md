# Setting up a workspace

Read this when a workspace should start reviewing a repository's Renovate pull requests, or stop. Every workspace already has the code and the daily `standard-dependency-updates` run from workflows `main`; with no settings file, they do nothing. A workspace turns it on with that file.

## Before you list a repository

- **One workspace per repository.** Nothing coordinates workspaces, so a repository listed in two gets two reviewers, and two fixers, on each update. Check the other workspaces' `dependency-updates.yml` on their `workspace/<name>` branches of workflows before you list one.
- **Only repositories of the workspace's own organisation.** A workspace's bots commit in no other, so the handle run of another one fails.
- **Start with a few.** Each workspace runs one review at a time, and a repository can have dozens of open updates. List a few repositories, read the first reviews, and widen once they look right.
- **The workflow has its Kynes token.** Reviewers and fixers commit as their agents' bots, by the token that an operator signed for `dagu-workflow:dependency-updates-handle`. It holds `commit-as-bot=<org>`, marked as one that may be passed on, for the workspace's own organisation (`org` in `/etc/workspace/config.yml`), and its signer is an operator of this workspace (`git operator list`). It is in the field `token` of `kv/workspace/kynes/<org>/dependency-updates-handle`, with the organisation in lower case, which this workspace's Wyrwood policy has to let it read. One token serves every workspace of the organisation. A fork signs and stores its own. Without it, a handle run fails before it starts a thread.
- **The repository has a T3 project.** Each repository is mapped to the T3 project its reviewers open in, beside its checkout: usually the repository's own folder, such as `/workspace/<project>/<name>`. Add it as a T3 project when it is not one.
- **Both review Apps are configured.** In `/etc/gh-vault-agent-app-token/config.yml`, `harnesses.antigravity` and `harnesses.claude` must each name a bot login listed under `apps`. Set up those identities in the workspace-ansible GitHub App map for this workspace's organisation and apply it with `ansible-sync`.
- **The automation App can merge.** The merge workflow fast-forwards the base branch through GitHub's API, as the automation App. When the branch is protected, or a ruleset requires pull requests or reviews, the App must be allowed to bypass it, or every merge is refused (exit 4).
- **Actions run history on private repositories.** The automation App needs Actions read access to identify runs that a newer run superseded. If GitHub denies access to the run history, every check run GitHub lists for the commit still counts.
- **Renovate runs on it.** Only pull requests by `renovate[bot]` are reviewed.

## Turn it on

1. **Add the settings file** with a pull request to this workspace's branch of workflows, `workspace/<name>`, checked out at `/workflows/local`, as `/workflows/local/AGENTS.md` says. The file is `dependency-updates.yml`:

   ```yaml
   operator: <handle>          # whom reviewers and fixers contact when they need a decision
   repos:                      # each repository, and the T3 project its reviews open in
     <owner>/<name>: /workspace/<project>/<name>
   ```

   [The README](../../../README.md#dependency-updates) describes every key.
2. **Start it,** once the pull request is merged, or wait for the daily run at 06:17 UTC:

   ```sh
   /workflows/main/bin/dependency-updates trowel     # the hook that turns finished CI runs into reviews
   /workflows/main/bin/dependency-updates catch-up   # queue each repository with an open update
   ```

3. **Check it started:** `dagu status --config /etc/dagu/config.yml dependency-updates-handle` shows the handle run, and a thread titled `Renovate: <owner/name>#<number> at <head> (<attempt>)` opens in the repository's project.

## Check events arrive

The Trowel hook queues a review when a CI run finishes on a Renovate branch. It needs this workspace's Trowel to receive `github.<owner>.*.workflow_run.completed` events for the repository's owner. When a CI run on a Renovate branch finishes and no `dependency-updates-handle` run follows within minutes, they are not arriving: updates are then picked up only by the daily run. Report it to the operator; the events come from outside the workspace.

## Change or stop it

Edit the file by the same kind of pull request. A thread already started stays in its project when its repository's project changes. Removing a repository stops new reviews of it; a review already running finishes. With no repositories left, the daily run removes the Trowel hook.
