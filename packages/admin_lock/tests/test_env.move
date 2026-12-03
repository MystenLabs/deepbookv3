// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Shared setup for the admin lock tests. `stage` publishes the upgrade lock,
/// the admin lock and test registries the way Mainnet has them before the
/// install: every `UpgradeCap` locked, one pause cap per registry, one
/// `MaintainerCap` and a Pyth config. `setup` then installs the lock.
#[test_only]
module admin_lock::test_env;

use admin_lock::{admin_lock::{Self, AdminLock, InstallCap, AdminProposerCap}, margin, spot};
use deepbook::{
    constants,
    pool::Pool,
    registry::{Self, Registry, DeepbookAdminCap, DeepbookCorePauseCap}
};
use deepbook_margin::{
    margin_constants,
    margin_pool::MarginPool,
    margin_registry::{Self, MarginRegistry, MarginAdminCap, MarginPauseCap, MaintainerCap},
    test_constants,
    test_helpers
};
use margin_liquidation::liquidation_vault::{Self, LiquidationAdminCap};
use std::{type_name, unit_test::{assert_eq, destroy}};
use sui::{
    clock::{Self, Clock},
    package,
    test_scenario::{Self, Scenario, return_shared},
    vec_set::VecSet
};
use upgrade_lock::upgrade_lock::{
    Self,
    UpgradeLocks,
    InstallCap as UpgradeInstallCap,
    UpgradeProposerCap,
};

const PUBLISHER: address = @0x37F187;
// Holds the second pause cap that `mint_second_*_pause_cap` adds.
const SECOND_PAUSE_HOLDER: address = @0x5EC0;
// The DeepBook caps' packages. `install_unchecked` skips the on-chain
// package check, and a cap for package 0x0 can't be upgraded in a unit test.
const CORE_PACKAGE: address = @0xC0DE;
const MARGIN_PACKAGE: address = @0x3A26;
const VAULT_PACKAGE: address = @0xFA17;
// 2023-11-14, so "48h after the last revoke" with no revoke is long past.
const START_MS: u64 = 1_700_000_000_000;
const DIGEST: vector<u8> = x"0101010101010101010101010101010101010101010101010101010101010101";

public struct Ids has copy, drop {
    lock: ID,
    upgrade_locks: ID,
    registry: ID,
    margin_registry: ID,
    own_cap: ID,
    core_cap: ID,
    margin_cap: ID,
    vault_cap: ID,
    maintainer_cap: ID,
    core_pause_cap: ID,
    margin_pause_cap: ID,
}

/// The `UpgradeProposerCap`s and the two pause caps.
public struct Keys {
    locks_own: UpgradeProposerCap,
    own: UpgradeProposerCap,
    core: UpgradeProposerCap,
    margin: UpgradeProposerCap,
    vault: UpgradeProposerCap,
    core_pause_cap: DeepbookCorePauseCap,
    margin_pause_cap: MarginPauseCap,
}

/// What the publisher holds before the install.
public struct Staged {
    install_cap: InstallCap,
    deepbook_admin_cap: DeepbookAdminCap,
    margin_admin_cap: MarginAdminCap,
    liquidation_admin_cap: LiquidationAdminCap,
    maintainer_cap: MaintainerCap,
    keys: Keys,
}

/// What the multisig holds after the install.
public struct Caps {
    spot: AdminProposerCap,
    margin: AdminProposerCap,
    vault: AdminProposerCap,
    keys: Keys,
}

public fun publisher(): address { PUBLISHER }

public fun start_ms(): u64 { START_MS }

// === Ids ===
public fun lock(ids: &Ids): ID { ids.lock }

public fun upgrade_locks(ids: &Ids): ID { ids.upgrade_locks }

public fun registry(ids: &Ids): ID { ids.registry }

public fun margin_registry(ids: &Ids): ID { ids.margin_registry }

public fun own_cap(ids: &Ids): ID { ids.own_cap }

public fun core_cap(ids: &Ids): ID { ids.core_cap }

public fun margin_cap(ids: &Ids): ID { ids.margin_cap }

public fun vault_cap(ids: &Ids): ID { ids.vault_cap }

public fun maintainer_cap(ids: &Ids): ID { ids.maintainer_cap }

public fun core_pause_cap(ids: &Ids): ID { ids.core_pause_cap }

public fun margin_pause_cap(ids: &Ids): ID { ids.margin_pause_cap }

// === Caps ===
public fun spot(caps: &Caps): &AdminProposerCap { &caps.spot }

public fun margin(caps: &Caps): &AdminProposerCap { &caps.margin }

public fun vault(caps: &Caps): &AdminProposerCap { &caps.vault }

public fun locks_own(caps: &Caps): &UpgradeProposerCap { &caps.keys.locks_own }

