# admin_lock

`admin_lock` holds DeepBook's admin caps so that every change that could hurt users runs only after a public 48h delay. Changes that can't hurt users, such as closing a pair or tightening a limit, still run at once, and pause caps keep acting on DeepBook directly. Anyone watching the chain sees the exact arguments of every delayed change two days before it can run.

It holds core's `DeepbookAdminCap`, margin's `MarginAdminCap` with every `MarginPoolCap` and `MaintainerCap`, and the liquidation vault's `LiquidationAdminCap`. The `UpgradeCap`s of those packages, and of this one, sit in [`upgrade_lock`](../upgrade_lock/README.md), and every upgrade of them goes through its [proposal review checklist](../upgrade_lock/README.md#reviewing-a-proposal).

## Objects

- `AdminLock`, shared. Holds the caps, the pending proposals, a counter per setting, its own copy of each registry's pause cap list, the 6h path state for core and margin, and the lock's own version number.
- `AdminProposerCap`, one per role: spot, margin and vault. Each is checked by object id and acts only through its own module. It has `store`, so the holder can move it, for example to a new multisig when rotating signers, and it keeps working. Replacing a lost one takes an upgrade of this package.
- `InstallCap`, made once by `init` for the publisher and used up by `finish_install`.

## Install

1. Publish the package from the account that will hold the `AdminProposerCap`s, and in the same transaction lock its fresh `UpgradeCap` in the upgrade lock, next to the core, margin and vault `UpgradeCap`s. `init` shares the lock and sends that account the `InstallCap`.
2. In one transaction:
   - `install` with the `InstallCap`, the upgrade lock, the four `UpgradeCap` ids, both registries, the version and pause cap lists each registry should have, and the three admin caps. It returns the spot, margin and vault `AdminProposerCap`s.
   - `deposit_margin_pool_cap` and `margin::seed_margin_pool_at_install` for every margin pool, and `deposit_maintainer_cap` for every `MaintainerCap`.
   - `finish_install` with the id of every margin pool. It checks that the lock holds every `MaintainerCap` margin accepts, and the `MarginPoolCap` and a seed of every margin pool margin has registered, then uses up the `InstallCap`. Nothing else works until it runs.

`install` checks that this package's `UpgradeCap` is fresh and controls this package, that all four caps use the compatible policy, that the core, margin and vault caps control those packages, and that both registries' version and pause cap lists match the plan, with at least one pause cap each.

## Proposals

A `propose_*` call fixes the exact arguments, records the counters of the settings it changes and returns a proposal id. It's ready `delay_ms()` (48h) later, and anyone can run the matching `execute_*` from then until `window_ms()` (72h) later. `cancel` removes a pending proposal, but only for the `AdminProposerCap` that made it.

The tables below name each 48h action without its prefix: `enable_version` is `propose_enable_version` and `execute_enable_version`.

Every change the lock makes to a setting bumps that setting's counter, and an execute aborts if any counter it recorded has moved. So an instant action voids every pending proposal for the same setting, such as closing a pair voiding a pending enable of it.

An instant `revoke_pause_cap` refuses the last pause cap of its registry. Core and margin are counted apart, so a second margin pause cap doesn't let the last core one go at once. The last one goes only through the 48h `revoke_pause_cap`, and every revoke, instant or 48h, voids that registry's pending 48h revokes. So a registry loses its last pause cap only through a proposal made while it was the last one.

## Spot

| Instant | 48h |
| --- | --- |
| `revoke_pause_cap` (not the last one), `deauthorize_app` | `enable_version`, `authorize_app` |
| `lower_tick_size`, `lower_lot_size` (lot size at least 1,000) | `raise_tick_size`, `raise_min_size` |
| `create_pool` (not whitelisted), `unregister_pool` | `create_whitelisted_pool` |
| `add_stablecoin`, `remove_stablecoin` | `mint_pause_cap` to a fixed recipient, `revoke_pause_cap` (including the last one) |
| `enable_ewma_state`, `set_ewma_params` | |
| `set_treasury_address`, `init_balance_manager_map` | |

## Margin

| Instant | 48h |
| --- | --- |
| `revoke_pause_cap` (not the last one), `mint_maintainer_cap`, `revoke_maintainer_cap` | `enable_version`, `mint_pause_cap` to a fixed recipient, `revoke_pause_cap` (including the last one) |
| `register_deepbook_pool` (stored off), `disable_deepbook_pool` | `enable_deepbook_pool` |
| `disable_deepbook_pool_for_loan` | `enable_deepbook_pool_for_loan` (seeded pools only) |
| `create_margin_pool`, `seed_margin_pool`, `admin_inject_capital` (seeded pools only) | `update_margin_pool_config`, `update_interest_params` |
| `withdraw_protocol_fees`, `admin_withdraw_default_referral_fees`, `withdraw_maintainer_fees` | `add_pyth_config`, `remove_pyth_config`, `replace_pyth_config` |
| `tighten_price_tolerance`, `tighten_max_price_age`, `tighten_max_order_ttl`, `tighten_min_open_risk_ratio` | the matching `loosen_*` |
| | `update_risk_params` for an open pair, `update_risk_params_reduce_only` for a closed one |

