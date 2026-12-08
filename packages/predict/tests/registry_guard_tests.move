// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Guard coverage for the registry's creation/version/pause abort codes and the
/// builder-code owner guard.
///
/// `builder_code::ENotOwner` is covered with an empty `AccumulatorRoot`:
/// `claim_all_builder_fees` runs `assert_owner` before touching accumulator funds.
/// The non-zero builder-fee
/// claim itself, where fees are delivered to the builder-code object address
/// through the system settlement barrier, still needs integration coverage; see
/// `packages/account/ACCUMULATOR_TESTING_STATUS.md`.
#[test_only]
module deepbook_predict::registry_guard_tests;

use deepbook_predict::{
    accumulator_support,
    admin::{Self, AdminCap},
    builder_code::{Self, BuilderCode},
    config_events::MarketCreated,
    constants,
    expiry_market::ExpiryMarket,
    flow_test_helpers,
    market_lifecycle_cap::MarketLifecycleCap,
    market_manager,
    oracle_fixture,
    plp::{Self, PoolVault},
    protocol_config::ProtocolConfig,
    registry::{Self, Registry},
    strike_exposure_config,
    test_constants,
    test_helpers
};
use propbook::{
    pyth_feed::PythFeed,
    registry::{Self as propbook_registry, OracleRegistry, RegistryAdminCap}
};
use std::unit_test::{assert_eq, destroy};
use sui::{bcs, clock::{Self, Clock}, event, object, test_scenario::{Self, Scenario, return_shared}};

/// A Propbook underlying id the registry never approves.
const UNREGISTERED_UNDERLYING_ID: u32 = 777;
const START_OF_TIME_MS: u64 = 0;
const WINDOW_SIZE_THREE: u64 = 3;
const WINDOW_SIZE_TWO: u64 = 2;
// Periods and clock times in milliseconds, written out by hand (1 minute = 60,000 ms).
const ONE_MINUTE_MS: u64 = 60_000;
const TWO_MINUTES_MS: u64 = 120_000;
const TEN_MINUTES_MS: u64 = 600_000;
const FIFTEEN_MINUTES_MS: u64 = 900_000;
const TWENTY_MINUTES_MS: u64 = 1_200_000;
const FIFTY_MINUTES_MS: u64 = 3_000_000;
const SIXTY_MINUTES_MS: u64 = 3_600_000;
const SEVENTY_FIVE_MINUTES_MS: u64 = 4_500_000;
// Entry probabilities in FLOAT_SCALING, written out by hand (25c = 250_000_000). The
// template starts at the shipped default band [1c, 99c].
const DEFAULT_MIN_PROBABILITY: u64 = 10_000_000;
const DEFAULT_MAX_PROBABILITY: u64 = 990_000_000;
const BAND_MIN_PROBABILITY: u64 = 250_000_000;
const BAND_MAX_PROBABILITY: u64 = 400_000_000;
const BELOW_DEFAULT_MIN_PROBABILITY: u64 = 5_000_000;
const ABOVE_DEFAULT_MAX_PROBABILITY: u64 = 995_000_000;
const WHOLE_PROBABILITY: u64 = 1_000_000_000;
// `MarketCreated` fields before the band: two IDs, the u32 underlying, then expiry,
// tick_size, admission_tick_size, max_expiry_allocation, initial_expiry_cash,
// backing_buffer_lambda, base_fee and min_fee.
const U64_FIELDS_BEFORE_BAND: u64 = 8;
// The same fields before base_fee.
const U64_FIELDS_BEFORE_FEES: u64 = 6;
// base_fee through expiry_fee_max_multiplier.
const CREATED_TERMS: u64 = 6;
const THREE_MINUTES_MS: u64 = 180_000;
// The shipped template's fee terms, written out: a 0.1 base fee, a 0.022 minimum
// fee, and a one-day ramp window to 1x (no ramp).
const TEMPLATE_BASE_FEE: u64 = 100_000_000;
const TEMPLATE_MIN_FEE: u64 = 22_000_000;
const TEMPLATE_WINDOW_MS: u64 = 86_400_000;
const TEMPLATE_MULTIPLIER: u64 = 1_000_000_000;
// An underlying's own fee schedule, every term unlike the template's: base fee 0.1856,
// minimum fee 0.049, a 60 s ramp to 1.5x, a 10% subsidy rate and a [15c, 85c] band.
const OWN_BASE_FEE: u64 = 185_600_000;
const OWN_MIN_FEE: u64 = 49_000_000;
const OWN_WINDOW_MS: u64 = 60_000;
const OWN_MULTIPLIER: u64 = 1_500_000_000;
const OWN_RATE: u64 = 100_000_000;
const OWN_MIN_PROBABILITY: u64 = 150_000_000;
const OWN_MAX_PROBABILITY: u64 = 850_000_000;

// === builder_code owner guard ===

