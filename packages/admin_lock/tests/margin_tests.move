// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Margin actions on the lock's `MarginAdminCap`, `MarginPoolCap`s and
/// `MaintainerCap`s. The pair is BTC/USDC with the margin tests' risk numbers:
/// liquidation 1.10, min borrow 1.25 and min withdraw 2.00.
///
/// A proposal for a margin pool can't run against another pool of the same
/// asset, because margin keeps one pool per asset. Those `EWrongPool` checks
/// guard a future margin change, so only the spot pool checks have tests.
#[test_only]
module admin_lock::margin_tests;

use admin_lock::{
    admin_lock::{Self, AdminLock, InstantActionEvent, PauseCapMintedEvent},
    margin,
    spot,
    test_env::{Self, Caps}
};
use deepbook::{pool::Pool, registry::Registry};
use deepbook_margin::{
    margin_pool::{Self, MarginPool},
    margin_registry::{MarginRegistry, MarginPauseCap},
    oracle::{Self, PythConfig},
    protocol_config,
    test_constants::{Self, BTC, USDC, SUI},
    test_helpers
};
use std::unit_test::assert_eq;
use sui::{bcs, clock::Clock, coin, event, test_scenario::{Self, Scenario, return_shared}};

const DELAY_MS: u64 = 172_800_000;
const SEED: u64 = 1_000_000;
const INJECTION: u64 = 500_000;
// Risk numbers in 1e9 units.
const LOWER_LIQUIDATION: u64 = 1_080_000_000;
const DEFAULT_MIN_OPEN: u64 = 1_175_000_000; // midpoint of 1.10 and 1.25
const HIGHER_MIN_OPEN: u64 = 1_200_000_000;
const LOWER_MIN_OPEN: u64 = 1_150_000_000;
// A min open override at the min borrow ratio, and a min borrow that would
// leave it out of range.
const MIN_OPEN_AT_MIN_BORROW: u64 = 1_250_000_000;
const LOWER_MIN_BORROW: u64 = 1_200_000_000;
// Margin's defaults: 5% price tolerance, 5 minute price age, 3 day order TTL.
const DEFAULT_TOLERANCE: u64 = 50_000_000;
const TIGHTER_TOLERANCE: u64 = 20_000_000;
const LOOSER_TOLERANCE: u64 = 80_000_000;
const DEFAULT_PRICE_AGE_MS: u64 = 300_000;
const SHORTER_PRICE_AGE_MS: u64 = 60_000;
const LONGER_PRICE_AGE_MS: u64 = 600_000;
const DEFAULT_ORDER_TTL_MS: u64 = 259_200_000;
const SHORTER_ORDER_TTL_MS: u64 = 86_400_000;
const LONGER_ORDER_TTL_MS: u64 = 604_800_000;
const NEW_SUPPLY_CAP: u64 = 2_000_000_000_000_000;
const NEW_BASE_RATE: u64 = 100_000_000;
const PYTH_MAX_AGE_SECS: u64 = 30;
const RECIPIENT: address = @0xBEEF;
// `PauseCapMintedEvent`'s package for margin.
const MARGIN: u8 = 1;

fun margin_version(): u64 { test_env::margin_version() }

