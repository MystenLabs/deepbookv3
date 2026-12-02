# upgrade_lock

`upgrade_lock` holds `UpgradeCap`s so that every upgrade, release or burn of a locked package runs only after a public 48h delay. Whoever holds a package's `UpgradeCap` can replace its code in one transaction. Locking the cap here means anyone watching the chain sees the exact digest of every upgrade two days before it can run.

The DeepBook admin timelock uses it for the core, margin and liquidation vault packages, and for its own admin lock package. It is general and knows nothing about DeepBook.

## Objects

- `UpgradeLocks`, shared. Holds the locked `UpgradeCap`s keyed by their object id, at most one pending action per cap, and the lock's own version number.
- `ProposerCap`, one per locked cap, checked by object id. It proposes and cancels actions on that cap. The `ProposerCap` of the lock's own `UpgradeCap` also locks new caps, takes in released caps and runs `migrate`.
- `InstallCap`, made once by `init` for the publisher and used up by `install`.

## Lifecycle

1. Publish the package from the account that will hold the `ProposerCap`s. `init` shares the lock and sends that account the `InstallCap`.
2. `install` with the `InstallCap` and the lock's own `UpgradeCap`, fresh from the publish. It returns the lock's own `ProposerCap`.
3. `lock` each other `UpgradeCap` with the lock's own `ProposerCap`. Each call returns that cap's `ProposerCap`.

## Actions

Each action is proposed by the cap's `ProposerCap`, matures `delay_ms()` (48h) after the proposal, and can then be run by anyone until `window_ms()` (72h) later. A proposal that wasn't run in that window lapses, and the next proposal replaces it. A live one has to be cancelled first, which restarts the 48h.

| Action | Propose | Run |
| --- | --- | --- |
| Upgrade | `propose_upgrade(digest)` | `authorize` returns the ticket for exactly that digest under the cap's own policy. The same transaction runs the upgrade and passes the receipt to `commit`. |
| Release | `propose_release(to)` | `release` sends the cap to `to`, and the cap's `ProposerCap` stops working here. `to` can be another lock's object address, where that lock takes the cap in with `receive` and its own `ProposerCap` and returns the cap's new `ProposerCap`. It can also be an account, which then holds the cap with no timelock. The lock can't tell which, so reviewers check `to` during the 48h. |
| Burn | `propose_burn` | `burn` makes the package immutable. Burning the lock's own cap also ends `lock`, `receive` and `migrate`. |

`cancel` removes the cap's pending action at any time, matured or not.

Release doesn't go through `authorize` or `commit`, so it's the way out if either ever breaks. A cap can't be released to the lock it's in.

## Version gate

The lock keeps its own version number, and every function that changes state checks it. After an upgrade of the lock itself, `migrate`, run with the lock's own `ProposerCap`, moves the number up, so the older code stops working. It only moves up. Every read skips the check, so a package that links an older version of the lock can always read it.

## Reads

`delay_ms`, `window_ms`, `version`, `own_cap_id`, `is_locked`, `cap_package`, `cap_version`, `cap_policy`, `cap_original_package`, `proposer_cap_id`, `upgrade_cap_id` (on a `ProposerCap`), `has_pending`, `pending_upgrade`, `pending_release` and `pending_burn`.

## Events

Every state change emits an event carrying the lock's id: `LockInstalledEvent`, `CapLockedEvent`, `CapReceivedEvent`, `UpgradeProposedEvent`, `ReleaseProposedEvent`, `BurnProposedEvent`, `ProposalCancelledEvent`, `UpgradeAuthorizedEvent`, `UpgradeCommittedEvent`, `CapReleasedEvent`, `CapBurnedEvent` and `LockMigratedEvent`.

## Upgrading a package added by an upgrade

Anyone can run a matured upgrade, and an `init` in a module the upgrade adds runs as whoever sent that transaction. So no module added by an upgrade of a locked package may use `ctx.sender()` in its `init`, including through framework helpers that send to the sender.

## Testing

```sh
sui move test --path packages/upgrade_lock --gas-limit 100000000000 --package-size 64
```

`cap_original_package` has no unit test, because its native needs a package published on chain.

The unit tests can't run a real upgrade, where Sui checks the package against the ticket's digest, or hand a cap to `receive`. [`scripts/e2e/upgradeLockFork.ts`](../../scripts/e2e/upgradeLockFork.ts) does both on a local fork of Mainnet made by `sui-fork`, which ships in the Sui release tarball:

```sh
cd scripts && SUI_FORK_BIN=/path/to/sui-fork pnpm tsx e2e/upgradeLockFork.ts
```

It locks the real core and margin `UpgradeCap`s, upgrades core through the lock, releases the margin cap to a second lock that takes it in with `receive` and upgrades margin, upgrades the lock itself and runs `migrate`, and reads `cap_original_package`. It also checks that running an upgrade before the delay, with a package that doesn't match the digest, or a second time fails. It needs network access to Mainnet, so it doesn't run in CI.
