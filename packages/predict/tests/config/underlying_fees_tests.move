// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Per-underlying fee schedules on `ProtocolConfig`: the admin setter's version
/// gate and validation, the post-state `UnderlyingFeesUpdated` event, and what a
/// market created on an underlying copies (`se_for` and `bnd_to`) and what its mints
/// read (`fee_incentive_subsidy_rate_for`), with and without a schedule.
/// `registry_guard_tests` covers market creation and `order_flow_tests` the commit.
#[test_only]
module deepbook_predict::underlying_fees_tests;

use deepbook_predict::{
    admin::{Self, AdminCap},
    config_constants,
    config_events,
    protocol_config::{Self, ProtocolConfig},
    strike_exposure_config::{Self, StrikeExposureConfig},
    test_constants
};
use std::{bcs, unit_test::{assert_eq, destroy}};
use sui::{clock::{Self, Clock}, event, test_scenario::{Self as test, Scenario, return_shared}};

/// The underlying given a schedule, and one left without.
const SCHEDULED: u32 = 1;
const UNSCHEDULED: u32 = 2;

/// The version before the first whose watermark opens schedules.
const PREVIOUS_VERSION: u64 = 5;

/// The schedule's terms, in FLOAT_SCALING except the window. Each differs from the
/// template's below, so a read shows which one it came from.
const OWN_BASE_FEE: u64 = 185_600_000;
const OWN_MIN_FEE: u64 = 49_000_000;
const OWN_WINDOW_MS: u64 = 60_000;
const OWN_MULTIPLIER: u64 = 1_500_000_000;
const OWN_RATE: u64 = 100_000_000;
const OWN_MIN_ENTRY: u64 = 150_000_000;
const OWN_MAX_ENTRY: u64 = 850_000_000;

/// A second schedule, for replacement.
const NEW_BASE_FEE: u64 = 300_000_000;
const NEW_RATE: u64 = 0;

/// The template and global rate the test sets first.
const TEMPLATE_BASE_FEE: u64 = 500_000_000;
const GLOBAL_RATE: u64 = 0;
const GLOBAL_RATE_RAISED: u64 = 250_000_000;

/// Contract prices and band multipliers, in FLOAT_SCALING.
const ZERO_PRICE: u64 = 0;
const FORTY_CENTS: u64 = 400_000_000;
const FIFTY_CENTS: u64 = 500_000_000;
const SIXTY_CENTS: u64 = 600_000_000;
const ONE_DOLLAR: u64 = 1_000_000_000;
const ONE_X: u64 = 1_000_000_000;
const TWO_X: u64 = 2_000_000_000;
const THREE_X: u64 = 3_000_000_000;

/// The setter's envelope edges, from `config_constants`, written out.
const MIN_BASE_FEE: u64 = 1;
const MAX_BASE_FEE: u64 = 1_000_000_000;
const MAX_MIN_FEE: u64 = 1_000_000_000;
const MIN_WINDOW_MS: u64 = 60_000;
const MIN_MULTIPLIER: u64 = 1_000_000_000;
const MAX_MULTIPLIER: u64 = 10_000_000_000;
const MAX_RATE: u64 = 500_000_000;
const MIN_MIN_FEE: u64 = 0;
const MAX_WINDOW_MS: u64 = 31_536_000_000;
const MIN_RATE: u64 = 0;
const MIN_MIN_ENTRY: u64 = 10_000_000;
const MAX_ENTRY_BOUND: u64 = 999_999_999;
/// The highest minimum a band can have: one below the highest maximum. The minimum's
/// own ceiling, 999_999_999, leaves no room for a maximum above it.
const HIGHEST_MIN_ENTRY: u64 = 999_999_998;

const EVENT_TIMESTAMP_MS: u64 = 1_750_000_000_000;
const ONE_EVENT: u64 = 1;
const TWO_EVENTS: u64 = 2;

public struct ExpectedUnderlyingFeesUpdated has copy, drop {
    propbook_underlying_id: u32,
    fees: vector<u64>,
    fee_bands: vector<u64>,
    onchain_timestamp_ms: u64,
}

// === Setup ===

