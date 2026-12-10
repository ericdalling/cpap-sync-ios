# Main branch governance

All changes enter main by squash-merging a pull request. Resolve review conversations, check the current base and head, and require the iOS CI `test` job and any other applicable checks to pass on the current PR head. The repository owner authorizes the Dot to independently merge its own passing, in-scope PRs. No separate approval is required for those merges.

`CODEOWNERS` still identifies @ericdalling. Review is welcome, but the current connector opens PRs as the repository owner, and GitHub does not permit authors to approve their own PRs. Do not self-approve, pretend approval was given, or bypass a live rule.

## Ruleset

`config/github/main-ruleset.json` is an importable configuration, not evidence of live enforcement. If activating it is separately planned, confirm plan support without changing repository visibility. Target only main: require PRs, resolved review conversations, the up-to-date GitHub Actions `test` check, linear history and squash merges; block force pushes and deletion; add no bypass actors. Set required approvals to zero, with code-owner approval and last-push approval disabled.

The CI job named `test` covers version resolver tests, bootstrap, unit tests, UI tests, unsigned device archive and packaging. The main-only publisher and separate TestFlight workflow are not PR gates.

## Verification if activated

Confirm the exact check context and source in Settings. On a disposable branch with the same rule set, verify that direct pushes and failing CI block merges and that an up-to-date green PR can merge without a second approval. Record the evidence in issue #4; a negative XCTest alone establishes CI behavior, not branch enforcement.
