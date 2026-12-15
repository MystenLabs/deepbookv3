---
paths:
  - "scripts/**"
---

# Scripts Development Rules

**Update this file** when you discover new TypeScript/Sui SDK patterns, transaction gotchas, or debugging tips during sessions.

## What lives here

`scripts/` holds the **protocol package-upgrade** transactions, a couple of SDK examples and the upgrade lock's end-to-end fork run:

- `scripts/transactions/mainPackageUpgrade.ts`, `marginPackageUpgrade.ts`, `vaultPackageUpgrade.ts`, `accountPackageUpgrade.ts`, `predictPackageUpgrade.ts`, `propbookPackageUpgrade.ts`, `predictMathPackageUpgrade.ts`, `predictOrdersPackageUpgrade.ts`, `sessionsPackageUpgrade.ts` — run `sui client upgrade` and serialize an unsigned upgrade tx to `tx/tx-data.txt` for the multisig. One script per package; each has a matching `transaction_type` option in `.github/workflows/deepbookv3-build-tx.yml`.
- `scripts/transactions/mainPackageUpgradeEnableVersion.ts` — the core upgrade from `mainPackageUpgrade.ts` plus steps 2–3 of the core sequence below (`enable_version` for the new `CURRENT_VERSION`, then `update_pool_allowed_versions` on every pool) in one transaction, simulated before it writes `tx/tx-data.txt`. Its `transaction_type` is `Upgrade Protocol and Enable Version`. It refuses to build unless the UpgradeCap and the core `DeepbookAdminCap` are at one address, every registered pool is among the pools it found by type, and the bytes leave 4 KiB under `max_tx_size_bytes` for the multisig signature.
- `scripts/transactions/marginPackageUpgradeEnableVersion.ts` — the margin upgrade plus `margin_registry::enable_version` for the new `MARGIN_VERSION` in one transaction, simulated before it writes `tx/tx-data.txt`. Its `transaction_type` is `Upgrade Margin Protocol and Enable Version`. It refuses to build unless the margin UpgradeCap and the `MarginAdminCap` are at one address, the build links the newest core package on chain, and the bytes leave 4 KiB under `max_tx_size_bytes`.
- `scripts/transactions/vaultPackageUpgradeSetTraders.ts` — the margin_liquidation upgrade plus `authorize_trader` / `deauthorize_trader` calls that leave the `LiquidationVault`'s trader list equal to `liquidationVaultTraders` in `config/constants.ts`, in one transaction, simulated before it writes `tx/tx-data.txt`. Its `transaction_type` is `Upgrade Vault Protocol and Set Traders`. It refuses to build unless `liquidationVaultTraders` is non-empty, the liquidation UpgradeCap and the `LiquidationAdminCap` are at one address, the build links the newest core and margin packages on chain, and the bytes leave 4 KiB under `max_tx_size_bytes`. The newest-package check only sees packages already on chain, so build it after any pending core or margin upgrade has executed and been recorded. The trader list is stored on the vault, so the change binds on every package version at once.
- `scripts/transactions/propbookPredictMathPackageUpgrade.ts` — the propbook and predict_math upgrades from `propbookPackageUpgrade.ts` and `predictMathPackageUpgrade.ts` in one transaction, simulated before it writes `tx/tx-data.txt`. Its `transaction_type` is `Upgrade Propbook and Predict Math Protocols`. Neither package links the other, so neither build needs the other's `Published.toml` record. It refuses to build if either build links the package the other upgrade replaces, if the two UpgradeCaps are not at the gas coin's owner, or if the bytes leave less than 4 KiB under `max_tx_size_bytes`. A transaction cannot link a package it upgrades, so Predict, predict_orders and sessions, which link both, are still built after both records merge.
- `scripts/transactions/upgradeAndEnableVersion.ts` — what the enable-version scripts, `vaultPackageUpgradeSetTraders.ts` and `propbookPredictMathPackageUpgrade.ts` share: the checked `sui client upgrade` commands, the cap-owner check, the version read, and the size check, simulation and write.
- `scripts/transactions/serializeUnsignedUpgrade.ts` — shared `GAS_OBJECT` check and `execFileSync` argv invocation for those upgrade scripts.
- `scripts/transactions/createPermissionlessPool.ts`, `deepbookMarketMaker.ts` — SDK usage examples.
- `scripts/config/constants.ts` — the DeepBook core `upgradeCapID`, the core `adminCapID` and `registryID` that `mainPackageUpgradeEnableVersion.ts` spends, the margin `marginUpgradeCapID`, `marginAdminCapID` and `marginRegistryID` that `marginPackageUpgradeEnableVersion.ts` spends, the `liquidationUpgradeCapID`, `liquidationAdminCapID`, `liquidationVaultID` and `liquidationVaultTraders` that `vaultPackageUpgradeSetTraders.ts` uses, and the `propbookUpgradeCapID` and `predictMathUpgradeCapID` that `propbookPredictMathPackageUpgrade.ts` spends.
- `scripts/tx/` — output directory for serialized transaction bytes.
- `scripts/e2e/upgradeLockFork.ts` — the upgrade lock's end-to-end run on a local Mainnet fork (`sui-fork`, from the Sui release tarball): real upgrades of core, margin and the lock itself through the lock, release and `receive`, and the 48h delay passed by moving the fork's clock. It builds copies of the packages, so it never rewrites a tracked `Move.lock`, and sends nothing to Mainnet. Run it by hand with `SUI_FORK_BIN` set. [The upgrade lock README](../../packages/upgrade_lock/README.md#testing) owns what it covers.

The **mainnet multisig admin scripts** (create/disable pools, fund vaults, transfer funds, pool params, margin-pool ops, version enable/disable, MVR/package-registry setup) moved to the private **deepbook-services** repo under `multisig-txs/`, where reads go over gRPC. Build those there, not here.

## Common Commands

- Run script: `pnpm tsx transactions/<script>.ts`
- With gas object: `GAS_OBJECT=0x... pnpm tsx transactions/<script>.ts`

## User Preferences

### "Update SDK"
When the user says "update sdk", directly update the version in `scripts/package.json` and run `pnpm install` in the `scripts/` directory. Do not ask for confirmation — just do it.

## Upgrading deepbook core: `CURRENT_VERSION` is a two-part change
`sui client upgrade` reads `[published.<env>]` from `Published.toml` and rewrites `published-at`, `version`, and `toolchain-version` on success — commit that file (precedent: #957, #1111).
`Move.toml` stays `deepbook = "0x0"`.

Publishing is only half the job. Every gated entrypoint asserts `allowed_versions.contains(current_version())` (`registry.move`; each `Pool` also caches its own copy), so a package whose `constants::CURRENT_VERSION` is not in the Registry's set aborts with `EPackageVersionNotEnabled` on essentially every call — the upgrade lands and is dead on arrival.
Full sequence:
1. `sui client upgrade -c <UpgradeCap>` — `mainPackageUpgrade.ts` (UpgradeCap id in `config/constants.ts`).
2. `registry::enable_version(registry, N, admin_cap)` for the new `CURRENT_VERSION`.
3. `pool::update_pool_allowed_versions(pool, registry)` for **every** pool — pools cache `allowed_versions` and never re-read the Registry, so an unrefreshed pool still rejects the new version. Permissionless, no admin cap.

When the UpgradeCap and the core `DeepbookAdminCap` sit at the same multisig, `mainPackageUpgradeEnableVersion.ts` builds steps 1–3 as one transaction, so the new package works on every pool that existed at build time as soon as it lands. Pool creation is permissionless, and a pool created between the build and execution copies the Registry's old set, so re-run step 3 on such pools and check every pool after execution. Otherwise steps 2–3 are separate multisig admin actions, built from **deepbook-services** `multisig-txs/`: `enableVersion.ts` + `updateAllPoolAllowedVersions.ts` on mainnet, `enableTestnetVersionsAndPools.ts` on testnet (it enumerates pools via GraphQL — there is no testnet `pool_created` indexer — and chunks them across txs, since a single PTB over all ~117 pools is both a size and shared-object-congestion risk).

`enable_version`, `update_allowed_versions`, and `update_pool_allowed_versions` are all explicitly gate-exempt ("This function does not have version restrictions"), so there is no chicken-and-egg deadlock — you can call them from the newly-published package immediately.

Server consumers are part of the same rollout: follow the [package publication and server coordination rule](move.md#package-manifests-and-publication-identity) when upgrading core or retiring an older version.

Gotchas:
- `enable_version` asserts the version is **not** already present (`EVersionAlreadyEnabled`), so only pass missing versions. Read the live set first: `Registry.inner` is a `Versioned` whose UID is *not* a top-level object (GraphQL `object(address:)` returns null) — read it with `sui client dynamic-field <Registry.inner.id>` and decode the `Field<u64, RegistryInner>` BCS (`allowed_versions` is the first field; same for `PoolInner`).
- Keep testnet's set equal to mainnet's. Enable the version the *previous* package reports too, or you brick the still-referenced old package. As of 2026-07, both are `{1,2,3,4,5,6,8}`.
- **7 was never a `CURRENT_VERSION`** — the constant went 6 → 8 (`1ba89515` → `43c3416d`). `ee85e213` ("bump core to v7") was a *package* version, not the gate constant. Don't "fill the gap" by enabling 7; mainnet skips it on purpose.

## Upgrading deepbook margin: enable `MARGIN_VERSION` in the same transaction
Every gated margin entrypoint asserts that `margin_constants::MARGIN_VERSION` is in the `MarginRegistry`'s allowed set (`margin_registry::load_inner`), so a margin upgrade also needs `margin_registry::enable_version` for the new version. Margin pools and managers read the registry's set instead of caching it, so there is no sweep. `marginPackageUpgradeEnableVersion.ts` builds both as one transaction.

Margin calls core through the core package it links, which `packages/deepbook/Published.toml` decides at build time. A margin package linked to an older core stops working once that core version is disabled, so record a core upgrade in `Published.toml` before building margin. The script refuses a build that doesn't link the newest core package.

## Move Abort Errors
Format: `MoveAbort(MoveLocation { module: ModuleId { address: ..., name: "module_name" }, function: N, instruction: M }, ERROR_CODE)`

To decode:
1. Find the module in `packages/`
2. Search for `const E.*: u64 = ERROR_CODE` in that module — the source constant is the authority (codes hardcoded here drifted and were removed)

## Environment Variables
- `RPC_URL` - Custom RPC endpoint
- `GAS_OBJECT` - Gas coin object ID for the upgrade tx (`0x` plus 1-64 hex characters; passed as one `sui` argv, not interpolated into a shell)
- `SUI_BINARY` - Path to sui binary (default: `sui`)
- `NODE_ENV=development` - Outputs to `tx-data-local.txt`