/// Proposes opening the pair and runs it 48h later.
fun enable_pair(
    lock: &mut AdminLock,
    caps: &Caps,
    margin_registry: &mut MarginRegistry,
    pool: &mut Pool<BTC, USDC>,
    clock: &mut Clock,
) {
    let proposal_id = margin::propose_enable_deepbook_pool(
        lock,
        caps.margin(),
        margin_registry,
        pool,
        clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_enable_deepbook_pool(lock, margin_registry, pool, proposal_id, clock);
}

fun seed<Asset>(
    lock: &mut AdminLock,
    caps: &Caps,
    margin_pool: &mut MarginPool<Asset>,
    margin_registry: &MarginRegistry,
    amount: u64,
    clock: &Clock,
    scenario: &mut Scenario,
) {
    let coin = coin::mint_for_testing<Asset>(amount, scenario.ctx());
    margin::seed_margin_pool(
        lock,
        caps.margin(),
        margin_pool,
        margin_registry,
        coin,
        clock,
        scenario.ctx(),
    );
}

/// Stores a first price for the pair, which the price setters need. Ends the
/// transaction, so the caller hands the pool back and takes it again.
fun init_price(
    pool: Pool<BTC, USDC>,
    margin_registry: &mut MarginRegistry,
    clock: &Clock,
    scenario: &mut Scenario,
): Pool<BTC, USDC> {
    let pool_id = object::id(&pool);
    return_shared(pool);
    test_helpers::initialize_pool_price<BTC, USDC>(pool_id, margin_registry, clock, scenario);
    scenario.next_tx(test_env::publisher());
    scenario.take_shared_by_id(pool_id)
}

/// Unregisters `old_pool` and creates a new pool of the same pair, so a
/// proposal made for the old pool can be run against the new one.
fun replace_pool(
    lock: &AdminLock,
    caps: &Caps,
    registry: &mut Registry,
    old_pool: &mut Pool<BTC, USDC>,
    scenario: &mut Scenario,
): Pool<BTC, USDC> {
    spot::unregister_pool(lock, caps.spot(), old_pool, registry);
    test_env::create_pool<BTC, USDC>(lock, caps, registry, scenario)
}

fun put_pair(pool: Pool<BTC, USDC>, btc_pool: MarginPool<BTC>, usdc_pool: MarginPool<USDC>) {
    return_shared(pool);
    return_shared(btc_pool);
    return_shared(usdc_pool);
}

// === Pairs ===

#[test]
fun revoke_pause_cap_removes_it_everywhere() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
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
    assert_eq!(margin_registry.allowed_pause_caps().contains(&ids.margin_pause_cap()), false);
    assert_eq!(margin_registry.allowed_pause_caps().length(), 1);
    assert_eq!(lock.margin_pause_caps().contains(&ids.margin_pause_cap()), false);
    assert_eq!(lock.margin_pause_caps().length(), 1);
    assert_eq!(lock.last_revoke_ms(), clock.timestamp_ms());
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::ELastPauseCap)]
fun revoke_last_pause_cap_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    margin::revoke_pause_cap(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        ids.margin_pause_cap(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ELastPauseCap)]
fun second_core_pause_cap_doesnt_count_for_margin() {
    // Core and margin count their pause caps separately.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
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
    margin::revoke_pause_cap(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        ids.margin_pause_cap(),
        &clock,
    );
    abort 999
}

#[test]
fun revoke_last_pause_cap_after_48h() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = margin::propose_revoke_pause_cap(
        &mut lock,
        caps.margin(),
        ids.margin_pause_cap(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_revoke_pause_cap(&mut lock, &mut margin_registry, proposal_id, &clock);
    assert_eq!(margin_registry.allowed_pause_caps().length(), 0);
    assert_eq!(lock.margin_pause_caps().length(), 0);
    assert_eq!(lock.last_revoke_ms(), clock.timestamp_ms());
    // Core's pause cap is untouched.
    assert_eq!(registry.allowed_pause_caps().length(), 1);
    assert_eq!(lock.core_pause_caps().length(), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun instant_revoke_voids_a_pending_48h_revoke() {
    // With two caps, a 48h revoke of the first is pending when the second is
    // revoked at once. Running the first would now remove the last cap.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let second = test_env::mint_second_margin_pause_cap(
        &mut lock,
        &mut margin_registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    let proposal_id = margin::propose_revoke_pause_cap(
        &mut lock,
        caps.margin(),
        ids.margin_pause_cap(),
        &clock,
    );
    margin::revoke_pause_cap(&mut lock, caps.margin(), &mut margin_registry, second, &clock);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_revoke_pause_cap(&mut lock, &mut margin_registry, proposal_id, &clock);
    abort 999
}

#[test]
fun revoke_pause_cap_works_during_a_margin_pause() {
    // Margin's own pause cap list can't be read during a pause, so the lock
    // checks its copy.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    test_env::mint_second_margin_pause_cap(
        &mut lock,
        &mut margin_registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    margin_registry.disable_version_pause_cap(margin_version(), caps.margin_pause());
    margin::revoke_pause_cap(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        ids.margin_pause_cap(),
        &clock,
    );
    assert_eq!(lock.margin_pause_caps().contains(&ids.margin_pause_cap()), false);
    assert_eq!(lock.margin_pause_caps().length(), 1);
    assert_eq!(lock.last_revoke_ms(), clock.timestamp_ms());
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::ENotPauseCap)]
fun propose_revoke_of_a_core_pause_cap_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    margin::propose_revoke_pause_cap(&mut lock, caps.margin(), ids.core_pause_cap(), &clock);
    abort 999
}

#[test]
fun register_stores_the_pair_off() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let pool_id = object::id(&pool);
    let (registered, on) = margin_registry.pair_state(pool_id);
    assert_eq!(registered, true);
    assert_eq!(on, false);
    assert_eq!(
        margin_registry.liquidation_risk_ratio(pool_id),
        test_constants::liquidation_risk_ratio(),
    );
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun enable_pair_runs_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    let (_, on) = margin_registry.pair_state(object::id(&pool));
    assert_eq!(on, true);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::EPairNotRegistered)]