#[test, expected_failure(abort_code = builder_code::ENotOwner)]
fun claim_builder_fees_by_non_owner_aborts() {
    let (mut scenario, registry_id) = test_helpers::setup_test();

    // Alice creates a builder code: its owner is the sender.
    scenario.next_tx(test_constants::alice());
    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let config = scenario.take_shared<ProtocolConfig>();
    let code_id = reg.create_and_share_builder_code(&config, 0, scenario.ctx());
    return_shared(reg);
    return_shared(config);

    // An empty accumulator root suffices: `claim_all_builder_fees` runs `assert_owner`
    // before reading any settled funds.
    scenario.next_tx(test_constants::admin());
    accumulator_support::create_shared_root(&mut scenario);

    // Bob is not the owner, so the owner guard aborts.
    scenario.next_tx(test_constants::bob());
    let mut code = scenario.take_shared_by_id<BuilderCode>(code_id);
    let root = accumulator_support::take_root(&scenario);
    let coin = code.claim_all_builder_fees(&root, scenario.ctx());
    destroy(coin);
    abort 999
}

// === create_and_share_expiry_market ===

#[test, expected_failure(abort_code = market_manager::ECadenceDisabled)]
fun create_expiry_market_with_disabled_cadence_aborts() {
    let mut fx = flow_test_helpers::setup_market_default();

    let _expiry_id = fx.create_next_expiry_for_cadence(market_manager::cadence_five_minute!());
    abort 999
}

#[test]
fun create_expiry_market_creates_next_missing_expiries_until_window_full() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    let first_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    let second_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    let third_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );

    let one_minute = constants::one_minute_ms!();
    assert_market_id(&reg, one_minute, first_id);
    assert_market_id(&reg, 2 * one_minute, second_id);
    assert_market_id(&reg, 3 * one_minute, third_id);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test, expected_failure(abort_code = market_manager::ECadenceWindowExceeded)]
fun create_expiry_market_after_window_full_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        _admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    let _first_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    let _second_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    let _third_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    let _fourth_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    abort 999
}

#[test]
fun create_expiry_market_skips_higher_rank_overlap() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        mut clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_five_minute!(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        test_constants::default_cadence_window_size(),
    );
    clock.set_for_testing(constants::five_minutes_ms!() - constants::one_minute_ms!());

    let first_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    let second_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );

    assert!(
        reg
            .expiry_market_id(
                test_constants::propbook_underlying_id(),
                constants::five_minutes_ms!(),
            )
            .is_none(),
    );
    assert_market_id(&reg, constants::five_minutes_ms!() + constants::one_minute_ms!(), first_id);
    assert_market_id(
        &reg,
        constants::five_minutes_ms!() + 2 * constants::one_minute_ms!(),
        second_id,
    );

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test]
fun create_expiry_market_snapshots_five_minute_reference_tick_source() {
    let (
        mut scenario,
        registry_id,
        admin_cap,
        propbook_admin_cap,
        pyth_id,
    ) = setup_registered_feeds();
    let period_ms = constants::five_minutes_ms!();
    let expected_expiry = 2 * period_ms;

    scenario.next_tx(test_constants::admin());
    bind_pyth_spot_and_surface(
        &mut scenario,
        &propbook_admin_cap,
        pyth_id,
    );
    scenario.next_tx(test_constants::admin());

    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(period_ms);
    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let mut vault = scenario.take_shared<PoolVault>();
    let oracle_registry = scenario.take_shared<OracleRegistry>();
    let config = scenario.take_shared<ProtocolConfig>();
    let lifecycle_cap = reg.mint_lifecycle_cap(&config, &admin_cap, scenario.ctx());
    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_five_minute!(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        test_constants::default_cadence_window_size(),
    );

    let expiry_id = reg.create_and_share_expiry_market(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_five_minute!(),
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);

    scenario.next_tx(test_constants::admin());
    let market = scenario.take_shared_by_id<ExpiryMarket>(expiry_id);
    assert_eq!(market.expiry(), expected_expiry);
    assert_eq!(market.admission_tick_size(), test_constants::default_admission_tick_size());
    assert_eq!(market.reference_tick_source_timestamp_ms(), period_ms);
    assert!(market.reference_tick().is_none());

    return_shared(market);
    lifecycle_cap.destroy();
    destroy(propbook_admin_cap);
    destroy(admin_cap);
    scenario.end();
}

#[test, expected_failure(abort_code = market_manager::ECadenceWindowExceeded)]
fun create_expiry_market_with_only_reserved_slot_in_window_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        mut clock,
    ) = setup_bound_creation_context(test_constants::default_cadence_window_size());

    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_five_minute!(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        test_constants::default_cadence_window_size(),
    );
    clock.set_for_testing(constants::five_minutes_ms!() - constants::one_minute_ms!());

    let _expiry_id = create_one_minute_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        &clock,
        &mut scenario,
    );
    abort 999
}

