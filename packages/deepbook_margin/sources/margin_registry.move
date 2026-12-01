// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Registry holds all margin pools.
module deepbook_margin::margin_registry;

use deepbook::{constants, math, pool::Pool};
use deepbook_margin::margin_constants;
use std::{string::String, type_name::{Self, TypeName}};
use sui::{
    clock::Clock,
    dynamic_field as df,
    event,
    table::{Self, Table},
    vec_map::{Self, VecMap},
    vec_set::{Self, VecSet},
    versioned::{Self, Versioned}
};

use fun df::add as UID.add;
use fun df::borrow as UID.borrow;
use fun df::borrow_mut as UID.borrow_mut;
use fun df::exists_with_type as UID.exists_with_type;
use fun df::remove as UID.remove;

// === Errors ===
const EInvalidRiskParam: u64 = 1;
const EPoolAlreadyRegistered: u64 = 2;
const EPoolNotRegistered: u64 = 3;
const EPoolNotEnabled: u64 = 4;
const EPoolAlreadyEnabled: u64 = 5;
const EPoolAlreadyDisabled: u64 = 6;
const EMarginPoolAlreadyExists: u64 = 7;
const EMarginPoolDoesNotExists: u64 = 8;
const EMaintainerCapNotValid: u64 = 9;
const EPackageVersionDisabled: u64 = 10;
const EVersionAlreadyEnabled: u64 = 11;
const EVersionNotEnabled: u64 = 12;
const EMaxMarginManagersReached: u64 = 13;
const EPauseCapNotValid: u64 = 14;
const EMarginManagerNotRegistered: u64 = 15;
const EPriceDeviationTooHigh: u64 = 16;
const EPriceUpdateRequired: u64 = 17;
const EPriceNotInitialized: u64 = 18;
const EToleranceTooLow: u64 = 19;
const EToleranceTooHigh: u64 = 20;
const EMaxPriceAgeTooLow: u64 = 21;
const EMaxPriceAgeTooHigh: u64 = 22;
const EInvalidOrderTtl: u64 = 23;
const EPriceToleranceExceedsLiquidationBuffer: u64 = 24;

public struct MARGIN_REGISTRY has drop {}

// === Structs ===
public struct MarginRegistry has key {
    id: UID,
    inner: Versioned,
}

public struct MarginRegistryInner has store {
    registry_id: ID,
    allowed_versions: VecSet<u64>,
    pool_registry: Table<ID, PoolConfig>,
    margin_pools: Table<TypeName, ID>,
    margin_managers: Table<address, VecSet<ID>>,
    allowed_maintainers: VecSet<ID>,
    allowed_pause_caps: VecSet<ID>,
}

public struct PoolConfig has copy, drop, store {
    base_margin_pool_id: ID,
    quote_margin_pool_id: ID,
    risk_ratios: RiskRatios,
    user_liquidation_reward: u64, // fractional reward for liquidating a position, in 9 decimals
    pool_liquidation_reward: u64, // fractional reward for the pool, in 9 decimals
    enabled: bool, // whether the pool is enabled for margin trading
    extra_fields: VecMap<String, u64>,
}

public struct RiskRatios has copy, drop, store {
    min_withdraw_risk_ratio: u64,
    min_borrow_risk_ratio: u64,
    liquidation_risk_ratio: u64,
    target_liquidation_risk_ratio: u64,
}

public struct ConfigKey<phantom Config> has copy, drop, store {}

/// Dynamic field key for storing current price of a pool
public struct CurrentPriceKey has copy, drop, store {
    pool_id: ID,
}

/// Stored current price data for a pool
public struct CurrentPriceData has store {
    price: u64,
    last_price_update_ms: u64,
    tolerance: u64,
    max_price_age_ms: u64,
}

/// Dynamic field key for storing the per-pool max limit-order TTL (in ms).
/// Stored value is `u64`; absent means use `margin_constants::default_max_order_ttl_ms()`.
public struct MaxOrderTtlKey(ID) has copy, drop, store;

/// Dynamic field key for the per-pool `min_open_risk_ratio` override (9
/// decimals). Stored value is `u64`; absent means use the midpoint of
/// `liquidation_risk_ratio` and `min_borrow_risk_ratio`.
public struct MinOpenRiskRatioKey(ID) has copy, drop, store;

// === Caps ===
public struct MarginAdminCap has key, store {
    id: UID,
}

public struct MarginPauseCap has key, store {
    id: UID,
}

public struct MaintainerCap has key, store {
    id: UID,
}

public struct MarginPoolCap has key, store {
    id: UID,
    margin_pool_id: ID,
}

// === Events ===
public struct MaintainerCapUpdated has copy, drop {
    maintainer_cap_id: ID,
    allowed: bool,
    timestamp: u64,
}

public struct PauseCapUpdated has copy, drop {
    pause_cap_id: ID,
    allowed: bool,
    timestamp: u64,
}

public struct DeepbookPoolRegistered has copy, drop {
    pool_id: ID,
    config: PoolConfig,
    timestamp: u64,
}

public struct DeepbookPoolUpdated has copy, drop {
    pool_id: ID,
    enabled: bool,
    timestamp: u64,
}

public struct DeepbookPoolConfigUpdated has copy, drop {
    pool_id: ID,
    config: PoolConfig,
    timestamp: u64,
}

