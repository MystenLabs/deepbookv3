// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// The lock's own rules: install, proposals and their timing, cancel,
/// counters, the 6h path, drops and migrate. Spot actions stand in for any
/// proposal. The install's on-chain package check needs published packages,
/// so these tests install with `install_unchecked` and the Testnet run
/// covers that check.
#[test_only]
module admin_lock::admin_lock_tests;

use admin_lock::{
    admin_lock::{
        Self,
        AdminLock,
        InstallCap,
        LockInstalledEvent,
        ProposedEvent,
        ExecutedEvent,
        CancelledEvent,
        EnablesDroppedEvent,
        LockMigratedEvent,
    },
    margin,
    spot::{Self, EnableVersion, RaiseTickSize, RaiseMinSize},
    test_env::{Self, Ids, Caps, Staged}
};
use deepbook::{constants, pool::Pool, registry::{Self, Registry}};
use deepbook_margin::{
    margin_constants,
    margin_pool::{Self, MarginPool},
    margin_registry::{Self, MarginRegistry, MaintainerCap, MarginPoolCap},
    test_constants::{BTC, USDC},
    test_helpers
};
use margin_liquidation::liquidation_vault;
use std::{type_name, unit_test::{assert_eq, destroy}};
use sui::{
    clock::Clock,
    coin,
    event,
    package::{Self, UpgradeCap},
    test_scenario::{Self, Scenario, return_shared},
    vec_set
};
use upgrade_lock::upgrade_lock::{
    Self,
    UpgradeLocks,
    InstallCap as UpgradeInstallCap,
    UpgradeProposerCap,
};

// 48h, 6h and 72h in ms.
const DELAY_MS: u64 = 172_800_000;
const FAST_DELAY_MS: u64 = 21_600_000;
const WINDOW_MS: u64 = 259_200_000;
const HOUR_MS: u64 = 3_600_000;
const SPOT_ROLE: u8 = 0;
const MARGIN_ROLE: u8 = 1;
const VAULT_ROLE: u8 = 2;
// Package indexes for the 6h path and the version counters.
const CORE: u8 = 0;
const MARGIN: u8 = 1;
const LOCK_VERSION: u64 = 1;
const FRESH_CAP_VERSION: u64 = 1;
const UPGRADED_CAP_VERSION: u64 = 2;
const RAISED_TICK_SIZE: u64 = 10_000;
const LOWER_TICK_SIZE: u64 = 100;
const ADDITIVE_PACKAGE: address = @0xADD;
// The first supply is 1:1, so this is exactly the smallest seed.
const SEED: u64 = 1_000_000;

fun core_version(): u64 { constants::current_version() }

fun margin_version(): u64 { margin_constants::margin_version() }

/// Runs `install_unchecked` with the given plan and returns everything, so
/// the caller can deposit and finish.
fun install_plan(
    scenario: &mut Scenario,
    ids: &Ids,
    staged: Staged,
    own_cap_id: ID,
    vault_cap_id: ID,
    core_versions: vector<u64>,
    core_pause_caps: vector<ID>,
    margin_versions: vector<u64>,
    margin_pause_caps: vector<ID>,
): (Caps, InstallCap, MaintainerCap) {
    let (
        install_cap,
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        maintainer_cap,
        keys,
    ) = staged.unpack();
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(scenario, ids);
    let (spot, margin, vault) = lock.install_unchecked(
        &install_cap,
        &upgrade_locks,
        own_cap_id,
        ids.core_cap(),
        ids.margin_cap(),
        vault_cap_id,
        &registry,
        &margin_registry,
        core_versions,
        margin_versions,
        core_pause_caps,
        margin_pause_caps,
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        scenario.ctx(),
    );
    test_env::put(lock, upgrade_locks, registry, margin_registry);
    (test_env::caps(spot, margin, vault, keys), install_cap, maintainer_cap)
}

/// The default plan.
fun install_default(
    scenario: &mut Scenario,
    ids: &Ids,
    staged: Staged,
): (Caps, InstallCap, MaintainerCap) {
    install_plan(
        scenario,
        ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    )
}

/// Deposits the `MaintainerCap` and finishes, in a new transaction.
fun finish_install(
    scenario: &mut Scenario,
    ids: &Ids,
    install_cap: InstallCap,
    maintainer_cap: MaintainerCap,
) {
    scenario.next_tx(test_env::publisher());
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(scenario, ids);
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[]);
    test_env::put(lock, upgrade_locks, registry, margin_registry);
    scenario.next_tx(test_env::publisher());
}

/// Installed, with core allowing only the version before this code's, so
/// the newest version the lock records is that one.
fun setup_core_one_behind(): (Scenario, Clock, Ids, Caps) {
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let mut registry = scenario.take_shared_by_id<Registry>(ids.registry());
    registry.enable_version(core_version() - 1, staged.deepbook_admin_cap());
    registry.disable_version(core_version(), staged.deepbook_admin_cap());
    return_shared(registry);
    scenario.next_tx(test_env::publisher());
    let (caps, install_cap, maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version() - 1],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    finish_install(&mut scenario, &ids, install_cap, maintainer_cap);
    (scenario, clock, ids, caps)
}

