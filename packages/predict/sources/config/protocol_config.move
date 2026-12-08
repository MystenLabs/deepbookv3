// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Protocol-wide configuration and flow gates for Predict.
///
/// This shared object owns the admin-tunable config structs, the fee-incentive
/// subsidy, live-target, and lifetime-cap rates, the fee-band template, per-underlying fee
/// schedules, the trading pause gate, the
/// protocol-wide emergency freeze, the version watermark (reaching
/// `constants::cutover_version!()` is also the delayed-execution cutover), the allowlists of
/// operators that may finish an LP flush and of the order-flow companion witness
/// types that may drive the order-flow primitives, and the full-pool valuation in-flight
/// state (flag + flush ordinal, held across the transactions a flush spans;
/// keeper/config flows gate on it, trading flows read it only to discard stale
/// stamps lazily). Flow modules decide which gates apply before they mutate expiry,
/// oracle, pool, or account state.
module deepbook_predict::protocol_config;

use deepbook_predict::{
    admin::AdminCap,
    config_constants,
    config_events,
    constants,
    ewma_config::{Self, EwmaConfig},
    pricing_config::{Self, PricingConfig},
    strike_exposure_config::{Self, StrikeExposureConfig}
};
use std::type_name;
use sui::{clock::Clock, dynamic_field as df, vec_set::{Self, VecSet}};

use fun df::add as UID.add;
use fun df::borrow as UID.borrow;
use fun df::borrow_mut as UID.borrow_mut;
use fun df::exists as UID.exists_;
use fun df::remove as UID.remove;

const ETradingPaused: u64 = 0;
const EValuationInProgress: u64 = 1;
const EValuationNotInProgress: u64 = 2;
const EPackageVersionDisabled: u64 = 3;
const EVersionWatermarkNotAdvanced: u64 = 4;
const EProtocolFrozen: u64 = 5;
const ESnapshotInProgress: u64 = 6;
#[test_only]
const ETradeWindowClosed: u64 = 7;
const EFlushOperatorAlreadyAdded: u64 = 10;
const EFlushOperatorNotFound: u64 = 11;
const ENotFlushOperator: u64 = 12;
const ECutoverNotReached: u64 = 13;
const EEwmaRetired: u64 = 14;
const EOrderFlowNotAllowed: u64 = 15;
const EBuilderFeeCutoverNotReached: u64 = 16;
const ESettledRedeemRetired: u64 = 17;
const EUnderlyingFeesCutoverNotReached: u64 = 18;

/// Shared protocol policy and config state.
public struct ProtocolConfig has key {
    id: UID,
    pricing_config: PricingConfig,
    /// Merged protocol + insurance reserve share of materialized terminal profit,
    /// in FLOAT_SCALING. The complement accrues to LPs.
    protocol_reserve_profit_share: u64,
    /// Portion of a referred mint's trader-paid trading fee and congestion
    /// surcharge routed to the referrer, in FLOAT_SCALING.
    referral_fee_rate: u64,
    /// Fee charged on an executed PLP supply fill, in FLOAT_SCALING, deducted from
    /// the USDC taken in before shares are priced. Ships at zero — a deposit
    /// dilutes the pool's risk per dollar rather than concentrating it, so it is
    /// not taxed; the knob exists to keep that reversible.
    plp_supply_fee_rate: u64,
    /// Fee charged on an executed PLP withdraw fill, in FLOAT_SCALING, withheld
    /// from the marked payout. Retained by the pool, so it accrues to the holders
    /// who stay. Both rates are read once per flush into the frozen mark, so every
    /// fill in one flush is charged the same pair.
    plp_withdraw_fee_rate: u64,
    /// Frozen-mark attempts a queued LP supply/withdraw request gets before the
    /// protocol cancels and refunds it. `1` (the default) is fill-or-kill; above
    /// that a missing request rests at the queue head and stops that queue for the
    /// flush, so this is an LP-queue liveness knob (RP-12).
    lp_request_limit_flush_attempts: u64,
    /// Ceiling on LP-attributable pool value that queued supplies may raise the pool
    /// to, enforced at the flush against the frozen mark. Defaults to 500,000 USDC
    /// (RP-23).
    max_lp_pool_value: u64,
    /// Hard staleness bound: `finish_flush` refuses to complete a flush in flight
    /// longer than this, so no LP request fills at a mark older than the window;
    /// past it the operator starts a fresh flush (which discards the stale one).
    /// A stalled flush blocks only LP queue fills and the flush-set markets'
    /// settlement — trading continues — so this also bounds LP-fill latency and is
    /// tuned alongside flush cadence (RP-29).
    max_valuation_window_ms: u64,
    /// Window before a market's expiry in which live quotes, mints, and live
    /// redeems abort. Read live at trade time rather than snapshotted per market,
    /// so it can be widened on markets already trading. `0` disables.
    no_trade_window_ms: u64,
    strike_exposure_template_config: StrikeExposureConfig,
    ewma_config: EwmaConfig,
    /// Minimum package version permitted to run version-gated flows. Monotonic;
    /// `bump_version_watermark` advances it to the running `current_version!()`,
    /// retiring older versions. A running version below this floor is dead
    /// (`chk_version`). `current_version!()` stays the upgrade-required code
    /// constant; this is the runtime floor.
    version_watermark: u64,
    /// Blocks new risk creation while true.
    trading_paused: bool,
    /// Emergency hard stop. While true, `chk_version` aborts, halting every
    /// version-gated flow (mint, redeem, settlement, valuation, LP supply/withdraw,
    /// admin config) — the same blast radius as a version-disable, but reversible
    /// without a package upgrade. Force-on via `PauseCap`; cleared by `AdminCap`.
    /// Account-package custody withdrawals and builder-fee claims are ungated and
    /// stay available (already-earned funds).
    frozen: bool,
    /// True for the whole duration of a full-pool valuation, across every
    /// transaction it spans. Keeper cash flows, market lifecycle, and config
    /// mutations gate on it; trading flows do NOT — they read it (with
    /// `flush_seq`) only to discard a stale valuation stamp lazily; a pending
    /// market's snapshot state is captured, never recorded per trade (see `plp`).
    valuation_in_progress: bool,
    /// True ONLY while the atomic snapshot stage is open — set by `op_snp`
    /// at `start_pool_valuation` and cleared by `en_snp` at
    /// `seal_valuation_snapshot`. Both live in one PTB (the `SnapshotStage` hot
    /// potato forces it), so this can never be observed across transactions: it
    /// blocks only a trade the keeper composes INTO its own snapshot PTB, where a
    /// mid-stamp cash move would skew the figures the seal freezes. The resumable
    /// valuation stage after the seal leaves it false, so trading stays live.
    snapshot_in_progress: bool,
    /// Monotonic flush ordinal, bumped by `begin_val`. A market's valuation
    /// stamp names the flush that made it; a stamp whose ordinal is not the
    /// current one — or held while no valuation is in flight — is stale and is
    /// lazily discarded by the next trade, so aborting a flush never has to visit
    /// its stamped markets.
    flush_seq: u64,
}