public struct CurrentPriceUpdated has copy, drop {
    pool_id: ID,
    price: u64,
    timestamp: u64,
}

public struct PriceToleranceUpdated has copy, drop {
    pool_id: ID,
    tolerance: u64,
    timestamp: u64,
}

public struct MaxPriceAgeUpdated has copy, drop {
    pool_id: ID,
    max_age_ms: u64,
    timestamp: u64,
}

public struct MaxOrderTtlUpdated has copy, drop {
    pool_id: ID,
    max_order_ttl_ms: u64,
    timestamp: u64,
}

public struct MinOpenRiskRatioUpdated has copy, drop {
    pool_id: ID,
    min_open_risk_ratio: u64,
    timestamp: u64,
}

fun init(_: MARGIN_REGISTRY, ctx: &mut TxContext) {
    let id = object::new(ctx);
    let margin_registry_inner = MarginRegistryInner {
        registry_id: id.to_inner(),
        allowed_versions: vec_set::singleton(margin_constants::margin_version()),
        pool_registry: table::new(ctx),
        margin_pools: table::new(ctx),
        margin_managers: table::new(ctx),
        allowed_maintainers: vec_set::empty(),
        allowed_pause_caps: vec_set::empty(),
    };

    let registry = MarginRegistry {
        id,
        inner: versioned::create(margin_constants::margin_version(), margin_registry_inner, ctx),
    };
    let margin_admin_cap = MarginAdminCap { id: object::new(ctx) };
    transfer::share_object(registry);
    transfer::public_transfer(margin_admin_cap, ctx.sender());
}

// === Public Functions * ADMIN * ===
/// Mint a `MaintainerCap`, only admin can mint a `MaintainerCap`.
/// This function does not have version restrictions
public fun mint_maintainer_cap(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    clock: &Clock,
    ctx: &mut TxContext,
): MaintainerCap {
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    let id = object::new(ctx);
    self.allowed_maintainers.insert(id.to_inner());

    event::emit(MaintainerCapUpdated {
        maintainer_cap_id: id.to_inner(),
        allowed: true,
        timestamp: clock.timestamp_ms(),
    });

    MaintainerCap {
        id,
    }
}

/// Revoke a `MaintainerCap`. Only the admin can revoke a `MaintainerCap`.
/// This function does not have version restrictions
public fun revoke_maintainer_cap(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    maintainer_cap_id: ID,
    clock: &Clock,
) {
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    assert!(self.allowed_maintainers.contains(&maintainer_cap_id), EMaintainerCapNotValid);
    self.allowed_maintainers.remove(&maintainer_cap_id);

    event::emit(MaintainerCapUpdated {
        maintainer_cap_id,
        allowed: false,
        timestamp: clock.timestamp_ms(),
    });
}

/// Register a margin pool for margin trading with existing margin pools
public fun register_deepbook_pool<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    pool_config: PoolConfig,
    clock: &Clock,
) {
    let inner = self.load_inner_mut();
    let pool_id = pool.id();
    assert!(!inner.pool_registry.contains(pool_id), EPoolAlreadyRegistered);

    // A fresh pool runs at `default_price_tolerance()` until `set_price_tolerance`
    // overrides it, so its liquidation buffer must cover that default: a single
    // self-fill overpays by up to the tolerance, and `buffer >= tolerance` bounds the
    // worst-case deferred fill to `1 - tolerance^2` (a `tolerance^2` sliver, negligible
    // at sane tolerances; see move.md). This is gated here (admission), NOT in the
    // `new_pool_config` builder — `set_price_tolerance` / `update_risk_params` re-check
    // against the pool's *actual* tolerance, so a higher-leverage pool (liquidation
    // below `1 + default_tolerance`) is reachable by tightening the tolerance first and
    // then lowering liquidation via `update_risk_params`.
    assert!(
        margin_constants::default_price_tolerance() + constants::float_scaling()
            <= pool_config.risk_ratios.liquidation_risk_ratio,
        EPriceToleranceExceedsLiquidationBuffer,
    );

    inner.pool_registry.add(pool_id, pool_config);

    event::emit(DeepbookPoolRegistered {
        pool_id,
        config: pool_config,
        timestamp: clock.timestamp_ms(),
    });
}

/// Enables a deepbook pool for margin trading.
public fun enable_deepbook_pool<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    clock: &Clock,
) {
    let inner = self.load_inner_mut();
    let pool_id = pool.id();
    assert!(inner.pool_registry.contains(pool_id), EPoolNotRegistered);

    let config = inner.pool_registry.borrow_mut(pool_id);
    assert!(config.enabled == false, EPoolAlreadyEnabled);
    config.enabled = true;

    event::emit(DeepbookPoolUpdated {
        pool_id,
        enabled: true,
        timestamp: clock.timestamp_ms(),
    });
}

/// Disables a deepbook pool from margin trading. Only reduce only orders, cancels, and withdraw settled amounts are allowed.
public fun disable_deepbook_pool<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    clock: &Clock,
) {
    let inner = self.load_inner_mut();
    let pool_id = pool.id();
    assert!(inner.pool_registry.contains(pool_id), EPoolNotRegistered);

    let config = inner.pool_registry.borrow_mut(pool_id);
    assert!(config.enabled == true, EPoolAlreadyDisabled);
    config.enabled = false;

    event::emit(DeepbookPoolUpdated {
        pool_id,
        enabled: false,
        timestamp: clock.timestamp_ms(),
    });
}