/// Sends this package's `UpgradeCap` to a second upgrade lock and back, as a
/// move between locks would. Returns its new `UpgradeProposerCap` in the first
/// lock, which leaves the one in `caps` stale. Moves the clock 96h.
fun round_trip_own_cap(
    scenario: &mut Scenario,
    ids: &Ids,
    caps: &Caps,
    upgrade_locks: &mut UpgradeLocks,
    clock: &mut Clock,
): UpgradeProposerCap {
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let other_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    let mut other = scenario.take_shared_by_id<UpgradeLocks>(other_id);
    let other_own = other.install(
        scenario.take_from_sender<UpgradeInstallCap>(),
        package::test_publish(
            object::id_from_address(type_name::original_id<UpgradeLocks>()),
            scenario.ctx(),
        ),
        scenario.ctx(),
    );
    upgrade_locks.propose_release(caps.own_upgrade(), other_id.to_address(), clock);
    clock.increment_for_testing(DELAY_MS);
    upgrade_locks.release(ids.own_cap(), clock);
    scenario.next_tx(test_env::publisher());
    let away = other.receive(
        &other_own,
        test_scenario::receiving_ticket_by_id<UpgradeCap>(ids.own_cap()),
        scenario.ctx(),
    );
    other.propose_release(&away, ids.upgrade_locks().to_address(), clock);
    clock.increment_for_testing(DELAY_MS);
    other.release(ids.own_cap(), clock);
    scenario.next_tx(test_env::publisher());
    let back = upgrade_locks.receive(
        caps.locks_own(),
        test_scenario::receiving_ticket_by_id<UpgradeCap>(ids.own_cap()),
        scenario.ctx(),
    );
    return_shared(other);
    destroy(other_own);
    destroy(away);
    back
}

fun propose_raise(lock: &mut AdminLock, caps: &Caps, pool: &Pool<BTC, USDC>, clock: &Clock): u64 {
    spot::propose_raise_tick_size(lock, caps.spot(), pool, RAISED_TICK_SIZE, clock)
}

fun ready_ms<Action: copy + drop + store>(lock: &AdminLock, proposal_id: u64): u64 {
    let (_, _, _, ready_ms, _) = lock.proposal<Action>(proposal_id);
    ready_ms
}

// === Install ===