#[test]
fun create_expiry_market_skips_occupied_lower_rank_collision() {
    let (
        mut scenario,
        registry_id,
        admin_cap,
        propbook_admin_cap,
        pyth_id,
    ) = setup_registered_feeds();

    scenario.next_tx(test_constants::admin());
    bind_pyth_spot_and_surface(
        &mut scenario,
        &propbook_admin_cap,
        pyth_id,
    );
    scenario.next_tx(test_constants::admin());

    let mut daily_clock = clock::create_for_testing(scenario.ctx());
    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let mut vault = scenario.take_shared<PoolVault>();
    let oracle_registry = scenario.take_shared<OracleRegistry>();
    let config = scenario.take_shared<ProtocolConfig>();
    let lifecycle_cap = reg.mint_lifecycle_cap(&config, &admin_cap, scenario.ctx());
    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_day!(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        test_constants::default_cadence_window_size(),
    );
    daily_clock.set_for_testing(constants::one_week_ms!() - constants::one_day_ms!());
    let daily_id = reg.create_and_share_expiry_market(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_day!(),
        &daily_clock,
        scenario.ctx(),
    );
    daily_clock.destroy_for_testing();
    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_week!(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        WINDOW_SIZE_THREE,
    );
    let mut weekly_clock = clock::create_for_testing(scenario.ctx());
    weekly_clock.set_for_testing(START_OF_TIME_MS);
    let weekly_id = reg.create_and_share_expiry_market(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_week!(),
        &weekly_clock,
        scenario.ctx(),
    );
    assert_market_id(&reg, constants::one_week_ms!(), daily_id);
    assert_market_id(&reg, 2 * constants::one_week_ms!(), weekly_id);

    weekly_clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(propbook_admin_cap);
    destroy(admin_cap);
    scenario.end();
}

// === admin-added cadences ===

#[test]
fun create_five_minute_skips_quarter_hours_owned_by_added_fifteen() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        mut clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);
    enable_cadence(&mut reg, &config, &admin_cap, market_manager::cadence_five_minute!());
    let fifteen = reg.add_cadence(&config, &admin_cap, FIFTEEN_MINUTES_MS);
    enable_cadence(&mut reg, &config, &admin_cap, fifteen);
    clock.set_for_testing(TEN_MINUTES_MS);

    // 5m at 10:00 with window 2 may list up to 20:00. Its first slot, 15:00, is a
    // multiple of the enabled 15m period, so 5m skips it and lists 20:00.
    let five_id = create_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        market_manager::cadence_five_minute!(),
        &clock,
        &mut scenario,
    );
    // 15m lists the quarter-hour 5m left open.
    let fifteen_id = create_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        fifteen,
        &clock,
        &mut scenario,
    );

    assert_market_id(&reg, TWENTY_MINUTES_MS, five_id);
    assert_market_id(&reg, FIFTEEN_MINUTES_MS, fifteen_id);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test]
fun create_added_fifteen_yields_the_hour_to_one_hour() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        mut clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);
    enable_cadence(&mut reg, &config, &admin_cap, market_manager::cadence_one_hour!());
    let fifteen = reg.add_cadence(&config, &admin_cap, FIFTEEN_MINUTES_MS);
    enable_cadence(&mut reg, &config, &admin_cap, fifteen);
    clock.set_for_testing(FIFTY_MINUTES_MS);

    // 15m at 50:00 with window 2 may list up to 80:00. 60:00 belongs to the enabled
    // 1h cadence, so 15m lists 75:00.
    let fifteen_id = create_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        fifteen,
        &clock,
        &mut scenario,
    );
    let hour_id = create_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        market_manager::cadence_one_hour!(),
        &clock,
        &mut scenario,
    );

    assert_market_id(&reg, SEVENTY_FIVE_MINUTES_MS, fifteen_id);
    assert_market_id(&reg, SIXTY_MINUTES_MS, hour_id);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test]
fun create_added_twenty_takes_the_shared_hour_from_added_fifteen() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        mut clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);
    let fifteen = reg.add_cadence(&config, &admin_cap, FIFTEEN_MINUTES_MS);
    let twenty = reg.add_cadence(&config, &admin_cap, TWENTY_MINUTES_MS);
    enable_cadence(&mut reg, &config, &admin_cap, fifteen);
    enable_cadence(&mut reg, &config, &admin_cap, twenty);
    clock.set_for_testing(FIFTY_MINUTES_MS);

    // Neither period divides the other, but both divide 60:00; the longer one (20m)
    // owns it, so 15m lists 75:00 and 20m lists 60:00.
    let fifteen_id = create_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        fifteen,
        &clock,
        &mut scenario,
    );
    let twenty_id = create_market(
        &mut reg,
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        twenty,
        &clock,
        &mut scenario,
    );

    assert_market_id(&reg, SEVENTY_FIVE_MINUTES_MS, fifteen_id);
    assert_market_id(&reg, SIXTY_MINUTES_MS, twenty_id);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test]