/// A real shared `ProtocolConfig` with a known template base fee and global rate,
/// and an `AdminCap`.
fun new_shared_config(): (Scenario, AdminCap, ProtocolConfig, Clock) {
    let mut scenario = test::begin(test_constants::admin());
    let config_id = protocol_config::create_and_share(scenario.ctx());
    let admin_cap = admin::new(scenario.ctx());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(EVENT_TIMESTAMP_MS);
    scenario.next_tx(test_constants::admin());
    let mut config = scenario.take_shared_by_id<ProtocolConfig>(config_id);
    config.set_template_base_fee(&admin_cap, TEMPLATE_BASE_FEE, &clock);
    config.set_fee_incentive_subsidy_rate(&admin_cap, GLOBAL_RATE, &clock);
    (scenario, admin_cap, config, clock)
}

fun finish(scenario: Scenario, admin_cap: AdminCap, config: ProtocolConfig, clock: Clock) {
    return_shared(config);
    clock.destroy_for_testing();
    destroy(admin_cap);
    scenario.end();
}

fun own_fees(): vector<u64> {
    vector[
        OWN_BASE_FEE,
        OWN_MIN_FEE,
        OWN_WINDOW_MS,
        OWN_MULTIPLIER,
        OWN_RATE,
        OWN_MIN_ENTRY,
        OWN_MAX_ENTRY,
    ]
}

fun own_bands(): vector<u64> { vector[FIFTY_CENTS, SIXTY_CENTS, THREE_X] }

/// Set `fees` (laid out as `own_fees`) and `bands` on `underlying`.
fun set(
    config: &mut ProtocolConfig,
    admin_cap: &AdminCap,
    underlying: u32,
    fees: vector<u64>,
    bands: vector<u64>,
    clock: &Clock,
) {
    config.set_underlying_fees(
        admin_cap,
        underlying,
        fees[0],
        fees[1],
        fees[2],
        fees[3],
        fees[4],
        fees[5],
        fees[6],
        bands,
        clock,
    );
}

fun set_own(config: &mut ProtocolConfig, admin_cap: &AdminCap, clock: &Clock) {
    set(config, admin_cap, SCHEDULED, own_fees(), own_bands(), clock);
}

/// `own_fees` with the term at `index` replaced by `value`.
fun own_fees_with(index: u64, value: u64): vector<u64> {
    let mut fees = own_fees();
    *fees.borrow_mut(index) = value;
    fees
}

/// The band multiplier a market created now on `underlying` would apply at `price`.
fun mult_at(config: &ProtocolConfig, scenario: &mut Scenario, underlying: u32, price: u64): u64 {
    let mut id = object::new(scenario.ctx());
    config.bnd_to(underlying, &mut id);
    let mult = protocol_config::bnd_ml(&id, price);
    id.delete();
    mult
}

fun assert_snapshot_terms(
    snapshot: &StrikeExposureConfig,
    base_fee: u64,
    min_fee: u64,
    window_ms: u64,
    multiplier: u64,
) {
    assert_eq!(snapshot.base_fee(), base_fee);
    assert_eq!(snapshot.min_fee(), min_fee);
    assert_eq!(snapshot.efw_ms(), window_ms);
    assert_eq!(snapshot.efm_ml(), multiplier);
}

/// The snapshot's entry band is exactly `[min, max]`: both ends admit, and one
/// unit outside each does not.
fun assert_snapshot_band(snapshot: &StrikeExposureConfig, min: u64, max: u64) {
    assert!(snapshot.prb_ok(min));
    assert!(!snapshot.prb_ok(min - 1));
    assert!(snapshot.prb_ok(max));
    assert!(!snapshot.prb_ok(max + 1));
}

fun expected_event(
    underlying: u32,
    fees: vector<u64>,
    bands: vector<u64>,
): ExpectedUnderlyingFeesUpdated {
    ExpectedUnderlyingFeesUpdated {
        propbook_underlying_id: underlying,
        fees,
        fee_bands: bands,
        onchain_timestamp_ms: EVENT_TIMESTAMP_MS,
    }
}

// === Reads with and without a schedule ===

/// A fresh config starts at the current version, past the version gate, so the setter
/// runs at genesis.
#[test]
fun a_fresh_config_accepts_a_schedule() {
    let (scenario, admin_cap, mut config, clock) = new_shared_config();
    set_own(&mut config, &admin_cap, &clock);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), OWN_RATE);
    finish(scenario, admin_cap, config, clock);
}