#[test]
fun install_records_the_plan() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    assert_eq!(lock.installed(), true);
    assert_eq!(lock.version(), LOCK_VERSION);
    assert_eq!(lock.upgrade_locks_id(), ids.upgrade_locks());
    let (own_cap_id, core_cap_id, margin_cap_id) = lock.upgrade_cap_ids();
    assert_eq!(own_cap_id, ids.own_cap());
    assert_eq!(core_cap_id, ids.core_cap());
    assert_eq!(margin_cap_id, ids.margin_cap());
    assert_eq!(
        lock.proposer_cap_ids(),
        vector[object::id(caps.spot()), object::id(caps.margin()), object::id(caps.vault())],
    );
    assert_eq!(admin_lock::role(caps.spot()), SPOT_ROLE);
    assert_eq!(admin_lock::role(caps.margin()), MARGIN_ROLE);
    assert_eq!(admin_lock::role(caps.vault()), VAULT_ROLE);
    assert_eq!(lock.core_pause_caps().into_keys(), vector[ids.core_pause_cap()]);
    assert_eq!(lock.margin_pause_caps().into_keys(), vector[ids.margin_pause_cap()]);
    assert_eq!(lock.active_maintainers().into_keys(), vector[ids.maintainer_cap()]);
    assert_eq!(lock.last_revoke_ms(), 0);
    assert_eq!(lock.next_proposal_id(), 0);
    let (newest, cap_version, closed) = lock.fast_path(CORE);
    assert_eq!(newest, core_version());
    assert_eq!(cap_version, FRESH_CAP_VERSION);
    assert_eq!(closed, false);
    let (newest, cap_version, closed) = lock.fast_path(MARGIN);
    assert_eq!(newest, margin_version());
    assert_eq!(cap_version, FRESH_CAP_VERSION);
    assert_eq!(closed, false);
    assert_eq!(admin_lock::delay_ms(), DELAY_MS);
    assert_eq!(admin_lock::fast_delay_ms(), FAST_DELAY_MS);
    assert_eq!(admin_lock::window_ms(), WINDOW_MS);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun install_emits_one_event() {
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let (caps, install_cap, maintainer_cap) = install_default(&mut scenario, &ids, staged);
    assert_eq!(event::events_by_type<LockInstalledEvent>().length(), 1);
    finish_install(&mut scenario, &ids, install_cap, maintainer_cap);
    let (lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun install_records_the_highest_version_on_not_the_code_version() {
    let (scenario, clock, ids, caps) = setup_core_one_behind();
    let (lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let (newest, _, _) = lock.fast_path(CORE);
    assert_eq!(newest, core_version() - 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::EVersionsMismatch)]
fun install_with_other_versions_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version() - 1],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EVersionsMismatch)]
fun install_with_other_margin_versions_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version() - 1],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EPauseCapsMismatch)]
fun install_with_other_margin_pause_caps_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.core_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = vec_set::EKeyAlreadyExists)]
fun install_with_a_repeated_core_version_aborts() {
    // Core allows the current version and the one before it, and the plan
    // names the current one twice.
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let mut registry = scenario.take_shared_by_id<Registry>(ids.registry());
    registry.enable_version(core_version() - 1, staged.deepbook_admin_cap());
    return_shared(registry);
    scenario.next_tx(test_env::publisher());
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version(), core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = vec_set::EKeyAlreadyExists)]
fun install_with_a_repeated_margin_version_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let mut margin_registry = scenario.take_shared_by_id<MarginRegistry>(ids.margin_registry());
    margin_registry.enable_version(margin_version() - 1, staged.margin_admin_cap());
    return_shared(margin_registry);
    scenario.next_tx(test_env::publisher());
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version(), margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EPauseCapsMismatch)]
fun install_with_other_pause_caps_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.margin_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoPauseCaps)]
fun install_with_no_pause_caps_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENotOwnPackage)]
fun install_with_another_packages_cap_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.core_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EOwnCapNotFresh)]
fun install_with_an_upgraded_cap_aborts() {
    // The own cap's package is 0x0 in unit tests, which can't upgrade, so an
    // upgraded core cap stands in for it. The version check runs first.
    let (mut scenario, mut clock, ids, staged) = test_env::stage();
    let mut upgrade_locks = scenario.take_shared_by_id<UpgradeLocks>(ids.upgrade_locks());
    test_env::upgrade_cap(
        &mut upgrade_locks,
        staged.staged_core_upgrade(),
        ids.core_cap(),
        &mut clock,
    );
    assert_eq!(upgrade_locks.cap_version(ids.core_cap()), UPGRADED_CAP_VERSION);
    return_shared(upgrade_locks);
    scenario.next_tx(test_env::publisher());
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.core_cap(),
        ids.vault_cap(),
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EIncompatiblePolicy)]
fun install_with_an_additive_only_cap_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let mut upgrade_locks = scenario.take_shared_by_id<UpgradeLocks>(ids.upgrade_locks());
    let mut cap = package::test_publish(object::id_from_address(ADDITIVE_PACKAGE), scenario.ctx());
    cap.only_additive_upgrades();
    let additive_cap_id = object::id(&cap);
    let proposer = upgrade_locks.lock(staged.staged_locks_own(), cap, scenario.ctx());
    destroy(proposer);
    return_shared(upgrade_locks);
    scenario.next_tx(test_env::publisher());
    let (_caps, _install_cap, _maintainer_cap) = install_plan(
        &mut scenario,
        &ids,
        staged,
        ids.own_cap(),
        additive_cap_id,
        vector[core_version()],
        vector[ids.core_pause_cap()],
        vector[margin_version()],
        vector[ids.margin_pause_cap()],
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EAlreadyInstalled)]
fun install_twice_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, install_cap, _maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let deepbook_admin_cap = registry::get_admin_cap_for_testing(scenario.ctx());
    let margin_admin_cap = margin_registry::new_for_testing(scenario.ctx());
    let liquidation_admin_cap = liquidation_vault::create_admin_cap_for_testing(scenario.ctx());
    let (_spot, _margin, _vault) = lock.install_unchecked(
        &install_cap,
        &upgrade_locks,
        ids.own_cap(),
        ids.core_cap(),
        ids.margin_cap(),
        ids.vault_cap(),
        &registry,
        &margin_registry,
        vector[core_version()],
        vector[margin_version()],
        vector[ids.core_pause_cap()],
        vector[ids.margin_pause_cap()],
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        scenario.ctx(),
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EVersionNotCurrent)]
fun install_on_a_newer_lock_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let mut lock = scenario.take_shared_by_id<AdminLock>(ids.lock());
    lock.set_version_for_testing(LOCK_VERSION + 1);
    return_shared(lock);
    scenario.next_tx(test_env::publisher());
    let (_caps, _install_cap, _maintainer_cap) = install_default(&mut scenario, &ids, staged);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EMaintainersMismatch)]
fun finish_without_every_maintainer_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (_caps, install_cap, _maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.finish_install(install_cap, &margin_registry, vector[]);
    abort 999
}

/// Creates a margin pool before the install, as Mainnet has them, and keeps
/// its cap outside the lock. Ends the transaction.
fun create_margin_pool_before_install<Asset>(
    scenario: &mut Scenario,
    ids: &Ids,
    staged: &Staged,
    clock: &Clock,
): MarginPoolCap {
    let mut margin_registry = scenario.take_shared_by_id<MarginRegistry>(ids.margin_registry());
    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<Asset>(
        &mut margin_registry,
        staged.staged_maintainer_cap(),
        test_helpers::default_protocol_config(),
        clock,
        scenario.ctx(),
    );
    return_shared(margin_registry);
    scenario.next_tx(test_env::publisher());
    margin_pool_cap
}