fun create_expiry_market_at_expected_expiry_creates() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // At 0:00 the next 1m slot is 1:00.
    let market_id = reg.create_and_share_expiry_market_at(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        ONE_MINUTE_MS,
        &clock,
        scenario.ctx(),
    );

    assert_market_id(&reg, ONE_MINUTE_MS, market_id);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test, expected_failure(abort_code = registry::EUnexpectedExpiry)]
fun create_expiry_market_at_other_expiry_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        _admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // The contract's next 1m slot is 1:00, not the 2:00 the caller expects.
    reg.create_and_share_expiry_market_at(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        TWO_MINUTES_MS,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test]
fun create_expiry_market_with_band_narrows_only_the_new_market() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // At 0:00 the next 1m slots are 1:00 and 2:00: the first banded, the second not.
    let banded_id = reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(ONE_MINUTE_MS),
        BAND_MIN_PROBABILITY,
        BAND_MAX_PROBABILITY,
        &clock,
        scenario.ctx(),
    );
    let plain_id = reg.create_and_share_expiry_market_at(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        TWO_MINUTES_MS,
        &clock,
        scenario.ctx(),
    );
    assert_market_id(&reg, ONE_MINUTE_MS, banded_id);
    assert_market_id(&reg, TWO_MINUTES_MS, plain_id);

    // `MarketCreated` reports each market's own band, and the template is untouched.
    let created = event::events_by_type<MarketCreated>();
    assert_eq!(created.length(), 2);
    let (banded_min, banded_max) = created_band(&created[0]);
    assert_eq!(banded_min, BAND_MIN_PROBABILITY);
    assert_eq!(banded_max, BAND_MAX_PROBABILITY);
    let (plain_min, plain_max) = created_band(&created[1]);
    assert_eq!(plain_min, DEFAULT_MIN_PROBABILITY);
    assert_eq!(plain_max, DEFAULT_MAX_PROBABILITY);

    // The stored band is the one the market's own reads report.
    return_shared(vault);
    scenario.next_tx(test_constants::admin());
    let banded = scenario.take_shared_by_id<ExpiryMarket>(banded_id);
    let plain = scenario.take_shared_by_id<ExpiryMarket>(plain_id);
    let (_, _, banded_floor) = banded.order_flow_state();
    let (_, _, plain_floor) = plain.order_flow_state();
    assert_eq!(banded_floor, BAND_MIN_PROBABILITY);
    assert_eq!(plain_floor, DEFAULT_MIN_PROBABILITY);
    return_shared(banded);
    return_shared(plain);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test]
fun create_expiry_market_with_band_never_loosens_the_template() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // A floor below the template's 1c: the market keeps 1c and the 40c cap.
    reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(ONE_MINUTE_MS),
        BELOW_DEFAULT_MIN_PROBABILITY,
        BAND_MAX_PROBABILITY,
        &clock,
        scenario.ctx(),
    );
    // A cap above the template's 99c: the market keeps the 25c floor and 99c.
    reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(TWO_MINUTES_MS),
        BAND_MIN_PROBABILITY,
        std::u64::max_value!(),
        &clock,
        scenario.ctx(),
    );

    let created = event::events_by_type<MarketCreated>();
    assert_eq!(created.length(), 2);
    let (low_min, low_max) = created_band(&created[0]);
    assert_eq!(low_min, DEFAULT_MIN_PROBABILITY);
    assert_eq!(low_max, BAND_MAX_PROBABILITY);
    let (high_min, high_max) = created_band(&created[1]);
    assert_eq!(high_min, BAND_MIN_PROBABILITY);
    assert_eq!(high_max, DEFAULT_MAX_PROBABILITY);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

