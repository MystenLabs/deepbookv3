// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Registry and creation entrypoints for the Predict protocol.
///
/// This module creates shared setup objects, owns registry-level capabilities,
/// and exposes registry-owned governance/creation entrypoints. Market identity,
/// cadence policy, underlying watermarks, and market uniqueness live in the
/// embedded `market_manager`. Runtime pool accounting, expiry risk, oracle feeds,
/// and user positions stay in their owning modules.
module deepbook_predict::registry;

use deepbook_predict::{
    admin::{Self, AdminCap},
    builder_code,
    config_events,
    expiry_market::{Self, ExpiryMarket},
    market_lifecycle_cap::{Self, MarketLifecycleCap},
    market_manager::{Self, CadenceConfig, MarketManager},
    pause_cap::{Self, PauseCap},
    plp::{Self, PoolValuationProof, PoolVault},
    pool_valuation_cap::{Self, PoolValuationCap},
    protocol_config::{Self, ProtocolConfig}
};
use propbook::registry::OracleRegistry;
use sui::{clock::Clock, dynamic_field as df, vec_set::{Self, VecSet}};

use fun df::add as UID.add;
use fun df::borrow as UID.borrow;
use fun df::borrow_mut as UID.borrow_mut;
use fun df::exists as UID.exists_;

const EPauseCapNotValid: u64 = 0;
const ELifecycleCapNotValid: u64 = 1;
const ELifecycleCapNotFound: u64 = 2;
const EPoolValuationCapNotValid: u64 = 3;
const EPoolValuationCapNotFound: u64 = 4;
const EUnexpectedExpiry: u64 = 5;

/// The band the unbanded creation entrypoints request: it narrows nothing, so the
/// market keeps the band it copied, its underlying's own or the template's. Constants rather than literals and
/// `std::u64::max_value!()`, which expand at each call site, to save package bytes.
const OPEN_MIN_ENTRY_PROBABILITY: u64 = 0;
const OPEN_MAX_ENTRY_PROBABILITY: u64 = 18_446_744_073_709_551_615;

/// Shared registry for setup, capabilities, and market creation entrypoints.
public struct Registry has key {
    id: UID,
    /// Market identity, cadence deployment terms, underlying watermarks, and uniqueness.
    market_manager: MarketManager,
    /// IDs of `PauseCap` objects currently authorized to use pause-only entries.
    /// Admin mints into this set and revokes from it.
    allowed_pause_caps: VecSet<ID>,
    /// IDs of `MarketLifecycleCap` objects currently authorized to create expiry
    /// markets. Admin mints into this set and revokes from it.
    allowed_lifecycle_caps: VecSet<ID>,
    /// IDs of `PoolValuationCap` objects currently authorized to start the
    /// full-pool valuation. Admin mints into this set and revokes from it.
    allowed_pool_valuation_caps: VecSet<ID>,
}

/// Dynamic-field key of the registry's cadence table: a `vector<u64>` of cadence
/// periods in milliseconds, indexed by cadence ID. Absent until the first
/// `add_cadence`, when it is created from `market_manager::bs_per`.
public struct CadencePeriodsKey() has copy, drop, store;

// === Public Functions ===

/// Return the registry object ID for external discovery and PTB construction.
public fun id(registry: &Registry): ID {
    registry.id.to_inner()
}

/// Resolve an expiry market ID for external discovery and PTB construction.
public fun expiry_market_id(
    registry: &Registry,
    propbook_underlying_id: u32,
    expiry: u64,
): Option<ID> {
    registry.market_manager.em_id(propbook_underlying_id, expiry)
}

/// Return deployment policy for SDK and devInspect market discovery.
public fun cadence_config(
    registry: &Registry,
    propbook_underlying_id: u32,
    cadence_id: u8,
): CadenceConfig {
    registry.market_manager.cd_cf(&registry.cd_prs(), propbook_underlying_id, cadence_id)
}

/// Return one underlying's complete deployment policy as a single coherent
/// snapshot, for off-chain consumers (SDK and devInspect cadence discovery by
/// the keeper, price updater, and dashboard) that would otherwise need one
/// read per cadence. The vector holds one entry per cadence in `cadence_periods`,
/// indexed by cadence ID; disabled cadences are present as their all-zero
/// configuration. Aborts if the underlying is not registered.
public fun cadence_configs(
    registry: &Registry,
    propbook_underlying_id: u32,
): vector<CadenceConfig> {
    registry.market_manager.cd_cfs(&registry.cd_prs(), propbook_underlying_id)
}