/// Puts a deepbook pool in reduce-only mode. It works at any time, including
/// while margin or spot is paused: it skips the margin version gate, like
/// `enable_version`, and identifies the pool by object id because `pool.id()`
/// aborts once a spot pause is swept to the pool. It can only close a pool, and
/// does nothing if it's already closed, so an incident can close a pair before
/// a re-enable runs.
public fun disable_deepbook_pool_ungated<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    let inner: &mut MarginRegistryInner = self.inner.load_value_mut();
    assert!(inner.pool_registry.contains(pool_id), EPoolNotRegistered);

    let config = inner.pool_registry.borrow_mut(pool_id);
    if (config.enabled) {
        config.enabled = false;
        event::emit(DeepbookPoolUpdated {
            pool_id,
            enabled: false,
            timestamp: clock.timestamp_ms(),
        });
    };
}

/// Updates risk params for a deepbook pool as the admin.
public fun update_risk_params<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    pool_config: PoolConfig,
    clock: &Clock,
) {
    // Lowering liquidation shrinks the buffer; re-check it still covers the effective
    // price tolerance (the stored override if set, else the default a fresh price uses)
    // so the pair can't drift into `buffer < tolerance` (see register_deepbook_pool).
    let price_key = CurrentPriceKey { pool_id: pool.id() };
    let effective_tolerance = if (
        self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(price_key)
    ) {
        self.id.borrow<CurrentPriceKey, CurrentPriceData>(price_key).tolerance
    } else {
        margin_constants::default_price_tolerance()
    };
    assert!(
        effective_tolerance + constants::float_scaling()
            <= pool_config.risk_ratios.liquidation_risk_ratio,
        EPriceToleranceExceedsLiquidationBuffer,
    );

    let inner = self.load_inner_mut();
    let pool_id = pool.id();
    assert!(inner.pool_registry.contains(pool_id), EPoolNotRegistered);

    let prev_config = inner.pool_registry.remove(pool_id);
    assert!(
        pool_config.risk_ratios.liquidation_risk_ratio <= prev_config
            .risk_ratios
            .liquidation_risk_ratio,
        EInvalidRiskParam,
    );
    assert!(prev_config.enabled, EPoolNotEnabled);

    // Validate new risk parameters
    assert!(
        pool_config.risk_ratios.min_borrow_risk_ratio < pool_config
            .risk_ratios
            .min_withdraw_risk_ratio,
        EInvalidRiskParam,
    );
    assert!(
        pool_config.risk_ratios.liquidation_risk_ratio < pool_config
            .risk_ratios
            .min_borrow_risk_ratio,
        EInvalidRiskParam,
    );
    assert!(
        pool_config.risk_ratios.liquidation_risk_ratio < pool_config
            .risk_ratios
            .target_liquidation_risk_ratio,
        EInvalidRiskParam,
    );
    assert!(
        pool_config.risk_ratios.liquidation_risk_ratio >= constants::float_scaling(),
        EInvalidRiskParam,
    );

    inner.pool_registry.add(pool_id, pool_config);

    event::emit(DeepbookPoolConfigUpdated {
        pool_id,
        config: pool_config,
        timestamp: clock.timestamp_ms(),
    });
}

/// Add Pyth Config to the MarginRegistry.
public fun add_config<Config: store + drop>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    config: Config,
) {
    self.load_inner();
    self.id.add(ConfigKey<Config> {}, config);
}

/// Remove Pyth Config from the MarginRegistry.
public fun remove_config<Config: store + drop>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
): Config {
    self.load_inner();
    self.id.remove(ConfigKey<Config> {})
}

/// Enables a package version
/// Only Admin can enable a package version
/// This function does not have version restrictions
public fun enable_version(self: &mut MarginRegistry, version: u64, _admin_cap: &MarginAdminCap) {
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    assert!(!self.allowed_versions.contains(&version), EVersionAlreadyEnabled);
    self.allowed_versions.insert(version);
}

/// Disables a package version
/// Only Admin can disable a package version
/// This function does not have version restrictions
public fun disable_version(self: &mut MarginRegistry, version: u64, _admin_cap: &MarginAdminCap) {
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    assert!(self.allowed_versions.contains(&version), EVersionNotEnabled);
    self.allowed_versions.remove(&version);
}

/// Disables a package version
/// Pause Cap must be valid and can disable the version
/// This function does not have version restrictions
public fun disable_version_pause_cap(
    self: &mut MarginRegistry,
    version: u64,
    pause_cap: &MarginPauseCap,
) {
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    assert!(self.allowed_pause_caps.contains(&pause_cap.id.to_inner()), EPauseCapNotValid);
    assert!(self.allowed_versions.contains(&version), EVersionNotEnabled);
    self.allowed_versions.remove(&version);
}

/// Mint a pause cap
/// Only Admin can mint a pause cap
/// This function does not have version restrictions
public fun mint_pause_cap(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    clock: &Clock,
    ctx: &mut TxContext,
): MarginPauseCap {
    let id = object::new(ctx);
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    self.allowed_pause_caps.insert(id.to_inner());

    event::emit(PauseCapUpdated {
        pause_cap_id: id.to_inner(),
        allowed: true,
        timestamp: clock.timestamp_ms(),
    });
    MarginPauseCap { id }
}