fun enable_of_an_unregistered_pair_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let pool = test_env::create_pool<SUI, USDC>(&lock, &caps, &mut registry, &mut scenario);
    margin::propose_enable_deepbook_pool(&mut lock, caps.margin(), &margin_registry, &pool, &clock);
    abort 999
}

#[test, expected_failure(abort_code = margin::EPairAlreadyOn)]
fun enable_of_a_pair_thats_on_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    margin::propose_enable_deepbook_pool(&mut lock, caps.margin(), &margin_registry, &pool, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun close_voids_a_pending_enable() {
    // Closing a pair that's already closed still voids its pending enables.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_enable_deepbook_pool(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        &clock,
    );
    margin::disable_deepbook_pool(&mut lock, caps.margin(), &mut margin_registry, &pool, &clock);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_enable_deepbook_pool(
        &mut lock,
        &mut margin_registry,
        &mut pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun enable_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_enable_deepbook_pool(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        &clock,
    );
    spot::unregister_pool(&lock, caps.spot(), &mut old_pool, &mut registry);
    let mut new_pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_enable_deepbook_pool(
        &mut lock,
        &mut margin_registry,
        &mut new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test]
fun disable_pair_closes_it_even_during_a_margin_pause() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    margin_registry.disable_version_pause_cap(margin_version(), caps.margin_pause());
    margin::disable_deepbook_pool(&mut lock, caps.margin(), &mut margin_registry, &pool, &clock);
    let (registered, on) = margin_registry.pair_state(object::id(&pool));
    assert_eq!(registered, true);
    assert_eq!(on, false);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun instant_action_with_another_roles_cap_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    margin::disable_deepbook_pool(&mut lock, caps.spot(), &mut margin_registry, &pool, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun proposal_with_another_roles_cap_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    margin::propose_mint_pause_cap(&mut lock, caps.vault(), RECIPIENT, &clock);
    abort 999
}

// === Lending ===

#[test]
fun lending_opens_after_48h_and_stops_at_once() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, btc_pool, mut usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let pool_id = object::id(&pool);
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    let proposal_id = margin::propose_enable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &usdc_pool,
        &margin_registry,
        pool_id,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_enable_deepbook_pool_for_loan(
        &mut lock,
        &mut usdc_pool,
        &margin_registry,
        proposal_id,
        &clock,
    );
    assert_eq!(usdc_pool.deepbook_pool_allowed(pool_id), true);
    margin::disable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &mut usdc_pool,
        &margin_registry,
        pool_id,
        &clock,
    );
    assert_eq!(usdc_pool.deepbook_pool_allowed(pool_id), false);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::ENotSeeded)]
fun lending_from_an_unseeded_pool_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::propose_enable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &usdc_pool,
        &margin_registry,
        object::id(&pool),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EPairNotRegistered)]
