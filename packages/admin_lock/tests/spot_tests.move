// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Spot actions on the lock's `DeepbookAdminCap`. Version enables are in
/// `admin_lock_tests`, with the 6h path.
#[test_only]
module admin_lock::spot_tests;

use admin_lock::{
    admin_lock::{Self, InstantActionEvent, PauseCapMintedEvent},
    margin,
    spot,
    test_env
};
use deepbook::{pool::{Self, Pool}, registry::{Self, DeepbookCorePauseCap}};
use deepbook_margin::test_constants::{BTC, SUI, USDC};
use std::{type_name, unit_test::assert_eq};
use sui::{bcs, coin::Coin, event, test_scenario::{Self, return_shared}};
use token::deep::DEEP;

public struct TestApp has drop {}

public struct OtherApp has drop {}

const DELAY_MS: u64 = 172_800_000;
// DeepBook's default pool sizes are tick 1,000, lot 1,000 and min 10,000.
const DEFAULT_TICK_SIZE: u64 = 1_000;
const DEFAULT_LOT_SIZE: u64 = 1_000;
const DEFAULT_MIN_SIZE: u64 = 10_000;
const SMALLER_TICK_SIZE: u64 = 100;
const LARGER_TICK_SIZE: u64 = 10_000;
const SMALLER_LOT_SIZE: u64 = 100;
const SMALLER_MIN_SIZE: u64 = 1_000;
const LARGER_MIN_SIZE: u64 = 100_000;
const TREASURY: address = @0x7EA5;
const RECIPIENT: address = @0xBEEF;
// `PauseCapMintedEvent`'s package for core.
const CORE: u8 = 0;
// Within DeepBook's EWMA bounds.
const EWMA_ALPHA: u64 = 1_000_000;
const EWMA_Z_SCORE: u64 = 2_000_000_000;
const EWMA_TAKER_FEE: u64 = 1_000_000;
const OUT_OF_RANGE_ALPHA: u64 = 1_000_000_000_000;

// === Instant ===

#[test]
fun revoke_pause_cap_removes_it_everywhere() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    test_env::mint_second_core_pause_cap(
        &mut lock,
        &mut registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, ids.core_pause_cap(), &clock);
    assert_eq!(registry.allowed_pause_caps().contains(&ids.core_pause_cap()), false);
    assert_eq!(registry.allowed_pause_caps().length(), 1);
    assert_eq!(lock.core_pause_caps().contains(&ids.core_pause_cap()), false);
    assert_eq!(lock.core_pause_caps().length(), 1);
    assert_eq!(lock.last_revoke_ms(), clock.timestamp_ms());
    assert_eq!(event::events_by_type<InstantActionEvent>().length(), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = spot::ELastPauseCap)]
fun revoke_last_pause_cap_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, ids.core_pause_cap(), &clock);
    abort 999
}

#[test, expected_failure(abort_code = spot::ELastPauseCap)]
fun second_margin_pause_cap_doesnt_count_for_core() {
    // Core and margin count their pause caps separately.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, mut margin_registry) = test_env::take(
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
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, ids.core_pause_cap(), &clock);
    abort 999
}

#[test]
fun lower_tick_size_lowers_it() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_tick_size(&mut lock, caps.spot(), &mut pool, SMALLER_TICK_SIZE, &clock);
    let (tick_size, lot_size, min_size) = pool.pool_book_params();
    assert_eq!(tick_size, SMALLER_TICK_SIZE);
    assert_eq!(lot_size, DEFAULT_LOT_SIZE);
    assert_eq!(min_size, DEFAULT_MIN_SIZE);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = spot::ENotSmaller)]
fun lower_tick_size_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_tick_size(&mut lock, caps.spot(), &mut pool, DEFAULT_TICK_SIZE, &clock);
    abort 999
}

#[test]
fun lower_lot_size_lowers_the_min_size() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_lot_size(
        &mut lock,
        caps.spot(),
        &mut pool,
        DEFAULT_LOT_SIZE,
        SMALLER_MIN_SIZE,
        &clock,
    );
    let (_, lot_size, min_size) = pool.pool_book_params();
    assert_eq!(lot_size, DEFAULT_LOT_SIZE);
    assert_eq!(min_size, SMALLER_MIN_SIZE);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = spot::ELotSizeTooSmall)]
fun lower_lot_size_below_1000_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_lot_size(
        &mut lock,
        caps.spot(),
        &mut pool,
        SMALLER_LOT_SIZE,
        SMALLER_MIN_SIZE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::ENotSmaller)]