public fun own_upgrade(caps: &Caps): &UpgradeProposerCap { &caps.keys.own }

public fun core_upgrade(caps: &Caps): &UpgradeProposerCap { &caps.keys.core }

public fun margin_upgrade(caps: &Caps): &UpgradeProposerCap { &caps.keys.margin }

public fun core_pause(caps: &Caps): &DeepbookCorePauseCap { &caps.keys.core_pause_cap }

public fun margin_pause(caps: &Caps): &MarginPauseCap { &caps.keys.margin_pause_cap }

// === Staged ===
public fun install_cap(staged: &Staged): &InstallCap { &staged.install_cap }

public fun deepbook_admin_cap(staged: &Staged): &DeepbookAdminCap { &staged.deepbook_admin_cap }

public fun margin_admin_cap(staged: &Staged): &MarginAdminCap { &staged.margin_admin_cap }

public fun staged_maintainer_cap(staged: &Staged): &MaintainerCap { &staged.maintainer_cap }

public fun staged_core_pause(staged: &Staged): &DeepbookCorePauseCap {
    &staged.keys.core_pause_cap
}

public fun staged_locks_own(staged: &Staged): &UpgradeProposerCap { &staged.keys.locks_own }

public fun staged_own_upgrade(staged: &Staged): &UpgradeProposerCap { &staged.keys.own }

public fun staged_core_upgrade(staged: &Staged): &UpgradeProposerCap { &staged.keys.core }

public fun unpack(
    staged: Staged,
): (InstallCap, DeepbookAdminCap, MarginAdminCap, LiquidationAdminCap, MaintainerCap, Keys) {
    let Staged {
        install_cap,
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        maintainer_cap,
        keys,
    } = staged;
    (install_cap, deepbook_admin_cap, margin_admin_cap, liquidation_admin_cap, maintainer_cap, keys)
}

public fun caps(
    spot: AdminProposerCap,
    margin: AdminProposerCap,
    vault: AdminProposerCap,
    keys: Keys,
): Caps {
    Caps { spot, margin, vault, keys }
}

// === Shared objects ===
public fun take(
    scenario: &Scenario,
    ids: &Ids,
): (AdminLock, UpgradeLocks, Registry, MarginRegistry) {
    (
        scenario.take_shared_by_id<AdminLock>(ids.lock),
        scenario.take_shared_by_id<UpgradeLocks>(ids.upgrade_locks),
        scenario.take_shared_by_id<Registry>(ids.registry),
        scenario.take_shared_by_id<MarginRegistry>(ids.margin_registry),
    )
}

public fun put(
    lock: AdminLock,
    upgrade_locks: UpgradeLocks,
    registry: Registry,
    margin_registry: MarginRegistry,
) {
    return_shared(lock);
    return_shared(upgrade_locks);
    return_shared(registry);
    return_shared(margin_registry);
}

// === Setup ===
/// Everything as it stands before the install. Core allows its current
/// version and margin allows its current version.
public fun stage(): (Scenario, Clock, Ids, Staged) {
    let mut scenario = test_scenario::begin(PUBLISHER);
    upgrade_lock::init_for_testing(scenario.ctx());
    admin_lock::init_for_testing(scenario.ctx());
    let registry_id = registry::test_registry(scenario.ctx());
    let margin_admin_cap = margin_registry::new_for_testing(scenario.ctx());
    let deepbook_admin_cap = registry::get_admin_cap_for_testing(scenario.ctx());
    let liquidation_admin_cap = liquidation_vault::create_admin_cap_for_testing(scenario.ctx());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(START_MS);
    scenario.next_tx(PUBLISHER);

    let upgrade_locks_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    let lock_id = test_scenario::most_recent_id_shared<AdminLock>().destroy_some();
    let margin_registry_id = test_scenario::most_recent_id_shared<MarginRegistry>().destroy_some();

    let mut upgrade_locks = scenario.take_shared_by_id<UpgradeLocks>(upgrade_locks_id);
    let locks_own = upgrade_locks.install(
        scenario.take_from_sender<UpgradeInstallCap>(),
        package::test_publish(
            object::id_from_address(type_name::original_id<UpgradeLocks>()),
            scenario.ctx(),
        ),
        scenario.ctx(),
    );
    let (own_cap, own) = lock_cap(
        &mut upgrade_locks,
        &locks_own,
        type_name::original_id<AdminLock>(),
        &mut scenario,
    );
    let (core_cap, core) = lock_cap(&mut upgrade_locks, &locks_own, CORE_PACKAGE, &mut scenario);
    let (margin_cap, margin) = lock_cap(
        &mut upgrade_locks,
        &locks_own,
        MARGIN_PACKAGE,
        &mut scenario,
    );
    let (vault_cap, vault) = lock_cap(&mut upgrade_locks, &locks_own, VAULT_PACKAGE, &mut scenario);
    return_shared(upgrade_locks);

    let mut registry = scenario.take_shared_by_id<Registry>(registry_id);
    let core_pause_cap = registry.mint_pause_cap(&deepbook_admin_cap, scenario.ctx());
    return_shared(registry);

    let mut margin_registry = scenario.take_shared_by_id<MarginRegistry>(margin_registry_id);
    let margin_pause_cap = margin_registry.mint_pause_cap(
        &margin_admin_cap,
        &clock,
        scenario.ctx(),
    );
    let maintainer_cap = margin_registry.mint_maintainer_cap(
        &margin_admin_cap,
        &clock,
        scenario.ctx(),
    );
    margin_registry.add_config(&margin_admin_cap, test_helpers::create_test_pyth_config());
    return_shared(margin_registry);

    let install_cap = scenario.take_from_sender<InstallCap>();
    scenario.next_tx(PUBLISHER);

    let ids = Ids {
        lock: lock_id,
        upgrade_locks: upgrade_locks_id,
        registry: registry_id,
        margin_registry: margin_registry_id,
        own_cap,
        core_cap,
        margin_cap,
        vault_cap,
        maintainer_cap: object::id(&maintainer_cap),
        core_pause_cap: object::id(&core_pause_cap),
        margin_pause_cap: object::id(&margin_pause_cap),
    };
    let staged = Staged {
        install_cap,
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        maintainer_cap,
        keys: Keys { locks_own, own, core, margin, vault, core_pause_cap, margin_pause_cap },
    };
    (scenario, clock, ids, staged)
}