/// Dynamic-field key on `ProtocolConfig` for the `VecSet<address>` of keepers
/// that package versions before 5 allowed to call
/// `expiry_market::redeem_settled_permissionless`. Retired with that entrypoint:
/// nothing reads or writes the set, and a set left by an earlier version stays
/// in place.
public struct SettledRedeemKeepersKey() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for the admin-set `u64` fee-incentive
/// subsidy rate. The rate became admin-tunable after deploy, so it lives off the
/// struct layout; an absent field reads as
/// `config_constants::default_fee_incentive_subsidy_rate`, the fixed rate earlier
/// package versions charged, so no migration step is needed. An underlying with its own
/// fee schedule uses that schedule's rate instead (`fee_incentive_subsidy_rate_for`).
public struct FeeIncentiveSubsidyRateKey() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for the admin-set `u64` fee-incentive live
/// target rate, stored off the struct layout for the same reason. An absent field
/// reads as `config_constants::default_fee_incentive_live_target_rate`, the fixed
/// share earlier package versions used.
public struct FeeIncentiveLiveTargetRateKey() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for the admin-set `u64` fee-incentive
/// lifetime cap rate template, stored off the struct layout for the same reason. An
/// absent field reads as `config_constants::default_fee_incentive_lifetime_cap_rate`,
/// the fixed share earlier package versions used.
public struct FeeIncentiveLifetimeCapRateKey() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for the `VecSet<address>` of flush
/// operators allowed to call `plp::finish_flush`. An absent field is an empty set,
/// which rejects every caller.
public struct FlushOperatorsKey() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` whose presence allowlists the witness
/// type `W` for Predict's order-flow primitives. Holds `true`; an absent field
/// refuses `W`.
public struct OrderFlowKey<phantom W>() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for the admin-set `u64` builder fee cap,
/// stored off the struct layout because it was added after deploy. An absent field
/// reads as `config_constants::default_builder_fee_cap`.
public struct BuilderFeeCapKey() has copy, drop, store;

/// Dynamic-field key for the admin-set fee-band template on `ProtocolConfig`, and
/// for the copy each expiry market takes at creation on its own UID: a flat
/// `vector<u64>` of `[low, high, multiplier]` triples (see
/// `config_constants::chk_bands`). An absent field charges every price 1x.
public struct FeeBandsKey() has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for one Propbook underlying's own fee
/// terms, a `vector<u64>` of `[base_fee, min_fee, expiry_fee_window_ms,
/// expiry_fee_max_multiplier, fee_incentive_subsidy_rate, min_entry_probability,
/// max_entry_probability]`. A market created on that underlying snapshots the fee
/// terms and the entry band in place of the template's, and its mints use the subsidy
/// rate in place of the global one. An absent field means the template's terms and
/// the global subsidy rate. The layout is append-only: a later version adds a term at
/// the end and reads it only from a vector long enough to hold it.
public struct UnderlyingFeesKey(u32) has copy, drop, store;

/// Dynamic-field key on `ProtocolConfig` for one Propbook underlying's own fee bands,
/// in the `set_template_fee_bands` layout and possibly empty. Present exactly when
/// `UnderlyingFeesKey` is, and copied onto new markets in place of the template's.
public struct UnderlyingFeeBandsKey(u32) has copy, drop, store;

// === Public Functions ===

/// Return the protocol config object ID for external discovery and PTB construction.
public fun id(config: &ProtocolConfig): ID {
    config.id.to_inner()
}

/// Return the global trading-pause state for SDK and devInspect reads.
public fun trading_paused(config: &ProtocolConfig): bool {
    config.trading_paused
}

/// Return the global protocol-freeze state for SDK and devInspect reads.
public fun frozen(config: &ProtocolConfig): bool {
    config.frozen
}

/// Return whether a full-pool valuation is in flight, for SDK and devInspect
/// reads. The flush spans transactions, so "in flight" is an observable state: a
/// keeper reads it to notice a flush it must finish or discard, and an integrator
/// reads it to explain a gated keeper/config transaction. Trading is not gated on
/// it.
public fun valuation_in_progress(config: &ProtocolConfig): bool {
    config.valuation_in_progress
}

/// Return the live referral fee rate for SDK and devInspect reads.
public fun referral_fee_rate(config: &ProtocolConfig): u64 {
    config.referral_fee_rate
}

/// Return the global fee-incentive subsidy rate: the fraction of each mint's trading
/// fee paid from the market's sponsor-funded fee-incentive balance, in FLOAT_SCALING,
/// on underlyings without their own fee schedule. `public` for SDK and devInspect
/// reads. A market's mints use `fee_incentive_subsidy_rate_for`, which also covers an
/// underlying's own rate.
public fun fee_incentive_subsidy_rate(config: &ProtocolConfig): u64 {
    config.u64_or(
        FeeIncentiveSubsidyRateKey(),
        config_constants::default_fee_incentive_subsidy_rate!(),
    )
}

/// The fee-incentive subsidy rate mints on `propbook_underlying_id` use: its own
/// when it has a fee schedule, otherwise the global rate. For PTB and devInspect
/// quotes of a market's subsidy.
public fun fee_incentive_subsidy_rate_for(
    config: &ProtocolConfig,
    propbook_underlying_id: u32,
): u64 {
    let key = UnderlyingFeesKey(propbook_underlying_id);
    if (config.id.exists_(key)) {
        let fees: &vector<u64> = config.id.borrow(key);
        fees[4]
    } else config.fee_incentive_subsidy_rate()
}

/// Return the builder fee cap: the most a trade's builder fee can charge per
/// contract, in FLOAT_SCALING of a contract's $1 payout. Admission charges a
/// trade's named fee capped at this value. `public` for SDK and devInspect reads,
/// so an app can show the fee a trade will actually pay.
public fun builder_fee_cap(config: &ProtocolConfig): u64 {
    config.u64_or(BuilderFeeCapKey(), config_constants::default_builder_fee_cap!())
}

/// Return the live fee-incentive target rate: the share of an expiry's allocation
/// cap each live rebalance tops its sponsor-funded balance up to, in FLOAT_SCALING.
/// `public` for SDK and devInspect reads, so a client can tell how much a market
/// can hold before reading its balance.
public fun fee_incentive_live_target_rate(config: &ProtocolConfig): u64 {
    config.u64_or(
        FeeIncentiveLiveTargetRateKey(),
        config_constants::default_fee_incentive_live_target_rate!(),
    )
}

/// Return the fee-incentive lifetime cap rate that newly created expiry markets
/// snapshot: the share of an expiry's allocation cap it may receive in
/// sponsor-funded incentives over its life, in FLOAT_SCALING. `public` for SDK and
/// devInspect reads.
public fun fee_incentive_lifetime_cap_rate(config: &ProtocolConfig): u64 {
    config.u64_or(
        FeeIncentiveLifetimeCapRateKey(),
        config_constants::default_fee_incentive_lifetime_cap_rate!(),
    )
}

/// Window before expiry in which live quotes, mints, and live redeems abort.
/// `public` for SDK and devInspect reads: a client that cannot see this value
/// can only learn the window closed by decoding `ETradeWindowClosed` from a
/// failed quote.
public fun no_trade_window_ms(config: &ProtocolConfig): u64 {
    config.no_trade_window_ms
}

/// Whether `operator` may call `plp::finish_flush`. For SDK, keeper, and
/// devInspect reads; `finish_flush` gates through `chk_op`.
public fun is_flush_operator(config: &ProtocolConfig, operator: address): bool {
    let key = FlushOperatorsKey();
    if (!config.id.exists_(key)) return false;
    let operators: &VecSet<address> = config.id.borrow(key);
    operators.contains(&operator)
}

/// Whether the witness type `W` may drive Predict's order-flow primitives
/// (admission, commit, and fill). For SDK, keeper, and devInspect reads and the
/// companion's setup checks; the primitives gate through `ck_flw`.
public fun is_order_flow<W: drop>(config: &ProtocolConfig): bool {
    config.id.exists_(OrderFlowKey<W>())
}

/// Return the runtime version floor. For SDK, keeper, and devInspect reads: the
/// delayed-execution cutover is reached once it is at least 4
/// (`constants::cutover_version!()`).
public fun version_watermark(config: &ProtocolConfig): u64 {
    config.version_watermark
}

/// Set the base fee multiplier snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`).
public fun set_template_base_fee(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    fee: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_bas(fee);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Replace the fee-band template snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`):
/// flat `[low, high, multiplier]` triples, in FLOAT_SCALING. A trade whose
/// contract price is in `[low, high)` pays its trading fee times the multiplier.
/// Empty clears the template. Markets already created keep their copy.
public fun set_template_fee_bands(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    bands: vector<u64>,
    clock: &Clock,
) {
    config.chk_version();
    config_constants::chk_bands(&bands);
    if (config.id.exists_(FeeBandsKey())) {
        let _: vector<u64> = config.id.remove(FeeBandsKey());
    };
    config_events::bd_upd(bands, clock.timestamp_ms());
    if (!bands.is_empty()) config.id.add(FeeBandsKey(), bands);
}

/// Set the minimum fee floor snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`).
public fun set_template_min_fee(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    fee: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_mfe(fee);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set the expiry-fee ramp window snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`).
public fun set_template_expiry_fee_window_ms(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_win(value);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set the expiry-fee max multiplier snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`).
public fun set_template_expiry_fee_max_multiplier(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_mul(value);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set the backing-buffer lambda snapshotted by newly created expiry markets.
public fun set_template_backing_buffer_lambda(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_lam(value);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set the maximum marginal inventory-impact rate snapshotted by newly created
/// expiry markets. `0` (the default) disables both charges and rebates.
public fun set_template_inventory_impact_max_rate(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_imp(value);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set the minimum raw entry probability snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`).
public fun set_template_min_entry_probability(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_mnp(value);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set the maximum raw entry probability snapshotted by newly created expiry markets on
/// underlyings without their own fee schedule (`set_underlying_fees`).
public fun set_template_max_entry_probability(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.strike_exposure_template_config.st_mxp(value);
    config_events::se_upd(
        &config.strike_exposure_template_config,
        clock.timestamp_ms(),
    );
}

/// Set `propbook_underlying_id`'s own fee schedule, replacing any it had. Markets
/// created on it from now on snapshot this base fee, minimum fee, expiry-fee ramp,
/// entry band and fee bands in place of the template's, and markets already created
/// keep theirs. The subsidy rate applies at once to every mint on that underlying, like
/// `set_fee_incentive_subsidy_rate`. While the schedule is set, the template setters and
/// the global subsidy rate no longer reach the underlying. Each value has its template
/// setter's bounds, and the entry band is checked as a pair. Empty `fee_bands` means no
/// bands, not the template's.
///
/// Aborts until the version watermark reaches `constants::underlying_fees_version!()`.
public fun set_underlying_fees(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    propbook_underlying_id: u32,
    base_fee: u64,
    min_fee: u64,
    expiry_fee_window_ms: u64,
    expiry_fee_max_multiplier: u64,
    fee_incentive_subsidy_rate: u64,
    min_entry_probability: u64,
    max_entry_probability: u64,
    fee_bands: vector<u64>,
    clock: &Clock,
) {
    config.chk_version();
    assert!(
        config.version_watermark >= constants::underlying_fees_version!(),
        EUnderlyingFeesCutoverNotReached,
    );
    config_constants::ck_bas(base_fee);
    config_constants::ck_mfe(min_fee);
    config_constants::ck_win(expiry_fee_window_ms);
    config_constants::ck_mul(expiry_fee_max_multiplier);
    config_constants::ck_sub(fee_incentive_subsidy_rate);
    strike_exposure_config::ck_ent(min_entry_probability, max_entry_probability);
    config_constants::chk_bands(&fee_bands);
    config.put_uf(
        propbook_underlying_id,
        vector[
            base_fee,
            min_fee,
            expiry_fee_window_ms,
            expiry_fee_max_multiplier,
            fee_incentive_subsidy_rate,
            min_entry_probability,
            max_entry_probability,
        ],
        fee_bands,
        clock,
    );
}

/// Remove `propbook_underlying_id`'s own fee schedule: its mints use the global
/// subsidy rate at once, and markets created on it from now on take the template's
/// fees, entry band and fee bands again. Does nothing, and emits nothing, when it has
/// no schedule.
public fun remove_underlying_fees(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    propbook_underlying_id: u32,
    clock: &Clock,
) {
    config.chk_version();
    config.put_uf(propbook_underlying_id, vector[], vector[], clock);
}

/// Select which source the live forward is built from: `true` carries the Block
/// Scholes basis on a fresh Pyth spot, `false` uses the Block Scholes forward
/// directly. Locked during valuation so one flush marks every market on one formula.
/// Clearing it also lifts the live-trade Pyth freshness requirement
/// (`pricing::assert_pyth_spot_fresh`), which is the way to keep mints and live
/// redeems open through a Pyth outage once no valuation is in flight.
public fun set_use_pyth_spot_for_forward(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    enabled: bool,
    clock: &Clock,
) {
    config.chk_version();
    config.chk_no_val();
    config.pricing_config.st_upf(enabled);
    config_events::pr_upd(&config.pricing_config, clock.timestamp_ms());
}

/// Set the live Pyth spot freshness threshold. While `use_pyth_spot_for_forward`
/// is set, a Pyth spot older than this makes valuation price off the Block Scholes
/// forward and makes every mint, mint quote, and live redeem abort
/// `pricing::EPythSpotStale`, so tightening it rejects more live trades and
/// widening it admits older Pyth spots. A window shorter than the time a Pyth
/// update takes to land halts live trading. Locked during valuation, like the
/// source selector.
public fun set_pyth_spot_freshness_ms(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.chk_no_val();
    config.pricing_config.st_psf(value);
    config_events::pr_upd(&config.pricing_config, clock.timestamp_ms());
}

/// Set the live Block Scholes spot/forward freshness threshold.
public fun set_block_scholes_price_freshness_ms(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.chk_no_val();
    config.pricing_config.st_bpf(value);
    config_events::pr_upd(&config.pricing_config, clock.timestamp_ms());
}

/// Set the live Block Scholes SVI freshness threshold.
public fun set_block_scholes_svi_freshness_ms(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.chk_no_val();
    config.pricing_config.st_bsf(value);
    config_events::pr_upd(&config.pricing_config, clock.timestamp_ms());
}

/// Set how many frozen-mark attempts a queued LP request gets before it is
/// cancelled and refunded. `1` is fill-or-kill. Raising it lets a request rest at
/// the head across flushes, which stops that queue each time it misses — see RP-12
/// for the liveness cost that buys.
public fun set_lp_request_limit_flush_attempts(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    attempts: u64,
) {
    config.chk_version();
    // The flush reads this value mid-PTB; refuse to move it under a valuation in
    // flight, as the other setters a flush reads from do.
    config.chk_no_val();
    config_constants::ck_att(attempts);
    config.lp_request_limit_flush_attempts = attempts;
}

/// Set how long a started full-pool valuation may stay in flight before anyone may
/// discard it. A stalled flush costs LP-fill latency (and settlement latency for
/// its own market set), not a trading pause, so this is an operator liveness knob:
/// too short and a legitimate long flush can be discarded from under the keeper,
/// too long and an abandoned one delays queued LP fills for that duration. See
/// RP-29.
public fun set_max_valuation_window_ms(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    window_ms: u64,
) {
    config.chk_version();
    // The deadline is read against a flush already in flight; refuse to move it
    // under one, so a started flush cannot have its escape hatch shifted.
    config.chk_no_val();
    config_constants::chk_vw(window_ms);
    config.max_valuation_window_ms = window_ms;
}

/// Set the ceiling on LP-attributable pool value that queued supplies may raise the
/// pool to. A supply that would carry the pool past it is filled up to the cap at the
/// flush and its remainder stays queued;
/// withdrawals and already-issued PLP are unaffected, so lowering this below current
/// pool value closes the pool to new capital rather than forcing anyone out.
public fun set_max_lp_pool_value(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    max_pool_value: u64,
) {
    config.chk_version();
    // The flush reads this mid-PTB, like the attempt count.
    config.chk_no_val();
    config_constants::ck_pol(max_pool_value);
    config.max_lp_pool_value = max_pool_value;
}

/// Retired with instant trading: the congestion penalty only priced instant
/// trades, and queued fills charge none. Always aborts `EEwmaRetired`.
public fun set_ewma_params(
    _config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    _alpha: u64,
    _z_score_threshold: u64,
    _penalty_rate: u64,
    _clock: &Clock,
) {
    abort EEwmaRetired
}

/// Retired with instant trading: the congestion penalty only priced instant
/// trades, and queued fills charge none. Always aborts `EEwmaRetired`.
public fun set_ewma_enabled(
    _config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    _enabled: bool,
    _clock: &Clock,
) {
    abort EEwmaRetired
}

/// Set the window before expiry in which live quotes, mints, and live redeems
/// abort. `0` disables the block. Read live at trade time, so a change applies
/// to markets already trading and stays available as an incident control.
///
/// Deliberately not gated on `chk_no_val`, matching
/// `set_trading_paused`: a stalled flush must not be able to trap a safety
/// control. Nothing in the flush reads this value, so a mid-valuation change
/// cannot skew a frozen mark.
public fun set_no_trade_window_ms(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    value: u64,
    clock: &Clock,
) {
    config.chk_version();
    config_constants::chk_nt(value);
    config.no_trade_window_ms = value;
    config_events::nt_upd(value, clock.timestamp_ms());
}

/// Set whether trading is paused.
public fun set_trading_paused(config: &mut ProtocolConfig, _admin_cap: &AdminCap, paused: bool) {
    config.chk_version();
    config.put_ps(paused);
}

/// Set the protocol-wide emergency freeze.
///
/// Intentionally NOT version-gated, unlike every other admin setter: the freeze
/// gate lives inside `chk_version`, so routing this through it would make an
/// engaged freeze unclearable without a package upgrade — defeating the point.
public fun set_frozen(config: &mut ProtocolConfig, _admin_cap: &AdminCap, frozen: bool) {
    config.put_fz(frozen);
}

/// Retired with `redeem_settled_permissionless`, the only call the keeper
/// allowlist gated. Always aborts `ESettledRedeemRetired`.
public fun add_settled_redeem_keeper(
    _config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    _keeper: address,
) {
    abort ESettledRedeemRetired
}

/// Retired with `redeem_settled_permissionless`, the only call the keeper
/// allowlist gated. Always aborts `ESettledRedeemRetired`.
public fun remove_settled_redeem_keeper(
    _config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    _keeper: address,
) {
    abort ESettledRedeemRetired
}

/// Allow `operator` to call `plp::finish_flush`. Admin-only and version-gated;
/// aborts if `operator` is already allowed. Not gated on an open LP valuation,
/// so an admin can always add an operator to finish a stuck flush.
public fun add_flush_operator(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    operator: address,
    clock: &Clock,
) {
    config.chk_version();
    if (!config.id.exists_(FlushOperatorsKey())) {
        config.id.add(FlushOperatorsKey(), vec_set::empty<address>());
    };
    let operators: &mut VecSet<address> = config.id.borrow_mut(FlushOperatorsKey());
    assert!(!operators.contains(&operator), EFlushOperatorAlreadyAdded);
    operators.insert(operator);
    config_events::op_upd(operator, true, clock.timestamp_ms());
}

/// Revoke `operator`'s access to `plp::finish_flush`. Admin-only. Bypasses the
/// version gate, like `remove_settled_redeem_keeper`, so revocation stays
/// available under the emergency freeze and from a package version below the
/// runtime floor. Aborts if `operator` is not allowed.
public fun remove_flush_operator(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    operator: address,
    clock: &Clock,
) {
    assert!(config.is_flush_operator(operator), EFlushOperatorNotFound);
    let operators: &mut VecSet<address> = config.id.borrow_mut(FlushOperatorsKey());
    operators.remove(&operator);
    config_events::op_upd(operator, false, clock.timestamp_ms());
}

/// Allowlist (`enabled = true`) or remove the witness type `W` of an order-flow
/// companion for Predict's order-flow primitives. Removing it stops admissions,
/// commits, and fills only: `release` and `try_pay_settled` need a receipt, not
/// the allowlist, so waiting orders still drain and queue-held positions are
/// still paid. Admin-only. Enabling is version-gated, since it grants authority;
/// removing is ungated, like `remove_flush_operator`, so it works under the
/// emergency freeze and from a package version below the runtime floor. Setting
/// the state `W` already has changes nothing but still emits `OrderFlowUpdated`.
public fun set_order_flow<W: drop>(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    enabled: bool,
    clock: &Clock,
) {
    if (enabled) config.chk_version();
    let key = OrderFlowKey<W>();
    let listed = config.id.exists_(key);
    if (enabled && !listed) {
        config.id.add(key, true);
    } else if (!enabled && listed) {
        let _: bool = config.id.remove(key);
    };
    config_events::fl_upd(
        type_name::with_defining_ids<W>(),
        enabled,
        clock.timestamp_ms(),
    );
}

/// Advance the version floor to this package's compiled-in `current_version!()`.
///
/// The floor cannot be set above the executing package's version. This function
/// is ungated so an upgraded package can retire older versions; it aborts unless
/// the executing version is strictly greater than the existing floor.
public fun bump_version_watermark(config: &mut ProtocolConfig, _admin_cap: &AdminCap) {
    let version = constants::current_version!();
    assert!(version > config.version_watermark, EVersionWatermarkNotAdvanced);
    config.version_watermark = version;
}

/// Set the protocol reserve profit share used when materializing aggregate
/// expiry profit. Admin-gated; validated against its config-constants envelope.
public fun set_protocol_reserve_profit_share(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    protocol_reserve_profit_share: u64,
) {
    config.chk_version();
    config.chk_no_val();
    config_constants::ck_rsv(protocol_reserve_profit_share);
    config.protocol_reserve_profit_share = protocol_reserve_profit_share;
}

/// Set the portion of referred mint fees routed to the referrer. The new rate
/// applies to subsequent mints without changing their all-in account withdrawal.
public fun set_referral_fee_rate(config: &mut ProtocolConfig, _admin_cap: &AdminCap, rate: u64) {
    config.chk_version();
    config_constants::ck_ref(rate);
    config.referral_fee_rate = rate;
}

/// Set the fraction of each mint's trading fee paid from the market's sponsor-funded
/// fee-incentive balance, for every underlying without its own fee schedule
/// (`set_underlying_fees`). One with a schedule uses that schedule's rate. Read live at
/// mint time, so the new rate applies to the next mint on every such market, including
/// markets already trading, and `0` stops their incentives from being spent without
/// moving them. The subsidy never changes the trading fee charged, only how much of
/// it the trader pays; on a referred mint the referral is computed on the trader-paid
/// part, so a higher rate also shrinks the referral.
///
/// Binds every mint only once the version watermark has retired package versions
/// older than 4: those compiled in a fixed 20% and never read this rate, so until
/// then a mint routed through one still draws 20% from the market's balance. A
/// zero rate does not stop `rebalance_expiry_cash` allocating the pool reserve into
/// markets; to wind incentives down, also withdraw the reserve
/// (`plp::withdraw_fee_incentives`), or, once the watermark has retired versions
/// older than 4, set the live target rate to zero, which keeps the reserve in the
/// pool.
///
/// Not gated on the valuation flag, matching `set_referral_fee_rate`: nothing in the
/// flush reads this rate, and a mint that consumes a subsidy mid-flush lands after
/// the snapshot captured that market's cash, so it cannot reach the frozen mark.
public fun set_fee_incentive_subsidy_rate(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    rate: u64,
    clock: &Clock,
) {
    config.chk_version();
    config_constants::ck_sub(rate);
    config.st_u64(FeeIncentiveSubsidyRateKey(), rate);
    config_events::sb_upd(rate, clock.timestamp_ms());
}

/// Set the builder fee cap: the most a trade's builder fee can charge per
/// contract, in FLOAT_SCALING of a contract's $1 payout, from `0` up to the whole
/// payout. A trade that names a higher fee pays the cap. Read when an order is
/// admitted, so the new cap applies to the next order on every market, and an
/// order already queued keeps the fee it was admitted with. `0` stops builder fees.
///
/// Not gated on the valuation flag, matching `set_fee_incentive_subsidy_rate`:
/// nothing in the flush reads the cap, and a builder fee leaves with the trader's
/// own payment, never market cash.
public fun set_builder_fee_cap(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    cap: u64,
    clock: &Clock,
) {
    config.chk_version();
    config_constants::ck_bcp(cap);
    config.st_u64(BuilderFeeCapKey(), cap);
    config_events::bc_upd(cap, clock.timestamp_ms());
}

/// Set the share of an expiry's allocation cap each live rebalance tops its
/// sponsor-funded fee-incentive balance up to. Read at every rebalance, so it
/// applies to markets already trading. Lowering it never claws back a balance
/// already allocated: a market above the new target receives nothing more until it
/// spends below it. `0` stops the pool reserve being allocated to markets, so it
/// stays in the pool and withdrawable. It may exceed a market's lifetime cap: the
/// cap still bounds what the market receives, so the target is not checked against
/// the lifetime cap rate.
///
/// Binds every rebalance only once the version watermark has retired package
/// versions older than 4: `rebalance_expiry_cash` is permissionless, and those
/// versions top a market up to a fixed 2% whatever this is set to. Not gated on the
/// valuation flag: the flush never reads it, and the reserve and market incentive
/// balances it moves between are outside PLP NAV.
public fun set_fee_incentive_live_target_rate(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    rate: u64,
    clock: &Clock,
) {
    config.chk_version();
    config_constants::ck_liv(rate);
    config.st_u64(FeeIncentiveLiveTargetRateKey(), rate);
    config.rt_upd(clock);
}

/// Set the share of an expiry's allocation cap it may receive in sponsor-funded fee
/// incentives over its life. Snapshotted into each expiry's pool accounting row when
/// the market is created, so markets already created keep the cap they were created
/// with, and `vault_events::FeeIncentiveLifetimeCapSnapshotted` reports each market's cap.
///
/// Binds market creation only once the version watermark has retired package
/// versions older than 4, which snapshot a fixed 10% whatever this is set to. Not
/// gated on the valuation flag, for the same reason as the live target rate.
public fun set_template_fee_incentive_lifetime_cap_rate(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    rate: u64,
    clock: &Clock,
) {
    config.chk_version();
    config_constants::ck_lif(rate);
    config.st_u64(FeeIncentiveLifetimeCapRateKey(), rate);
    config.rt_upd(clock);
}

/// Set the fee charged on executed PLP supply fills. Admin-gated and validated
/// against its config-constants envelope. Locked during valuation so the rate a
/// flush froze into its mark cannot change midway through that flush.
public fun set_plp_supply_fee_rate(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    rate: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.chk_no_val();
    config_constants::ck_sup(rate);
    config.plp_supply_fee_rate = rate;
    config_events::fe_upd(
        config.plp_supply_fee_rate,
        config.plp_withdraw_fee_rate,
        clock.timestamp_ms(),
    );
}

/// Set the fee charged on executed PLP withdraw fills. Same gating as the supply
/// leg; the two are independent so the exit charge can move without taxing entry.
public fun set_plp_withdraw_fee_rate(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    rate: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.chk_no_val();
    config_constants::ck_wdf(rate);
    config.plp_withdraw_fee_rate = rate;
    config_events::fe_upd(
        config.plp_supply_fee_rate,
        config.plp_withdraw_fee_rate,
        clock.timestamp_ms(),
    );
}

// === Public-Package Functions ===

public(package) fun pr_cfg(config: &ProtocolConfig): &PricingConfig {
    &config.pricing_config
}

/// plp_supply_fee_rate
public(package) fun supfee(config: &ProtocolConfig): u64 {
    config.plp_supply_fee_rate
}

public(package) fun wd_fee(config: &ProtocolConfig): u64 {
    config.plp_withdraw_fee_rate
}

/// protocol_reserve_profit_share
public(package) fun rsv_sh(config: &ProtocolConfig): u64 {
    config.protocol_reserve_profit_share
}

/// lp_request_limit_flush_attempts
public(package) fun rq_att(config: &ProtocolConfig): u64 {
    config.lp_request_limit_flush_attempts
}

/// max_lp_pool_value
public(package) fun mx_pol(config: &ProtocolConfig): u64 {
    config.max_lp_pool_value
}

/// max_valuation_window_ms
public(package) fun valwin(config: &ProtocolConfig): u64 {
    config.max_valuation_window_ms
}

public(package) fun flush_seq(config: &ProtocolConfig): u64 {
    config.flush_seq
}

/// True iff a valuation stamp minted under `stamp_seq` belongs to the flush that
/// is in flight right now. False for a stale stamp (an aborted or completed
/// flush's leftovers) and when no flush is in flight — the caller lazily discards
/// the stamp in those cases.
public(package) fun is_cur(config: &ProtocolConfig, stamp_seq: u64): bool {
    config.valuation_in_progress && config.flush_seq == stamp_seq
}

/// strike_exposure_template_config
public(package) fun se_tpl(config: &ProtocolConfig): &StrikeExposureConfig {
    &config.strike_exposure_template_config
}

/// snapshot_strike_exposure_template
public(package) fun se_snp(config: &ProtocolConfig): StrikeExposureConfig {
    strike_exposure_config::snapshot(&config.strike_exposure_template_config)
}

/// strike_exposure_snapshot_for_underlying
///
/// The template snapshot for a new market on `propbook_underlying_id`, with that
/// underlying's own fee terms and entry band in place of the template's when it has
/// them.
public(package) fun se_for(
    config: &ProtocolConfig,
    propbook_underlying_id: u32,
): StrikeExposureConfig {
    let mut snapshot = config.se_snp();
    let key = UnderlyingFeesKey(propbook_underlying_id);
    if (config.id.exists_(key)) {
        snapshot.st_tms(config.id.borrow(key));
    };
    snapshot
}

/// fee_band_multiplier
///
/// The multiplier of the band on `id` holding `price`, in FLOAT_SCALING; 1.0
/// when no band holds it.
public(package) fun bnd_ml(id: &UID, price: u64): u64 {
    if (id.exists_(FeeBandsKey())) {
        let bands: &vector<u64> = id.borrow(FeeBandsKey());
        let mut i = 0;
        while (i < bands.length()) {
            if (price >= bands[i] && price < bands[i + 1]) return bands[i + 2];
            i = i + 3;
        };
    };
    fixed_math::math::float_scaling!()
}

/// copy_fee_bands_to
///
/// Copy the fee bands for `propbook_underlying_id` onto a new market's `id`: the
/// underlying's own when it has a fee schedule, otherwise the template's. A market
/// keeps its copy for life, so a change applies only to markets created after it.
public(package) fun bnd_to(config: &ProtocolConfig, propbook_underlying_id: u32, id: &mut UID) {
    let own = UnderlyingFeeBandsKey(propbook_underlying_id);
    let bands: vector<u64> = if (config.id.exists_(own)) *config.id.borrow(own)
    else if (config.id.exists_(FeeBandsKey())) *config.id.borrow(FeeBandsKey())
    else vector[];
    if (!bands.is_empty()) id.add(FeeBandsKey(), bands);
}

#[test_only]
public(package) fun ewma_config(config: &ProtocolConfig): &EwmaConfig {
    &config.ewma_config
}

/// Abort unless the transaction sender is a flush operator. An absent allowlist
/// rejects everyone.
public(package) fun chk_op(config: &ProtocolConfig, ctx: &TxContext) {
    assert!(config.is_flush_operator(ctx.sender()), ENotFlushOperator);
}

/// check_order_flow_allowed
///
/// Abort unless the witness type `W` is allowlisted for the order-flow primitives.
public(package) fun ck_flw<W: drop>(config: &ProtocolConfig) {
    assert!(config.is_order_flow<W>(), EOrderFlowNotAllowed);
}

/// check_delayed_execution_cutover
///
/// Abort until the watermark has reached the delayed-execution cutover,
/// `constants::cutover_version!()`, which retires every package version without
/// the order flow. Queued placement waits for it, so no older package that knows
/// nothing about the queue can run while an order waits. The cutover is a fixed
/// version, not `current_version!()`, so a later upgrade keeps placement open
/// before its own floor bump.
public(package) fun ck_cov(config: &ProtocolConfig) {
    assert!(config.version_watermark >= constants::cutover_version!(), ECutoverNotReached);
}

/// check_builder_fee_cutover
///
/// Abort until the watermark has reached `constants::builder_fee_version!()`, which
/// retires every package version whose fill ignores the builder fee a receipt
/// records. Builder admission waits for it, so no older resolver that still
/// shares the queue can fill a builder order at the legacy fee.
public(package) fun ck_cut(config: &ProtocolConfig) {
    assert!(
        config.version_watermark >= constants::builder_fee_version!(),
        EBuilderFeeCutoverNotReached,
    );
}

/// Abort only when the running package version is below the watermark floor.
/// Unlike `chk_version`, it ignores the emergency freeze, so refunds, admin
/// refunds, and cleanup stay available while frozen.
public(package) fun chk_floor(config: &ProtocolConfig) {
    assert!(constants::current_version!() >= config.version_watermark, EPackageVersionDisabled);
}

/// Abort unless the protocol is operational: not emergency-frozen, and the
/// running package version is at or above the watermark floor.
///
/// Version-gated flows thread the shared `ProtocolConfig` through this check, so
/// the freeze here reaches every one of them.
public(package) fun chk_version(config: &ProtocolConfig) {
    assert!(!config.frozen, EProtocolFrozen);
    assert!(constants::current_version!() >= config.version_watermark, EPackageVersionDisabled);
}

/// Abort unless trading mutations are currently allowed.
///
/// Intentionally omits the package-version gate: callers assert the version
/// separately via `chk_version` when the flow is version-gated.
public(package) fun chk_trading(config: &ProtocolConfig) {
    config.ck_unp();
}

/// Abort when `expiry_ms` is inside the no-trade window. The blocked region is
/// `remaining <= window`, so a `0` window blocks nothing and disables the check.
/// `now < expiry_ms` guards the subtraction against underflow for any future
/// caller; on today's paths it cannot be false, because a `&Pricer` only exists
/// if `load_live_pricer` already asserted `now < expiry` in the same transaction.
#[test_only]
public(package) fun assert_trade_window_open(
    config: &ProtocolConfig,
    expiry_ms: u64,
    clock: &Clock,
) {
    let window = config.no_trade_window_ms();
    if (window == 0) return;
    let now = clock.timestamp_ms();
    assert!(now < expiry_ms && expiry_ms - now > window, ETradeWindowClosed);
}

/// check_valuation_active
///
/// Abort unless a valuation lock is currently active.
public(package) fun ck_val(config: &ProtocolConfig) {
    assert!(config.valuation_in_progress, EValuationNotInProgress);
}

/// Abort unless no valuation lock is currently active.
public(package) fun chk_no_val(config: &ProtocolConfig) {
    assert!(!config.valuation_in_progress, EValuationInProgress);
}

/// Abort while the atomic snapshot stage is open — used by the trade gates so the
/// keeper cannot compose a mint or redeem into its own snapshot PTB.
public(package) fun chk_ns(config: &ProtocolConfig) {
    assert!(!config.snapshot_in_progress, ESnapshotInProgress);
}

/// Create and share the protocol-wide configuration object.
public(package) fun create_and_share(ctx: &mut TxContext): ID {
    let config = new(ctx);
    let id = config.id();
    transfer::share_object(config);
    id
}

/// pause_all
///
/// Force `trading_paused = true` without admin authority. Reserved for
/// `PauseCap` holders going through the registry; cannot be used to unpause.
public(package) fun ps_all(config: &mut ProtocolConfig) {
    config.put_ps(true);
}

/// freeze_all
///
/// Force `frozen = true` without admin authority. Reserved for `PauseCap`
/// holders going through the registry; cannot be used to lift the freeze.
public(package) fun fz_all(config: &mut ProtocolConfig) {
    config.put_fz(true);
}

/// begin_valuation
///
/// Begin a full-pool valuation: engage the in-flight flag for the flush's whole
/// multi-transaction span and mint its ordinal. Bumping `flush_seq` here is what
/// invalidates every stamp a previous flush left behind, so neither completion
/// nor abort ever needs to visit stamped markets.
public(package) fun bg_val(config: &mut ProtocolConfig) {
    config.chk_no_val();
    config.flush_seq = config.flush_seq + 1;
    config.valuation_in_progress = true;
}

/// End a full-pool valuation (completion and abort both land here). Stamps naming
/// this flush go stale the moment the flag drops.
public(package) fun end_val(config: &mut ProtocolConfig) {
    config.ck_val();
    config.valuation_in_progress = false;
}

/// open_snapshot
///
/// Open the atomic snapshot stage — set at `start_pool_valuation`, so any trade
/// composed later in the same PTB aborts `ESnapshotInProgress`.
public(package) fun op_snp(config: &mut ProtocolConfig) {
    config.snapshot_in_progress = true;
}

/// end_snapshot
///
/// Close the atomic snapshot stage — set at `seal_valuation_snapshot`, in the
/// same PTB, so trading is live again the instant the snapshot is sealed.
public(package) fun en_snp(config: &mut ProtocolConfig) {
    config.snapshot_in_progress = false;
}

/// put_paused
fun put_ps(config: &mut ProtocolConfig, paused: bool) {
    config.trading_paused = paused;
    config_events::ps_upd(config.id(), paused);
}

/// put_frozen
fun put_fz(config: &mut ProtocolConfig, frozen: bool) {
    config.frozen = frozen;
    config_events::fz_upd(config.id(), frozen);
}

/// check_trading_unpaused
///
/// Abort unless trading is not paused.
fun ck_unp(config: &ProtocolConfig) {
    assert!(!config.trading_paused, ETradingPaused);
}

/// emit_fee_incentive_allocation_rates_updated
///
/// Emit both fee-incentive allocation rates, sampled after the setter's write.
fun rt_upd(config: &ProtocolConfig, clock: &Clock) {
    config_events::rt_upd(
        config.fee_incentive_live_target_rate(),
        config.fee_incentive_lifetime_cap_rate(),
        clock.timestamp_ms(),
    );
}

/// put_underlying_fees
fun put_uf(
    config: &mut ProtocolConfig,
    propbook_underlying_id: u32,
    fees: vector<u64>,
    fee_bands: vector<u64>,
    clock: &Clock,
) {
    let key = UnderlyingFeesKey(propbook_underlying_id);
    let bands_key = UnderlyingFeeBandsKey(propbook_underlying_id);
    let had = config.id.exists_(key);
    if (had) {
        let _: vector<u64> = config.id.remove(key);
        let _: vector<u64> = config.id.remove(bands_key);
    };
    if (!fees.is_empty()) {
        config.id.add(key, fees);
        config.id.add(bands_key, fee_bands);
    } else if (!had) return;
    config_events::uf_upd(propbook_underlying_id, fees, fee_bands, clock.timestamp_ms());
}

/// u64_field_or_default
///
/// Read a `u64` knob made tunable after deploy and stored in a dynamic field, or
/// `default` when it has never been set.
fun u64_or<K: copy + drop + store>(config: &ProtocolConfig, key: K, default: u64): u64 {
    if (!config.id.exists_(key)) return default;
    *config.id.borrow(key)
}

/// set_u64_field
fun st_u64<K: copy + drop + store>(config: &mut ProtocolConfig, key: K, value: u64) {
    if (config.id.exists_(key)) {
        *config.id.borrow_mut(key) = value;
    } else {
        config.id.add(key, value);
    };
}

fun new(ctx: &mut TxContext): ProtocolConfig {
    ProtocolConfig {
        id: object::new(ctx),
        pricing_config: pricing_config::new(),
        protocol_reserve_profit_share: config_constants::default_protocol_reserve_profit_share!(),
        referral_fee_rate: config_constants::default_referral_fee_rate!(),
        plp_supply_fee_rate: config_constants::default_plp_supply_fee_rate!(),
        plp_withdraw_fee_rate: config_constants::default_plp_withdraw_fee_rate!(),
        lp_request_limit_flush_attempts: config_constants::default_lp_request_limit_flush_attempts!(),
        max_lp_pool_value: config_constants::default_max_lp_pool_value!(),
        max_valuation_window_ms: config_constants::default_max_valuation_window_ms!(),
        no_trade_window_ms: config_constants::default_no_trade_window_ms!(),
        strike_exposure_template_config: strike_exposure_config::new(),
        ewma_config: ewma_config::new(),
        version_watermark: constants::current_version!(),
        trading_paused: false,
        frozen: false,
        valuation_in_progress: false,
        snapshot_in_progress: false,
        flush_seq: 0,
    }
}

// === Test-Only Functions ===

#[test_only]
/// Seed the version floor, so tests can model the window between a package
/// upgrade and its `bump_version_watermark`.
public fun set_version_watermark_for_testing(config: &mut ProtocolConfig, version_watermark: u64) {
    config.version_watermark = version_watermark;
}

#[test_only]
public fun set_ewma_params_for_testing(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    alpha: u64,
    z_score_threshold: u64,
    penalty_rate: u64,
    clock: &Clock,
) {
    config.chk_version();
    config.ewma_config.set_params(alpha, z_score_threshold, penalty_rate);
    config_events::emit_ewma_config_updated(&config.ewma_config, clock.timestamp_ms());
}

#[test_only]
public fun set_ewma_enabled_for_testing(
    config: &mut ProtocolConfig,
    _admin_cap: &AdminCap,
    enabled: bool,
    clock: &Clock,
) {
    config.chk_version();
    config.ewma_config.set_enabled(enabled);
    config_events::emit_ewma_config_updated(&config.ewma_config, clock.timestamp_ms());
}