/// Return every cadence's period in milliseconds, indexed by cadence ID, for
/// devInspect cadence discovery by the keeper, price collector, and dashboard.
/// The table starts with the six built-in cadences and grows through `add_cadence`;
/// read it in the same transaction as `cadence_configs` for a consistent pair.
public fun cadence_periods(registry: &Registry): vector<u64> {
    registry.cd_prs()
}

// === PauseCap Lifecycle (admin) ===

/// Mint a new `PauseCap`. This bypasses the version gate so emergency pause
/// authority remains available from a package version below the runtime floor.
public fun mint_pause_cap(
    registry: &mut Registry,
    _admin_cap: &AdminCap,
    ctx: &mut TxContext,
): PauseCap {
    let cap = pause_cap::new(ctx);
    registry.allowed_pause_caps.insert(cap.id());
    cap
}

/// Revoke a previously minted `PauseCap` by ID. Admin-only.
public fun revoke_pause_cap(registry: &mut Registry, _admin_cap: &AdminCap, pause_cap_id: ID) {
    assert!(registry.allowed_pause_caps.contains(&pause_cap_id), EPauseCapNotValid);
    registry.allowed_pause_caps.remove(&pause_cap_id);
}

// === MarketLifecycleCap Lifecycle (admin) ===

/// Mint a version-gated `MarketLifecycleCap` with market-creation authority.
public fun mint_lifecycle_cap(
    registry: &mut Registry,
    config: &ProtocolConfig,
    _admin_cap: &AdminCap,
    ctx: &mut TxContext,
): MarketLifecycleCap {
    config.chk_version();
    let cap = market_lifecycle_cap::new(ctx);
    registry.allowed_lifecycle_caps.insert(cap.id());
    cap
}

/// Revoke a `MarketLifecycleCap` by ID without applying the version gate.
public fun revoke_lifecycle_cap(
    registry: &mut Registry,
    _admin_cap: &AdminCap,
    lifecycle_cap_id: ID,
) {
    assert!(registry.allowed_lifecycle_caps.contains(&lifecycle_cap_id), ELifecycleCapNotFound);
    registry.allowed_lifecycle_caps.remove(&lifecycle_cap_id);
}

// === PoolValuationCap Lifecycle (admin) ===

/// Mint a version-gated `PoolValuationCap` with authority to start the full-pool
/// valuation.
public fun mint_pool_valuation_cap(
    registry: &mut Registry,
    _admin_cap: &AdminCap,
    config: &ProtocolConfig,
    ctx: &mut TxContext,
): PoolValuationCap {
    config.chk_version();
    let cap = pool_valuation_cap::new(ctx);
    registry.allowed_pool_valuation_caps.insert(cap.id());
    cap
}

/// Revoke a `PoolValuationCap` by ID without applying the version gate.
public fun revoke_pool_valuation_cap(
    registry: &mut Registry,
    _admin_cap: &AdminCap,
    pool_valuation_cap_id: ID,
) {
    assert!(
        registry.allowed_pool_valuation_caps.contains(&pool_valuation_cap_id),
        EPoolValuationCapNotFound,
    );
    registry.allowed_pool_valuation_caps.remove(&pool_valuation_cap_id);
}

/// Generate a transaction-local proof that `pool_valuation_cap` is currently
/// allowlisted. `plp::start_pool_valuation` takes the proof by value so a revoked
/// cap cannot start a valuation.
public fun generate_pool_valuation_proof(
    registry: &Registry,
    pool_valuation_cap: &PoolValuationCap,
): PoolValuationProof {
    registry.ck_pvc(pool_valuation_cap);
    plp::nw_prf()
}

// === Emergency Pause (PauseCap) ===

/// Force `trading_paused = true` via a valid `PauseCap`. One-way.
public fun pause_trading_pause_cap(
    config: &mut ProtocolConfig,
    registry: &Registry,
    pause_cap: &PauseCap,
) {
    registry.ck_pc(pause_cap);
    config.ps_all();
}

