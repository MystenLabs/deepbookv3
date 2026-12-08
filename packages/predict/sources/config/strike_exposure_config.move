// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Stored strike-exposure policy config.
///
/// ProtocolConfig owns the current global template. Each StrikeExposure stores a
/// snapshot initialized from that template, with its underlying's own fee terms and
/// entry band when it has a fee schedule, so later admin updates do not reprice
/// active markets. Fee policy lives here because fees consume prices but are not
/// themselves contract probability.
module deepbook_predict::strike_exposure_config;

use deepbook_predict::{config_constants, pricing::RangePrice};
use deepbook_predict_math::math as pmath;
use fixed_math::math;

#[test_only]
const EEntryProbabilityOutOfBounds: u64 = 0;
const EInvalidEntryProbabilityBound: u64 = 1;
const EInvalidFeeProbability: u64 = 2;
#[test_only]
const EPremiumBelowMinimum: u64 = 3;

/// Expiry-local exposure and fee policy expressed in Predict's 1e9 fixed-point scale.
public struct StrikeExposureConfig has store {
    /// Fraction of the disjoint-book backing gap reserved for early exits.
    /// A value of 1.0 reserves the full gap.
    backing_buffer_lambda: u64,
    /// Base fee multiplier for Bernoulli scaling.
    /// Effective base fee = base_fee * sqrt(price * (1 - price)).
    base_fee: u64,
    /// Minimum per-unit fee floor; live trade fees never go below this value.
    min_fee: u64,
    /// Minimum raw entry probability allowed for mint admission.
    min_entry_probability: u64,
    /// Maximum raw entry probability allowed for mint admission.
    max_entry_probability: u64,
    /// Window before expiry over which trade fees ramp up.
    expiry_fee_window_ms: u64,
    /// Fee multiplier reached at expiry, in FLOAT_SCALING; 1x disables the ramp.
    expiry_fee_max_multiplier: u64,
    /// Maximum marginal rate of the path-independent inventory-impact curve, in
    /// FLOAT_SCALING. `0` disables both charges and rebates.
    inventory_impact_max_rate: u64,
}

// === Public-Package Functions ===

/// backing_buffer_lambda
public(package) fun bb_lam(config: &StrikeExposureConfig): u64 {
    config.backing_buffer_lambda
}

public(package) fun base_fee(config: &StrikeExposureConfig): u64 {
    config.base_fee
}

public(package) fun min_fee(config: &StrikeExposureConfig): u64 {
    config.min_fee
}

/// min_entry_probability
public(package) fun mn_prb(config: &StrikeExposureConfig): u64 {
    config.min_entry_probability
}

/// max_entry_probability
public(package) fun mx_prb(config: &StrikeExposureConfig): u64 {
    config.max_entry_probability
}

/// expiry_fee_window_ms
public(package) fun efw_ms(config: &StrikeExposureConfig): u64 {
    config.expiry_fee_window_ms
}

/// expiry_fee_max_multiplier
public(package) fun efm_ml(config: &StrikeExposureConfig): u64 {
    config.expiry_fee_max_multiplier
}

/// inventory_impact_max_rate
public(package) fun iim_rt(config: &StrikeExposureConfig): u64 {
    config.inventory_impact_max_rate
}

/// trading_fee
///
/// Charge each finite boundary independently, including its floor and rounding.
/// Infinite boundaries contribute no fee; a finite tail still pays the floor.
public(package) fun tr_fee(
    config: &StrikeExposureConfig,
    expiry_ms: u64,
    price: &RangePrice,
    quantity: u64,
    timestamp_ms: u64,
): u64 {
    let lower_fee = price
        .lower_up()
        .map!(|p| config.leg_fee(expiry_ms, p, quantity, timestamp_ms))
        .get_with_default(0);
    let higher_fee = price
        .higher_up()
        .map!(|p| config.leg_fee(expiry_ms, p, quantity, timestamp_ms))
        .get_with_default(0);
    lower_fee + higher_fee
}