/// Installs with the plan that matches `stage`, deposits the `MaintainerCap`
/// and finishes.
public fun install(scenario: &mut Scenario, ids: &Ids, staged: Staged): Caps {
    let (
        install_cap,
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        maintainer_cap,
        keys,
    ) = staged.unpack();
    let (mut lock, upgrade_locks, registry, margin_registry) = take(scenario, ids);
    let (spot, margin, vault) = lock.install_unchecked(
        &install_cap,
        &upgrade_locks,
        ids.own_cap,
        ids.core_cap,
        ids.margin_cap,
        ids.vault_cap,
        &registry,
        &margin_registry,
        registry.allowed_versions().into_keys(),
        margin_registry.allowed_versions().into_keys(),
        vector[ids.core_pause_cap],
        vector[ids.margin_pause_cap],
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        scenario.ctx(),
    );
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[]);
    put(lock, upgrade_locks, registry, margin_registry);
    scenario.next_tx(PUBLISHER);
    Caps { spot, margin, vault, keys }
}

public fun setup(): (Scenario, Clock, Ids, Caps) {
    let (mut scenario, clock, ids, staged) = stage();
    let caps = install(&mut scenario, &ids, staged);
    (scenario, clock, ids, caps)
}

/// Creates a spot pool through the lock with DeepBook's default sizes, and
/// takes it. Ends the transaction.
public fun create_pool<BaseAsset, QuoteAsset>(
    lock: &AdminLock,
    caps: &Caps,
    registry: &mut Registry,
    scenario: &mut Scenario,
): Pool<BaseAsset, QuoteAsset> {
    let pool_id = spot::create_pool<BaseAsset, QuoteAsset>(
        lock,
        &caps.spot,
        registry,
        constants::tick_size(),
        constants::lot_size(),
        constants::min_size(),
        false,
        scenario.ctx(),
    );
    scenario.next_tx(PUBLISHER);
    scenario.take_shared_by_id(pool_id)
}

/// Creates a margin pool through the lock with the margin tests' defaults,
/// and takes it. Ends the transaction.
public fun create_margin_pool<Asset>(
    lock: &mut AdminLock,
    caps: &Caps,
    ids: &Ids,
    margin_registry: &mut MarginRegistry,
    clock: &Clock,
    scenario: &mut Scenario,
): MarginPool<Asset> {
    let margin_pool_id = margin::create_margin_pool<Asset>(
        lock,
        &caps.margin,
        margin_registry,
        ids.maintainer_cap,
        test_helpers::default_protocol_config(),
        clock,
        scenario.ctx(),
    );
    scenario.next_tx(PUBLISHER);
    scenario.take_shared_by_id(margin_pool_id)
}