#[test, expected_failure(abort_code = admin_lock::EMissingMarginPoolCap)]
fun finish_without_every_margin_pool_cap_aborts() {
    // Margin has one pool, and the plan leaves it out.
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let _usdc_cap = create_margin_pool_before_install<USDC>(&mut scenario, &ids, &staged, &clock);
    let (_caps, install_cap, maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[]);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EMissingMarginPoolCap)]
fun finish_with_a_listed_cap_left_outside_aborts() {
    // The plan lists the pool, but its cap was never deposited.
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let usdc_cap = create_margin_pool_before_install<USDC>(&mut scenario, &ids, &staged, &clock);
    let (_caps, install_cap, maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[usdc_cap.margin_pool_id()]);
    abort 999
}

#[test, expected_failure(abort_code = vec_set::EKeyAlreadyExists)]
fun finish_with_a_repeated_margin_pool_aborts() {
    // Two pools, only one cap deposited, and that pool listed twice.
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let usdc_cap = create_margin_pool_before_install<USDC>(&mut scenario, &ids, &staged, &clock);
    let _btc_cap = create_margin_pool_before_install<BTC>(&mut scenario, &ids, &staged, &clock);
    let usdc_pool_id = usdc_cap.margin_pool_id();
    let (_caps, install_cap, maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    let usdc_pool = scenario.take_shared_by_id<MarginPool<USDC>>(usdc_pool_id);
    lock.deposit_margin_pool_cap(&install_cap, usdc_cap, &usdc_pool);
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[usdc_pool_id, usdc_pool_id]);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENotInstalled)]
fun finish_before_install_aborts() {
    let (scenario, _clock, ids, staged) = test_env::stage();
    let (install_cap, _a, _b, _c, _d, _keys) = staged.unpack();
    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.finish_install(install_cap, &margin_registry, vector[]);
    abort 999
}

#[test]
fun install_holds_and_seeds_a_live_margin_pool() {
    // A margin pool that exists before the install, as on Mainnet.
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let margin_pool_cap = create_margin_pool_before_install<USDC>(
        &mut scenario,
        &ids,
        &staged,
        &clock,
    );
    let margin_pool_id = margin_pool_cap.margin_pool_id();
    let (caps, install_cap, maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());

    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut margin_pool = scenario.take_shared_by_id<MarginPool<USDC>>(margin_pool_id);
    lock.deposit_margin_pool_cap(&install_cap, margin_pool_cap, &margin_pool);
    margin::seed_margin_pool_at_install(
        &mut lock,
        &install_cap,
        &mut margin_pool,
        &margin_registry,
        coin::mint_for_testing<USDC>(SEED, scenario.ctx()),
        &clock,
        scenario.ctx(),
    );
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[margin_pool_id]);
    assert_eq!(lock.installed(), true);
    assert_eq!(lock.has_margin_pool_cap(margin_pool_id), true);
    assert_eq!(lock.is_seeded(margin_pool_id), true);
    assert_eq!(margin_pool.total_supply(), SEED);
    return_shared(margin_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::EPoolNotSeeded)]
fun finish_with_an_unseeded_margin_pool_aborts() {
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let margin_pool_cap = create_margin_pool_before_install<USDC>(
        &mut scenario,
        &ids,
        &staged,
        &clock,
    );
    let margin_pool_id = margin_pool_cap.margin_pool_id();
    let (_caps, install_cap, maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());

    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    let margin_pool = scenario.take_shared_by_id<MarginPool<USDC>>(margin_pool_id);
    lock.deposit_margin_pool_cap(&install_cap, margin_pool_cap, &margin_pool);
    lock.deposit_maintainer_cap(&install_cap, maintainer_cap);
    lock.finish_install(install_cap, &margin_registry, vector[margin_pool_id]);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EWrongMarginPoolCap)]
fun deposit_with_another_margin_pool_aborts() {
    let (mut scenario, clock, ids, staged) = test_env::stage();
    let mut margin_registry = scenario.take_shared_by_id<MarginRegistry>(ids.margin_registry());
    let usdc_cap = margin_pool::create_margin_pool_with_cap<USDC>(
        &mut margin_registry,
        staged.staged_maintainer_cap(),
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );
    let btc_cap = margin_pool::create_margin_pool_with_cap<BTC>(
        &mut margin_registry,
        staged.staged_maintainer_cap(),
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );
    let btc_pool_id = btc_cap.margin_pool_id();
    destroy(btc_cap);
    return_shared(margin_registry);
    scenario.next_tx(test_env::publisher());
    let (_caps, install_cap, _maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());

    let mut lock = scenario.take_shared_by_id<AdminLock>(ids.lock());
    let btc_pool = scenario.take_shared_by_id<MarginPool<BTC>>(btc_pool_id);
    lock.deposit_margin_pool_cap(&install_cap, usdc_cap, &btc_pool);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENotInstalled)]
