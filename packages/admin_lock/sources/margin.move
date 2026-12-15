// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// DeepBook margin actions on the lock's `MarginAdminCap`, `MarginPoolCap`s
/// and `MaintainerCap`s, for the margin `AdminProposerCap`. Instant actions only
/// remove permissions, close pairs, stop lending, tighten limits, move protocol
/// money or set up things that stay off. Turning a version, a pair or lending
/// on, minting a pause cap, changing risk, rates or oracles, loosening a limit
/// and revoking the last pause cap are 48h proposals that anyone can run once
/// they mature.
module admin_lock::margin;

use admin_lock::admin_lock::{Self, AdminLock, InstallCap, AdminProposerCap};
use deepbook::pool::Pool;
use deepbook_margin::{
    margin_constants,
    margin_pool::{Self, MarginPool},
    margin_registry::{MarginRegistry, MarginPauseCap, PoolConfig},
    oracle::{Self, PythConfig, CoinTypeData},
    protocol_config::{ProtocolConfig, MarginPoolConfig, InterestConfig}
};
use sui::{clock::Clock, coin::Coin};
use upgrade_lock::upgrade_lock::UpgradeLocks;

// === Errors ===
const EVersionAlreadyOn: u64 = 1;
const EVersionCodeMissing: u64 = 2;
const EPairNotRegistered: u64 = 3;
const EPairAlreadyOn: u64 = 4;
const EPairNotOn: u64 = 5;
const EPairNotOff: u64 = 6;
const EWrongPool: u64 = 7;
const ENotSeeded: u64 = 8;
const EAlreadySeeded: u64 = 9;
const ESeedTooSmall: u64 = 10;
const ENotTighter: u64 = 11;
const ENotLooser: u64 = 12;
const EConfigExists: u64 = 13;
const ENoConfig: u64 = 14;
const ELastPauseCap: u64 = 15;
const ENotPauseCap: u64 = 16;

// === Constants ===
macro fun role(): u8 { admin_lock::margin_role!() }

// Counter kinds for margin settings. Kinds are unique across the package.
macro fun pair_risk_kind(): u8 { 20 }

macro fun pair_on_kind(): u8 { 21 }

macro fun lending_kind(): u8 { 22 }

macro fun interest_kind(): u8 { 23 }

macro fun pool_config_kind(): u8 { 24 }

macro fun price_tolerance_kind(): u8 { 25 }

macro fun max_price_age_kind(): u8 { 26 }

macro fun max_order_ttl_kind(): u8 { 27 }

macro fun min_open_kind(): u8 { 28 }

macro fun oracle_config_kind(): u8 { 29 }

/// Bumped by every margin pause cap revoke, so a revoke voids pending 48h
/// revokes.
macro fun pause_cap_kind(): u8 { 30 }

/// The smallest permanent seed, in supply shares. With it, a capital
/// injection can only make dust deposits round down to zero shares.
macro fun min_seed_shares(): u64 { 1_000_000 }

// === Structs ===
public struct EnableVersion has copy, drop, store {
    version: u64,
}

public struct EnableDeepbookPool<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
}

public struct EnableLending<phantom Asset> has copy, drop, store {
    margin_pool_id: ID,
    deepbook_pool_id: ID,
}

/// The feeds a new Pyth config will hold, so the proposal shows them.
public struct AddPythConfig has copy, drop, store {
    setups: vector<CoinTypeData>,
    max_age_secs: u64,
}

public struct RemovePythConfig has copy, drop, store {}

/// Removes the current Pyth config and adds this one in one call, because
/// `add_config` aborts while a config exists.
public struct ReplacePythConfig has copy, drop, store {
    setups: vector<CoinTypeData>,
    max_age_secs: u64,
}

/// A risk update on a pair that's on. Execute leaves it on.
public struct UpdateRiskParams<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    pool_config: PoolConfig,
}

/// A risk update on a pair in reduce-only. Execute leaves it off.
public struct UpdateRiskParamsReduceOnly<
    phantom BaseAsset,
    phantom QuoteAsset,
> has copy, drop, store {
    pool_id: ID,
    pool_config: PoolConfig,
}