/// Revoke a pause cap
/// Only Admin can revoke a pause cap
/// This function does not have version restrictions
public fun revoke_pause_cap(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    clock: &Clock,
    pause_cap_id: ID,
) {
    let self: &mut MarginRegistryInner = self.inner.load_value_mut();
    assert!(self.allowed_pause_caps.contains(&pause_cap_id), EPauseCapNotValid);
    self.allowed_pause_caps.remove(&pause_cap_id);

    event::emit(PauseCapUpdated {
        pause_cap_id,
        allowed: false,
        timestamp: clock.timestamp_ms(),
    });
}

/// Set price deviation tolerance for a pool
/// tolerance is in 9 decimals where 1.0 = 1_000_000_000 (e.g., 100_000_000 = 0.1 = 10%)
/// Only Admin can set tolerance
/// Requires price to be initialized first via update_current_price
public fun set_price_tolerance<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    tolerance: u64,
    clock: &Clock,
) {
    assert!(tolerance >= margin_constants::min_price_tolerance(), EToleranceTooLow);
    assert!(tolerance <= margin_constants::max_price_tolerance(), EToleranceTooHigh);

    self.load_inner();
    let pool_id = pool.id();
    let key = CurrentPriceKey { pool_id };

    assert!(self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(key), EPriceNotInitialized);

    // Keep the tolerance within the liquidation buffer (see register_deepbook_pool): a single
    // self-fill can lower a danger-band short's ratio by ~tolerance, so require
    // `tolerance + 1.0 <= liquidation_risk_ratio`.
    assert!(
        tolerance + constants::float_scaling() <= self.liquidation_risk_ratio(pool_id),
        EPriceToleranceExceedsLiquidationBuffer,
    );

    let price_data: &mut CurrentPriceData = self.id.borrow_mut(key);
    price_data.tolerance = tolerance;

    event::emit(PriceToleranceUpdated {
        pool_id,
        tolerance,
        timestamp: clock.timestamp_ms(),
    });
}

/// Set maximum price age in milliseconds for a pool
/// Only Admin can set max price age
/// Requires price to be initialized first via update_current_price
public fun set_max_price_age<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    max_age_ms: u64,
    clock: &Clock,
) {
    assert!(max_age_ms >= margin_constants::min_price_age_ms(), EMaxPriceAgeTooLow);
    assert!(max_age_ms <= margin_constants::max_price_age_ms(), EMaxPriceAgeTooHigh);

    self.load_inner();
    let pool_id = pool.id();
    let key = CurrentPriceKey { pool_id };

    assert!(self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(key), EPriceNotInitialized);

    let price_data: &mut CurrentPriceData = self.id.borrow_mut(key);
    price_data.max_price_age_ms = max_age_ms;

    event::emit(MaxPriceAgeUpdated {
        pool_id,
        max_age_ms,
        timestamp: clock.timestamp_ms(),
    });
}

/// Set the maximum lifetime (in ms) of margin limit orders for a pool.
/// User-supplied `expire_timestamp` on margin limit-order placements is
/// clamped to at most `now + max_order_ttl_ms`. Bounds margin orders'
/// exposure to stale-price exploitation if liquidity disappears after
/// placement.
/// Only Admin can set max order TTL.
public fun set_max_order_ttl<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    max_order_ttl_ms: u64,
    clock: &Clock,
) {
    self.load_inner();
    assert!(max_order_ttl_ms >= margin_constants::min_max_order_ttl_ms(), EInvalidOrderTtl);
    assert!(max_order_ttl_ms <= margin_constants::max_max_order_ttl_ms(), EInvalidOrderTtl);

    let pool_id = pool.id();
    let key = MaxOrderTtlKey(pool_id);

    if (self.id.exists_with_type<MaxOrderTtlKey, u64>(key)) {
        let stored: &mut u64 = self.id.borrow_mut(key);
        *stored = max_order_ttl_ms;
    } else {
        self.id.add(key, max_order_ttl_ms);
    };

    event::emit(MaxOrderTtlUpdated {
        pool_id,
        max_order_ttl_ms,
        timestamp: clock.timestamp_ms(),
    });
}

/// Set the per-pool `min_open_risk_ratio` override — the post-trade solvency
/// floor enforced on opening (risk-increasing) orders. Must sit in
/// `(liquidation_risk_ratio, min_borrow_risk_ratio]`: above liquidation so an
/// open can't land in the liquidatable zone, at or below the borrow floor.
/// Absent an override the floor defaults to the midpoint of liquidation and
/// min_borrow. Only Admin can set it.
public fun set_min_open_risk_ratio<BaseAsset, QuoteAsset>(
    self: &mut MarginRegistry,
    _admin_cap: &MarginAdminCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    min_open_risk_ratio: u64,
    clock: &Clock,
) {
    self.load_inner();
    let pool_id = pool.id();
    let liquidation = self.liquidation_risk_ratio(pool_id);
    let min_borrow = self.min_borrow_risk_ratio(pool_id);
    assert!(
        min_open_risk_ratio > liquidation && min_open_risk_ratio <= min_borrow,
        EInvalidRiskParam,
    );

    let key = MinOpenRiskRatioKey(pool_id);
    if (self.id.exists_with_type<MinOpenRiskRatioKey, u64>(key)) {
        let stored: &mut u64 = self.id.borrow_mut(key);
        *stored = min_open_risk_ratio;
    } else {
        self.id.add(key, min_open_risk_ratio);
    };

    event::emit(MinOpenRiskRatioUpdated {
        pool_id,
        min_open_risk_ratio,
        timestamp: clock.timestamp_ms(),
    });
}