fun lending_to_an_unregistered_pair_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    margin::propose_enable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &usdc_pool,
        &margin_registry,
        ids.registry(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EPairNotRegistered)]
fun stop_lending_to_an_unregistered_pair_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::disable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &mut usdc_pool,
        &margin_registry,
        ids.registry(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun stop_lending_voids_a_pending_enable() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, mut usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let pool_id = object::id(&pool);
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    let proposal_id = margin::propose_enable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &usdc_pool,
        &margin_registry,
        pool_id,
        &clock,
    );
    margin::disable_deepbook_pool_for_loan(
        &mut lock,
        caps.margin(),
        &mut usdc_pool,
        &margin_registry,
        pool_id,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_enable_deepbook_pool_for_loan(
        &mut lock,
        &mut usdc_pool,
        &margin_registry,
        proposal_id,
        &clock,
    );
    abort 999
}

// === Margin pools ===

#[test]
fun maintainer_caps_mint_and_revoke() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let maintainer_cap_id = margin::mint_maintainer_cap(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &clock,
        scenario.ctx(),
    );
    assert_eq!(lock.active_maintainers().contains(&maintainer_cap_id), true);
    assert_eq!(margin_registry.allowed_maintainers().contains(&maintainer_cap_id), true);
    margin::revoke_maintainer_cap(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        maintainer_cap_id,
        &clock,
    );
    assert_eq!(lock.active_maintainers().contains(&maintainer_cap_id), false);
    assert_eq!(margin_registry.allowed_maintainers().contains(&maintainer_cap_id), false);
    assert_eq!(event::events_by_type<InstantActionEvent>().length(), 2);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun create_margin_pool_keeps_its_cap() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    assert_eq!(lock.has_margin_pool_cap(usdc_pool.id()), true);
    assert_eq!(margin_registry.get_margin_pool_id<USDC>(), usdc_pool.id());
    return_shared(usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun seed_supplies_permanent_shares() {
    // The first supply is 1:1, so 1,000,000 units give 1,000,000 shares.
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    assert_eq!(lock.is_seeded(usdc_pool.id()), true);
    let supplier_cap_id = object::id(lock.seed_supplier_cap(usdc_pool.id()));
    assert_eq!(usdc_pool.user_supply_shares(supplier_cap_id), SEED);
    assert_eq!(usdc_pool.total_supply(), SEED);
    return_shared(usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::ESeedTooSmall)]
fun seed_below_a_million_shares_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED - 1, &clock, &mut scenario);
    abort 999
}

#[test, expected_failure(abort_code = margin::EAlreadySeeded)]
fun seed_twice_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    abort 999
}

#[test]
fun injection_raises_a_seeded_pools_supply() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    seed(&mut lock, &caps, &mut usdc_pool, &margin_registry, SEED, &clock, &mut scenario);
    let coin = coin::mint_for_testing<USDC>(INJECTION, scenario.ctx());
    margin::admin_inject_capital(&lock, caps.margin(), &mut usdc_pool, coin, &clock);
    assert_eq!(usdc_pool.total_supply(), SEED + INJECTION);
    return_shared(usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::ENotSeeded)]
fun injection_into_an_unseeded_pool_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let coin = coin::mint_for_testing<USDC>(INJECTION, scenario.ctx());
    margin::admin_inject_capital(&lock, caps.margin(), &mut usdc_pool, coin, &clock);
    abort 999
}