public struct UpdateMarginPoolConfig<phantom Asset> has copy, drop, store {
    margin_pool_id: ID,
    margin_pool_config: MarginPoolConfig,
}

public struct UpdateInterestParams<phantom Asset> has copy, drop, store {
    margin_pool_id: ID,
    interest_config: InterestConfig,
}

public struct LoosenPriceTolerance<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    tolerance: u64,
}

public struct LoosenMaxPriceAge<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    max_age_ms: u64,
}

public struct LoosenMaxOrderTtl<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    max_order_ttl_ms: u64,
}

public struct LoosenMinOpenRiskRatio<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    min_open_risk_ratio: u64,
}

public struct MintPauseCap has copy, drop, store {
    recipient: address,
}

public struct RevokePauseCap has copy, drop, store {
    pause_cap_id: ID,
}

// === Instant Functions ===
/// Revokes a margin pause cap at once, unless it's the last one. The last one
/// goes through `propose_revoke_pause_cap`, and every revoke voids pending
/// 48h revokes, so margin never loses its last pause cap without 48h notice.
public fun revoke_pause_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pause_cap_id: ID,
    clock: &Clock,
) {
    lock.instant(proposer_cap, role!(), b"revoke_pause_cap", option::some(pause_cap_id));
    assert!(lock.margin_pause_caps().length() > 1, ELastPauseCap);
    registry.revoke_pause_cap(lock.margin_admin_cap(), clock, pause_cap_id);
    lock.remove_margin_pause_cap(pause_cap_id, clock);
    lock.bump(admin_lock::type_key<MarginPauseCap>(pause_cap_kind!()));
}

/// Puts a pair in reduce-only mode. Works during a margin or spot pause. On a
/// pair that's already off it changes nothing in margin, but still voids
/// pending proposals to turn it on.
public fun disable_deepbook_pool<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"disable_deepbook_pool", option::some(pool_id));
    registry.disable_deepbook_pool_ungated(lock.margin_admin_cap(), pool, clock);
    lock.bump(admin_lock::object_key(pair_on_kind!(), pool_id));
}

/// Stops new borrows from `margin_pool` for a registered pair. Works during
/// a margin pause. Checks the pair is registered first, because the margin
/// call does nothing on an id it doesn't know.
public fun disable_deepbook_pool_for_loan<Asset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    deepbook_pool_id: ID,
    clock: &Clock,
) {
    let margin_pool_id = margin_pool.id();
    lock.instant(
        proposer_cap,
        role!(),
        b"disable_deepbook_pool_for_loan",
        option::some(margin_pool_id),
    );
    let (registered, _) = registry.pair_state(deepbook_pool_id);
    assert!(registered, EPairNotRegistered);
    margin_pool.disable_deepbook_pool_for_loan_ungated(
        lock.margin_pool_cap(margin_pool_id),
        deepbook_pool_id,
        clock,
    );
    lock.bump(admin_lock::pair_key(lending_kind!(), margin_pool_id, deepbook_pool_id));
}

/// Mints a `MaintainerCap` that stays inside the lock. Returns its id.
public fun mint_maintainer_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    lock.assert_proposer(proposer_cap, role!());
    let maintainer_cap = registry.mint_maintainer_cap(lock.margin_admin_cap(), clock, ctx);
    let maintainer_cap_id = object::id(&maintainer_cap);
    lock.add_maintainer_cap(maintainer_cap);
    lock.emit_instant(role!(), b"mint_maintainer_cap", option::some(maintainer_cap_id));
    maintainer_cap_id
}

public fun revoke_maintainer_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    maintainer_cap_id: ID,
    clock: &Clock,
) {
    lock.instant(proposer_cap, role!(), b"revoke_maintainer_cap", option::some(maintainer_cap_id));
    registry.revoke_maintainer_cap(lock.margin_admin_cap(), maintainer_cap_id, clock);
    lock.forget_maintainer_cap(maintainer_cap_id);
}