// === Public Helper Functions ===
/// Create a PoolConfig with margin pool IDs and risk parameters
/// Enable is false by default, must be enabled after registration
public fun new_pool_config<BaseAsset, QuoteAsset>(
    self: &MarginRegistry,
    min_withdraw_risk_ratio: u64,
    min_borrow_risk_ratio: u64,
    liquidation_risk_ratio: u64,
    target_liquidation_risk_ratio: u64,
    user_liquidation_reward: u64,
    pool_liquidation_reward: u64,
): PoolConfig {
    assert!(min_borrow_risk_ratio < min_withdraw_risk_ratio, EInvalidRiskParam);
    assert!(liquidation_risk_ratio < min_borrow_risk_ratio, EInvalidRiskParam);
    assert!(liquidation_risk_ratio < target_liquidation_risk_ratio, EInvalidRiskParam);
    assert!(liquidation_risk_ratio >= constants::float_scaling(), EInvalidRiskParam);
    assert!(user_liquidation_reward <= constants::float_scaling(), EInvalidRiskParam);
    assert!(pool_liquidation_reward <= constants::float_scaling(), EInvalidRiskParam);
    assert!(
        user_liquidation_reward + pool_liquidation_reward <= constants::float_scaling(),
        EInvalidRiskParam,
    );
    assert!(
        target_liquidation_risk_ratio >
        constants::float_scaling() + user_liquidation_reward + pool_liquidation_reward,
        EInvalidRiskParam,
    );

    PoolConfig {
        base_margin_pool_id: self.get_margin_pool_id<BaseAsset>(),
        quote_margin_pool_id: self.get_margin_pool_id<QuoteAsset>(),
        risk_ratios: RiskRatios {
            min_withdraw_risk_ratio,
            min_borrow_risk_ratio,
            liquidation_risk_ratio,
            target_liquidation_risk_ratio,
        },
        user_liquidation_reward,
        pool_liquidation_reward,
        enabled: false,
        extra_fields: vec_map::empty(),
    }
}

/// Create a PoolConfig with default risk parameters based on leverage
public fun new_pool_config_with_leverage<BaseAsset, QuoteAsset>(
    self: &MarginRegistry,
    leverage: u64,
): PoolConfig {
    self.load_inner();
    assert!(leverage > margin_constants::min_leverage(), EInvalidRiskParam);
    assert!(leverage <= margin_constants::max_leverage(), EInvalidRiskParam);

    let factor = math::div(constants::float_scaling(), leverage - constants::float_scaling());
    let risk_ratios = calculate_risk_ratios(factor);

    self.new_pool_config<BaseAsset, QuoteAsset>(
        risk_ratios.min_withdraw_risk_ratio,
        risk_ratios.min_borrow_risk_ratio,
        risk_ratios.liquidation_risk_ratio,
        risk_ratios.target_liquidation_risk_ratio,
        margin_constants::default_user_liquidation_reward(),
        margin_constants::default_pool_liquidation_reward(),
    )
}

// === Public-View Functions ===
/// Check if a deepbook pool is registered for margin trading
public fun pool_enabled<BaseAsset, QuoteAsset>(
    self: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
): bool {
    let inner = self.load_inner();
    let pool_id = pool.id();
    if (inner.pool_registry.contains(pool_id)) {
        let config = inner.pool_registry.borrow(pool_id);

        config.enabled
    } else {
        false
    }
}

/// Get the margin pool id for the given asset.
public fun get_margin_pool_id<Asset>(self: &MarginRegistry): ID {
    let inner = self.load_inner();
    let key = type_name::with_defining_ids<Asset>();
    assert!(inner.margin_pools.contains(key), EMarginPoolDoesNotExists);

    *inner.margin_pools.borrow<TypeName, ID>(key)
}

/// Get the margin pool IDs for a deepbook pool
public fun get_deepbook_pool_margin_pool_ids(
    self: &MarginRegistry,
    deepbook_pool_id: ID,
): (ID, ID) {
    self.load_inner();
    let config = self.get_pool_config(deepbook_pool_id);
    (config.base_margin_pool_id, config.quote_margin_pool_id)
}

/// Get the margin manager IDs for a given owner
public fun get_margin_manager_ids(self: &MarginRegistry, owner: address): VecSet<ID> {
    let inner = self.load_inner();
    if (inner.margin_managers.contains(owner)) {
        *inner.margin_managers.borrow<address, VecSet<ID>>(owner)
    } else {
        vec_set::empty()
    }
}

public fun can_liquidate(self: &MarginRegistry, deepbook_pool_id: ID, risk_ratio: u64): bool {
    let config = self.get_pool_config(deepbook_pool_id);
    risk_ratio < config.risk_ratios.liquidation_risk_ratio
}

public fun base_margin_pool_id(self: &MarginRegistry, deepbook_pool_id: ID): ID {
    let config = self.get_pool_config(deepbook_pool_id);
    config.base_margin_pool_id
}