/// A spot pool registered for margin with the margin tests' risk numbers,
/// stored off, plus its base and quote margin pools. Ends the transaction.
public fun setup_pair<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    caps: &Caps,
    ids: &Ids,
    registry: &mut Registry,
    margin_registry: &mut MarginRegistry,
    clock: &Clock,
    scenario: &mut Scenario,
): (Pool<BaseAsset, QuoteAsset>, MarginPool<BaseAsset>, MarginPool<QuoteAsset>) {
    let base_margin_pool = create_margin_pool<BaseAsset>(
        lock,
        caps,
        ids,
        margin_registry,
        clock,
        scenario,
    );
    let quote_margin_pool = create_margin_pool<QuoteAsset>(
        lock,
        caps,
        ids,
        margin_registry,
        clock,
        scenario,
    );
    let pool = create_pool<BaseAsset, QuoteAsset>(lock, caps, registry, scenario);
    register(lock, caps, margin_registry, &pool, clock);
    (pool, base_margin_pool, quote_margin_pool)
}

/// Registers a pair for margin through the lock with the margin tests' risk
/// numbers.
public fun register<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    caps: &Caps,
    margin_registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    clock: &Clock,
) {
    margin::register_deepbook_pool(
        lock,
        &caps.margin,
        margin_registry,
        pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        test_constants::liquidation_risk_ratio(),
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        clock,
    );
}

/// Proposes an upgrade of `cap_id` in the upgrade lock. It can run 48h later.
public fun propose_cap_upgrade(
    upgrade_locks: &mut UpgradeLocks,
    proposer: &UpgradeProposerCap,
    clock: &Clock,
) {
    upgrade_locks.propose_upgrade(proposer, DIGEST, clock);
}

/// Runs a matured upgrade of `cap_id`, which moves its version up by one.
public fun run_cap_upgrade(upgrade_locks: &mut UpgradeLocks, cap_id: ID, clock: &Clock) {
    let ticket = upgrade_locks.authorize(cap_id, clock);
    upgrade_locks.commit(package::test_upgrade(ticket));
}

/// Upgrades `cap_id` through the upgrade lock, moving the clock 48h.
public fun upgrade_cap(
    upgrade_locks: &mut UpgradeLocks,
    proposer: &UpgradeProposerCap,
    cap_id: ID,
    clock: &mut Clock,
) {
    propose_cap_upgrade(upgrade_locks, proposer, clock);
    clock.increment_for_testing(upgrade_lock::delay_ms());
    run_cap_upgrade(upgrade_locks, cap_id, clock);
}

/// Mints a second core pause cap through the lock's 48h path, so the setup's
/// one isn't the last, and returns its id. Moves the clock 48h.
public fun mint_second_core_pause_cap(
    lock: &mut AdminLock,
    registry: &mut Registry,
    caps: &Caps,
    clock: &mut Clock,
    ctx: &mut TxContext,
): ID {
    let before = lock.core_pause_caps();
    let proposal_id = spot::propose_mint_pause_cap(lock, &caps.spot, SECOND_PAUSE_HOLDER, clock);
    clock.increment_for_testing(admin_lock::delay_ms());
    spot::execute_mint_pause_cap(lock, registry, proposal_id, clock, ctx);
    new_id(before, lock.core_pause_caps())
}

/// The margin twin of `mint_second_core_pause_cap`.
public fun mint_second_margin_pause_cap(
    lock: &mut AdminLock,
    margin_registry: &mut MarginRegistry,
    caps: &Caps,
    clock: &mut Clock,
    ctx: &mut TxContext,
): ID {
    let before = lock.margin_pause_caps();
    let proposal_id = margin::propose_mint_pause_cap(
        lock,
        &caps.margin,
        SECOND_PAUSE_HOLDER,
        clock,
    );
    clock.increment_for_testing(admin_lock::delay_ms());
    margin::execute_mint_pause_cap(lock, margin_registry, proposal_id, clock, ctx);
    new_id(before, lock.margin_pause_caps())
}

/// The one id in `after` that isn't in `before`.
fun new_id(before: VecSet<ID>, after: VecSet<ID>): ID {
    let added = after.into_keys().filter!(|id| !before.contains(id));
    assert_eq!(added.length(), 1);
    added[0]
}

/// Returns every shared object, destroys the rest and ends the scenario.
public fun finish(
    scenario: Scenario,
    clock: Clock,
    caps: Caps,
    lock: AdminLock,
    upgrade_locks: UpgradeLocks,
    registry: Registry,
    margin_registry: MarginRegistry,
) {
    put(lock, upgrade_locks, registry, margin_registry);
    destroy(caps);
    destroy(clock);
    scenario.end();
}

/// The margin version this code runs, for tests that read it.
public fun margin_version(): u64 { margin_constants::margin_version() }

fun lock_cap(
    upgrade_locks: &mut UpgradeLocks,
    locks_own: &UpgradeProposerCap,
    package: address,
    scenario: &mut Scenario,
): (ID, UpgradeProposerCap) {
    let cap = package::test_publish(object::id_from_address(package), scenario.ctx());
    let cap_id = object::id(&cap);
    (cap_id, upgrade_locks.lock(locks_own, cap, scenario.ctx()))
}