#[test]
fun fee_withdrawals_pay_out_what_accrued() {
    // Nothing is borrowed, so no fees accrue and each withdrawal pays zero.
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let protocol_fees = margin::withdraw_protocol_fees(
        &lock,
        caps.margin(),
        &mut usdc_pool,
        &margin_registry,
        &clock,
        scenario.ctx(),
    );
    let referral_fees = margin::admin_withdraw_default_referral_fees(
        &lock,
        caps.margin(),
        &mut usdc_pool,
        &margin_registry,
        scenario.ctx(),
    );
    let maintainer_fees = margin::withdraw_maintainer_fees(
        &lock,
        caps.margin(),
        &mut usdc_pool,
        &margin_registry,
        &clock,
        scenario.ctx(),
    );
    assert_eq!(protocol_fees.value(), 0);
    assert_eq!(referral_fees.value(), 0);
    assert_eq!(maintainer_fees.value(), 0);
    assert_eq!(event::events_by_type<InstantActionEvent>().length(), 3);
    protocol_fees.destroy_zero();
    referral_fees.destroy_zero();
    maintainer_fees.destroy_zero();
    return_shared(usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun margin_pool_config_runs_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_update_margin_pool_config(
        &mut lock,
        caps.margin(),
        &usdc_pool,
        protocol_config::new_margin_pool_config(
            NEW_SUPPLY_CAP,
            test_constants::max_utilization_rate(),
            test_constants::protocol_spread(),
            test_constants::min_borrow(),
        ),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_margin_pool_config(
        &mut lock,
        &mut usdc_pool,
        &margin_registry,
        proposal_id,
        &clock,
    );
    assert_eq!(usdc_pool.supply_cap(), NEW_SUPPLY_CAP);
    return_shared(usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun interest_params_run_after_48h() {
    // Nothing is borrowed, so the rate is the new base rate.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let mut usdc_pool = test_env::create_margin_pool<USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_update_interest_params(
        &mut lock,
        caps.margin(),
        &usdc_pool,
        protocol_config::new_interest_config(
            NEW_BASE_RATE,
            test_constants::base_slope(),
            test_constants::optimal_utilization(),
            test_constants::excess_slope(),
        ),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_interest_params(
        &mut lock,
        &mut usdc_pool,
        &margin_registry,
        proposal_id,
        &clock,
    );
    assert_eq!(usdc_pool.interest_rate(), NEW_BASE_RATE);
    return_shared(usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

// === Pyth config ===

#[test]
fun pyth_config_is_removed_and_added_after_48h() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let remove_id = margin::propose_remove_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_remove_pyth_config(&mut lock, &mut margin_registry, remove_id, &clock);
    assert_eq!(margin_registry.has_config<PythConfig>(), false);
    let add_id = margin::propose_add_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        vector[oracle::test_coin_type_data<USDC>(6, test_constants::usdc_price_feed_id())],
        PYTH_MAX_AGE_SECS,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_add_pyth_config(&mut lock, &mut margin_registry, add_id, &clock);
    assert_eq!(margin_registry.has_config<PythConfig>(), true);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun pyth_config_is_replaced_after_48h() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = margin::propose_replace_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        vector[oracle::test_coin_type_data<USDC>(6, test_constants::usdc_price_feed_id())],
        PYTH_MAX_AGE_SECS,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_replace_pyth_config(&mut lock, &mut margin_registry, proposal_id, &clock);
    assert_eq!(margin_registry.has_config<PythConfig>(), true);
    assert_eq!(lock.has_proposal<margin::ReplacePythConfig>(proposal_id), false);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::EConfigExists)]
fun add_pyth_config_while_one_exists_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    margin::propose_add_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        vector[],
        PYTH_MAX_AGE_SECS,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENoConfig)]
fun remove_pyth_config_without_one_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let remove_id = margin::propose_remove_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_remove_pyth_config(&mut lock, &mut margin_registry, remove_id, &clock);
    margin::propose_remove_pyth_config(&mut lock, caps.margin(), &margin_registry, &clock);
    abort 999
}

#[test, expected_failure(abort_code = margin::ENoConfig)]
fun replace_pyth_config_without_one_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let remove_id = margin::propose_remove_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_remove_pyth_config(&mut lock, &mut margin_registry, remove_id, &clock);
    margin::propose_replace_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        vector[],
        PYTH_MAX_AGE_SECS,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun pyth_change_voids_the_other_pending_one() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let replace_id = margin::propose_replace_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        vector[],
        PYTH_MAX_AGE_SECS,
        &clock,
    );
    let remove_id = margin::propose_remove_pyth_config(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_remove_pyth_config(&mut lock, &mut margin_registry, remove_id, &clock);
    margin::execute_replace_pyth_config(&mut lock, &mut margin_registry, replace_id, &clock);
    abort 999
}