/// Creates a margin pool with a `MaintainerCap` held here and keeps the new
/// pool's `MarginPoolCap`. The pool lends to no pair until a 48h
/// `propose_enable_deepbook_pool_for_loan`, which needs it seeded first.
/// Returns the new margin pool's id.
public fun create_margin_pool<Asset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    maintainer_cap_id: ID,
    config: ProtocolConfig,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    lock.assert_proposer(proposer_cap, role!());
    let margin_pool_cap = margin_pool::create_margin_pool_with_cap<Asset>(
        registry,
        lock.maintainer_cap(maintainer_cap_id),
        config,
        clock,
        ctx,
    );
    let margin_pool_id = margin_pool_cap.margin_pool_id();
    lock.add_margin_pool_cap(margin_pool_cap);
    lock.emit_instant(role!(), b"create_margin_pool", option::some(margin_pool_id));
    margin_pool_id
}

/// Registers a pair with risk numbers built here, and aborts unless it's
/// stored off. Opening it is a 48h `propose_enable_deepbook_pool`.
public fun register_deepbook_pool<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    min_withdraw_risk_ratio: u64,
    min_borrow_risk_ratio: u64,
    liquidation_risk_ratio: u64,
    target_liquidation_risk_ratio: u64,
    user_liquidation_reward: u64,
    pool_liquidation_reward: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"register_deepbook_pool", option::some(pool_id));
    let pool_config = registry.new_pool_config<BaseAsset, QuoteAsset>(
        min_withdraw_risk_ratio,
        min_borrow_risk_ratio,
        liquidation_risk_ratio,
        target_liquidation_risk_ratio,
        user_liquidation_reward,
        pool_liquidation_reward,
    );
    registry.register_deepbook_pool(lock.margin_admin_cap(), pool, pool_config, clock);
    // `new_pool_config` stores the pair off today, so this only guards a
    // future margin change. `EPairNotOff` is tested through
    // `propose_update_risk_params_reduce_only`.
    let (_, on) = registry.pair_state(pool_id);
    assert!(!on, EPairNotOff);
    lock.bump(admin_lock::object_key(pair_risk_kind!(), pool_id));
}

/// Supplies a permanent seed of at least `min_seed_shares` into a margin
/// pool. The lock keeps the `SupplierCap` and never withdraws it. Capital
/// injections and lending abort until a pool is seeded.
public fun seed_margin_pool<Asset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    coin: Coin<Asset>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    lock.assert_proposer(proposer_cap, role!());
    seed(lock, margin_pool, registry, coin, clock, ctx);
}

/// Seeds a live margin pool in the install transaction, before
/// `finish_install`, which requires every margin pool to be seeded.
public fun seed_margin_pool_at_install<Asset>(
    lock: &mut AdminLock,
    _install_cap: &InstallCap,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    coin: Coin<Asset>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    seed(lock, margin_pool, registry, coin, clock, ctx);
}

/// Protocol money into a seeded pool. It only raises suppliers' value.
public fun admin_inject_capital<Asset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &mut MarginPool<Asset>,
    coin: Coin<Asset>,
    clock: &Clock,
) {
    let margin_pool_id = margin_pool.id();
    lock.instant(proposer_cap, role!(), b"admin_inject_capital", option::some(margin_pool_id));
    assert!(lock.is_seeded(margin_pool_id), ENotSeeded);
    margin_pool.admin_inject_capital(lock.margin_admin_cap(), coin, clock);
}

public fun withdraw_protocol_fees<Asset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Asset> {
    lock.instant(proposer_cap, role!(), b"withdraw_protocol_fees", option::some(margin_pool.id()));
    let fees = margin_pool.withdraw_protocol_fees(registry, lock.margin_admin_cap(), clock, ctx);
    fees
}

public fun admin_withdraw_default_referral_fees<Asset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    ctx: &mut TxContext,
): Coin<Asset> {
    lock.instant(
        proposer_cap,
        role!(),
        b"admin_withdraw_default_referral_fees",
        option::some(margin_pool.id()),
    );
    let fees = margin_pool.admin_withdraw_default_referral_fees(
        registry,
        lock.margin_admin_cap(),
        ctx,
    );
    fees
}