/// Force the protocol-wide emergency freeze via a valid `PauseCap`. One-way;
/// admin's `protocol_config::set_frozen` is needed to lift the freeze.
public fun freeze_protocol_pause_cap(
    config: &mut ProtocolConfig,
    registry: &Registry,
    pause_cap: &PauseCap,
) {
    registry.ck_pc(pause_cap);
    config.fz_all();
}

/// Force `mint_paused = true` on a single expiry market via a valid `PauseCap`.
/// One-way; admin's `expiry_market::set_mint_paused` is needed to unpause.
public fun pause_expiry_market_mint_pause_cap(
    market: &mut ExpiryMarket,
    registry: &Registry,
    pause_cap: &PauseCap,
) {
    registry.ck_pc(pause_cap);
    market.ps_mnt();
}

/// Record admin approval of one Propbook underlying. Source IDs and canonical
/// oracle object IDs remain owned by Propbook; this row only gates which
/// underlyings Predict will build markets on and stores deployment watermarks.
public fun register_underlying(
    registry: &mut Registry,
    config: &ProtocolConfig,
    _admin_cap: &AdminCap,
    propbook_underlying_id: u32,
) {
    config.chk_version();
    registry.market_manager.reg_un(propbook_underlying_id);
}

/// Append a cadence with period `period_ms` to the cadence table and return its ID.
/// The period is a whole number of minutes, at most one year, and not already in the
/// table, which holds at most 16 cadences. A new cadence is disabled on every
/// underlying until `set_template_cadence_config` sets its terms; periods never
/// change, so retire a cadence by disabling it.
public fun add_cadence(
    registry: &mut Registry,
    config: &ProtocolConfig,
    _admin_cap: &AdminCap,
    period_ms: u64,
): u8 {
    config.chk_version();
    let registry_id = registry.id();
    if (!registry.id.exists_(CadencePeriodsKey())) {
        registry.id.add(CadencePeriodsKey(), market_manager::bs_per());
    };
    let cadence_id = market_manager::ad_per(
        registry.id.borrow_mut(CadencePeriodsKey()),
        period_ms,
    );
    config_events::cd_add(registry_id, cadence_id, period_ms);
    cadence_id
}

/// Set all deployment terms for one underlying's cadence. Passing zero for all
/// five values disables the cadence; otherwise all values must be nonzero and
/// valid. Aborts if the underlying's enabled windows would sum past the pool's
/// live-market cap.
public fun set_template_cadence_config(
    registry: &mut Registry,
    config: &ProtocolConfig,
    _admin_cap: &AdminCap,
    propbook_underlying_id: u32,
    cadence_id: u8,
    tick_size: u64,
    admission_tick_size: u64,
    max_expiry_allocation: u64,
    initial_expiry_cash: u64,
    window_size: u64,
) {
    config.chk_version();
    let periods = registry.cd_prs();
    registry
        .market_manager
        .st_tcc(
            &periods,
            propbook_underlying_id,
            cadence_id,
            tick_size,
            admission_tick_size,
            max_expiry_allocation,
            initial_expiry_cash,
            window_size,
        );
    config_events::cd_upd(
        registry.id(),
        propbook_underlying_id,
        cadence_id,
        tick_size,
        admission_tick_size,
        max_expiry_allocation,
        initial_expiry_cash,
        window_size,
    );
}

/// Create the next deployable `ExpiryMarket` for one cadence on a Propbook underlying.
///
/// Requires an allowlisted lifecycle capability, a registered underlying with all
/// canonical feed objects bound, and an enabled cadence with a deployable slot.
/// Slots owned by a longer enabled cadence and existing markets are skipped. The
/// market snapshots cadence and expiry policy, starts with zero cash, and cannot
/// mint until pool rebalancing funds it. Live pricing reads current Propbook bindings.
public fun create_and_share_expiry_market(
    registry: &mut Registry,
    pool_vault: &mut PoolVault,
    config: &ProtocolConfig,
    propbook_registry: &OracleRegistry,
    lifecycle_cap: &MarketLifecycleCap,
    propbook_underlying_id: u32,
    cadence_id: u8,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    registry.create_and_share_expiry_market_with_band(
        pool_vault,
        config,
        propbook_registry,
        lifecycle_cap,
        propbook_underlying_id,
        cadence_id,
        option::none(),
        OPEN_MIN_ENTRY_PROBABILITY,
        OPEN_MAX_ENTRY_PROBABILITY,
        clock,
        ctx,
    )
}

