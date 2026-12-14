# Sui release dependency proposals

The daily `Nightly Sui dependency updates` workflow checks both `MystenLabs/sui` release branches (`testnet` and `mainnet`) at 14:23 UTC. It can also be dispatched manually after it lands on the default branch. It opens draft PRs; it does not merge, build deployment images, or deploy.

## Scope and behavior

`config.json` lists the Rust indexer workspaces and the only manifests the bot may change. Existing branch dependencies are resolved through `Cargo.lock`, not assumed to be at the current upstream branch head. Each network has its own `automation/sui-deps-<network>` PR branch.

On a new release, the workflow converts the scoped Sui dependencies to the exact release SHA, aligns any direct git Rust SDK dependency with the SDK revision in that exact upstream manifest, and runs `cargo update -p sui-types` in every configured workspace. Unrelated Node services, keepers, Move packages and infrastructure are outside its scope. A test checks that workspace members' Sui dependencies are covered by the manifest allowlist.

Every release head that the source pin does not cover is proposed; no draft is skipped on format heuristics. The one skip is directional: a diverged head whose `MAX_PROTOCOL_VERSION` is below a pinned commit's (the mainnet branch, once the pin has adopted a newer testnet release) is logged and dropped, because merging it would move the workspace back to an older Sui; unknown versions propose anyway. Each draft reports, as advisory triage, whether the wire-format surface changed since the pins: the BCS format snapshot (`crates/sui-types/tests/snapshots/format__sui.yaml.snap`), which registers the serialized transaction, effects, event and checkpoint types, plus the `sui-types/src/signature.rs` and `crypto.rs` signature dispatch. Decoding also lives in per-scheme modules and dependency crates — Sui `9b79eb3` changed passkey challenge parsing in `passkey_authenticator.rs` alone — so an unchanged surface does not prove compatibility and never suppresses a draft. The publishing job also refuses to open a draft when main's dependency files changed after the validated base was tested; rerun the workflow to regenerate from the new base.

It runs `cargo test --workspace --all-targets --locked` for every configured workspace with PostgreSQL 16 and Rust 1.96.1 (the indexer image toolchain). This includes existing checkpoint fixtures and server/schema tests. It does not invent a fixture for every new upstream variant, run ignored tests, or prove that a deployed binary can decode all future checkpoints. Compilation failures, lockfile failures and test failures produce a draft marked `[validation failing]`, with log excerpts and a link to the run. A missing test log is not treated as a pass.

Candidate Cargo files are saved before running dependency build scripts. Validation has only read permissions. The separate publishing job starts from the original clean application commit, never executes candidate dependency code, and commits only the allowlisted Cargo files. It uses `GITHUB_TOKEN`; no PAT is required. GitHub must allow Actions to create pull requests. Ordinary PR workflows do not trigger on this token's pushes: a human must push a reviewed commit to trigger the normal required checks before merging. A scheduled run is not a substitute for those checks.

## Two networks, one source tree

Identical or ancestor release heads are reported as covered by the source pin, avoiding automatic downgrades after adopting a newer testnet release. This is ancestry evidence, not proof that an image has been deployed. Divergent release histories produce an explicitly flagged draft requiring compatibility review. Mixed workspace revisions that would require downgrading one workspace fail the run for manual reconciliation.

Testnet and mainnet can point to the same SHA; independent drafts may then contain the same changes. Merge one appropriate reviewed candidate and close the redundant draft. Do not merge an older open mainnet candidate over a newer testnet upgrade. Re-run checks against current main before merging.

An existing draft for the same upstream SHA is left untouched, preserving human edits. If upstream advances while a draft remains open, the run fails visibly and names the stale PR: merge or close it, then rerun. Closing a draft suppresses that exact SHA; reopen it if the decision changes. A new upstream SHA can be proposed later.

## Setup and follow-through

Optionally set repository variable `SUI_DEPS_REVIEWERS` to comma-separated GitHub usernames. Review requests are attempted after creating the draft, so a bad username cannot prevent creation. Configure GitHub Actions failure notifications for the owning team, particularly for stale drafts and preparation failures.

Optionally set repository secret `SUI_DEPS_SLACK_WEBHOOK_URL` to a Slack incoming webhook for the channel that should hear about new proposals: the `sui-deps-proposals` Slack app's webhook, which posts to `#defi-eng-alerts`. Newly opened drafts are announced there; updates to an existing draft branch are not. When the secret is absent the step logs a warning and the run continues.

Release-branch polling can occur after a release starts rolling out; it is not an advance activation deadline guarantee. It complements format-change notifications and release coordination. Reviewers must check the upstream diff, protocol activation timing, application migrations and Docker toolchain compatibility. Then merge, build the accepted application commit through the usual deployment process, update the matching network's image pin in `sui-operations`, and verify checkpoint progress. Merging or a green scheduled run does not complete deployment.

For a read-only local check (authenticated `gh`, Python 3.11+ and git required):

```sh
python3 .github/sui-deps/update.py prepare --network testnet --check-only
python3 .github/sui-deps/update.py prepare --network mainnet --check-only
python3 -m unittest discover -s .github/sui-deps -p 'test_*.py'
```

The helper, config and workflow are kept in each application repository so the owner can review changes with its dependency and test layout. Adapted from the nightly Sui dependency workflows in MystenLabs/data-science and MystenLabs/chainalysis-checkpoint-ingestion.