/// A market created after its underlying gets a fee schedule copies that schedule's
/// fee terms and entry band, and reports them, while a market created before keeps
/// the template's. Narrowing then works inside the underlying's band.
#[test]
fun a_fee_schedule_reaches_only_markets_created_after_it() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        mut config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);
    let before_id = reg.create_and_share_expiry_market_at(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        ONE_MINUTE_MS,
        &clock,
        scenario.ctx(),
    );
    config.set_underlying_fees(
        &admin_cap,
        test_constants::propbook_underlying_id(),
        OWN_BASE_FEE,
        OWN_MIN_FEE,
        OWN_WINDOW_MS,
        OWN_MULTIPLIER,
        OWN_RATE,
        OWN_MIN_PROBABILITY,
        OWN_MAX_PROBABILITY,
        vector[],
        &clock,
    );
    let after_id = reg.create_and_share_expiry_market_at(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        TWO_MINUTES_MS,
        &clock,
        scenario.ctx(),
    );
    // A floor below the underlying's 15c keeps 15c, and the 40c cap narrows it.
    reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(THREE_MINUTES_MS),
        BELOW_DEFAULT_MIN_PROBABILITY,
        BAND_MAX_PROBABILITY,
        &clock,
        scenario.ctx(),
    );

    let created = event::events_by_type<MarketCreated>();
    assert_eq!(created.length(), 3);
    assert_eq!(
        created_terms(&created[0]),
        vector[
            TEMPLATE_BASE_FEE,
            TEMPLATE_MIN_FEE,
            DEFAULT_MIN_PROBABILITY,
            DEFAULT_MAX_PROBABILITY,
            TEMPLATE_WINDOW_MS,
            TEMPLATE_MULTIPLIER,
        ],
    );
    assert_eq!(
        created_terms(&created[1]),
        vector[
            OWN_BASE_FEE,
            OWN_MIN_FEE,
            OWN_MIN_PROBABILITY,
            OWN_MAX_PROBABILITY,
            OWN_WINDOW_MS,
            OWN_MULTIPLIER,
        ],
    );
    assert_eq!(
        created_terms(&created[2]),
        vector[
            OWN_BASE_FEE,
            OWN_MIN_FEE,
            OWN_MIN_PROBABILITY,
            BAND_MAX_PROBABILITY,
            OWN_WINDOW_MS,
            OWN_MULTIPLIER,
        ],
    );

    // The stored floors match what the events report.
    return_shared(vault);
    scenario.next_tx(test_constants::admin());
    let before = scenario.take_shared_by_id<ExpiryMarket>(before_id);
    let after = scenario.take_shared_by_id<ExpiryMarket>(after_id);
    let (_, _, before_floor) = before.order_flow_state();
    let (_, _, after_floor) = after.order_flow_state();
    assert_eq!(before_floor, DEFAULT_MIN_PROBABILITY);
    assert_eq!(after_floor, OWN_MIN_PROBABILITY);
    return_shared(before);
    return_shared(after);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test, expected_failure(abort_code = strike_exposure_config::EInvalidEntryProbabilityBound)]
fun create_expiry_market_with_band_outside_the_template_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        _admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // [99.5c, 100c] does not overlap the template's [1c, 99c].
    reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(ONE_MINUTE_MS),
        ABOVE_DEFAULT_MAX_PROBABILITY,
        WHOLE_PROBABILITY,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test, expected_failure(abort_code = registry::EUnexpectedExpiry)]
fun create_expiry_market_with_band_other_expiry_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        _admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // The contract's next 1m slot is 1:00, not the 2:00 the caller expects.
    reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(TWO_MINUTES_MS),
        BAND_MIN_PROBABILITY,
        BAND_MAX_PROBABILITY,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test, expected_failure(abort_code = registry::ELifecycleCapNotValid)]
fun create_expiry_market_with_band_revoked_cap_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    reg.revoke_lifecycle_cap(&admin_cap, lifecycle_cap.id());
    reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::some(ONE_MINUTE_MS),
        BAND_MIN_PROBABILITY,
        BAND_MAX_PROBABILITY,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test, expected_failure(abort_code = registry::EUnexpectedExpiry)]
fun create_expiry_market_at_zero_expiry_aborts() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        _admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // No slot expires at 0, so a zero expected expiry is a stale plan, not "any expiry".
    reg.create_and_share_expiry_market_at(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        START_OF_TIME_MS,
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test]
fun create_expiry_market_with_band_without_expected_expiry_creates_the_next_slot() {
    let (
        mut scenario,
        mut reg,
        mut vault,
        oracle_registry,
        config,
        lifecycle_cap,
        admin_cap,
        clock,
    ) = setup_bound_creation_context(WINDOW_SIZE_THREE);

    // Unset, like `create_and_share_expiry_market`: at 0:00 the next 1m slot is 1:00.
    let market_id = reg.create_and_share_expiry_market_with_band(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        option::none(),
        BAND_MIN_PROBABILITY,
        BAND_MAX_PROBABILITY,
        &clock,
        scenario.ctx(),
    );
    assert_market_id(&reg, ONE_MINUTE_MS, market_id);
    let created = event::events_by_type<MarketCreated>();
    assert_eq!(created.length(), 1);
    let (min, max) = created_band(&created[0]);
    assert_eq!(min, BAND_MIN_PROBABILITY);
    assert_eq!(max, BAND_MAX_PROBABILITY);

    clock.destroy_for_testing();
    return_shared(config);
    return_shared(oracle_registry);
    return_shared(reg);
    return_shared(vault);
    lifecycle_cap.destroy();
    destroy(admin_cap);
    scenario.end();
}