/// `create_and_share_expiry_market`, aborting unless the deployable expiry is
/// `expected_expiry`. A keeper that planned the expiry off chain uses this so that a
/// stale view of the cadence table fails instead of creating an unplanned market.
public fun create_and_share_expiry_market_at(
    registry: &mut Registry,
    pool_vault: &mut PoolVault,
    config: &ProtocolConfig,
    propbook_registry: &OracleRegistry,
    lifecycle_cap: &MarketLifecycleCap,
    propbook_underlying_id: u32,
    cadence_id: u8,
    expected_expiry: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    registry.create_and_share_expiry_market_with_band(
        pool_vault,
        config,
        propbook_registry,
        lifecycle_cap,
        propbook_underlying_id,
        cadence_id,
        option::some(expected_expiry),
        OPEN_MIN_ENTRY_PROBABILITY,
        OPEN_MAX_ENTRY_PROBABILITY,
        clock,
        ctx,
    )
}

/// `create_and_share_expiry_market` with the new market's mint entry band narrowed
/// to `[min_entry_probability, max_entry_probability]`, aborting unless the deployable
/// expiry is `expected_expiry` when that is set. The other two creation entrypoints
/// call this with `[0, u64::MAX]`, which keeps the copied band: the underlying's own
/// when it has a fee schedule (`protocol_config::set_underlying_fees`), otherwise the
/// template's.
///
/// The band can only tighten: each side keeps the tighter of the requested value and
/// the copied band's, so a looser bound leaves that side at the copied band's, and the
/// call aborts when the two bands do not overlap. Like every
/// snapshotted term, the band is fixed for the market's life, and `MarketCreated`
/// reports it. A keeper uses this to admit fewer mints in markets open across a
/// chosen window.
public fun create_and_share_expiry_market_with_band(
    registry: &mut Registry,
    pool_vault: &mut PoolVault,
    config: &ProtocolConfig,
    propbook_registry: &OracleRegistry,
    lifecycle_cap: &MarketLifecycleCap,
    propbook_underlying_id: u32,
    cadence_id: u8,
    expected_expiry: Option<u64>,
    min_entry_probability: u64,
    max_entry_probability: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    config.chk_version();
    registry.ck_lcc(lifecycle_cap);
    config.chk_trading();
    // Deliberately NOT gated on the valuation flag: creation moves no cash
    // (`plp::rg_exp` records targets; funding is a later rebalance), an
    // in-flight flush's expected set is frozen at its snapshot so the new market
    // is simply not part of it, and funding it mid-window cannot reach the mark
    // — every figure it reads was frozen at the snapshot instant, which counts
    // that cash as the idle it then was. The market joins the next flush's
    // snapshot. Gating here would gap a fast market cadence for as long as a
    // stalled flush holds the flag.
    let mut strike_exposure_config = config.se_for(propbook_underlying_id);
    let (min_entry_probability, max_entry_probability) = strike_exposure_config.narrow(
        min_entry_probability,
        max_entry_probability,
    );
    let periods = registry.cd_prs();
    let deployable = registry
        .market_manager
        .next_deploy(&periods, propbook_registry, propbook_underlying_id, cadence_id, clock);
    let expiry = deployable.expiry();
    expected_expiry.do!(|expected| assert!(expiry == expected, EUnexpectedExpiry));
    let tick_size = deployable.tick_size();
    let admission_tick_size = deployable.adm_ts();
    // `ExpiryPnl` reports this stored time as the market's cadence-period start
    // (`period_start_ms`), so changing the lookback changes that event field's meaning.
    let reference_tick_source_timestamp_ms = expiry - market_manager::cd_per(&periods, cadence_id);
    let max_expiry_allocation = deployable.mx_alc();
    let initial_expiry_cash = deployable.in_csh();
    let pool_vault_id = pool_vault.id();
    let base_fee = strike_exposure_config.base_fee();
    let min_fee = strike_exposure_config.min_fee();
    let window_ms = strike_exposure_config.efw_ms();
    let max_multiplier = strike_exposure_config.efm_ml();
    let expiry_market_id = expiry_market::create_and_share(
        config,
        strike_exposure_config,
        propbook_underlying_id,
        expiry,
        tick_size,
        admission_tick_size,
        reference_tick_source_timestamp_ms,
        max_expiry_allocation,
        ctx,
    );
    pool_vault.rg_exp(
        expiry_market_id,
        expiry,
        max_expiry_allocation,
        initial_expiry_cash,
        config.fee_incentive_lifetime_cap_rate(),
        clock,
    );
    registry
        .market_manager
        .note_expiry(&periods, propbook_underlying_id, cadence_id, expiry, expiry_market_id);
    // The fee terms and band come from the market's own snapshot. Backing-buffer lambda
    // and the inventory-impact rate are never per underlying, so the template's are the
    // market's. A term an underlying's schedule ever overrides must be passed like the fees.
    config_events::mk_new(
        expiry_market_id,
        pool_vault_id,
        propbook_underlying_id,
        expiry,
        tick_size,
        admission_tick_size,
        max_expiry_allocation,
        initial_expiry_cash,
        config.se_tpl(),
        base_fee,
        min_fee,
        window_ms,
        max_multiplier,
        min_entry_probability,
        max_entry_probability,
    );

    expiry_market_id
}