fun actions_wait_for_finish_install() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (caps, _install_cap, _maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let (lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    spot::add_stablecoin<USDC>(&lock, caps.spot(), &mut registry);
    abort 999
}

// === Proposals ===

#[test]
fun proposal_records_its_terms() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    assert_eq!(proposal_id, 0);
    assert_eq!(lock.next_proposal_id(), 1);
    assert_eq!(lock.has_proposal<RaiseTickSize<BTC, USDC>>(proposal_id), true);
    let (role, proposer_cap_id, stored_proposed_ms, ready_ms, _) = lock.proposal<
        RaiseTickSize<BTC, USDC>,
    >(proposal_id);
    assert_eq!(role, SPOT_ROLE);
    assert_eq!(proposer_cap_id, object::id(caps.spot()));
    assert_eq!(stored_proposed_ms, proposed_ms);
    assert_eq!(ready_ms, proposed_ms + DELAY_MS);
    assert_eq!(event::events_by_type<ProposedEvent<RaiseTickSize<BTC, USDC>>>().length(), 1);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun proposal_runs_once_48h_pass() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_raise_tick_size(&mut lock, &mut pool, proposal_id, &clock);
    let (tick_size, _, _) = pool.pool_book_params();
    assert_eq!(tick_size, RAISED_TICK_SIZE);
    assert_eq!(lock.has_proposal<RaiseTickSize<BTC, USDC>>(proposal_id), false);
    assert_eq!(event::events_by_type<ExecutedEvent>().length(), 1);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotReady)]
fun proposal_before_48h_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    clock.increment_for_testing(DELAY_MS - 1);
    spot::execute_raise_tick_size(&mut lock, &mut pool, proposal_id, &clock);
    abort 999
}

#[test]
fun proposal_runs_until_the_window_closes() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS - 1);
    spot::execute_raise_tick_size(&mut lock, &mut pool, proposal_id, &clock);
    let (tick_size, _, _) = pool.pool_book_params();
    assert_eq!(tick_size, RAISED_TICK_SIZE);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::EWindowExpired)]