public fun quote_margin_pool_id(self: &MarginRegistry, deepbook_pool_id: ID): ID {
    let config = self.get_pool_config(deepbook_pool_id);
    config.quote_margin_pool_id
}

public fun min_withdraw_risk_ratio(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    config.risk_ratios.min_withdraw_risk_ratio
}

public fun min_borrow_risk_ratio(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    config.risk_ratios.min_borrow_risk_ratio
}

public fun liquidation_risk_ratio(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    config.risk_ratios.liquidation_risk_ratio
}

public fun target_liquidation_risk_ratio(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    config.risk_ratios.target_liquidation_risk_ratio
}

/// Post-trade solvency floor for *opening* (risk-increasing) orders, sitting in
/// `(liquidation_risk_ratio, min_borrow_risk_ratio]`. Lets a max-leverage open
/// absorb the opening trade's spread — which lands the post-trade ratio just
/// under the borrow floor — without aborting, while staying above the
/// liquidatable zone. Defaults to the midpoint of liquidation and min_borrow; an
/// admin override (`set_min_open_risk_ratio`) is honored only while it stays in
/// the valid band, so a later risk-param change can't strand it below
/// liquidation.
public fun min_open_risk_ratio(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    self.effective_min_open_risk_ratio(deepbook_pool_id, config)
}

public fun user_liquidation_reward(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    config.user_liquidation_reward
}

public fun pool_liquidation_reward(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let config = self.get_pool_config(deepbook_pool_id);
    config.pool_liquidation_reward
}

public fun allowed_maintainers(self: &MarginRegistry): VecSet<ID> {
    let inner = self.load_inner();
    inner.allowed_maintainers
}

public fun allowed_pause_caps(self: &MarginRegistry): VecSet<ID> {
    let inner = self.load_inner();
    inner.allowed_pause_caps
}

// === Ungated Views ===
// These skip the margin version gate, so they keep working while margin is
// paused. The admin timelock reads them to decide whether a change only
// tightens a setting, and to check its install against the live registry.

/// The registry's `allowed_versions` set, readable while paused.
public fun allowed_versions(self: &MarginRegistry): VecSet<u64> {
    let inner: &MarginRegistryInner = self.inner.load_value();
    inner.allowed_versions
}

/// The pool's price tolerance. Before the pool's first price update, returns
/// the default that update will store.
public fun price_tolerance(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let key = CurrentPriceKey { pool_id: deepbook_pool_id };
    if (self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(key)) {
        self.id.borrow<CurrentPriceKey, CurrentPriceData>(key).tolerance
    } else {
        margin_constants::default_price_tolerance()
    }
}

/// The pool's max price age in ms. Before the pool's first price update,
/// returns the default that update will store.
public fun max_price_age_ms(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let key = CurrentPriceKey { pool_id: deepbook_pool_id };
    if (self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(key)) {
        self.id.borrow<CurrentPriceKey, CurrentPriceData>(key).max_price_age_ms
    } else {
        margin_constants::default_max_price_age_ms()
    }
}

/// Returns the per-pool max limit-order TTL in ms. Falls back to the default
/// when the admin has not set a pool-specific value.
public fun max_order_ttl_ms(self: &MarginRegistry, pool_id: ID): u64 {
    let key = MaxOrderTtlKey(pool_id);
    if (self.id.exists_with_type<MaxOrderTtlKey, u64>(key)) {
        *self.id.borrow<MaxOrderTtlKey, u64>(key)
    } else {
        margin_constants::default_max_order_ttl_ms()
    }
}

/// The `min_open_risk_ratio` the pool enforces, the same value
/// `min_open_risk_ratio` returns, readable while paused.
public fun min_open_risk_ratio_ungated(self: &MarginRegistry, deepbook_pool_id: ID): u64 {
    let inner: &MarginRegistryInner = self.inner.load_value();
    assert!(inner.pool_registry.contains(deepbook_pool_id), EPoolNotRegistered);
    self.effective_min_open_risk_ratio(
        deepbook_pool_id,
        inner.pool_registry.borrow(deepbook_pool_id),
    )
}

/// Whether a deepbook pool is registered for margin, and whether it's enabled.
/// Takes the pool's object id, so it also works after a spot pause.
public fun pair_state(self: &MarginRegistry, deepbook_pool_id: ID): (bool, bool) {
    let inner: &MarginRegistryInner = self.inner.load_value();
    if (inner.pool_registry.contains(deepbook_pool_id)) {
        (true, inner.pool_registry.borrow(deepbook_pool_id).enabled)
    } else {
        (false, false)
    }
}

/// How many margin pools are registered, one per asset. Each pool has exactly
/// one `MarginPoolCap`, so the admin timelock's install checks that it holds
/// this many.
public fun margin_pool_count(self: &MarginRegistry): u64 {
    let inner: &MarginRegistryInner = self.inner.load_value();
    inner.margin_pools.length()
}

/// The margin pool a `MarginPoolCap` controls.
public fun margin_pool_id(margin_pool_cap: &MarginPoolCap): ID {
    margin_pool_cap.margin_pool_id
}