fun lower_lot_size_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_lot_size(
        &mut lock,
        caps.spot(),
        &mut pool,
        DEFAULT_LOT_SIZE,
        DEFAULT_MIN_SIZE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::ENotSmaller)]
fun lower_lot_size_with_a_larger_lot_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_lot_size(
        &mut lock,
        caps.spot(),
        &mut pool,
        DEFAULT_MIN_SIZE,
        DEFAULT_MIN_SIZE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::ENotSmaller)]
fun lower_lot_size_with_a_larger_min_size_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::lower_lot_size(
        &mut lock,
        caps.spot(),
        &mut pool,
        DEFAULT_LOT_SIZE,
        LARGER_MIN_SIZE,
        &clock,
    );
    abort 999
}

#[test]
fun unregister_pool_unregisters_it() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::unregister_pool(&lock, caps.spot(), &mut pool, &mut registry);
    assert_eq!(pool.registered_pool(), false);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun create_pool_isnt_whitelisted() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let pool_id = spot::create_pool<BTC, USDC>(
        &lock,
        caps.spot(),
        &mut registry,
        DEFAULT_TICK_SIZE,
        DEFAULT_LOT_SIZE,
        DEFAULT_MIN_SIZE,
        true,
        scenario.ctx(),
    );
    scenario.next_tx(test_env::publisher());
    let pool = scenario.take_shared_by_id<Pool<BTC, USDC>>(pool_id);
    assert_eq!(pool.whitelisted(), false);
    assert_eq!(pool.stable_pool(), true);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun stablecoins_are_added_and_removed() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let usdc = type_name::with_defining_ids<USDC>();
    spot::add_stablecoin<USDC>(&lock, caps.spot(), &mut registry);
    assert_eq!(registry.is_stablecoin(usdc), true);
    spot::remove_stablecoin<USDC>(&lock, caps.spot(), &mut registry);
    assert_eq!(registry.is_stablecoin(usdc), false);
    assert_eq!(event::events_by_type<InstantActionEvent>().length(), 2);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun ewma_actions_reach_the_pool() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::enable_ewma_state(&lock, caps.spot(), &mut pool, true, &clock, scenario.ctx());
    spot::set_ewma_params(
        &lock,
        caps.spot(),
        &mut pool,
        EWMA_ALPHA,
        EWMA_Z_SCORE,
        EWMA_TAKER_FEE,
        &clock,
        scenario.ctx(),
    );
    assert_eq!(event::events_by_type<InstantActionEvent>().length(), 2);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = pool::EInvalidEWMAAlpha)]
fun ewma_params_out_of_range_abort() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::set_ewma_params(
        &lock,
        caps.spot(),
        &mut pool,
        OUT_OF_RANGE_ALPHA,
        EWMA_Z_SCORE,
        EWMA_TAKER_FEE,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test]
fun treasury_address_receives_new_pool_fees() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    spot::set_treasury_address(&lock, caps.spot(), &mut registry, TREASURY);
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    assert_eq!(test_scenario::has_most_recent_for_address<Coin<DEEP>>(TREASURY), true);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun balance_manager_map_starts_empty() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    spot::init_balance_manager_map(&lock, caps.spot(), &mut registry, scenario.ctx());
    assert_eq!(registry.get_balance_manager_ids(test_env::publisher()).length(), 0);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

// === 48h ===

#[test]
fun authorize_app_runs_after_48h() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = spot::propose_authorize_app<TestApp>(&mut lock, caps.spot(), &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_authorize_app<TestApp>(&mut lock, &mut registry, proposal_id, &clock);
    registry.assert_app_is_authorized<TestApp>();
    assert_eq!(lock.has_proposal<spot::AuthorizeApp<TestApp>>(proposal_id), false);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = registry::EAppNotAuthorized)]