public fun withdraw_maintainer_fees<Asset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Asset> {
    let margin_pool_id = margin_pool.id();
    lock.instant(proposer_cap, role!(), b"withdraw_maintainer_fees", option::some(margin_pool_id));
    let fees = margin_pool.withdraw_maintainer_fees(
        registry,
        lock.margin_pool_cap(margin_pool_id),
        clock,
        ctx,
    );
    fees
}

/// Lowers a pair's price tolerance. Raising it is 48h.
public fun tighten_price_tolerance<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    tolerance: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"tighten_price_tolerance", option::some(pool_id));
    assert!(tolerance < registry.price_tolerance(pool_id), ENotTighter);
    registry.set_price_tolerance(lock.margin_admin_cap(), pool, tolerance, clock);
    lock.bump(admin_lock::object_key(price_tolerance_kind!(), pool_id));
}

/// Lowers a pair's max price age. Raising it is 48h.
public fun tighten_max_price_age<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    max_age_ms: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"tighten_max_price_age", option::some(pool_id));
    assert!(max_age_ms < registry.max_price_age_ms(pool_id), ENotTighter);
    registry.set_max_price_age(lock.margin_admin_cap(), pool, max_age_ms, clock);
    lock.bump(admin_lock::object_key(max_price_age_kind!(), pool_id));
}

/// Lowers a pair's max order TTL. Raising it is 48h.
public fun tighten_max_order_ttl<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    max_order_ttl_ms: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"tighten_max_order_ttl", option::some(pool_id));
    assert!(max_order_ttl_ms < registry.max_order_ttl_ms(pool_id), ENotTighter);
    registry.set_max_order_ttl(lock.margin_admin_cap(), pool, max_order_ttl_ms, clock);
    lock.bump(admin_lock::object_key(max_order_ttl_kind!(), pool_id));
}

/// Raises the risk ratio opening orders must keep. Lowering it is 48h.
public fun tighten_min_open_risk_ratio<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    min_open_risk_ratio: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"tighten_min_open_risk_ratio", option::some(pool_id));
    assert!(min_open_risk_ratio > registry.min_open_risk_ratio_ungated(pool_id), ENotTighter);
    registry.set_min_open_risk_ratio(lock.margin_admin_cap(), pool, min_open_risk_ratio, clock);
    lock.bump(admin_lock::object_key(min_open_kind!(), pool_id));
}

// === 48h Functions ===
/// Proposes turning a margin version on. Aborts if it's already on. Ready in
/// 6h when it re-enables the newest version the lock turned on, otherwise in
/// 48h.
public fun propose_enable_version(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    upgrade_locks: &UpgradeLocks,
    version: u64,
    clock: &Clock,
): u64 {
    assert!(!registry.allowed_versions().contains(&version), EVersionAlreadyOn);
    lock.assert_upgrade_locks(upgrade_locks);
    let ready_ms = lock.enable_ready_ms(
        upgrade_locks,
        admin_lock::margin_package!(),
        version,
        clock.timestamp_ms(),
    );
    lock.propose_with_ready(
        proposer_cap,
        role!(),
        vector[admin_lock::version_key(admin_lock::margin_package!(), version)],
        EnableVersion { version },
        ready_ms,
        clock,
    )
}

/// The ready time is checked again here, and falls back to 48h after the
/// proposal if the 6h path no longer applies.
public fun execute_enable_version(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    upgrade_locks: &UpgradeLocks,
    proposal_id: u64,
    clock: &Clock,
) {
    let (EnableVersion { version }, proposed_ms) = lock.take_unchecked_time<EnableVersion>(
        proposal_id,
    );
    lock.assert_upgrade_locks(upgrade_locks);
    assert!(margin_constants::margin_version() >= version, EVersionCodeMissing);
    let ready_ms = lock.enable_ready_ms(
        upgrade_locks,
        admin_lock::margin_package!(),
        version,
        proposed_ms,
    );
    admin_lock::assert_runnable(proposed_ms, ready_ms, clock);
    registry.enable_version(version, lock.margin_admin_cap());
    lock.record_enable(upgrade_locks, admin_lock::margin_package!(), version);
}