#[test, expected_failure(abort_code = market_manager::EMarketAlreadyCreated)]
fun record_expiry_creation_duplicate_expiry_aborts() {
    let mut scenario = test_scenario::begin(test_constants::admin());
    let mut manager = market_manager::new(scenario.ctx());
    let periods = market_manager::bs_per();
    let expiry = constants::one_week_ms!();

    manager.reg_un(test_constants::propbook_underlying_id());
    manager.note_expiry(
        &periods,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_day!(),
        expiry,
        object::id_from_address(@0xCAFE),
    );
    manager.note_expiry(
        &periods,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_week!(),
        expiry,
        object::id_from_address(@0xF00D),
    );
    abort 999
}

#[test, expected_failure(abort_code = market_manager::EUnderlyingNotRegistered)]
fun create_expiry_market_with_unregistered_underlying_aborts() {
    let (mut scenario, mut reg, config, admin_cap) = test_helpers::begin_registry_test();
    plp::init_for_testing(scenario.ctx());
    propbook_registry::init_for_testing(scenario.ctx());
    let registry_id = reg.id();
    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        test_constants::default_cadence_id(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        test_constants::default_cadence_window_size(),
    );
    return_shared(reg);
    return_shared(config);

    scenario.next_tx(test_constants::admin());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(test_constants::now_ms());
    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let mut vault = scenario.take_shared<PoolVault>();
    let oracle_registry = scenario.take_shared<OracleRegistry>();
    let config = scenario.take_shared<ProtocolConfig>();
    let lifecycle_cap = reg.mint_lifecycle_cap(&config, &admin_cap, scenario.ctx());
    let _expiry_id = reg.create_and_share_expiry_market(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        UNREGISTERED_UNDERLYING_ID,
        test_constants::default_cadence_id(),
        &clock,
        scenario.ctx(),
    );
    abort 999
}

#[test, expected_failure(abort_code = market_manager::EPythFeedNotBoundToUnderlying)]
fun create_expiry_market_with_unbound_pyth_feed_aborts() {
    // Pyth source approved + feeds created, but nothing is bound to the underlying,
    // so the Pyth canonical-binding check (after the approval gate) fails first.
    let (
        mut scenario,
        registry_id,
        admin_cap,
        _propbook_admin_cap,
        _pyth_id,
    ) = setup_registered_feeds();

    scenario.next_tx(test_constants::admin());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(test_constants::now_ms());
    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let mut vault = scenario.take_shared<PoolVault>();
    let oracle_registry = scenario.take_shared<OracleRegistry>();
    let config = scenario.take_shared<ProtocolConfig>();
    let lifecycle_cap = reg.mint_lifecycle_cap(&config, &admin_cap, scenario.ctx());
    let _expiry_id = reg.create_and_share_expiry_market(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        test_constants::default_cadence_id(),
        &clock,
        scenario.ctx(),
    );
    abort 999
}

/// An underlying with a bound Pyth feed but no Block Scholes store pair has nowhere to price from,
/// so market creation must refuse it. There is no "registered but unbound" store state to test
/// separately: a pair is created and bound in one step.
#[test, expected_failure(abort_code = market_manager::EBlockScholesStoresNotBoundToUnderlying)]
fun create_expiry_market_without_block_scholes_stores_aborts() {
    let (
        mut scenario,
        registry_id,
        admin_cap,
        propbook_admin_cap,
        pyth_id,
    ) = setup_registered_feeds();

    scenario.next_tx(test_constants::admin());
    bind_only_pyth(&scenario, &propbook_admin_cap, pyth_id);

    scenario.next_tx(test_constants::admin());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(test_constants::now_ms());
    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let mut vault = scenario.take_shared<PoolVault>();
    let oracle_registry = scenario.take_shared<OracleRegistry>();
    let config = scenario.take_shared<ProtocolConfig>();
    let lifecycle_cap = reg.mint_lifecycle_cap(&config, &admin_cap, scenario.ctx());
    let _expiry_id = reg.create_and_share_expiry_market(
        &mut vault,
        &config,
        &oracle_registry,
        &lifecycle_cap,
        test_constants::propbook_underlying_id(),
        test_constants::default_cadence_id(),
        &clock,
        scenario.ctx(),
    );
    abort 999
}

/// Init all registries, approve the canonical underlying + default cadence, and create
/// the base real propbook feeds (catalog-only, NOT yet bound to an underlying).
/// Returns positioned for the caller to bind (or not) then create the market.
fun setup_registered_feeds(): (Scenario, ID, AdminCap, RegistryAdminCap, ID) {
    let (mut scenario, mut reg, config, admin_cap) = test_helpers::begin_registry_test();
    plp::init_for_testing(scenario.ctx());
    propbook_registry::init_for_testing(scenario.ctx());
    reg.register_underlying(&config, &admin_cap, test_constants::propbook_underlying_id());
    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        test_constants::default_cadence_id(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        test_constants::default_cadence_window_size(),
    );
    let registry_id = reg.id();
    return_shared(reg);
    return_shared(config);

    scenario.next_tx(test_constants::admin());
    let propbook_admin_cap = scenario.take_from_sender<RegistryAdminCap>();
    let mut oracle_registry = scenario.take_shared<OracleRegistry>();
    let pyth_id = propbook_registry::create_and_share_pyth_feed(
        &mut oracle_registry,
        test_constants::pyth_feed_id(),
        scenario.ctx(),
    );
    return_shared(oracle_registry);

    (scenario, registry_id, admin_cap, propbook_admin_cap, pyth_id)
}