/// Create a derived shared BuilderCode for the caller and index.
public fun create_and_share_builder_code(
    registry: &mut Registry,
    config: &ProtocolConfig,
    index: u64,
    ctx: &mut TxContext,
): ID {
    config.chk_version();
    builder_code::create_and_share(&mut registry.id, index, ctx)
}

// === Private Functions ===

/// Create and share protocol setup objects and transfer root authority to the publisher.
fun init(ctx: &mut TxContext) {
    let (registry, admin_cap) = nw_reg(ctx);
    let _ = protocol_config::create_and_share(ctx);
    transfer::share_object(registry);
    transfer::public_transfer(admin_cap, ctx.sender());
}

/// new_registry
///
/// Construct registry state and its root capability.
fun nw_reg(ctx: &mut TxContext): (Registry, AdminCap) {
    (
        Registry {
            id: object::new(ctx),
            market_manager: market_manager::new(ctx),
            allowed_pause_caps: vec_set::empty(),
            allowed_lifecycle_caps: vec_set::empty(),
            allowed_pool_valuation_caps: vec_set::empty(),
        },
        admin::new(ctx),
    )
}

/// check_pause_cap
///
/// Abort unless the supplied `PauseCap` was minted by admin and not revoked.
fun ck_pc(registry: &Registry, pause_cap: &PauseCap) {
    assert!(registry.allowed_pause_caps.contains(&pause_cap.id()), EPauseCapNotValid);
}

/// check_lifecycle_cap
///
/// Abort unless the supplied `MarketLifecycleCap` was minted by admin and not
/// revoked.
fun ck_lcc(registry: &Registry, cap: &MarketLifecycleCap) {
    assert!(registry.allowed_lifecycle_caps.contains(&cap.id()), ELifecycleCapNotValid);
}

/// check_pool_valuation_cap
///
/// Abort unless the supplied `PoolValuationCap` was minted by admin and not
/// revoked.
fun ck_pvc(registry: &Registry, cap: &PoolValuationCap) {
    assert!(registry.allowed_pool_valuation_caps.contains(&cap.id()), EPoolValuationCapNotValid);
}

/// cadence_periods
///
/// The cadence table: the stored periods once `add_cadence` has run, else the
/// built-in six.
fun cd_prs(registry: &Registry): vector<u64> {
    if (registry.id.exists_(CadencePeriodsKey())) *registry.id.borrow(CadencePeriodsKey())
    else market_manager::bs_per()
}

// === Test-Only Functions ===

#[test_only]
/// Initialize registry and admin cap for tests, returning the registry ID.
public fun init_for_testing(ctx: &mut TxContext): ID {
    let (registry, admin_cap) = nw_reg(ctx);
    let registry_id = registry.id();
    let _ = protocol_config::create_and_share(ctx);
    transfer::share_object(registry);
    transfer::public_transfer(admin_cap, ctx.sender());

    registry_id
}