fun proposal_after_the_window_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS);
    spot::execute_raise_tick_size(&mut lock, &mut pool, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun proposal_view_of_an_unknown_id_aborts() {
    let (scenario, _clock, ids, _caps) = test_env::setup();
    let (lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    lock.proposal<RaiseTickSize<BTC, USDC>>(0);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun unknown_proposal_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::execute_raise_tick_size(&mut lock, &mut pool, 7, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun proposal_of_another_action_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    clock.increment_for_testing(DELAY_MS);
    assert_eq!(lock.has_proposal<RaiseMinSize<BTC, USDC>>(proposal_id), false);
    spot::execute_raise_min_size(&mut lock, &mut pool, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun changed_setting_voids_the_proposal() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    spot::lower_tick_size(&mut lock, caps.spot(), &mut pool, LOWER_TICK_SIZE, &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_raise_tick_size(&mut lock, &mut pool, proposal_id, &clock);
    abort 999
}

#[test]
fun counter_starts_at_zero_and_counts_each_change() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let version_key = admin_lock::version_key(CORE, core_version());
    assert_eq!(lock.counter(version_key), 0);
    lock.bump(version_key);
    lock.bump(version_key);
    assert_eq!(lock.counter(version_key), 2);
    assert_eq!(lock.counter(admin_lock::version_key(MARGIN, core_version())), 0);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_tick_size(&mut lock, caps.spot(), &mut pool, LOWER_TICK_SIZE, &clock);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun proposal_settings_unchanged_reports_a_voided_proposal() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    assert_eq!(lock.proposal_settings_unchanged<RaiseTickSize<BTC, USDC>>(proposal_id), true);
    spot::lower_tick_size(&mut lock, caps.spot(), &mut pool, LOWER_TICK_SIZE, &clock);
    assert_eq!(lock.proposal_settings_unchanged<RaiseTickSize<BTC, USDC>>(proposal_id), false);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun cancel_removes_the_proposal() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    lock.cancel<RaiseTickSize<BTC, USDC>>(caps.spot(), proposal_id);
    assert_eq!(lock.has_proposal<RaiseTickSize<BTC, USDC>>(proposal_id), false);
    assert_eq!(event::events_by_type<CancelledEvent>().length(), 1);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotYourProposal)]
fun cancel_by_another_role_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = propose_raise(&mut lock, &caps, &pool, &clock);
    lock.cancel<RaiseTickSize<BTC, USDC>>(caps.margin(), proposal_id);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun cancel_of_an_unknown_proposal_aborts() {
    let (scenario, _clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    lock.cancel<RaiseTickSize<BTC, USDC>>(caps.spot(), 3);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun action_with_another_roles_cap_aborts() {
    let (scenario, _clock, ids, caps) = test_env::setup();
    let (lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    spot::add_stablecoin<USDC>(&lock, caps.margin(), &mut registry);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun proposal_with_another_roles_cap_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    spot::propose_authorize_app<USDC>(&mut lock, caps.margin(), &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun action_with_another_locks_cap_aborts() {
    // A second lock's spot cap has the right role but the wrong id.
    let (mut scenario, _clock, ids, caps) = test_env::setup();
    admin_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let other_id = test_scenario::most_recent_id_shared<AdminLock>().destroy_some();
    let mut other = scenario.take_shared_by_id<AdminLock>(other_id);
    let other_install_cap = scenario.take_from_sender<InstallCap>();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let (other_spot, _other_margin, _other_vault) = other.install_unchecked(
        &other_install_cap,
        &upgrade_locks,
        ids.own_cap(),
        ids.core_cap(),
        ids.margin_cap(),
        ids.vault_cap(),
        &registry,
        &margin_registry,
        vector[core_version()],
        vector[margin_version()],
        vector[ids.core_pause_cap()],
        vector[ids.margin_pause_cap()],
        registry::get_admin_cap_for_testing(scenario.ctx()),
        margin_registry::new_for_testing(scenario.ctx()),
        liquidation_vault::create_admin_cap_for_testing(scenario.ctx()),
        scenario.ctx(),
    );
    assert_eq!(admin_lock::role(&other_spot), SPOT_ROLE);
    spot::add_stablecoin<USDC>(&lock, &other_spot, &mut registry);
    destroy(caps);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EVersionNotCurrent)]
fun actions_stop_once_newer_code_migrates_the_lock() {
    let (scenario, _clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    lock.set_version_for_testing(LOCK_VERSION + 1);
    spot::add_stablecoin<USDC>(&lock, caps.spot(), &mut registry);
    abort 999
}

// === Versions and the 6h path ===

#[test]
fun paused_version_reenables_in_6h() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + FAST_DELAY_MS);
    clock.increment_for_testing(FAST_DELAY_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    assert_eq!(registry.allowed_versions().into_keys(), vector[core_version()]);
    assert_eq!(lock.counter(admin_lock::version_key(CORE, core_version())), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotReady)]
fun paused_version_before_6h_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    clock.increment_for_testing(FAST_DELAY_MS - 1);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    abort 999
}

#[test]
fun drop_closes_the_6h_path() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    lock.drop_pending_core_enables(caps.core_pause(), core_version());
    let (_, _, closed) = lock.fast_path(CORE);
    assert_eq!(closed, true);
    assert_eq!(event::events_by_type<EnablesDroppedEvent>().length(), 1);
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + DELAY_MS);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun drop_voids_a_pending_reenable() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    lock.drop_pending_core_enables(caps.core_pause(), core_version());
    clock.increment_for_testing(DELAY_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    abort 999
}

#[test]
fun drop_of_an_older_version_keeps_the_6h_path() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.drop_pending_core_enables(caps.core_pause(), core_version() - 1);
    let (_, _, closed) = lock.fast_path(CORE);
    assert_eq!(closed, false);
    assert_eq!(lock.counter(admin_lock::version_key(CORE, core_version() - 1)), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun revoke_holds_the_6h_path_for_48h() {
    // A revoke at R and a proposal 1h later: ready at R + 48h, an hour
    // before the proposal's own 48h.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    test_env::mint_second_core_pause_cap(
        &mut lock,
        &mut registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let revoke_ms = clock.timestamp_ms();
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, ids.core_pause_cap(), &clock);
    assert_eq!(lock.last_revoke_ms(), revoke_ms);
    clock.increment_for_testing(HOUR_MS);
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), revoke_ms + DELAY_MS);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotReady)]
fun revoke_after_a_6h_proposal_holds_it_for_48h() {
    // The re-enable is proposed at P on the 6h path, and a pause cap is
    // revoked at P + 1h. At P + 6h the revoke's 48h hold still applies.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    test_env::mint_second_core_pause_cap(
        &mut lock,
        &mut registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    clock.increment_for_testing(HOUR_MS);
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, ids.core_pause_cap(), &clock);
    clock.increment_for_testing(FAST_DELAY_MS - HOUR_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    abort 999
}

#[test]
fun upgraded_cap_closes_the_6h_path() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, mut upgrade_locks, mut registry, margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    test_env::upgrade_cap(&mut upgrade_locks, caps.core_upgrade(), ids.core_cap(), &mut clock);
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + DELAY_MS);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotReady)]
fun cap_upgrade_after_the_proposal_falls_back_to_48h() {
    // The core upgrade is proposed at T, the re-enable at T + 44h (ready at
    // T + 50h on the 6h path), and the upgrade runs at T + 48h. At T + 50h
    // the re-enable needs the full 48h.
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, mut upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    test_env::propose_cap_upgrade(&mut upgrade_locks, caps.core_upgrade(), &clock);
    clock.increment_for_testing(44 * HOUR_MS);
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    clock.increment_for_testing(4 * HOUR_MS);
    test_env::run_cap_upgrade(&mut upgrade_locks, ids.core_cap(), &clock);
    clock.increment_for_testing(2 * HOUR_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    abort 999
}

#[test]
fun older_version_waits_48h_and_keeps_the_6h_path() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version() - 1,
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + DELAY_MS);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    assert_eq!(registry.allowed_versions().contains(&(core_version() - 1)), true);
    let (newest, _, closed) = lock.fast_path(CORE);
    assert_eq!(newest, core_version());
    assert_eq!(closed, false);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun newer_version_moves_the_6h_path_up() {
    let (scenario, mut clock, ids, caps) = setup_core_one_behind();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    // The previous newest version's path is closed, then a newer version opens it.
    lock.drop_pending_core_enables(caps.core_pause(), core_version() - 1);
    let (_, _, closed) = lock.fast_path(CORE);
    assert_eq!(closed, true);

    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + DELAY_MS);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    let (newest, cap_version, closed) = lock.fast_path(CORE);
    assert_eq!(newest, core_version());
    assert_eq!(cap_version, FRESH_CAP_VERSION);
    assert_eq!(closed, false);

    // A pause of the new version can now be undone in 6h.
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + FAST_DELAY_MS);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun burned_cap_keeps_48h_enables_and_closes_the_6h_path() {
    // Core's newest version on is the one before this code's. A burn of core's
    // cap and an enable of the newer version mature together, and the burn
    // runs first.
    let (scenario, mut clock, ids, caps) = setup_core_one_behind();
    let (mut lock, mut upgrade_locks, mut registry, margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    upgrade_locks.propose_burn(caps.core_upgrade(), &clock);
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    upgrade_locks.burn(ids.core_cap(), &clock);
    assert_eq!(upgrade_locks.is_locked(ids.core_cap()), false);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    assert_eq!(registry.allowed_versions().contains(&core_version()), true);
    let (newest, cap_version, closed) = lock.fast_path(CORE);
    assert_eq!(newest, core_version());
    assert_eq!(cap_version, 0);
    assert_eq!(closed, true);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun released_cap_closes_the_6h_path() {
    // Core's cap moves to another upgrade lock, so a paused newest version
    // needs the full 48h.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, mut upgrade_locks, mut registry, margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let other_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    upgrade_locks.propose_release(caps.core_upgrade(), other_id.to_address(), &clock);
    clock.increment_for_testing(DELAY_MS);
    upgrade_locks.release(ids.core_cap(), &clock);
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    let proposed_ms = clock.timestamp_ms();
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    assert_eq!(ready_ms<EnableVersion>(&lock, proposal_id), proposed_ms + DELAY_MS);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    assert_eq!(registry.allowed_versions().into_keys(), vector[core_version()]);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun core_drop_keeps_margin_enables() {
    // Both packages' versions are keyed apart, so a core pause cap holder
    // dropping core's version leaves margin's proposal for the same number.
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    margin_registry.disable_version_pause_cap(margin_version(), caps.margin_pause());
    let proposal_id = margin::propose_enable_version(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &upgrade_locks,
        margin_version(),
        &clock,
    );
    lock.drop_pending_core_enables(caps.core_pause(), margin_version());
    clock.increment_for_testing(FAST_DELAY_MS);
    margin::execute_enable_version(
        &mut lock,
        &mut margin_registry,
        &upgrade_locks,
        proposal_id,
        &clock,
    );
    assert_eq!(margin_registry.allowed_versions().into_keys(), vector[margin_version()]);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun margin_drop_voids_a_margin_reenable() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, _registry, mut margin_registry) = test_env::take(&scenario, &ids);
    margin_registry.disable_version_pause_cap(margin_version(), caps.margin_pause());
    let proposal_id = margin::propose_enable_version(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &upgrade_locks,
        margin_version(),
        &clock,
    );
    lock.drop_pending_margin_enables(caps.margin_pause(), margin_version());
    clock.increment_for_testing(DELAY_MS);
    margin::execute_enable_version(
        &mut lock,
        &mut margin_registry,
        &upgrade_locks,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::EVersionAlreadyOn)]
fun enable_of_a_version_thats_on_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, _margin_registry) = test_env::take(&scenario, &ids);
    spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::EVersionCodeMissing)]