// === Risk ===

#[test]
fun risk_update_on_an_open_pair_keeps_it_open() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    let proposal_id = margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params(
        &mut lock,
        &mut margin_registry,
        &mut pool,
        proposal_id,
        &clock,
    );
    let pool_id = object::id(&pool);
    let (_, on) = margin_registry.pair_state(pool_id);
    assert_eq!(on, true);
    assert_eq!(margin_registry.liquidation_risk_ratio(pool_id), LOWER_LIQUIDATION);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun risk_update_on_a_closed_pair_keeps_it_closed() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_update_risk_params_reduce_only(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params_reduce_only(
        &mut lock,
        &mut margin_registry,
        &mut pool,
        proposal_id,
        &clock,
    );
    let pool_id = object::id(&pool);
    let (_, on) = margin_registry.pair_state(pool_id);
    assert_eq!(on, false);
    assert_eq!(margin_registry.liquidation_risk_ratio(pool_id), LOWER_LIQUIDATION);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::EPairNotOn)]
fun open_pair_risk_update_on_a_closed_pair_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EPairNotOff)]
fun closed_pair_risk_update_on_an_open_pair_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    margin::propose_update_risk_params_reduce_only(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EPairNotRegistered)]
fun risk_update_on_an_unregistered_pair_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let pool = test_env::create_pool<SUI, USDC>(&lock, &caps, &mut registry, &mut scenario);
    margin::propose_update_risk_params_reduce_only(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun closing_the_pair_voids_a_risk_update() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    let proposal_id = margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    margin::disable_deepbook_pool(&mut lock, caps.margin(), &mut margin_registry, &pool, &clock);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params(
        &mut lock,
        &mut margin_registry,
        &mut pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EPairNotRegistered)]