fun setup_bound_creation_context(
    window_size: u64,
): (
    Scenario,
    Registry,
    PoolVault,
    OracleRegistry,
    ProtocolConfig,
    MarketLifecycleCap,
    AdminCap,
    Clock,
) {
    let (
        mut scenario,
        registry_id,
        admin_cap,
        propbook_admin_cap,
        pyth_id,
    ) = setup_registered_feeds();

    scenario.next_tx(test_constants::admin());
    bind_pyth_spot_and_surface(
        &mut scenario,
        &propbook_admin_cap,
        pyth_id,
    );
    scenario.next_tx(test_constants::admin());
    destroy(propbook_admin_cap);

    let mut reg = scenario.take_shared_by_id<Registry>(registry_id);
    let vault = scenario.take_shared<PoolVault>();
    let oracle_registry = scenario.take_shared<OracleRegistry>();
    let config = scenario.take_shared<ProtocolConfig>();
    let lifecycle_cap = reg.mint_lifecycle_cap(&config, &admin_cap, scenario.ctx());
    reg.set_template_cadence_config(
        &config,
        &admin_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        window_size,
    );
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(START_OF_TIME_MS);

    (scenario, reg, vault, oracle_registry, config, lifecycle_cap, admin_cap, clock)
}

fun create_one_minute_market(
    reg: &mut Registry,
    vault: &mut PoolVault,
    config: &ProtocolConfig,
    oracle_registry: &OracleRegistry,
    lifecycle_cap: &MarketLifecycleCap,
    clock: &Clock,
    scenario: &mut Scenario,
): ID {
    reg.create_and_share_expiry_market(
        vault,
        config,
        oracle_registry,
        lifecycle_cap,
        test_constants::propbook_underlying_id(),
        market_manager::cadence_one_minute!(),
        clock,
        scenario.ctx(),
    )
}

fun create_market(
    reg: &mut Registry,
    vault: &mut PoolVault,
    config: &ProtocolConfig,
    oracle_registry: &OracleRegistry,
    lifecycle_cap: &MarketLifecycleCap,
    cadence_id: u8,
    clock: &Clock,
    scenario: &mut Scenario,
): ID {
    reg.create_and_share_expiry_market(
        vault,
        config,
        oracle_registry,
        lifecycle_cap,
        test_constants::propbook_underlying_id(),
        cadence_id,
        clock,
        scenario.ctx(),
    )
}

fun enable_cadence(
    reg: &mut Registry,
    config: &ProtocolConfig,
    admin_cap: &AdminCap,
    cadence_id: u8,
) {
    reg.set_template_cadence_config(
        config,
        admin_cap,
        test_constants::propbook_underlying_id(),
        cadence_id,
        test_constants::default_tick_size(),
        test_constants::default_admission_tick_size(),
        test_constants::default_max_expiry_allocation(),
        test_constants::default_initial_expiry_cash(),
        WINDOW_SIZE_TWO,
    );
}

/// Decode `(min_entry_probability, max_entry_probability)` from a `MarketCreated`.
fun created_band(created: &MarketCreated): (u64, u64) {
    let mut fields = bcs::new(std::bcs::to_bytes(created));
    fields.peel_address();
    fields.peel_address();
    fields.peel_u32();
    U64_FIELDS_BEFORE_BAND.do!(|_| { fields.peel_u64(); });
    let min = fields.peel_u64();
    let max = fields.peel_u64();
    (min, max)
}

/// A `MarketCreated`'s `[base_fee, min_fee, min_entry_probability,
/// max_entry_probability, expiry_fee_window_ms, expiry_fee_max_multiplier]`.
fun created_terms(created: &MarketCreated): vector<u64> {
    let mut fields = bcs::new(std::bcs::to_bytes(created));
    fields.peel_address();
    fields.peel_address();
    fields.peel_u32();
    U64_FIELDS_BEFORE_FEES.do!(|_| { fields.peel_u64(); });
    vector::tabulate!(CREATED_TERMS, |_| fields.peel_u64())
}

fun assert_market_id(reg: &Registry, expiry: u64, expected_id: ID) {
    let id = reg.expiry_market_id(test_constants::propbook_underlying_id(), expiry);
    assert!(id.is_some());
    assert_eq!(*id.borrow(), expected_id);
}