/// Proposes opening a registered pair. It records the pair's risk counter, so
/// the risk numbers that go live were public for the full 48h.
public fun propose_enable_deepbook_pool<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    let (registered, on) = registry.pair_state(pool_id);
    assert!(registered, EPairNotRegistered);
    assert!(!on, EPairAlreadyOn);
    let action = EnableDeepbookPool<BaseAsset, QuoteAsset> { pool_id };
    lock.propose(
        proposer_cap,
        role!(),
        vector[
            admin_lock::object_key(pair_risk_kind!(), pool_id),
            admin_lock::object_key(pair_on_kind!(), pool_id),
        ],
        action,
        clock,
    )
}

public fun execute_enable_deepbook_pool<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let EnableDeepbookPool { pool_id } = lock.take<EnableDeepbookPool<BaseAsset, QuoteAsset>>(
        proposal_id,
        clock,
    );
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.enable_deepbook_pool(lock.margin_admin_cap(), pool, clock);
    lock.bump(admin_lock::object_key(pair_on_kind!(), pool_id));
}

/// Proposes letting a registered pair borrow from a seeded margin pool. It
/// records the pair's risk counter for the same reason as enabling a pair.
public fun propose_enable_deepbook_pool_for_loan<Asset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &MarginPool<Asset>,
    registry: &MarginRegistry,
    deepbook_pool_id: ID,
    clock: &Clock,
): u64 {
    let margin_pool_id = margin_pool.id();
    let (registered, _) = registry.pair_state(deepbook_pool_id);
    assert!(registered, EPairNotRegistered);
    assert!(lock.is_seeded(margin_pool_id), ENotSeeded);
    lock.propose(
        proposer_cap,
        role!(),
        vector[
            admin_lock::object_key(pair_risk_kind!(), deepbook_pool_id),
            admin_lock::pair_key(lending_kind!(), margin_pool_id, deepbook_pool_id),
        ],
        EnableLending<Asset> { margin_pool_id, deepbook_pool_id },
        clock,
    )
}

public fun execute_enable_deepbook_pool_for_loan<Asset>(
    lock: &mut AdminLock,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let EnableLending { margin_pool_id, deepbook_pool_id } = lock.take<EnableLending<Asset>>(
        proposal_id,
        clock,
    );
    assert!(margin_pool.id() == margin_pool_id, EWrongPool);
    margin_pool.enable_deepbook_pool_for_loan(
        registry,
        deepbook_pool_id,
        lock.margin_pool_cap(margin_pool_id),
        clock,
    );
    lock.bump(admin_lock::pair_key(lending_kind!(), margin_pool_id, deepbook_pool_id));
}

public fun propose_add_pyth_config(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    setups: vector<CoinTypeData>,
    max_age_secs: u64,
    clock: &Clock,
): u64 {
    assert!(!registry.has_config<PythConfig>(), EConfigExists);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::type_key<PythConfig>(oracle_config_kind!())],
        AddPythConfig { setups, max_age_secs },
        clock,
    )
}

public fun execute_add_pyth_config(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let AddPythConfig { setups, max_age_secs } = lock.take<AddPythConfig>(proposal_id, clock);
    registry.add_config(lock.margin_admin_cap(), oracle::new_pyth_config(setups, max_age_secs));
    lock.bump(admin_lock::type_key<PythConfig>(oracle_config_kind!()));
}

public fun propose_remove_pyth_config(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    clock: &Clock,
): u64 {
    assert!(registry.has_config<PythConfig>(), ENoConfig);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::type_key<PythConfig>(oracle_config_kind!())],
        RemovePythConfig {},
        clock,
    )
}

public fun execute_remove_pyth_config(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let RemovePythConfig {} = lock.take<RemovePythConfig>(proposal_id, clock);
    let _: PythConfig = registry.remove_config(lock.margin_admin_cap());
    lock.bump(admin_lock::type_key<PythConfig>(oracle_config_kind!()));
}

public fun propose_replace_pyth_config(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    setups: vector<CoinTypeData>,
    max_age_secs: u64,
    clock: &Clock,
): u64 {
    assert!(registry.has_config<PythConfig>(), ENoConfig);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::type_key<PythConfig>(oracle_config_kind!())],
        ReplacePythConfig { setups, max_age_secs },
        clock,
    )
}