fun open_pair_risk_update_on_an_unregistered_pair_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let pool = test_env::create_pool<SUI, USDC>(&lock, &caps, &mut registry, &mut scenario);
    margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun open_pair_risk_update_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut old_pool, &mut clock);
    let proposal_id = margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    let mut new_pool = replace_pool(&lock, &caps, &mut registry, &mut old_pool, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params(
        &mut lock,
        &mut margin_registry,
        &mut new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun closed_pair_risk_update_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_update_risk_params_reduce_only(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    let mut new_pool = replace_pool(&lock, &caps, &mut registry, &mut old_pool, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params_reduce_only(
        &mut lock,
        &mut margin_registry,
        &mut new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun loosen_price_tolerance_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_loosen_price_tolerance(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        LOOSER_TOLERANCE,
        &clock,
    );
    let new_pool = replace_pool(&lock, &caps, &mut registry, &mut old_pool, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_loosen_price_tolerance(
        &mut lock,
        &mut margin_registry,
        &new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun loosen_max_price_age_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_loosen_max_price_age(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        LONGER_PRICE_AGE_MS,
        &clock,
    );
    let new_pool = replace_pool(&lock, &caps, &mut registry, &mut old_pool, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_loosen_max_price_age(
        &mut lock,
        &mut margin_registry,
        &new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun loosen_max_order_ttl_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_loosen_max_order_ttl(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        LONGER_ORDER_TTL_MS,
        &clock,
    );
    let new_pool = replace_pool(&lock, &caps, &mut registry, &mut old_pool, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_loosen_max_order_ttl(
        &mut lock,
        &mut margin_registry,
        &new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EWrongPool)]
fun loosen_min_open_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut old_pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let proposal_id = margin::propose_loosen_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &old_pool,
        LOWER_MIN_OPEN,
        &clock,
    );
    let new_pool = replace_pool(&lock, &caps, &mut registry, &mut old_pool, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_loosen_min_open_risk_ratio(
        &mut lock,
        &mut margin_registry,
        &new_pool,
        proposal_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun risk_update_voids_a_pending_min_open_loosen() {
    // The min open floor follows the pair's risk numbers, so a risk update
    // that runs first voids a pending loosen of it.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    let min_open_id = margin::propose_loosen_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        LOWER_MIN_OPEN,
        &clock,
    );
    let risk_id = margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        test_constants::min_borrow_risk_ratio(),
        LOWER_LIQUIDATION,
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params(&mut lock, &mut margin_registry, &mut pool, risk_id, &clock);
    margin::execute_loosen_min_open_risk_ratio(
        &mut lock,
        &mut margin_registry,
        &pool,
        min_open_id,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun min_open_tightening_voids_a_pending_risk_update() {
    // The risk update lowers min borrow to 1.20, which would leave a 1.25 min
    // open override out of range, so margin would fall back to the 1.15
    // midpoint. Tightening min open first voids the update.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (mut pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    enable_pair(&mut lock, &caps, &mut margin_registry, &mut pool, &mut clock);
    let risk_id = margin::propose_update_risk_params(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        test_constants::min_withdraw_risk_ratio(),
        LOWER_MIN_BORROW,
        test_constants::liquidation_risk_ratio(),
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
        &clock,
    );
    margin::tighten_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        MIN_OPEN_AT_MIN_BORROW,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_update_risk_params(&mut lock, &mut margin_registry, &mut pool, risk_id, &clock);
    abort 999
}

// === Limits ===

#[test]
fun price_limits_tighten_at_once_and_loosen_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let pool = init_price(pool, &mut margin_registry, &clock, &mut scenario);
    let pool_id = object::id(&pool);
    assert_eq!(margin_registry.price_tolerance(pool_id), DEFAULT_TOLERANCE);
    assert_eq!(margin_registry.max_price_age_ms(pool_id), DEFAULT_PRICE_AGE_MS);

    margin::tighten_price_tolerance(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        TIGHTER_TOLERANCE,
        &clock,
    );
    margin::tighten_max_price_age(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        SHORTER_PRICE_AGE_MS,
        &clock,
    );
    assert_eq!(margin_registry.price_tolerance(pool_id), TIGHTER_TOLERANCE);
    assert_eq!(margin_registry.max_price_age_ms(pool_id), SHORTER_PRICE_AGE_MS);

    let tolerance_id = margin::propose_loosen_price_tolerance(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        LOOSER_TOLERANCE,
        &clock,
    );
    let price_age_id = margin::propose_loosen_max_price_age(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        LONGER_PRICE_AGE_MS,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_loosen_price_tolerance(
        &mut lock,
        &mut margin_registry,
        &pool,
        tolerance_id,
        &clock,
    );
    margin::execute_loosen_max_price_age(
        &mut lock,
        &mut margin_registry,
        &pool,
        price_age_id,
        &clock,
    );
    assert_eq!(margin_registry.price_tolerance(pool_id), LOOSER_TOLERANCE);
    assert_eq!(margin_registry.max_price_age_ms(pool_id), LONGER_PRICE_AGE_MS);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun order_limits_tighten_at_once_and_loosen_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, btc_pool, usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    let pool_id = object::id(&pool);
    assert_eq!(margin_registry.max_order_ttl_ms(pool_id), DEFAULT_ORDER_TTL_MS);
    assert_eq!(margin_registry.min_open_risk_ratio_ungated(pool_id), DEFAULT_MIN_OPEN);

    margin::tighten_max_order_ttl(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        SHORTER_ORDER_TTL_MS,
        &clock,
    );
    margin::tighten_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        HIGHER_MIN_OPEN,
        &clock,
    );
    assert_eq!(margin_registry.max_order_ttl_ms(pool_id), SHORTER_ORDER_TTL_MS);
    assert_eq!(margin_registry.min_open_risk_ratio_ungated(pool_id), HIGHER_MIN_OPEN);

    let ttl_id = margin::propose_loosen_max_order_ttl(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        LONGER_ORDER_TTL_MS,
        &clock,
    );
    let min_open_id = margin::propose_loosen_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        LOWER_MIN_OPEN,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    margin::execute_loosen_max_order_ttl(&mut lock, &mut margin_registry, &pool, ttl_id, &clock);
    margin::execute_loosen_min_open_risk_ratio(
        &mut lock,
        &mut margin_registry,
        &pool,
        min_open_id,
        &clock,
    );
    assert_eq!(margin_registry.max_order_ttl_ms(pool_id), LONGER_ORDER_TTL_MS);
    assert_eq!(margin_registry.min_open_risk_ratio_ungated(pool_id), LOWER_MIN_OPEN);
    put_pair(pool, btc_pool, usdc_pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = margin::ENotTighter)]
fun tighten_price_tolerance_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::tighten_price_tolerance(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        DEFAULT_TOLERANCE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotTighter)]
fun tighten_max_price_age_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::tighten_max_price_age(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        DEFAULT_PRICE_AGE_MS,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotTighter)]
fun tighten_max_order_ttl_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::tighten_max_order_ttl(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        DEFAULT_ORDER_TTL_MS,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotTighter)]
fun tighten_min_open_to_a_lower_one_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::tighten_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &mut margin_registry,
        &pool,
        LOWER_MIN_OPEN,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotLooser)]
fun loosen_price_tolerance_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::propose_loosen_price_tolerance(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        DEFAULT_TOLERANCE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotLooser)]
fun loosen_max_price_age_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::propose_loosen_max_price_age(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        DEFAULT_PRICE_AGE_MS,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotLooser)]
fun loosen_max_order_ttl_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::propose_loosen_max_order_ttl(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        DEFAULT_ORDER_TTL_MS,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::ENotLooser)]
fun loosen_min_open_to_a_higher_one_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let (pool, _btc_pool, _usdc_pool) = test_env::setup_pair<BTC, USDC>(
        &mut lock,
        &caps,
        &ids,
        &mut registry,
        &mut margin_registry,
        &clock,
        &mut scenario,
    );
    margin::propose_loosen_min_open_risk_ratio(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &pool,
        HIGHER_MIN_OPEN,
        &clock,
    );
    abort 999
}

// === Versions and pause caps ===

#[test, expected_failure(abort_code = margin::EVersionAlreadyOn)]
fun enable_of_a_version_thats_on_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, _registry, margin_registry) = test_env::take(&scenario, &ids);
    margin::propose_enable_version(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &upgrade_locks,
        margin_version(),
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = margin::EVersionCodeMissing)]
fun enable_of_an_unpublished_version_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, _registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = margin::propose_enable_version(
        &mut lock,
        caps.margin(),
        &margin_registry,
        &upgrade_locks,
        margin_version() + 1,
        &clock,
    );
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