/// Bind only the Pyth feed to the canonical underlying, leaving the BS feeds
/// unbound. Operates within the current (admin) transaction.
fun bind_only_pyth(scenario: &Scenario, admin_cap: &RegistryAdminCap, pyth_id: ID) {
    let mut oracle_registry = scenario.take_shared<OracleRegistry>();
    let mut pyth = scenario.take_shared_by_id<PythFeed>(pyth_id);
    propbook_registry::bind_pyth_to_underlying(
        &mut oracle_registry,
        admin_cap,
        &mut pyth,
        test_constants::propbook_underlying_id(),
    );
    return_shared(pyth);
    return_shared(oracle_registry);
}

/// Bind all permanent feeds to the canonical underlying.
fun bind_pyth_spot_and_surface(scenario: &mut Scenario, admin_cap: &RegistryAdminCap, pyth_id: ID) {
    let mut oracle_registry = scenario.take_shared<OracleRegistry>();
    let mut pyth = scenario.take_shared_by_id<PythFeed>(pyth_id);
    propbook_registry::bind_pyth_to_underlying(
        &mut oracle_registry,
        admin_cap,
        &mut pyth,
        test_constants::propbook_underlying_id(),
    );
    propbook_registry::create_and_share_block_scholes_stores(
        &mut oracle_registry,
        admin_cap,
        test_constants::propbook_underlying_id(),
        test_constants::block_scholes_base_asset(),
        scenario.ctx(),
    );
    return_shared(pyth);
    return_shared(oracle_registry);
}

// === PauseCap ===

#[test]
fun pause_cap_pauses_expiry_market_mint() {
    let mut fx = oracle_fixture::setup_oracle_default();
    fx.scenario_mut().next_tx(test_constants::admin());
    let admin_cap = admin::new(fx.scenario_mut().ctx());
    let mut reg = fx.scenario_mut().take_shared<Registry>();
    let pause_cap = reg.mint_pause_cap(&admin_cap, fx.scenario_mut().ctx());
    let mut market = fx.take_expiry_market();

    assert!(!market.mint_paused());
    registry::pause_expiry_market_mint_pause_cap(&mut market, &reg, &pause_cap);
    assert!(market.mint_paused());

    pause_cap.destroy();
    destroy(admin_cap);
    return_shared(reg);
    oracle_fixture::return_expiry_market(market);
    fx.finish();
}

#[test, expected_failure(abort_code = registry::EPauseCapNotValid)]
fun revoked_pause_cap_cannot_pause_expiry_market_mint() {
    let mut fx = oracle_fixture::setup_oracle_default();
    fx.scenario_mut().next_tx(test_constants::admin());
    let admin_cap = admin::new(fx.scenario_mut().ctx());
    let mut reg = fx.scenario_mut().take_shared<Registry>();
    let pause_cap = reg.mint_pause_cap(&admin_cap, fx.scenario_mut().ctx());
    reg.revoke_pause_cap(&admin_cap, pause_cap.id());
    let mut market = fx.take_expiry_market();

    registry::pause_expiry_market_mint_pause_cap(&mut market, &reg, &pause_cap);
    abort 999
}

#[test, expected_failure(abort_code = registry::EPauseCapNotValid)]
fun revoked_pause_cap_cannot_pause_trading() {
    let (mut scenario, mut reg, mut config, admin_cap) = test_helpers::begin_registry_test();

    let pause_cap = reg.mint_pause_cap(&admin_cap, scenario.ctx());
    reg.revoke_pause_cap(&admin_cap, pause_cap.id());
    // A revoked pause cap can no longer force the trading pause.
    registry::pause_trading_pause_cap(&mut config, &reg, &pause_cap);
    abort 999
}

#[test]
fun pause_cap_freezes_protocol() {
    let (mut scenario, mut reg, mut config, admin_cap) = test_helpers::begin_registry_test();

    let pause_cap = reg.mint_pause_cap(&admin_cap, scenario.ctx());
    assert!(!config.frozen());
    registry::freeze_protocol_pause_cap(&mut config, &reg, &pause_cap);
    assert!(config.frozen());
    // PauseCap is force-on only; only the AdminCap lifts the freeze.
    config.set_frozen(&admin_cap, false);
    assert!(!config.frozen());

    pause_cap.destroy();
    destroy(admin_cap);
    return_shared(reg);
    return_shared(config);
    scenario.end();
}

#[test, expected_failure(abort_code = registry::EPauseCapNotValid)]
fun revoked_pause_cap_cannot_freeze_protocol() {
    let (mut scenario, mut reg, mut config, admin_cap) = test_helpers::begin_registry_test();

    let pause_cap = reg.mint_pause_cap(&admin_cap, scenario.ctx());
    reg.revoke_pause_cap(&admin_cap, pause_cap.id());
    // A revoked pause cap can no longer force the freeze.
    registry::freeze_protocol_pause_cap(&mut config, &reg, &pause_cap);
    abort 999
}
