// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Admin and configuration events for Predict.
module deepbook_predict::config_events;

use deepbook_predict::{pricing_config::PricingConfig, strike_exposure_config::StrikeExposureConfig};
use std::type_name::TypeName;
use sui::event;

/// Emitted when the strike-exposure policy template for future markets changes.
public struct StrikeExposureTemplateConfigUpdated has copy, drop, store {
    backing_buffer_lambda: u64,
    base_fee: u64,
    min_fee: u64,
    min_entry_probability: u64,
    max_entry_probability: u64,
    expiry_fee_window_ms: u64,
    expiry_fee_max_multiplier: u64,
    inventory_impact_max_rate: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when the fee-band template for future markets changes: flat
/// `[low, high, multiplier]` triples, empty when cleared.
public struct FeeBandsUpdated has copy, drop, store {
    bands: vector<u64>,
    onchain_timestamp_ms: u64,
}

/// Emitted when one Propbook underlying's own fee schedule changes. `fees` is
/// `[base_fee, min_fee, expiry_fee_window_ms, expiry_fee_max_multiplier,
/// fee_incentive_subsidy_rate, min_entry_probability, max_entry_probability]` and
/// `fee_bands` uses the `FeeBandsUpdated` layout.
/// Both are empty when the schedule is removed and the underlying takes the template
/// and the global subsidy rate again.
public struct UnderlyingFeesUpdated has copy, drop, store {
    propbook_underlying_id: u32,
    fees: vector<u64>,
    fee_bands: vector<u64>,
    onchain_timestamp_ms: u64,
}

/// Emitted when live pricing policy changes.
public struct PricingConfigUpdated has copy, drop, store {
    use_pyth_spot_for_forward: bool,
    pyth_spot_freshness_ms: u64,
    block_scholes_price_freshness_ms: u64,
    block_scholes_svi_freshness_ms: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when the EWMA gas-price penalty policy changes.
#[allow(unused_field)]
public struct EwmaConfigUpdated has copy, drop, store {
    alpha: u64,
    z_score_threshold: u64,
    penalty_rate: u64,
    enabled: bool,
    onchain_timestamp_ms: u64,
}

/// Emitted when either PLP fee rate changes.
public struct PlpFeeRatesUpdated has copy, drop, store {
    plp_supply_fee_rate: u64,
    plp_withdraw_fee_rate: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when the pre-expiry no-trade window changes.
public struct NoTradeWindowUpdated has copy, drop, store {
    no_trade_window_ms: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when the global fee-incentive subsidy rate changes, in FLOAT_SCALING. An
/// underlying's own rate is reported in `UnderlyingFeesUpdated`.
public struct FeeIncentiveSubsidyRateUpdated has copy, drop, store {
    fee_incentive_subsidy_rate: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when the builder fee cap changes: the most a trade's builder fee can
/// charge per contract, in FLOAT_SCALING of a contract's $1 payout.
public struct BuilderFeeCapUpdated has copy, drop, store {
    builder_fee_cap: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when either fee-incentive allocation rate changes, with both post-state
/// values in FLOAT_SCALING: the live target every rebalance tops a market up to, and
/// the lifetime cap newly created markets snapshot.
public struct FeeIncentiveAllocationRatesUpdated has copy, drop, store {
    fee_incentive_live_target_rate: u64,
    fee_incentive_lifetime_cap_rate: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted when global trading pause state changes.
public struct TradingPausedUpdated has copy, drop, store {
    protocol_config_id: ID,
    paused: bool,
}

/// Emitted when the protocol-wide emergency freeze state changes.
public struct ProtocolFrozenUpdated has copy, drop, store {
    protocol_config_id: ID,
    frozen: bool,
}

/// Emitted by package versions before 5 when admin added (`allowed = true`) or
/// removed (`allowed = false`) a keeper allowed to call
/// `expiry_market::redeem_settled_permissionless`. No longer emitted: the
/// allowlist setters always abort.
public struct SettledRedeemKeeperUpdated has copy, drop, store {
    keeper: address,
    allowed: bool,
}

/// Emitted when admin adds (`added = true`) or removes (`added = false`) an
/// address allowed to call `plp::finish_flush`.
public struct FlushOperatorUpdated has copy, drop, store {
    operator: address,
    added: bool,
    onchain_timestamp_ms: u64,
}

/// Emitted when admin allowlists (`enabled = true`) or removes (`enabled =
/// false`) an order-flow companion witness type, `order_flow`.
public struct OrderFlowUpdated has copy, drop, store {
    order_flow: TypeName,
    enabled: bool,
    onchain_timestamp_ms: u64,
}

/// Emitted when a new expiry market is created, with its cadence terms and
/// immutable expiry-policy snapshot: the template, with its underlying's own fee
/// terms and entry band when it has a fee schedule. Fraction, fee, probability, and
/// multiplier fields use FLOAT_SCALING; windows use milliseconds.
public struct MarketCreated has copy, drop, store {
    expiry_market_id: ID,
    pool_vault_id: ID,
    /// Propbook underlying this market resolves current oracle bindings through.
    propbook_underlying_id: u32,
    expiry: u64,
    /// Raw-price-per-tick factor; indexers/SDKs derive raw strikes as `tick * tick_size`.
    tick_size: u64,
    /// Coarser raw-price step that new finite mint boundaries must align to.
    admission_tick_size: u64,
    /// USDC pool allocation cap snapshotted for this expiry.
    max_expiry_allocation: u64,
    /// Minimum USDC cash target snapshotted for this expiry.
    initial_expiry_cash: u64,
    backing_buffer_lambda: u64,
    base_fee: u64,
    min_fee: u64,
    /// The market's own mint entry band: its underlying's or the template's, or
    /// narrower when the lifecycle-cap holder narrowed it at creation.
    min_entry_probability: u64,
    max_entry_probability: u64,
    expiry_fee_window_ms: u64,
    expiry_fee_max_multiplier: u64,
    /// Maximum marginal inventory-impact rate snapshotted by this market.
    inventory_impact_max_rate: u64,
}

/// Emitted when an admin updates or disables one underlying's cadence policy.
/// Passing zero for all numeric policy fields disables the cadence.
public struct CadenceConfigUpdated has copy, drop, store {
    registry_id: ID,
    propbook_underlying_id: u32,
    cadence_id: u8,
    tick_size: u64,
    admission_tick_size: u64,
    max_expiry_allocation: u64,
    initial_expiry_cash: u64,
    window_size: u64,
}

/// Emitted when an admin appends a cadence to the registry's cadence table. The new
/// cadence is disabled on every underlying until a `CadenceConfigUpdated` enables it.
public struct CadenceAdded has copy, drop, store {
    registry_id: ID,
    cadence_id: u8,
    period_ms: u64,
}

/// Emitted when minting pause state changes for one expiry market.
public struct ExpiryMarketMintPausedUpdated has copy, drop, store {
    expiry_market_id: ID,
    paused: bool,
}

/// Emitted when a market records its reference fine-grid tick from the exact
/// previous-window Propbook Pyth observation.
public struct ReferenceTickSet has copy, drop, store {
    expiry_market_id: ID,
    propbook_underlying_id: u32,
    source_timestamp_ms: u64,
    spot: u64,
    tick: u64,
    onchain_timestamp_ms: u64,
}

/// Emitted once when a market records its terminal settlement price from exact Propbook history.
public struct MarketSettled has copy, drop, store {
    expiry_market_id: ID,
    propbook_underlying_id: u32,
    expiry: u64,
    settlement_price: u64,
    /// `0` = Pyth and `1` = Block Scholes.
    settlement_source: u8,
    /// On-chain landing time of the settlement, `clock.timestamp_ms()`.
    onchain_timestamp_ms: u64,
}

// === Public-Package Functions ===

public(package) fun se_upd(config: &StrikeExposureConfig, onchain_timestamp_ms: u64) {
    event::emit(StrikeExposureTemplateConfigUpdated {
        backing_buffer_lambda: config.bb_lam(),
        base_fee: config.base_fee(),
        min_fee: config.min_fee(),
        min_entry_probability: config.mn_prb(),
        max_entry_probability: config.mx_prb(),
        expiry_fee_window_ms: config.efw_ms(),
        expiry_fee_max_multiplier: config.efm_ml(),
        inventory_impact_max_rate: config.iim_rt(),
        onchain_timestamp_ms,
    });
}

public(package) fun pr_upd(config: &PricingConfig, onchain_timestamp_ms: u64) {
    event::emit(PricingConfigUpdated {
        use_pyth_spot_for_forward: config.py_fwd(),
        pyth_spot_freshness_ms: config.py_age(),
        block_scholes_price_freshness_ms: config.bs_age(),
        block_scholes_svi_freshness_ms: config.sv_age(),
        onchain_timestamp_ms,
    });
}

#[test_only]
public(package) fun emit_ewma_config_updated(
    config: &deepbook_predict::ewma_config::EwmaConfig,
    onchain_timestamp_ms: u64,
) {
    event::emit(EwmaConfigUpdated {
        alpha: config.alpha(),
        z_score_threshold: config.z_score_threshold(),
        penalty_rate: config.penalty_rate(),
        enabled: config.enabled(),
        onchain_timestamp_ms,
    });
}

/// emit_plp_fee_rates_updated
public(package) fun fe_upd(
    plp_supply_fee_rate: u64,
    plp_withdraw_fee_rate: u64,
    onchain_timestamp_ms: u64,
) {
    event::emit(PlpFeeRatesUpdated {
        plp_supply_fee_rate,
        plp_withdraw_fee_rate,
        onchain_timestamp_ms,
    });
}

public(package) fun nt_upd(no_trade_window_ms: u64, onchain_timestamp_ms: u64) {
    event::emit(NoTradeWindowUpdated { no_trade_window_ms, onchain_timestamp_ms });
}

/// emit_fee_incentive_subsidy_rate_updated
public(package) fun sb_upd(fee_incentive_subsidy_rate: u64, onchain_timestamp_ms: u64) {
    event::emit(FeeIncentiveSubsidyRateUpdated {
        fee_incentive_subsidy_rate,
        onchain_timestamp_ms,
    });
}

public(package) fun bc_upd(builder_fee_cap: u64, onchain_timestamp_ms: u64) {
    event::emit(BuilderFeeCapUpdated { builder_fee_cap, onchain_timestamp_ms });
}

/// emit_fee_bands_updated
public(package) fun bd_upd(bands: vector<u64>, onchain_timestamp_ms: u64) {
    event::emit(FeeBandsUpdated { bands, onchain_timestamp_ms });
}

/// emit_underlying_fees_updated
public(package) fun uf_upd(
    propbook_underlying_id: u32,
    fees: vector<u64>,
    fee_bands: vector<u64>,
    onchain_timestamp_ms: u64,
) {
    event::emit(UnderlyingFeesUpdated {
        propbook_underlying_id,
        fees,
        fee_bands,
        onchain_timestamp_ms,
    });
}

/// emit_fee_incentive_allocation_rates_updated
public(package) fun rt_upd(
    fee_incentive_live_target_rate: u64,
    fee_incentive_lifetime_cap_rate: u64,
    onchain_timestamp_ms: u64,
) {
    event::emit(FeeIncentiveAllocationRatesUpdated {
        fee_incentive_live_target_rate,
        fee_incentive_lifetime_cap_rate,
        onchain_timestamp_ms,
    });
}

/// emit_trading_paused_updated
public(package) fun ps_upd(protocol_config_id: ID, paused: bool) {
    event::emit(TradingPausedUpdated {
        protocol_config_id,
        paused,
    });
}

/// emit_protocol_frozen_updated
public(package) fun fz_upd(protocol_config_id: ID, frozen: bool) {
    event::emit(ProtocolFrozenUpdated {
        protocol_config_id,
        frozen,
    });
}

/// emit_order_flow_updated
public(package) fun fl_upd(order_flow: TypeName, enabled: bool, onchain_timestamp_ms: u64) {
    event::emit(OrderFlowUpdated { order_flow, enabled, onchain_timestamp_ms });
}

public(package) fun op_upd(operator: address, added: bool, onchain_timestamp_ms: u64) {
    event::emit(FlushOperatorUpdated { operator, added, onchain_timestamp_ms });
}

/// emit_market_created
public(package) fun mk_new(
    expiry_market_id: ID,
    pool_vault_id: ID,
    propbook_underlying_id: u32,
    expiry: u64,
    tick_size: u64,
    admission_tick_size: u64,
    max_expiry_allocation: u64,
    initial_expiry_cash: u64,
    strike_exposure_config: &StrikeExposureConfig,
    base_fee: u64,
    min_fee: u64,
    expiry_fee_window_ms: u64,
    expiry_fee_max_multiplier: u64,
    min_entry_probability: u64,
    max_entry_probability: u64,
) {
    event::emit(MarketCreated {
        expiry_market_id,
        pool_vault_id,
        propbook_underlying_id,
        expiry,
        tick_size,
        admission_tick_size,
        max_expiry_allocation,
        initial_expiry_cash,
        backing_buffer_lambda: strike_exposure_config.bb_lam(),
        base_fee,
        min_fee,
        min_entry_probability,
        max_entry_probability,
        expiry_fee_window_ms,
        expiry_fee_max_multiplier,
        inventory_impact_max_rate: strike_exposure_config.iim_rt(),
    });
}

/// emit_cadence_config_updated
public(package) fun cd_upd(
    registry_id: ID,
    propbook_underlying_id: u32,
    cadence_id: u8,
    tick_size: u64,
    admission_tick_size: u64,
    max_expiry_allocation: u64,
    initial_expiry_cash: u64,
    window_size: u64,
) {
    event::emit(CadenceConfigUpdated {
        registry_id,
        propbook_underlying_id,
        cadence_id,
        tick_size,
        admission_tick_size,
        max_expiry_allocation,
        initial_expiry_cash,
        window_size,
    });
}

/// emit_cadence_added
public(package) fun cd_add(registry_id: ID, cadence_id: u8, period_ms: u64) {
    event::emit(CadenceAdded { registry_id, cadence_id, period_ms });
}

/// emit_expiry_market_mint_paused_updated
public(package) fun mk_ps(expiry_market_id: ID, paused: bool) {
    event::emit(ExpiryMarketMintPausedUpdated {
        expiry_market_id,
        paused,
    });
}

/// emit_reference_tick_set
public(package) fun rf_set(
    expiry_market_id: ID,
    propbook_underlying_id: u32,
    source_timestamp_ms: u64,
    spot: u64,
    tick: u64,
    onchain_timestamp_ms: u64,
) {
    event::emit(ReferenceTickSet {
        expiry_market_id,
        propbook_underlying_id,
        source_timestamp_ms,
        spot,
        tick,
        onchain_timestamp_ms,
    });
}

/// emit_market_settled
public(package) fun mk_stl(
    expiry_market_id: ID,
    propbook_underlying_id: u32,
    expiry: u64,
    settlement_price: u64,
    settlement_source: u8,
    onchain_timestamp_ms: u64,
) {
    event::emit(MarketSettled {
        expiry_market_id,
        propbook_underlying_id,
        expiry,
        settlement_price,
        settlement_source,
        onchain_timestamp_ms,
    });
}