#[test]
fun the_scheduled_underlying_takes_its_own_rate_and_others_the_global() {
    let (scenario, admin_cap, mut config, clock) = new_shared_config();
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), GLOBAL_RATE);
    set_own(&mut config, &admin_cap, &clock);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), OWN_RATE);
    assert_eq!(config.fee_incentive_subsidy_rate_for(UNSCHEDULED), GLOBAL_RATE);
    // The global setter keeps moving only the underlyings without a schedule.
    config.set_fee_incentive_subsidy_rate(&admin_cap, GLOBAL_RATE_RAISED, &clock);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), OWN_RATE);
    assert_eq!(config.fee_incentive_subsidy_rate_for(UNSCHEDULED), GLOBAL_RATE_RAISED);
    finish(scenario, admin_cap, config, clock);
}

#[test]
fun a_new_market_snapshot_takes_its_underlying_s_terms_and_band() {
    let (scenario, admin_cap, mut config, clock) = new_shared_config();
    set_own(&mut config, &admin_cap, &clock);

    let own = config.se_for(SCHEDULED);
    assert_snapshot_terms(&own, OWN_BASE_FEE, OWN_MIN_FEE, OWN_WINDOW_MS, OWN_MULTIPLIER);
    assert_snapshot_band(&own, OWN_MIN_ENTRY, OWN_MAX_ENTRY);

    // The other underlying copies the template, which the schedule left as it was.
    let template = config.se_for(UNSCHEDULED);
    let tpl = config.se_tpl();
    assert_eq!(template.base_fee(), TEMPLATE_BASE_FEE);
    assert_snapshot_terms(&template, tpl.base_fee(), tpl.min_fee(), tpl.efw_ms(), tpl.efm_ml());
    assert_eq!(tpl.base_fee(), TEMPLATE_BASE_FEE);
    destroy(own);
    destroy(template);
    finish(scenario, admin_cap, config, clock);
}

/// The scheduled underlying copies its own bands, the other the template's.
#[test]
fun own_fee_bands_replace_the_template_s() {
    let (mut scenario, admin_cap, mut config, clock) = new_shared_config();
    config.set_template_fee_bands(&admin_cap, vector[ZERO_PRICE, ONE_DOLLAR, TWO_X], &clock);
    set_own(&mut config, &admin_cap, &clock);
    assert_eq!(mult_at(&config, &mut scenario, SCHEDULED, FORTY_CENTS), ONE_X);
    assert_eq!(mult_at(&config, &mut scenario, SCHEDULED, FIFTY_CENTS), THREE_X);
    assert_eq!(mult_at(&config, &mut scenario, UNSCHEDULED, FORTY_CENTS), TWO_X);
    assert_eq!(mult_at(&config, &mut scenario, UNSCHEDULED, FIFTY_CENTS), TWO_X);
    finish(scenario, admin_cap, config, clock);
}

/// Empty own bands mean no bands, not the template's.
#[test]
fun empty_own_bands_charge_every_price_one_x() {
    let (mut scenario, admin_cap, mut config, clock) = new_shared_config();
    config.set_template_fee_bands(&admin_cap, vector[ZERO_PRICE, ONE_DOLLAR, TWO_X], &clock);
    set(&mut config, &admin_cap, SCHEDULED, own_fees(), vector[], &clock);
    assert_eq!(mult_at(&config, &mut scenario, SCHEDULED, FIFTY_CENTS), ONE_X);
    assert_eq!(mult_at(&config, &mut scenario, UNSCHEDULED, FIFTY_CENTS), TWO_X);
    finish(scenario, admin_cap, config, clock);
}

// === Replace and remove ===