public fun execute_replace_pyth_config(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let ReplacePythConfig { setups, max_age_secs } = lock.take<ReplacePythConfig>(
        proposal_id,
        clock,
    );
    let _: PythConfig = registry.remove_config(lock.margin_admin_cap());
    registry.add_config(lock.margin_admin_cap(), oracle::new_pyth_config(setups, max_age_secs));
    lock.bump(admin_lock::type_key<PythConfig>(oracle_config_kind!()));
}

/// Proposes new risk numbers for a pair that's on. The config is built and
/// checked now. Margin's checks against the pair's current settings, such as
/// its price tolerance, run at execute. For a pair in reduce-only, use
/// `propose_update_risk_params_reduce_only`.
public fun propose_update_risk_params<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    min_withdraw_risk_ratio: u64,
    min_borrow_risk_ratio: u64,
    liquidation_risk_ratio: u64,
    target_liquidation_risk_ratio: u64,
    user_liquidation_reward: u64,
    pool_liquidation_reward: u64,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    let (registered, on) = registry.pair_state(pool_id);
    assert!(registered, EPairNotRegistered);
    assert!(on, EPairNotOn);
    let pool_config = registry.new_pool_config<BaseAsset, QuoteAsset>(
        min_withdraw_risk_ratio,
        min_borrow_risk_ratio,
        liquidation_risk_ratio,
        target_liquidation_risk_ratio,
        user_liquidation_reward,
        pool_liquidation_reward,
    );
    lock.propose(
        proposer_cap,
        role!(),
        risk_keys(pool_id),
        UpdateRiskParams<BaseAsset, QuoteAsset> { pool_id, pool_config },
        clock,
    )
}

/// `update_risk_params` only runs on a pair that's on and stores it off, so
/// this turns it back on in the same call. It counts only as a risk change.
/// The proposal recorded the pair's on/off counter, so the pair is still on.
public fun execute_update_risk_params<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let UpdateRiskParams { pool_id, pool_config } = lock.take<
        UpdateRiskParams<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.update_risk_params(lock.margin_admin_cap(), pool, pool_config, clock);
    registry.enable_deepbook_pool(lock.margin_admin_cap(), pool, clock);
    lock.bump(admin_lock::object_key(pair_risk_kind!(), pool_id));
}

/// Proposes new risk numbers for a pair in reduce-only.
public fun propose_update_risk_params_reduce_only<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    min_withdraw_risk_ratio: u64,
    min_borrow_risk_ratio: u64,
    liquidation_risk_ratio: u64,
    target_liquidation_risk_ratio: u64,
    user_liquidation_reward: u64,
    pool_liquidation_reward: u64,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    let (registered, on) = registry.pair_state(pool_id);
    assert!(registered, EPairNotRegistered);
    assert!(!on, EPairNotOff);
    let pool_config = registry.new_pool_config<BaseAsset, QuoteAsset>(
        min_withdraw_risk_ratio,
        min_borrow_risk_ratio,
        liquidation_risk_ratio,
        target_liquidation_risk_ratio,
        user_liquidation_reward,
        pool_liquidation_reward,
    );
    lock.propose(
        proposer_cap,
        role!(),
        risk_keys(pool_id),
        UpdateRiskParamsReduceOnly<BaseAsset, QuoteAsset> { pool_id, pool_config },
        clock,
    )
}

/// Turns the pair on, updates it, which stores it off, all in one call, so
/// nobody can trade on it in between.
public fun execute_update_risk_params_reduce_only<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let UpdateRiskParamsReduceOnly { pool_id, pool_config } = lock.take<
        UpdateRiskParamsReduceOnly<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.enable_deepbook_pool(lock.margin_admin_cap(), pool, clock);
    registry.update_risk_params(lock.margin_admin_cap(), pool, pool_config, clock);
    // Margin stores the pair off today, so this only guards a future margin
    // change, like the check in `register_deepbook_pool`.
    let (_, on) = registry.pair_state(pool_id);
    assert!(!on, EPairNotOff);
    lock.bump(admin_lock::object_key(pair_risk_kind!(), pool_id));
}