fun deauthorize_app_removes_it() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let proposal_id = spot::propose_authorize_app<TestApp>(&mut lock, caps.spot(), &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_authorize_app<TestApp>(&mut lock, &mut registry, proposal_id, &clock);
    spot::deauthorize_app<TestApp>(&mut lock, caps.spot(), &mut registry);
    registry.assert_app_is_authorized<TestApp>();
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun deauthorize_voids_a_pending_authorize() {
    // Authorize, propose a second authorize, deauthorize, then run the second.
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let first = spot::propose_authorize_app<TestApp>(&mut lock, caps.spot(), &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_authorize_app<TestApp>(&mut lock, &mut registry, first, &clock);
    let second = spot::propose_authorize_app<TestApp>(&mut lock, caps.spot(), &clock);
    spot::deauthorize_app<TestApp>(&mut lock, caps.spot(), &mut registry);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_authorize_app<TestApp>(&mut lock, &mut registry, second, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun authorize_app_of_another_type_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let proposal_id = spot::propose_authorize_app<TestApp>(&mut lock, caps.spot(), &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_authorize_app<OtherApp>(&mut lock, &mut registry, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun whitelisted_pool_of_another_pair_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let proposal_id = spot::propose_create_whitelisted_pool<BTC, USDC>(
        &mut lock,
        caps.spot(),
        DEFAULT_TICK_SIZE,
        DEFAULT_LOT_SIZE,
        DEFAULT_MIN_SIZE,
        false,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    spot::execute_create_whitelisted_pool<SUI, USDC>(
        &mut lock,
        &mut registry,
        proposal_id,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test]
fun whitelisted_pool_runs_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = spot::propose_create_whitelisted_pool<BTC, USDC>(
        &mut lock,
        caps.spot(),
        DEFAULT_TICK_SIZE,
        DEFAULT_LOT_SIZE,
        DEFAULT_MIN_SIZE,
        false,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    let pool_id = spot::execute_create_whitelisted_pool<BTC, USDC>(
        &mut lock,
        &mut registry,
        proposal_id,
        &clock,
        scenario.ctx(),
    );
    scenario.next_tx(test_env::publisher());
    let pool = scenario.take_shared_by_id<Pool<BTC, USDC>>(pool_id);
    assert_eq!(pool.whitelisted(), true);
    let (tick_size, lot_size, min_size) = pool.pool_book_params();
    assert_eq!(tick_size, DEFAULT_TICK_SIZE);
    assert_eq!(lot_size, DEFAULT_LOT_SIZE);
    assert_eq!(min_size, DEFAULT_MIN_SIZE);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun revoke_last_pause_cap_after_48h() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = spot::propose_revoke_pause_cap(
        &mut lock,
        caps.spot(),
        ids.core_pause_cap(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    spot::execute_revoke_pause_cap(&mut lock, &mut registry, proposal_id, &clock);
    assert_eq!(registry.allowed_pause_caps().length(), 0);
    assert_eq!(lock.core_pause_caps().length(), 0);
    assert_eq!(lock.last_revoke_ms(), clock.timestamp_ms());
    // Margin's pause cap is untouched.
    assert_eq!(margin_registry.allowed_pause_caps().length(), 1);
    assert_eq!(lock.margin_pause_caps().length(), 1);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENotReady)]
fun revoke_last_pause_cap_one_ms_early_aborts() {
    let (scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let proposal_id = spot::propose_revoke_pause_cap(
        &mut lock,
        caps.spot(),
        ids.core_pause_cap(),
        &clock,
    );
    clock.increment_for_testing(DELAY_MS - 1);
    spot::execute_revoke_pause_cap(&mut lock, &mut registry, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun instant_revoke_voids_a_pending_48h_revoke() {
    // With two caps, a 48h revoke of the first is pending when the second is
    // revoked at once. Running the first would now remove the last cap.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let second = test_env::mint_second_core_pause_cap(
        &mut lock,
        &mut registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    let proposal_id = spot::propose_revoke_pause_cap(
        &mut lock,
        caps.spot(),
        ids.core_pause_cap(),
        &clock,
    );
    spot::revoke_pause_cap(&mut lock, caps.spot(), &mut registry, second, &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_revoke_pause_cap(&mut lock, &mut registry, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun one_48h_revoke_voids_another() {
    // Both caps are proposed for revoke together. The first to run voids the
    // second, which then needs its own 48h proposal as the last cap.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let second = test_env::mint_second_core_pause_cap(
        &mut lock,
        &mut registry,
        &caps,
        &mut clock,
        scenario.ctx(),
    );
    let first_id = spot::propose_revoke_pause_cap(
        &mut lock,
        caps.spot(),
        ids.core_pause_cap(),
        &clock,
    );
    let second_id = spot::propose_revoke_pause_cap(&mut lock, caps.spot(), second, &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_revoke_pause_cap(&mut lock, &mut registry, first_id, &clock);
    spot::execute_revoke_pause_cap(&mut lock, &mut registry, second_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun spot_execute_doesnt_run_a_margin_proposal() {
    // Spot and margin both define `MintPauseCap`, as different types.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let proposal_id = margin::propose_mint_pause_cap(&mut lock, caps.margin(), RECIPIENT, &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_mint_pause_cap(&mut lock, &mut registry, proposal_id, &clock, scenario.ctx());
    abort 999
}

#[test, expected_failure(abort_code = spot::ENotPauseCap)]
fun propose_revoke_of_a_margin_pause_cap_aborts() {
    let (scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    spot::propose_revoke_pause_cap(&mut lock, caps.spot(), ids.margin_pause_cap(), &clock);
    abort 999
}

#[test]
fun mint_pause_cap_goes_to_the_proposed_recipient() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let proposal_id = spot::propose_mint_pause_cap(&mut lock, caps.spot(), RECIPIENT, &clock);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_mint_pause_cap(&mut lock, &mut registry, proposal_id, &clock, scenario.ctx());
    let minted = event::events_by_type<PauseCapMintedEvent>();
    scenario.next_tx(test_env::publisher());
    let pause_cap = scenario.take_from_address<DeepbookCorePauseCap>(RECIPIENT);
    let pause_cap_id = object::id(&pause_cap);
    // The event's fields in order: lock id, package, cap id, recipient.
    let mut expected = bcs::to_bytes(&ids.lock());
    let package = CORE;
    expected.append(bcs::to_bytes(&package));
    expected.append(bcs::to_bytes(&pause_cap_id));
    let recipient = RECIPIENT;
    expected.append(bcs::to_bytes(&recipient));
    assert_eq!(minted.length(), 1);
    assert_eq!(bcs::to_bytes(&minted[0]), expected);
    assert_eq!(lock.core_pause_caps().contains(&pause_cap_id), true);
    assert_eq!(registry.allowed_pause_caps().contains(&pause_cap_id), true);
    assert_eq!(lock.core_pause_caps().length(), 2);
    test_scenario::return_to_address(RECIPIENT, pause_cap);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun raise_tick_size_runs_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = spot::propose_raise_tick_size(
        &mut lock,
        caps.spot(),
        &pool,
        LARGER_TICK_SIZE,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    spot::execute_raise_tick_size(&mut lock, &mut pool, proposal_id, &clock);
    let (tick_size, _, _) = pool.pool_book_params();
    assert_eq!(tick_size, LARGER_TICK_SIZE);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = spot::ENotLarger)]
fun raise_tick_size_to_a_smaller_one_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::propose_raise_tick_size(&mut lock, caps.spot(), &pool, SMALLER_TICK_SIZE, &clock);
    abort 999
}

#[test, expected_failure(abort_code = spot::EWrongPool)]
fun raise_on_a_replaced_pool_aborts() {
    // The pool is unregistered and a new pool of the same pair takes its place.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut old_pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = spot::propose_raise_tick_size(
        &mut lock,
        caps.spot(),
        &old_pool,
        LARGER_TICK_SIZE,
        &clock,
    );
    spot::unregister_pool(&lock, caps.spot(), &mut old_pool, &mut registry);
    let mut new_pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_raise_tick_size(&mut lock, &mut new_pool, proposal_id, &clock);
    abort 999
}

#[test]
fun raise_min_size_runs_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, mut registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = spot::propose_raise_min_size(
        &mut lock,
        caps.spot(),
        &pool,
        DEFAULT_LOT_SIZE,
        LARGER_MIN_SIZE,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    spot::execute_raise_min_size(&mut lock, &mut pool, proposal_id, &clock);
    let (_, lot_size, min_size) = pool.pool_book_params();
    assert_eq!(lot_size, DEFAULT_LOT_SIZE);
    assert_eq!(min_size, LARGER_MIN_SIZE);
    return_shared(pool);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = spot::ENotLarger)]
fun raise_min_size_to_the_same_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::propose_raise_min_size(
        &mut lock,
        caps.spot(),
        &pool,
        DEFAULT_LOT_SIZE,
        DEFAULT_MIN_SIZE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::ELotSizeTooSmall)]
fun raise_min_size_with_a_lot_below_1000_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    spot::propose_raise_min_size(
        &mut lock,
        caps.spot(),
        &pool,
        SMALLER_LOT_SIZE,
        LARGER_MIN_SIZE,
        &clock,
    );
    abort 999
}

#[test, expected_failure(abort_code = spot::EWrongPool)]
fun raise_min_size_on_a_replaced_pool_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, mut registry, _margin_registry) = test_env::take(
        &scenario,
        &ids,
    );
    let mut old_pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    let proposal_id = spot::propose_raise_min_size(
        &mut lock,
        caps.spot(),
        &old_pool,
        DEFAULT_LOT_SIZE,
        LARGER_MIN_SIZE,
        &clock,
    );
    spot::unregister_pool(&lock, caps.spot(), &mut old_pool, &mut registry);
    let mut new_pool = test_env::create_pool<BTC, USDC>(&lock, &caps, &mut registry, &mut scenario);
    clock.increment_for_testing(DELAY_MS);
    spot::execute_raise_min_size(&mut lock, &mut new_pool, proposal_id, &clock);
    abort 999
}
