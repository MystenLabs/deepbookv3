// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// The getters, pause-safe setters and cap-returning create function that the
/// admin timelock relies on. Most scenarios pause margin or spot first, because
/// the point of these functions is that they keep working during a pause.
#[test_only]
module deepbook_margin::timelock_support_tests;

use deepbook::{constants, pool::{Self, Pool}, registry::{Self, Registry}};
use deepbook_margin::{
    margin_constants,
    margin_pool::{Self, MarginPool, MarginPoolCreated},
    margin_registry::{Self, MarginAdminCap, MarginPauseCap, MarginPoolCap, MarginRegistry},
    oracle::PythConfig,
    test_constants::{Self, USDC, USDT},
    test_helpers
};
use std::unit_test::{assert_eq, destroy};
use sui::{clock::Clock, event, test_scenario::{Scenario, return_shared}};

// Test pool risk ratios: liquidation 1.10, min_borrow 1.25.
// The default min_open is their midpoint, (1.10 + 1.25) / 2 = 1.175.
const DEFAULT_MIN_OPEN_RISK_RATIO: u64 = 1_175_000_000;
const OVERRIDE_MIN_OPEN_RISK_RATIO: u64 = 1_200_000_000;
const TIGHTER_PRICE_TOLERANCE: u64 = 20_000_000; // 2%
const SHORTER_MAX_PRICE_AGE_MS: u64 = 60_000; // 1 minute
const SHORTER_MAX_ORDER_TTL_MS: u64 = 24 * 60 * 60 * 1000; // 1 day
// After lowering min_borrow to 1.15, an override of 1.20 is out of range and the
// pool falls back to the midpoint, (1.10 + 1.15) / 2 = 1.125.
const LOWER_MIN_BORROW_RISK_RATIO: u64 = 1_150_000_000;
const STRANDED_MIN_OPEN_RISK_RATIO: u64 = 1_125_000_000;
const UNREGISTERED_POOL: address = @0xABC;

/// Reduce-only and re-open events the registry emitted in this transaction.
fun registry_pair_updates(): u64 {
    event::events_by_type<margin_registry::DeepbookPoolUpdated>().length()
}

/// Lending on and off events margin pools emitted in this transaction.
fun margin_pool_lending_updates(): u64 {
    event::events_by_type<margin_pool::DeepbookPoolUpdated>().length()
}

fun pause_margin(
    registry: &mut MarginRegistry,
    admin_cap: &MarginAdminCap,
    clock: &Clock,
    scenario: &mut Scenario,
): MarginPauseCap {
    let pause_cap = registry.mint_pause_cap(admin_cap, clock, scenario.ctx());
    registry.disable_version_pause_cap(margin_constants::margin_version(), &pause_cap);
    pause_cap
}

/// Turns off the current core version and sweeps it to `pool`, the state a
/// spot pause leaves margin in.
fun pause_spot_and_sweep(
    core_registry: &mut Registry,
    pool: &mut Pool<USDT, USDC>,
    scenario: &mut Scenario,
) {
    let core_admin_cap = registry::get_admin_cap_for_testing(scenario.ctx());
    let core_pause_cap = core_registry.mint_pause_cap(&core_admin_cap, scenario.ctx());
    core_registry.disable_version_pause_cap(constants::current_version(), &core_pause_cap);
    pool.update_pool_allowed_versions(core_registry);
    destroy(core_admin_cap);
    destroy(core_pause_cap);
}

// === Ungated views ===