fun enable_of_an_unpublished_version_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = spot::propose_enable_version(
        &mut lock,
        caps.spot(),
        &registry,
        &upgrade_locks,
        core_version() + 1,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    spot::execute_enable_version(&mut lock, &mut registry, &upgrade_locks, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EWrongUpgradeLocks)]
fun enable_with_another_upgrade_lock_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    registry.disable_version_pause_cap(core_version(), caps.core_pause());
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let other_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    let other = scenario.take_shared_by_id<UpgradeLocks>(other_id);
    spot::propose_enable_version(&mut lock, caps.spot(), &registry, &other, core_version(), &clock);
    abort 999
}

// === Drops ===

#[test, expected_failure(abort_code = admin_lock::EInvalidPauseCap)]
fun drop_with_a_revoked_pause_cap_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    test_env::mint_second_core_pause_cap(
        &mut lock,
        &mut registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, ids.core_pause_cap(), &clock);
    lock.drop_pending_core_enables(caps.core_pause(), core_version());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidPauseCap)]
fun drop_with_another_registrys_pause_cap_aborts() {
    let (mut scenario, _clock, ids, _caps) = test_env::setup();
    let other_registry_id = registry::test_registry(scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let mut other_registry = scenario.take_shared_by_id<Registry>(other_registry_id);
    let other_admin_cap = registry::get_admin_cap_for_testing(scenario.ctx());
    let foreign_pause_cap = other_registry.mint_pause_cap(&other_admin_cap, scenario.ctx());
    let mut lock = scenario.take_shared_by_id<AdminLock>(ids.lock());
    lock.drop_pending_core_enables(&foreign_pause_cap, core_version());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidPauseCap)]