/// entry_probability_ok
///
/// Non-aborting policy half of `assert_mint_probability_policy`: whether
/// `entry_probability` lies inside the inclusive entry band. The assert calls
/// this, so the rule lives in one place.
public(package) fun prb_ok(config: &StrikeExposureConfig, entry_probability: u64): bool {
    entry_probability >= config.min_entry_probability
        && entry_probability <= config.max_entry_probability
}

/// range_entry_probability_ok
///
/// Non-aborting policy half of `assert_range_mint_probability_policy`: the
/// entry band applied to the actual lower-ABOVE and upper-BELOW legs and to
/// their combined range. An infinite boundary has no leg to check.
public(package) fun rng_ok(config: &StrikeExposureConfig, price: &RangePrice): bool {
    price.lower_up().map!(|p| config.prb_ok(p)).get_with_default(true)
        && price
            .higher_up()
            .map!(|p| config.prb_ok(math::float_scaling!() - p))
            .get_with_default(true)
        && config.prb_ok(price.probability())
}

/// Apply entry policy to the actual lower-ABOVE and upper-BELOW legs and to
/// their combined range. This is mint-only; tail positions remain closable.
#[test_only]
public(package) fun assert_range_mint_probability_policy(
    config: &StrikeExposureConfig,
    price: &RangePrice,
) {
    assert!(config.rng_ok(price), EEntryProbabilityOutOfBounds);
}

/// Assert entry-probability policy without deriving quantity-dependent mint
/// terms. Budget-bias sizing runs this before searching so a policy-invalid
/// request aborts with its domain code in the same order the mint admission
/// itself would report it.
#[test_only]
public(package) fun assert_mint_probability_policy(
    config: &StrikeExposureConfig,
    entry_probability: u64,
) {
    assert!(config.prb_ok(entry_probability), EEntryProbabilityOutOfBounds);
}

/// Assert entry-probability and premium policy; return the premium. The holder
/// pays the contract's full entry value, so no gross distinction remains.
#[test_only]
public(package) fun assert_mint_admission(
    config: &StrikeExposureConfig,
    entry_probability: u64,
    quantity: u64,
): u64 {
    config.assert_mint_probability_policy(entry_probability);

    let premium = math::mul_down(entry_probability, quantity);
    assert!(premium >= deepbook_predict::constants::min_premium!(), EPremiumBelowMinimum);
    premium
}

/// check_entry_band
///
/// Assert an entry band an admin sets in one call: each bound within its template
/// setter's envelope, and the band non-empty.
public(package) fun ck_ent(min_entry_probability: u64, max_entry_probability: u64) {
    config_constants::ck_mnp(min_entry_probability);
    config_constants::ck_mxp(max_entry_probability);
    assert!(min_entry_probability < max_entry_probability, EInvalidEntryProbabilityBound);
}

public(package) fun new(): StrikeExposureConfig {
    StrikeExposureConfig {
        backing_buffer_lambda: config_constants::default_backing_buffer_lambda!(),
        base_fee: config_constants::default_base_fee!(),
        min_fee: config_constants::default_min_fee!(),
        min_entry_probability: config_constants::default_min_entry_probability!(),
        max_entry_probability: config_constants::default_max_entry_probability!(),
        expiry_fee_window_ms: config_constants::default_expiry_fee_window_ms!(),
        expiry_fee_max_multiplier: config_constants::default_expiry_fee_max_multiplier!(),
        inventory_impact_max_rate: config_constants::default_inventory_impact_max_rate!(),
    }
}

/// Snapshot a strike-exposure config into an independent live copy.
public(package) fun snapshot(config: &StrikeExposureConfig): StrikeExposureConfig {
    StrikeExposureConfig {
        backing_buffer_lambda: config.backing_buffer_lambda,
        base_fee: config.base_fee,
        min_fee: config.min_fee,
        min_entry_probability: config.min_entry_probability,
        max_entry_probability: config.max_entry_probability,
        expiry_fee_window_ms: config.expiry_fee_window_ms,
        expiry_fee_max_multiplier: config.expiry_fee_max_multiplier,
        inventory_impact_max_rate: config.inventory_impact_max_rate,
    }
}