#[test]
fun allowed_versions_reads_while_margin_paused() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    assert!(registry.allowed_versions().contains(&margin_constants::margin_version()));

    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    assert_eq!(registry.allowed_versions().length(), 0);

    destroy(pause_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun core_allowed_versions_reads_while_spot_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        core_registry_id,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut core_registry = scenario.take_shared_by_id<Registry>(core_registry_id);
    let mut pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    assert!(core_registry.allowed_versions().contains(&constants::current_version()));

    pause_spot_and_sweep(&mut core_registry, &mut pool, &mut scenario);
    assert!(!core_registry.allowed_versions().contains(&constants::current_version()));

    return_shared(pool);
    return_shared(core_registry);
    let registry = scenario.take_shared<MarginRegistry>();
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun price_getters_return_defaults_then_set_values_while_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);

    // The setup's price update stored the defaults: 5% tolerance, 5 minutes max age.
    assert_eq!(registry.price_tolerance(pool_id), margin_constants::default_price_tolerance());
    assert_eq!(registry.max_price_age_ms(pool_id), margin_constants::default_max_price_age_ms());

    registry.set_price_tolerance(&admin_cap, &pool, TIGHTER_PRICE_TOLERANCE, &clock);
    registry.set_max_price_age(&admin_cap, &pool, SHORTER_MAX_PRICE_AGE_MS, &clock);
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);

    assert_eq!(registry.price_tolerance(pool_id), TIGHTER_PRICE_TOLERANCE);
    assert_eq!(registry.max_price_age_ms(pool_id), SHORTER_MAX_PRICE_AGE_MS);

    destroy(pause_cap);
    return_shared(pool);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun price_getters_return_defaults_before_first_price() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let registry = scenario.take_shared<MarginRegistry>();
    let unpriced_pool_id = object::id_from_address(UNREGISTERED_POOL);

    assert_eq!(
        registry.price_tolerance(unpriced_pool_id),
        margin_constants::default_price_tolerance(),
    );
    assert_eq!(
        registry.max_price_age_ms(unpriced_pool_id),
        margin_constants::default_max_price_age_ms(),
    );

    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun max_order_ttl_reads_default_then_set_value_while_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    assert_eq!(registry.max_order_ttl_ms(pool_id), margin_constants::default_max_order_ttl_ms());

    registry.set_max_order_ttl(&admin_cap, &pool, SHORTER_MAX_ORDER_TTL_MS, &clock);
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    assert_eq!(registry.max_order_ttl_ms(pool_id), SHORTER_MAX_ORDER_TTL_MS);

    destroy(pause_cap);
    return_shared(pool);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun min_open_risk_ratio_ungated_returns_effective_value_while_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);

    // No override stored: the midpoint default, not zero or a raw value.
    assert_eq!(registry.min_open_risk_ratio_ungated(pool_id), DEFAULT_MIN_OPEN_RISK_RATIO);
    assert_eq!(registry.min_open_risk_ratio(pool_id), DEFAULT_MIN_OPEN_RISK_RATIO);

    registry.set_min_open_risk_ratio(&admin_cap, &pool, OVERRIDE_MIN_OPEN_RISK_RATIO, &clock);
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    assert_eq!(registry.min_open_risk_ratio_ungated(pool_id), OVERRIDE_MIN_OPEN_RISK_RATIO);

    destroy(pause_cap);
    return_shared(pool);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

/// The case a raw read would get wrong: a later risk change leaves the stored
/// override out of range, and the pool enforces the midpoint instead.
#[test]
fun min_open_risk_ratio_ungated_ignores_a_stranded_override_while_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    registry.set_min_open_risk_ratio(&admin_cap, &pool, OVERRIDE_MIN_OPEN_RISK_RATIO, &clock);
    let lower_min_borrow = registry.new_pool_config<USDT, USDC>(
        test_constants::min_withdraw_risk_ratio(),
        LOWER_MIN_BORROW_RISK_RATIO,
        test_constants::liquidation_risk_ratio(),
        test_constants::target_liquidation_risk_ratio(),
        test_constants::user_liquidation_reward(),
        test_constants::pool_liquidation_reward(),
    );
    registry.update_risk_params(&admin_cap, &pool, lower_min_borrow, &clock);
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);

    assert_eq!(registry.min_open_risk_ratio_ungated(pool_id), STRANDED_MIN_OPEN_RISK_RATIO);

    destroy(pause_cap);
    return_shared(pool);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test, expected_failure(abort_code = margin_registry::EPoolNotRegistered)]
fun min_open_risk_ratio_ungated_unregistered_pool_aborts() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let registry = scenario.take_shared<MarginRegistry>();
    registry.min_open_risk_ratio_ungated(object::id_from_address(UNREGISTERED_POOL));

    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