#[test]
fun setting_again_replaces_the_whole_schedule() {
    let (mut scenario, admin_cap, mut config, clock) = new_shared_config();
    set_own(&mut config, &admin_cap, &clock);
    let mut replacement = own_fees_with(0, NEW_BASE_FEE);
    *replacement.borrow_mut(4) = NEW_RATE;
    let new_bands = vector[FORTY_CENTS, FIFTY_CENTS, TWO_X];
    set(&mut config, &admin_cap, SCHEDULED, replacement, new_bands, &clock);

    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), NEW_RATE);
    let snapshot = config.se_for(SCHEDULED);
    assert_eq!(snapshot.base_fee(), NEW_BASE_FEE);
    destroy(snapshot);
    assert_eq!(mult_at(&config, &mut scenario, SCHEDULED, FORTY_CENTS), TWO_X);
    assert_eq!(mult_at(&config, &mut scenario, SCHEDULED, FIFTY_CENTS), ONE_X);

    let events = event::events_by_type<config_events::UnderlyingFeesUpdated>();
    assert_eq!(events.length(), TWO_EVENTS);
    assert_eq!(
        bcs::to_bytes(&events[0]),
        bcs::to_bytes(&expected_event(SCHEDULED, own_fees(), own_bands())),
    );
    assert_eq!(
        bcs::to_bytes(&events[1]),
        bcs::to_bytes(&expected_event(SCHEDULED, replacement, new_bands)),
    );
    finish(scenario, admin_cap, config, clock);
}

/// Removal puts the underlying back on the global rate, the template's terms and
/// band, and the template's bands, and reports the removal with empty vectors.
#[test]
fun removing_restores_the_global_rate_and_the_template() {
    let (mut scenario, admin_cap, mut config, clock) = new_shared_config();
    config.set_template_fee_bands(&admin_cap, vector[ZERO_PRICE, ONE_DOLLAR, TWO_X], &clock);
    set_own(&mut config, &admin_cap, &clock);
    config.remove_underlying_fees(&admin_cap, SCHEDULED, &clock);

    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), GLOBAL_RATE);
    let snapshot = config.se_for(SCHEDULED);
    assert_eq!(snapshot.base_fee(), TEMPLATE_BASE_FEE);
    // The template's band admits a price below the removed schedule's floor.
    assert!(snapshot.prb_ok(OWN_MIN_ENTRY - 1));
    destroy(snapshot);
    assert_eq!(mult_at(&config, &mut scenario, SCHEDULED, FIFTY_CENTS), TWO_X);

    let events = event::events_by_type<config_events::UnderlyingFeesUpdated>();
    assert_eq!(events.length(), TWO_EVENTS);
    assert_eq!(
        bcs::to_bytes(&events[1]),
        bcs::to_bytes(&expected_event(SCHEDULED, vector[], vector[])),
    );
    finish(scenario, admin_cap, config, clock);
}

/// Removing a schedule that is not there changes nothing and emits nothing.
#[test]
fun removing_without_a_schedule_emits_nothing() {
    let (scenario, admin_cap, mut config, clock) = new_shared_config();
    set_own(&mut config, &admin_cap, &clock);
    config.remove_underlying_fees(&admin_cap, UNSCHEDULED, &clock);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), OWN_RATE);
    let events = event::events_by_type<config_events::UnderlyingFeesUpdated>();
    assert_eq!(events.length(), ONE_EVENT);
    finish(scenario, admin_cap, config, clock);
}

// === Version gate and freeze ===

#[test, expected_failure(abort_code = protocol_config::EUnderlyingFeesCutoverNotReached)]
fun setting_before_the_watermark_reaches_version_6_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    config.set_version_watermark_for_testing(PREVIOUS_VERSION);
    set_own(&mut config, &admin_cap, &clock);
    abort 999
}

/// Removal needs no gate: before the watermark reaches version 6 no schedule can
/// exist, so there is nothing to remove.
#[test]
fun removing_before_the_watermark_reaches_version_6_is_a_no_op() {
    let (scenario, admin_cap, mut config, clock) = new_shared_config();
    config.set_version_watermark_for_testing(PREVIOUS_VERSION);
    config.remove_underlying_fees(&admin_cap, SCHEDULED, &clock);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), GLOBAL_RATE);
    assert_eq!(event::events_by_type<config_events::UnderlyingFeesUpdated>().length(), 0);
    finish(scenario, admin_cap, config, clock);
}

#[test, expected_failure(abort_code = protocol_config::EProtocolFrozen)]
fun setting_while_frozen_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    config.set_frozen(&admin_cap, true);
    set_own(&mut config, &admin_cap, &clock);
    abort 999
}

#[test, expected_failure(abort_code = protocol_config::EProtocolFrozen)]
fun removing_while_frozen_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set_own(&mut config, &admin_cap, &clock);
    config.set_frozen(&admin_cap, true);
    config.remove_underlying_fees(&admin_cap, SCHEDULED, &clock);
    abort 999
}