/// Whether an oracle config of type `Config` is stored. The admin timelock
/// checks it when proposing, because `add_config` aborts on an existing config
/// and `remove_config` on a missing one.
public fun has_config<Config: store + drop>(self: &MarginRegistry): bool {
    self.id.exists_with_type<ConfigKey<Config>, Config>(ConfigKey<Config> {})
}

// === Public-Package Functions ===
/// Updates the current price for a pool.
/// Called internally with a pre-calculated safe oracle price.
/// Creates the price storage on first call, updates on subsequent calls.
public(package) fun update_current_price(
    self: &mut MarginRegistry,
    pool_id: ID,
    price: u64,
    clock: &Clock,
) {
    self.load_inner();
    let key = CurrentPriceKey { pool_id };
    let timestamp = clock.timestamp_ms();

    if (!self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(key)) {
        self
            .id
            .add(
                key,
                CurrentPriceData {
                    price,
                    last_price_update_ms: timestamp,
                    tolerance: margin_constants::default_price_tolerance(),
                    max_price_age_ms: margin_constants::default_max_price_age_ms(),
                },
            );
    };

    let price_data: &mut CurrentPriceData = self.id.borrow_mut(key);
    price_data.price = price;
    price_data.last_price_update_ms = timestamp;

    event::emit(CurrentPriceUpdated {
        pool_id,
        price,
        timestamp,
    });
}

// === Public-Package Functions ===
#[allow(lint(self_transfer))]
public(package) fun register_margin_pool(
    self: &mut MarginRegistry,
    key: TypeName,
    margin_pool_id: ID,
    maintainer_cap: &MaintainerCap,
    ctx: &mut TxContext,
) {
    let margin_pool_cap = self.register_margin_pool_with_cap(
        key,
        margin_pool_id,
        maintainer_cap,
        ctx,
    );
    transfer::public_transfer(margin_pool_cap, ctx.sender());
}

public(package) fun register_margin_pool_with_cap(
    self: &mut MarginRegistry,
    key: TypeName,
    margin_pool_id: ID,
    maintainer_cap: &MaintainerCap,
    ctx: &mut TxContext,
): MarginPoolCap {
    self.assert_maintainer_cap_valid(maintainer_cap);
    let inner = self.load_inner_mut();
    assert!(!inner.margin_pools.contains(key), EMarginPoolAlreadyExists);
    inner.margin_pools.add(key, margin_pool_id);

    MarginPoolCap {
        id: object::new(ctx),
        margin_pool_id,
    }
}

public(package) fun add_margin_manager(
    self: &mut MarginRegistry,
    margin_manager_id: ID,
    ctx: &TxContext,
) {
    let owner = ctx.sender();
    let inner = self.load_inner_mut();
    if (!inner.margin_managers.contains(owner)) {
        inner.margin_managers.add(owner, vec_set::empty());
    };
    let margin_manager_ids = inner.margin_managers.borrow_mut(owner);
    margin_manager_ids.insert(margin_manager_id);
    assert!(
        margin_manager_ids.length() <= margin_constants::max_margin_managers(),
        EMaxMarginManagersReached,
    );
}

public(package) fun remove_margin_manager(
    self: &mut MarginRegistry,
    margin_manager_id: ID,
    ctx: &TxContext,
) {
    let owner = ctx.sender();
    let inner = self.load_inner_mut();
    let margin_manager_ids = inner.margin_managers.borrow_mut(owner);
    assert!(margin_manager_ids.contains(&margin_manager_id), EMarginManagerNotRegistered);
    margin_manager_ids.remove(&margin_manager_id);
}

public(package) fun load_inner_mut(self: &mut MarginRegistry): &mut MarginRegistryInner {
    let inner: &mut MarginRegistryInner = self.inner.load_value_mut();
    let package_version = margin_constants::margin_version();
    assert!(inner.allowed_versions.contains(&package_version), EPackageVersionDisabled);

    inner
}

public(package) fun load_inner(self: &MarginRegistry): &MarginRegistryInner {
    let inner: &MarginRegistryInner = self.inner.load_value();
    let package_version = margin_constants::margin_version();
    assert!(inner.allowed_versions.contains(&package_version), EPackageVersionDisabled);

    inner
}

/// Get the pool configuration for a deepbook pool
public fun get_pool_config(self: &MarginRegistry, deepbook_pool_id: ID): &PoolConfig {
    let inner = self.load_inner();
    assert!(inner.pool_registry.contains(deepbook_pool_id), EPoolNotRegistered);
    inner.pool_registry.borrow(deepbook_pool_id)
}

public(package) fun can_withdraw(
    self: &MarginRegistry,
    deepbook_pool_id: ID,
    risk_ratio: u64,
): bool {
    let config = self.get_pool_config(deepbook_pool_id);
    risk_ratio >= config.risk_ratios.min_withdraw_risk_ratio
}

public(package) fun can_borrow(self: &MarginRegistry, deepbook_pool_id: ID, risk_ratio: u64): bool {
    let config = self.get_pool_config(deepbook_pool_id);
    risk_ratio >= config.risk_ratios.min_borrow_risk_ratio
}

public(package) fun get_config<Config: store + drop>(self: &MarginRegistry): &Config {
    self.id.borrow(ConfigKey<Config> {})
}

public(package) fun pool_cap_id(margin_pool_cap: &MarginPoolCap): ID {
    margin_pool_cap.id.to_inner()
}