#[test]
fun pair_state_reports_registration_and_enabled() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();

    let (registered, enabled) = registry.pair_state(pool_id);
    assert!(registered && enabled);
    let (registered, enabled) = registry.pair_state(object::id_from_address(UNREGISTERED_POOL));
    assert!(!registered && !enabled);

    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    let (registered, enabled) = registry.pair_state(pool_id);
    assert!(registered && enabled);

    destroy(pause_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

// === Pause-safe reduce-only ===

#[test]
fun margin_pool_count_counts_every_pool_while_paused() {
    // One pool through the cap-returning create and one through the old one.
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    assert_eq!(registry.margin_pool_count(), 0);

    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<USDC>(
        &mut registry,
        &maintainer_cap,
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );
    margin_pool::create_margin_pool<USDT>(
        &mut registry,
        test_helpers::default_protocol_config(),
        &maintainer_cap,
        &clock,
        scenario.ctx(),
    );
    assert_eq!(registry.margin_pool_count(), 2);

    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    assert_eq!(registry.margin_pool_count(), 2);

    destroy(margin_pool_cap);
    destroy(pause_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun disable_deepbook_pool_ungated_closes_pair_while_margin_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);

    registry.disable_deepbook_pool_ungated(&admin_cap, &pool, &clock);
    let (registered, enabled) = registry.pair_state(pool_id);
    assert!(registered && !enabled);
    assert_eq!(registry_pair_updates(), 1);

    // Already closed: a second call changes nothing, emits nothing and doesn't abort.
    registry.disable_deepbook_pool_ungated(&admin_cap, &pool, &clock);
    let (registered, enabled) = registry.pair_state(pool_id);
    assert!(registered && !enabled);
    assert_eq!(registry_pair_updates(), 1);

    destroy(pause_cap);
    return_shared(pool);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test]
fun disable_deepbook_pool_ungated_closes_pair_after_spot_pause() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        core_registry_id,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut core_registry = scenario.take_shared_by_id<Registry>(core_registry_id);
    let mut pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    pause_spot_and_sweep(&mut core_registry, &mut pool, &mut scenario);

    let mut registry = scenario.take_shared<MarginRegistry>();
    registry.disable_deepbook_pool_ungated(&admin_cap, &pool, &clock);
    let (registered, enabled) = registry.pair_state(pool_id);
    assert!(registered && !enabled);

    return_shared(pool);
    return_shared(core_registry);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

/// Why the ungated setter exists: after a swept spot pause, the existing
/// reduce-only setter aborts reading `pool.id()`.
#[test, expected_failure(abort_code = pool::EPackageVersionDisabled)]
fun disable_deepbook_pool_aborts_after_spot_pause() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        _,
        pool_id,
        core_registry_id,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    scenario.next_tx(test_constants::admin());
    let mut core_registry = scenario.take_shared_by_id<Registry>(core_registry_id);
    let mut pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    pause_spot_and_sweep(&mut core_registry, &mut pool, &mut scenario);

    let mut registry = scenario.take_shared<MarginRegistry>();
    registry.disable_deepbook_pool(&admin_cap, &mut pool, &clock);

    return_shared(pool);
    return_shared(core_registry);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

#[test, expected_failure(abort_code = margin_registry::EPoolNotRegistered)]
fun disable_deepbook_pool_ungated_unregistered_pool_aborts() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    let (pool_id, _) = test_helpers::create_pool_for_testing<USDT, USDC>(&mut scenario);
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pool = scenario.take_shared_by_id<Pool<USDT, USDC>>(pool_id);
    registry.disable_deepbook_pool_ungated(&admin_cap, &pool, &clock);

    return_shared(pool);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

// === Pause-safe stop borrowing ===

#[test]
fun disable_deepbook_pool_for_loan_ungated_stops_lending_while_margin_paused() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        usdc_pool_id,
        usdt_pool_id,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    let (usdt_pool_cap, usdc_pool_cap) = test_helpers::get_margin_pool_caps(
        &mut scenario,
        usdt_pool_id,
    );
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    let mut usdt_pool = scenario.take_shared_by_id<MarginPool<USDT>>(usdt_pool_id);
    assert!(usdt_pool.deepbook_pool_allowed(pool_id));

    usdt_pool.disable_deepbook_pool_for_loan_ungated(&usdt_pool_cap, pool_id, &clock);
    assert!(!usdt_pool.deepbook_pool_allowed(pool_id));
    assert_eq!(margin_pool_lending_updates(), 1);

    // Already closed: a second call changes nothing, emits nothing and doesn't abort.
    usdt_pool.disable_deepbook_pool_for_loan_ungated(&usdt_pool_cap, pool_id, &clock);
    assert!(!usdt_pool.deepbook_pool_allowed(pool_id));
    assert_eq!(margin_pool_lending_updates(), 1);

    // The other margin pool keeps lending to the pair.
    let usdc_pool = scenario.take_shared_by_id<MarginPool<USDC>>(usdc_pool_id);
    assert!(usdc_pool.deepbook_pool_allowed(pool_id));

    destroy(pause_cap);
    return_shared(usdt_pool);
    return_shared(usdc_pool);
    destroy(usdt_pool_cap);
    destroy(usdc_pool_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test, expected_failure(abort_code = margin_pool::EInvalidMarginPoolCap)]
fun disable_deepbook_pool_for_loan_ungated_wrong_cap_aborts() {
    let (
        mut scenario,
        clock,
        admin_cap,
        maintainer_cap,
        _,
        usdt_pool_id,
        pool_id,
        _,
    ) = test_helpers::setup_usdc_usdt_deepbook_margin();
    let (usdt_pool_cap, usdc_pool_cap) = test_helpers::get_margin_pool_caps(
        &mut scenario,
        usdt_pool_id,
    );
    let mut usdt_pool = scenario.take_shared_by_id<MarginPool<USDT>>(usdt_pool_id);
    usdt_pool.disable_deepbook_pool_for_loan_ungated(&usdc_pool_cap, pool_id, &clock);

    return_shared(usdt_pool);
    destroy(usdt_pool_cap);
    destroy(usdc_pool_cap);
    let registry = scenario.take_shared<MarginRegistry>();
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

// === Create a margin pool and keep its cap ===

#[test]
fun create_margin_pool_with_cap_returns_the_new_pools_cap() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();

    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<USDC>(
        &mut registry,
        &maintainer_cap,
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );
    let margin_pool_id = margin_pool_cap.margin_pool_id();
    assert_eq!(margin_pool_id, registry.get_margin_pool_id<USDC>());
    assert_eq!(event::events_by_type<MarginPoolCreated>().length(), 1);
    return_shared(registry);

    // The pool is shared under the cap's id, and nothing was sent to the signer.
    scenario.next_tx(test_constants::admin());
    let margin_pool = scenario.take_shared_by_id<MarginPool<USDC>>(margin_pool_id);
    assert_eq!(margin_pool.id(), margin_pool_id);
    assert!(!scenario.has_most_recent_for_sender<MarginPoolCap>());
    return_shared(margin_pool);
    let registry = scenario.take_shared<MarginRegistry>();

    destroy(margin_pool_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}

#[test, expected_failure(abort_code = margin_registry::EMarginPoolAlreadyExists)]
fun create_margin_pool_with_cap_same_asset_aborts() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    test_helpers::create_margin_pool<USDC>(
        &mut scenario,
        &maintainer_cap,
        test_helpers::default_protocol_config(),
        &clock,
    );
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<USDC>(
        &mut registry,
        &maintainer_cap,
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );

    destroy(margin_pool_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

#[test, expected_failure(abort_code = margin_registry::EMaintainerCapNotValid)]
fun create_margin_pool_with_cap_revoked_maintainer_aborts() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    registry.revoke_maintainer_cap(&admin_cap, object::id(&maintainer_cap), &clock);
    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<USDC>(
        &mut registry,
        &maintainer_cap,
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );

    destroy(margin_pool_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

/// Unlike the setters above, creating a pool stays behind the version gate.
#[test, expected_failure(abort_code = margin_registry::EPackageVersionDisabled)]
fun create_margin_pool_with_cap_while_paused_aborts() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    let pause_cap = pause_margin(&mut registry, &admin_cap, &clock, &mut scenario);
    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<USDC>(
        &mut registry,
        &maintainer_cap,
        test_helpers::default_protocol_config(),
        &clock,
        scenario.ctx(),
    );

    destroy(pause_cap);
    destroy(margin_pool_cap);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
    abort 999
}

// === Oracle config presence ===

#[test]
fun has_config_reports_whether_an_oracle_config_is_stored() {
    let (mut scenario, clock, admin_cap, maintainer_cap) = test_helpers::setup_margin_registry();
    scenario.next_tx(test_constants::admin());
    let mut registry = scenario.take_shared<MarginRegistry>();
    // The setup stores a Pyth config.
    assert!(registry.has_config<PythConfig>());

    let removed: PythConfig = registry.remove_config(&admin_cap);
    assert!(!registry.has_config<PythConfig>());

    destroy(removed);
    test_helpers::cleanup_margin_test(registry, admin_cap, maintainer_cap, clock, scenario);
}