`disable_deepbook_pool` and `disable_deepbook_pool_for_loan` work during a margin or spot pause. Closing a pair that's already closed changes nothing, but still voids pending proposals to open it.

The `tighten_*` and `loosen_*` actions check only the direction. The floors and maxima are margin's own, in `margin_constants`, not this package's.

`create_margin_pool` keeps the new pool's `MarginPoolCap` in the lock. `seed_margin_pool` supplies at least 1,000,000 shares that the lock keeps and never withdraws. That's a share count, so its value depends on the asset's decimals. Capital injections and lending need a seeded pool.

Margin's `update_risk_params` stores a pair closed. The open-pair variant reopens it in the same call, and the closed-pair variant opens it first, so a pair's state doesn't change and nobody can trade between the two calls. The reduce-only variant also checks the pair is still off afterwards. Both emit margin's `DeepbookPoolUpdated { enabled: true }` along the way, so the pair's state is the last of that event and `DeepbookPoolConfigUpdated` in the transaction.

## Liquidation vault

| Instant | 48h |
| --- | --- |
| `deposit`, `create_liquidation_vault`, `deauthorize_trader` | `withdraw` (vault, coin type, amount and recipient fixed), `authorize_trader` |

## Versions and the 6h path

`propose_enable_version` aborts for a version that's on, and `execute_enable_version` aborts unless that version's code is published.

A core enable or pause changes only the registry's list. Each core pool keeps its own copy, so after `spot::execute_enable_version`, and after a pause cap holder turns a version off, run `pool::update_pool_allowed_versions` on every pool. Anyone can call it, and until it runs a pool keeps its old list. Margin pools read the registry, so a margin enable needs no follow-up.

A version normally comes back 48h after the proposal. A pause of the newest version the lock turned on can be undone in 6h instead, while both of these hold:

- the package's `UpgradeCap` is still in the upgrade lock, at the version it had when the lock turned that version on,
- no pause cap holder has closed the path.

A pause cap revoke holds the 6h path for 48h, but never past the normal 48h, so the ready time is `min(propose + 48h, max(propose + 6h, last revoke + 48h))`. Execute checks the conditions again and falls back to 48h after the proposal if one no longer holds.

`install` takes each package's newest version as the highest one in its registry's list, not the code's `current_version()`. A newer version turned on through the lock moves the path up and opens it again, unless the package's `UpgradeCap` has been burned or released.

A holder of a pause cap on the lock's own copy of that registry's list can call `drop_pending_core_enables` or `drop_pending_margin_enables` for a version. It voids every pending enable of that version and, for the newest one, closes the 6h path. Drops work during a pause and between an upgrade of this package and its `migrate`. Core and margin versions are counted apart, so a core pause cap can't void a margin enable.

## Linkage

Sui's unified linkage runs every package in a transaction at one version. A transaction that also calls a newer published core or margin runs the lock's calls on that code. A core or margin upgrade only needs an upgrade of this package when the list of wrapped functions changes. It can still change what a wrapped instant action does, so review each core or margin upgrade proposal against the instant actions above.

## Version gate

The lock keeps its own version number, and every action checks it. After an upgrade of this package, `migrate` moves the number up, so the older code stops working. Only the `UpgradeProposerCap` for this package's own `UpgradeCap` can run it, and it only moves up. Every read skips the check.

## Reads

`delay_ms`, `fast_delay_ms`, `window_ms`, `version`, `installed`, `upgrade_locks_id`, `upgrade_cap_ids`, `proposer_cap_ids`, `role` (on an `AdminProposerCap`), `core_pause_caps`, `margin_pause_caps`, `last_revoke_ms`, `fast_path`, `active_maintainers`, `has_margin_pool_cap`, `is_seeded`, `next_proposal_id`, `has_proposal`, `proposal` and `proposal_settings_unchanged`, which tells whether a pending proposal has been voided by a setting changing.

## Events

The lock emits `LockInstalledEvent`, `ProposedEvent` (with the full action), `ExecutedEvent`, `CancelledEvent`, `InstantActionEvent` (naming the action and the object it changed), `PauseCapMintedEvent` (the new cap's id and recipient), `EnablesDroppedEvent` and `LockMigratedEvent`, each carrying the lock's id. DeepBook's own functions emit their usual events as well. An instant action's values, such as a new treasury address, are arguments of its transaction. `finish_install` emits nothing itself, and runs in the same transaction as `install`'s `LockInstalledEvent`.

## Testing

```sh
sui move test --path packages/admin_lock --gas-limit 100000000000 --package-size 64
```

The tests install with `install_unchecked`, which skips the check that the core, margin and vault caps control those packages, because its native needs packages published on chain. Margin keeps one margin pool per asset, so the checks that bind a margin pool proposal to its pool can't be reached in a test.