public(package) fun maintainer_cap_id(maintainer_cap: &MaintainerCap): ID {
    maintainer_cap.id.to_inner()
}

public(package) fun assert_maintainer_cap_valid(
    self: &MarginRegistry,
    maintainer_cap: &MaintainerCap,
) {
    let inner = self.load_inner();
    assert!(
        inner.allowed_maintainers.contains(&maintainer_cap.id.to_inner()),
        EMaintainerCapNotValid,
    );
}

/// Returns the valid price bounds (lower_bound, upper_bound) for a pool.
/// Requires stored price to be fresh (within max_price_age).
/// Aborts if stored price is stale or if price not initialized.
public(package) fun get_price_bounds(
    self: &MarginRegistry,
    pool_id: ID,
    clock: &Clock,
): (u64, u64) {
    self.load_inner();
    let key = CurrentPriceKey { pool_id };

    assert!(self.id.exists_with_type<CurrentPriceKey, CurrentPriceData>(key), EPriceNotInitialized);

    let price_data: &CurrentPriceData = self.id.borrow(key);
    let current_price = price_data.price;
    let price_age_ms = clock.timestamp_ms() - price_data.last_price_update_ms;

    assert!(price_age_ms <= price_data.max_price_age_ms, EPriceUpdateRequired);

    let tolerance = price_data.tolerance;
    let lower_bound = math::mul(current_price, constants::float_scaling() - tolerance);
    let upper_bound = math::mul(current_price, constants::float_scaling() + tolerance);

    (lower_bound, upper_bound)
}

/// Checks if a price is within the configured tolerance of the stored current price.
/// For bids: only checks upper bound (buying above oracle is bad, below is fine).
/// For asks: only checks lower bound (selling below oracle is bad, above is fine).
/// Aborts if price deviation exceeds tolerance, if stored price is stale, or if price not initialized.
public(package) fun assert_price(
    self: &MarginRegistry,
    pool_id: ID,
    price: u64,
    is_bid: bool,
    clock: &Clock,
) {
    let (lower_bound, upper_bound) = self.get_price_bounds(pool_id, clock);
    if (is_bid) {
        assert!(price <= upper_bound, EPriceDeviationTooHigh);
    } else {
        assert!(price >= lower_bound, EPriceDeviationTooHigh);
    };
}

/// Clamps a user-supplied limit-order `expire_timestamp` to at most
/// `clock.timestamp_ms() + max_order_ttl_ms(pool_id)`. Applied at every
/// margin limit-order placement site (regular, reduce-only, TPSL) so a
/// resting order cannot outlive the price-protection envelope and become an
/// instrument for stale-price extraction.
public(package) fun clamp_expire_timestamp(
    self: &MarginRegistry,
    pool_id: ID,
    expire_timestamp: u64,
    clock: &Clock,
): u64 {
    let cap = clock.timestamp_ms() + self.max_order_ttl_ms(pool_id);
    if (expire_timestamp > cap) cap else expire_timestamp
}

/// The stored override only while it sits in `(liquidation, min_borrow]`,
/// otherwise the midpoint of the two, so a later risk-param change can't
/// strand it below liquidation.
fun effective_min_open_risk_ratio(
    self: &MarginRegistry,
    deepbook_pool_id: ID,
    config: &PoolConfig,
): u64 {
    let liquidation = config.risk_ratios.liquidation_risk_ratio;
    let min_borrow = config.risk_ratios.min_borrow_risk_ratio;
    let default = (liquidation + min_borrow) / 2;

    let key = MinOpenRiskRatioKey(deepbook_pool_id);
    if (self.id.exists_with_type<MinOpenRiskRatioKey, u64>(key)) {
        let stored = *self.id.borrow<MinOpenRiskRatioKey, u64>(key);
        if (stored > liquidation && stored <= min_borrow) stored else default
    } else {
        default
    }
}

/// Calculate risk parameters based on leverage factor
fun calculate_risk_ratios(leverage_factor: u64): RiskRatios {
    RiskRatios {
        min_withdraw_risk_ratio: constants::float_scaling() + 4 * leverage_factor, // 1 + 1 = 2x
        min_borrow_risk_ratio: constants::float_scaling() + leverage_factor, // 1 + 0.25 = 1.25x
        liquidation_risk_ratio: constants::float_scaling() +
        leverage_factor / 2, // 1 + 0.125 = 1.125x
        target_liquidation_risk_ratio: constants::float_scaling() +
        leverage_factor, // 1 + 0.25 = 1.25x
    }
}

#[test_only]
public fun new_for_testing(ctx: &mut TxContext): MarginAdminCap {
    let id = object::new(ctx);
    let margin_registry_inner = MarginRegistryInner {
        registry_id: id.to_inner(),
        allowed_versions: vec_set::singleton(margin_constants::margin_version()),
        pool_registry: table::new(ctx),
        margin_pools: table::new(ctx),
        margin_managers: table::new(ctx),
        allowed_maintainers: vec_set::empty(),
        allowed_pause_caps: vec_set::empty(),
    };

    let registry = MarginRegistry {
        id,
        inner: versioned::create(margin_constants::margin_version(), margin_registry_inner, ctx),
    };
    let margin_admin_cap = MarginAdminCap { id: object::new(ctx) };

    transfer::share_object(registry);

    margin_admin_cap
}