#[test]
fun mint_pause_cap_goes_to_the_proposed_recipient() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, mut margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = margin::propose_mint_pause_cap(&mut lock, caps.margin(), RECIPIENT, &clock);
    clock.increment_for_testing(DELAY_MS);
    margin::execute_mint_pause_cap(
        &mut lock,
        &mut margin_registry,
        proposal_id,
        &clock,
        scenario.ctx(),
    );
    let minted = event::events_by_type<PauseCapMintedEvent>();
    scenario.next_tx(test_env::publisher());
    let pause_cap = scenario.take_from_address<MarginPauseCap>(RECIPIENT);
    let pause_cap_id = object::id(&pause_cap);
    // The event's fields in order: lock id, package, cap id, recipient.
    let mut expected = bcs::to_bytes(&ids.lock());
    let package = MARGIN;
    expected.append(bcs::to_bytes(&package));
    expected.append(bcs::to_bytes(&pause_cap_id));
    let recipient = RECIPIENT;
    expected.append(bcs::to_bytes(&recipient));
    assert_eq!(minted.length(), 1);
    assert_eq!(bcs::to_bytes(&minted[0]), expected);
    assert_eq!(lock.margin_pause_caps().contains(&pause_cap_id), true);
    assert_eq!(margin_registry.allowed_pause_caps().contains(&pause_cap_id), true);
    assert_eq!(lock.margin_pause_caps().length(), 2);
    test_scenario::return_to_address(RECIPIENT, pause_cap);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}