fun margin_drop_with_a_revoked_pause_cap_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    test_env::mint_second_margin_pause_cap(
        &mut lock,
        &mut margin_registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    margin::revoke_pause_cap(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        ids.margin_pause_cap(),
        &clock,
    );
    lock.drop_pending_margin_enables(caps.margin_pause(), margin_version());
    abort 999
}

#[test]
fun drop_works_before_migrate() {
    // After an upgrade of this package and before its `migrate`, the lock is
    // one version behind the code. Drops still work, actions don't.
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.set_version_for_testing(LOCK_VERSION - 1);
    lock.drop_pending_core_enables(caps.core_pause(), core_version());
    assert_eq!(lock.counter(admin_lock::version_key(CORE, core_version())), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ELockNewerThanCode)]
fun drop_through_older_code_aborts() {
    let (scenario, _clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    lock.set_version_for_testing(LOCK_VERSION + 1);
    lock.drop_pending_core_enables(caps.core_pause(), core_version());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENotInstalled)]
fun drop_before_finish_install_aborts() {
    let (mut scenario, _clock, ids, staged) = test_env::stage();
    let (caps, _install_cap, _maintainer_cap) = install_default(&mut scenario, &ids, staged);
    scenario.next_tx(test_env::publisher());
    let mut lock = scenario.take_shared_by_id<AdminLock>(ids.lock());
    lock.drop_pending_core_enables(caps.core_pause(), core_version());
    abort 999
}

// === Migrate ===

#[test]
fun migrate_moves_the_lock_up() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    lock.set_version_for_testing(LOCK_VERSION - 1);
    lock.migrate(&upgrade_locks, caps.own_upgrade());
    assert_eq!(lock.version(), LOCK_VERSION);
    assert_eq!(event::events_by_type<LockMigratedEvent>().length(), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotNewerVersion)]
fun migrate_at_the_current_version_aborts() {
    let (scenario, _clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    lock.migrate(&upgrade_locks, caps.own_upgrade());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun migrate_with_another_caps_proposer_aborts() {
    let (scenario, _clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    lock.set_version_for_testing(LOCK_VERSION - 1);
    lock.migrate(&upgrade_locks, caps.core_upgrade());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EWrongUpgradeLocks)]
fun migrate_with_another_upgrade_lock_aborts() {
    let (mut scenario, _clock, ids, caps) = test_env::setup();
    let mut lock = scenario.take_shared_by_id<AdminLock>(ids.lock());
    lock.set_version_for_testing(LOCK_VERSION - 1);
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let other_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    let other = scenario.take_shared_by_id<UpgradeLocks>(other_id);
    lock.migrate(&other, caps.own_upgrade());
    abort 999
}

#[test]
fun migrate_follows_the_own_caps_current_proposer() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, mut upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let current = round_trip_own_cap(&mut scenario, &ids, &caps, &mut upgrade_locks, &mut clock);
    assert_eq!(upgrade_locks.proposer_cap_id(ids.own_cap()), object::id(&current));
    lock.set_version_for_testing(LOCK_VERSION - 1);
    lock.migrate(&upgrade_locks, &current);
    assert_eq!(lock.version(), LOCK_VERSION);
    destroy(current);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun migrate_with_a_stale_proposer_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, mut upgrade_locks, _registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let _current = round_trip_own_cap(&mut scenario, &ids, &caps, &mut upgrade_locks, &mut clock);
    lock.set_version_for_testing(LOCK_VERSION - 1);
    lock.migrate(&upgrade_locks, caps.own_upgrade());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENotInstalled)]
fun migrate_before_install_aborts() {
    let (scenario, _clock, ids, staged) = test_env::stage();
    let (mut lock, upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    lock.migrate(&upgrade_locks, staged.staged_own_upgrade());
    abort 999
}