/// set_backing_buffer_lambda
public(package) fun st_lam(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_lam(value);
    config.backing_buffer_lambda = value;
}

/// set_base_fee
public(package) fun st_bas(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_bas(value);
    config.base_fee = value;
}

/// set_min_fee
public(package) fun st_mfe(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_mfe(value);
    config.min_fee = value;
}

/// set_min_entry_probability
public(package) fun st_mnp(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_mnp(value);
    assert!(value < config.max_entry_probability, EInvalidEntryProbabilityBound);
    config.min_entry_probability = value;
}

/// set_max_entry_probability
public(package) fun st_mxp(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_mxp(value);
    assert!(value > config.min_entry_probability, EInvalidEntryProbabilityBound);
    config.max_entry_probability = value;
}

/// Narrow a new market's snapshot to the overlap of its entry band and
/// `[min_entry_probability, max_entry_probability]`, and return the resulting
/// `(min, max)` for the creation event. Each side keeps the tighter value, so a
/// market can never be looser than the band it copied (its underlying's own, or the
/// template's), and the band stays inside the setters' validated envelope. Aborts
/// when the overlap is empty.
public(package) fun narrow(
    config: &mut StrikeExposureConfig,
    min_entry_probability: u64,
    max_entry_probability: u64,
): (u64, u64) {
    let min = min_entry_probability.max(config.min_entry_probability);
    let max = max_entry_probability.min(config.max_entry_probability);
    assert!(min < max, EInvalidEntryProbabilityBound);
    config.min_entry_probability = min;
    config.max_entry_probability = max;
    (min, max)
}

/// set_expiry_fee_window_ms
public(package) fun st_win(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_win(value);
    config.expiry_fee_window_ms = value;
}

/// set_expiry_fee_max_multiplier
public(package) fun st_mul(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_mul(value);
    config.expiry_fee_max_multiplier = value;
}

/// set_inventory_impact_max_rate
public(package) fun st_imp(config: &mut StrikeExposureConfig, value: u64) {
    config_constants::ck_imp(value);
    config.inventory_impact_max_rate = value;
}

/// set_underlying_fee_terms
///
/// Overwrite a creation snapshot's fee terms and entry band with an underlying's
/// own, laid out as `protocol_config::UnderlyingFeesKey` documents. The admin setter
/// already bounded every value, so a market's creation never aborts on them.
public(package) fun st_tms(config: &mut StrikeExposureConfig, terms: &vector<u64>) {
    config.base_fee = terms[0];
    config.min_fee = terms[1];
    config.expiry_fee_window_ms = terms[2];
    config.expiry_fee_max_multiplier = terms[3];
    config.min_entry_probability = terms[5];
    config.max_entry_probability = terms[6];
}

/// Return one finite boundary's fee, rounding down so the trader keeps sub-unit dust:
/// `deepbook_predict_math::math::leg_fee` over this config's Bernoulli fee curve, minimum
/// fee, and expiry ramp.
///
/// Precondition: `timestamp_ms < expiry_ms`; callers must enforce pre-expiry
/// liveness before this helper derives `expiry_ms - timestamp_ms`.
fun leg_fee(
    config: &StrikeExposureConfig,
    expiry_ms: u64,
    probability: u64,
    quantity: u64,
    timestamp_ms: u64,
): u64 {
    // RangePrice fields are private to pricing; its digital probabilities are clamped to [0, 1].
    assert!(probability <= math::float_scaling!(), EInvalidFeeProbability);
    pmath::leg_fee(
        config.base_fee,
        config.min_fee,
        config.expiry_fee_window_ms,
        config.expiry_fee_max_multiplier,
        probability,
        quantity,
        expiry_ms - timestamp_ms,
    )
}