public fun propose_update_margin_pool_config<Asset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &MarginPool<Asset>,
    margin_pool_config: MarginPoolConfig,
    clock: &Clock,
): u64 {
    let margin_pool_id = margin_pool.id();
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(pool_config_kind!(), margin_pool_id)],
        UpdateMarginPoolConfig<Asset> { margin_pool_id, margin_pool_config },
        clock,
    )
}

public fun execute_update_margin_pool_config<Asset>(
    lock: &mut AdminLock,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let UpdateMarginPoolConfig { margin_pool_id, margin_pool_config } = lock.take<
        UpdateMarginPoolConfig<Asset>,
    >(proposal_id, clock);
    assert!(margin_pool.id() == margin_pool_id, EWrongPool);
    margin_pool.update_margin_pool_config(
        registry,
        margin_pool_config,
        lock.margin_pool_cap(margin_pool_id),
        clock,
    );
    lock.bump(admin_lock::object_key(pool_config_kind!(), margin_pool_id));
}

public fun propose_update_interest_params<Asset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    margin_pool: &MarginPool<Asset>,
    interest_config: InterestConfig,
    clock: &Clock,
): u64 {
    let margin_pool_id = margin_pool.id();
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(interest_kind!(), margin_pool_id)],
        UpdateInterestParams<Asset> { margin_pool_id, interest_config },
        clock,
    )
}

public fun execute_update_interest_params<Asset>(
    lock: &mut AdminLock,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let UpdateInterestParams { margin_pool_id, interest_config } = lock.take<
        UpdateInterestParams<Asset>,
    >(proposal_id, clock);
    assert!(margin_pool.id() == margin_pool_id, EWrongPool);
    margin_pool.update_interest_params(
        registry,
        interest_config,
        lock.margin_pool_cap(margin_pool_id),
        clock,
    );
    lock.bump(admin_lock::object_key(interest_kind!(), margin_pool_id));
}

public fun propose_loosen_price_tolerance<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    tolerance: u64,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    assert!(tolerance > registry.price_tolerance(pool_id), ENotLooser);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(price_tolerance_kind!(), pool_id)],
        LoosenPriceTolerance<BaseAsset, QuoteAsset> { pool_id, tolerance },
        clock,
    )
}

public fun execute_loosen_price_tolerance<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let LoosenPriceTolerance { pool_id, tolerance } = lock.take<
        LoosenPriceTolerance<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.set_price_tolerance(lock.margin_admin_cap(), pool, tolerance, clock);
    lock.bump(admin_lock::object_key(price_tolerance_kind!(), pool_id));
}

public fun propose_loosen_max_price_age<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    max_age_ms: u64,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    assert!(max_age_ms > registry.max_price_age_ms(pool_id), ENotLooser);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(max_price_age_kind!(), pool_id)],
        LoosenMaxPriceAge<BaseAsset, QuoteAsset> { pool_id, max_age_ms },
        clock,
    )
}

public fun execute_loosen_max_price_age<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let LoosenMaxPriceAge { pool_id, max_age_ms } = lock.take<
        LoosenMaxPriceAge<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.set_max_price_age(lock.margin_admin_cap(), pool, max_age_ms, clock);
    lock.bump(admin_lock::object_key(max_price_age_kind!(), pool_id));
}

public fun propose_loosen_max_order_ttl<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    max_order_ttl_ms: u64,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    assert!(max_order_ttl_ms > registry.max_order_ttl_ms(pool_id), ENotLooser);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(max_order_ttl_kind!(), pool_id)],
        LoosenMaxOrderTtl<BaseAsset, QuoteAsset> { pool_id, max_order_ttl_ms },
        clock,
    )
}

public fun execute_loosen_max_order_ttl<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let LoosenMaxOrderTtl { pool_id, max_order_ttl_ms } = lock.take<
        LoosenMaxOrderTtl<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.set_max_order_ttl(lock.margin_admin_cap(), pool, max_order_ttl_ms, clock);
    lock.bump(admin_lock::object_key(max_order_ttl_kind!(), pool_id));
}