// === Validation envelope ===

/// Every reachable edge of every term, in two schedules: the lower edges with the
/// upper ones of the other terms, then the reverse. The entry band's edges are its
/// widest band and its highest one-unit band.
#[test]
fun the_setter_accepts_its_envelope_edges() {
    let (scenario, admin_cap, mut config, clock) = new_shared_config();
    set(
        &mut config,
        &admin_cap,
        SCHEDULED,
        vector[
            MIN_BASE_FEE,
            MAX_MIN_FEE,
            MIN_WINDOW_MS,
            MAX_MULTIPLIER,
            MAX_RATE,
            MIN_MIN_ENTRY,
            MAX_ENTRY_BOUND,
        ],
        vector[],
        &clock,
    );
    let snapshot = config.se_for(SCHEDULED);
    assert_snapshot_terms(&snapshot, MIN_BASE_FEE, MAX_MIN_FEE, MIN_WINDOW_MS, MAX_MULTIPLIER);
    assert!(snapshot.prb_ok(MIN_MIN_ENTRY));
    assert!(snapshot.prb_ok(MAX_ENTRY_BOUND));
    destroy(snapshot);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), MAX_RATE);

    set(
        &mut config,
        &admin_cap,
        SCHEDULED,
        vector[
            MAX_BASE_FEE,
            MIN_MIN_FEE,
            MAX_WINDOW_MS,
            MIN_MULTIPLIER,
            MIN_RATE,
            HIGHEST_MIN_ENTRY,
            MAX_ENTRY_BOUND,
        ],
        vector[],
        &clock,
    );
    let snapshot = config.se_for(SCHEDULED);
    assert_snapshot_terms(&snapshot, MAX_BASE_FEE, MIN_MIN_FEE, MAX_WINDOW_MS, MIN_MULTIPLIER);
    assert_snapshot_band(&snapshot, HIGHEST_MIN_ENTRY, MAX_ENTRY_BOUND);
    destroy(snapshot);
    assert_eq!(config.fee_incentive_subsidy_rate_for(SCHEDULED), MIN_RATE);
    finish(scenario, admin_cap, config, clock);
}

#[test, expected_failure(abort_code = config_constants::EInvalidBaseFee)]
fun a_zero_base_fee_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(0, MIN_BASE_FEE - 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidBaseFee)]
fun a_base_fee_above_one_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(0, MAX_BASE_FEE + 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidMinFee)]
fun a_min_fee_above_one_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(1, MAX_MIN_FEE + 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidExpiryFeeWindowMs)]
fun a_window_below_one_minute_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(2, MIN_WINDOW_MS - 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidExpiryFeeWindowMs)]
fun a_window_above_one_year_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(2, MAX_WINDOW_MS + 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidExpiryFeeMaxMultiplier)]
fun a_multiplier_below_one_x_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(3, MIN_MULTIPLIER - 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidExpiryFeeMaxMultiplier)]
fun a_multiplier_above_ten_x_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(3, MAX_MULTIPLIER + 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidFeeIncentiveSubsidyRate)]
fun a_rate_above_half_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(4, MAX_RATE + 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidMinEntryProbability)]
fun a_min_entry_below_one_cent_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(5, MIN_MIN_ENTRY - 1), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidMinEntryProbability)]
fun a_min_entry_of_one_dollar_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(5, ONE_DOLLAR), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidMaxEntryProbability)]
fun a_max_entry_of_one_dollar_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(6, ONE_DOLLAR), vector[], &clock);
    abort 999
}

/// The band is checked as a pair, so a min equal to the max aborts even though
/// each bound is inside its envelope.
#[test, expected_failure(abort_code = strike_exposure_config::EInvalidEntryProbabilityBound)]
fun an_empty_entry_band_aborts() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees_with(6, OWN_MIN_ENTRY), vector[], &clock);
    abort 999
}

#[test, expected_failure(abort_code = config_constants::EInvalidFeeBands)]
fun invalid_fee_bands_abort() {
    let (_scenario, admin_cap, mut config, clock) = new_shared_config();
    set(&mut config, &admin_cap, SCHEDULED, own_fees(), vector[FIFTY_CENTS, SIXTY_CENTS], &clock);
    abort 999
}