/// Records the pair's risk counter too, because without a valid override
/// margin derives the floor from the pair's liquidation and borrow ratios.
public fun propose_loosen_min_open_risk_ratio<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    min_open_risk_ratio: u64,
    clock: &Clock,
): u64 {
    let pool_id = object::id(pool);
    assert!(min_open_risk_ratio < registry.min_open_risk_ratio_ungated(pool_id), ENotLooser);
    lock.propose(
        proposer_cap,
        role!(),
        vector[
            admin_lock::object_key(min_open_kind!(), pool_id),
            admin_lock::object_key(pair_risk_kind!(), pool_id),
        ],
        LoosenMinOpenRiskRatio<BaseAsset, QuoteAsset> { pool_id, min_open_risk_ratio },
        clock,
    )
}

public fun execute_loosen_min_open_risk_ratio<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    pool: &Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let LoosenMinOpenRiskRatio { pool_id, min_open_risk_ratio } = lock.take<
        LoosenMinOpenRiskRatio<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    registry.set_min_open_risk_ratio(lock.margin_admin_cap(), pool, min_open_risk_ratio, clock);
    lock.bump(admin_lock::object_key(min_open_kind!(), pool_id));
}

/// Proposes a new margin pause cap for `recipient`, fixed in the proposal.
public fun propose_mint_pause_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    recipient: address,
    clock: &Clock,
): u64 {
    lock.propose(proposer_cap, role!(), vector[], MintPauseCap { recipient }, clock)
}

public fun execute_mint_pause_cap(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let MintPauseCap { recipient } = lock.take<MintPauseCap>(proposal_id, clock);
    let pause_cap = registry.mint_pause_cap(lock.margin_admin_cap(), clock, ctx);
    lock.add_margin_pause_cap(object::id(&pause_cap), recipient);
    transfer::public_transfer(pause_cap, recipient);
}

/// Proposes revoking a margin pause cap, including the last one, which
/// `revoke_pause_cap` refuses. Any other margin pause cap revoke before it
/// runs voids it.
public fun propose_revoke_pause_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    pause_cap_id: ID,
    clock: &Clock,
): u64 {
    assert!(lock.margin_pause_caps().contains(&pause_cap_id), ENotPauseCap);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::type_key<MarginPauseCap>(pause_cap_kind!())],
        RevokePauseCap { pause_cap_id },
        clock,
    )
}

public fun execute_revoke_pause_cap(
    lock: &mut AdminLock,
    registry: &mut MarginRegistry,
    proposal_id: u64,
    clock: &Clock,
) {
    let RevokePauseCap { pause_cap_id } = lock.take<RevokePauseCap>(proposal_id, clock);
    registry.revoke_pause_cap(lock.margin_admin_cap(), clock, pause_cap_id);
    lock.remove_margin_pause_cap(pause_cap_id, clock);
    lock.bump(admin_lock::type_key<MarginPauseCap>(pause_cap_kind!()));
}

// === Private Functions ===
fun seed<Asset>(
    lock: &mut AdminLock,
    margin_pool: &mut MarginPool<Asset>,
    registry: &MarginRegistry,
    coin: Coin<Asset>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let margin_pool_id = margin_pool.id();
    assert!(!lock.is_seeded(margin_pool_id), EAlreadySeeded);
    let supplier_cap = margin_pool::mint_supplier_cap(registry, clock, ctx);
    margin_pool.supply(registry, &supplier_cap, coin, option::none(), clock);
    assert!(
        margin_pool.user_supply_shares(object::id(&supplier_cap)) >= min_seed_shares!(),
        ESeedTooSmall,
    );
    lock.add_seed(margin_pool_id, supplier_cap);
    lock.emit_instant(role!(), b"seed_margin_pool", option::some(margin_pool_id));
}

/// A risk update depends on the pair's risk numbers, its on/off state, and its
/// min open override, which margin ignores once new numbers leave it out of
/// range.
fun risk_keys(pool_id: ID): vector<admin_lock::CounterKey> {
    vector[
        admin_lock::object_key(pair_risk_kind!(), pool_id),
        admin_lock::object_key(pair_on_kind!(), pool_id),
        admin_lock::object_key(min_open_kind!(), pool_id),
    ]
}
