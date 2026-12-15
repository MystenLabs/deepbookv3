// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// DeepBook spot actions on the lock's `DeepbookAdminCap`, for the spot
/// `AdminProposerCap`. Instant actions revoke pause caps other than the last
/// one, deauthorize apps, lower tick and lot sizes, unregister pools, create
/// pools that aren't whitelisted, and set the stablecoin list, EWMA, the
/// treasury address and the balance manager map. Turning a version or an app
/// on, creating a whitelisted pool, minting a pause cap, revoking the last one
/// and raising a size are 48h proposals that anyone can run once they mature.
module admin_lock::spot;

use admin_lock::admin_lock::{Self, AdminLock, AdminProposerCap};
use deepbook::{constants, pool::{Self, Pool}, registry::{Registry, DeepbookCorePauseCap}};
use sui::clock::Clock;
use upgrade_lock::upgrade_lock::UpgradeLocks;

// === Errors ===
const EVersionAlreadyOn: u64 = 1;
const EVersionCodeMissing: u64 = 2;
const ENotSmaller: u64 = 3;
const ELotSizeTooSmall: u64 = 4;
const ENotLarger: u64 = 5;
const EWrongPool: u64 = 6;
const ELastPauseCap: u64 = 7;
const ENotPauseCap: u64 = 8;

// === Constants ===
macro fun role(): u8 { admin_lock::spot_role!() }

// Counter kinds for spot settings. Kinds are unique across the package.
macro fun app_kind(): u8 { 10 }

macro fun tick_size_kind(): u8 { 11 }

macro fun lot_size_kind(): u8 { 12 }

/// Bumped by every core pause cap revoke, so a revoke voids pending 48h revokes.
macro fun pause_cap_kind(): u8 { 13 }

/// The smallest lot size a new pool can have.
macro fun min_lot_size(): u64 { 1000 }

// === Structs ===
public struct EnableVersion has copy, drop, store {
    version: u64,
}

public struct AuthorizeApp<phantom App> has copy, drop, store {}

public struct CreateWhitelistedPool<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    tick_size: u64,
    lot_size: u64,
    min_size: u64,
    stable_pool: bool,
}

public struct MintPauseCap has copy, drop, store {
    recipient: address,
}

public struct RevokePauseCap has copy, drop, store {
    pause_cap_id: ID,
}

public struct RaiseTickSize<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    tick_size: u64,
}

public struct RaiseMinSize<phantom BaseAsset, phantom QuoteAsset> has copy, drop, store {
    pool_id: ID,
    lot_size: u64,
    min_size: u64,
}

// === Instant Functions ===
/// Revokes a core pause cap at once, unless it's the last one. The last one
/// goes through `propose_revoke_pause_cap`, and every revoke voids pending
/// 48h revokes, so core never loses its last pause cap without 48h notice.
public fun revoke_pause_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
    pause_cap_id: ID,
    clock: &Clock,
) {
    lock.instant(proposer_cap, role!(), b"revoke_pause_cap", option::some(pause_cap_id));
    assert!(lock.core_pause_caps().length() > 1, ELastPauseCap);
    registry.revoke_pause_cap(lock.deepbook_admin_cap(), pause_cap_id);
    lock.remove_core_pause_cap(pause_cap_id, clock);
    lock.bump(admin_lock::type_key<DeepbookCorePauseCap>(pause_cap_kind!()));
}

public fun deauthorize_app<App: drop>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
) {
    lock.instant(proposer_cap, role!(), b"deauthorize_app", option::none());
    registry.deauthorize_app<App>(lock.deepbook_admin_cap());
    lock.bump(admin_lock::type_key<App>(app_kind!()));
}

/// Lowers a pool's tick size. Raising it is `propose_raise_tick_size`.
public fun lower_tick_size<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    tick_size: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"lower_tick_size", option::some(pool_id));
    let (current_tick_size, _, _) = pool.pool_book_params();
    assert!(tick_size < current_tick_size, ENotSmaller);
    pool.adjust_tick_size_admin(tick_size, lock.deepbook_admin_cap(), clock);
    lock.bump(admin_lock::object_key(tick_size_kind!(), pool_id));
}

/// Lowers a pool's lot size, minimum size or both, never below the 1,000
/// lot size a new pool starts at. Raising the minimum size is
/// `propose_raise_min_size`.
public fun lower_lot_size<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    lot_size: u64,
    min_size: u64,
    clock: &Clock,
) {
    let pool_id = object::id(pool);
    lock.instant(proposer_cap, role!(), b"lower_lot_size", option::some(pool_id));
    let (_, current_lot_size, current_min_size) = pool.pool_book_params();
    assert!(
        lot_size <= current_lot_size && min_size <= current_min_size
            && (lot_size < current_lot_size || min_size < current_min_size),
        ENotSmaller,
    );
    assert!(lot_size >= min_lot_size!(), ELotSizeTooSmall);
    pool.adjust_min_lot_size_admin(lot_size, min_size, lock.deepbook_admin_cap(), clock);
    lock.bump(admin_lock::object_key(lot_size_kind!(), pool_id));
}

public fun unregister_pool<BaseAsset, QuoteAsset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    registry: &mut Registry,
) {
    lock.instant(proposer_cap, role!(), b"unregister_pool", option::some(object::id(pool)));
    pool.unregister_pool_admin(registry, lock.deepbook_admin_cap());
}

/// Creates a pool that isn't whitelisted. A whitelisted pool is
/// `propose_create_whitelisted_pool`.
public fun create_pool<BaseAsset, QuoteAsset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
    tick_size: u64,
    lot_size: u64,
    min_size: u64,
    stable_pool: bool,
    ctx: &mut TxContext,
): ID {
    lock.assert_proposer(proposer_cap, role!());
    let pool_id = pool::create_pool_admin<BaseAsset, QuoteAsset>(
        registry,
        tick_size,
        lot_size,
        min_size,
        false,
        stable_pool,
        lock.deepbook_admin_cap(),
        ctx,
    );
    lock.emit_instant(role!(), b"create_pool", option::some(pool_id));
    pool_id
}

public fun add_stablecoin<StableCoin>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
) {
    lock.instant(proposer_cap, role!(), b"add_stablecoin", option::none());
    registry.add_stablecoin<StableCoin>(lock.deepbook_admin_cap());
}

public fun remove_stablecoin<StableCoin>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
) {
    lock.instant(proposer_cap, role!(), b"remove_stablecoin", option::none());
    registry.remove_stablecoin<StableCoin>(lock.deepbook_admin_cap());
}

public fun enable_ewma_state<BaseAsset, QuoteAsset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    enable: bool,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    lock.instant(proposer_cap, role!(), b"enable_ewma_state", option::some(object::id(pool)));
    pool.enable_ewma_state(lock.deepbook_admin_cap(), enable, clock, ctx);
}

public fun set_ewma_params<BaseAsset, QuoteAsset>(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    alpha: u64,
    z_score_threshold: u64,
    additional_taker_fee: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    lock.instant(proposer_cap, role!(), b"set_ewma_params", option::some(object::id(pool)));
    pool.set_ewma_params(
        lock.deepbook_admin_cap(),
        alpha,
        z_score_threshold,
        additional_taker_fee,
        clock,
        ctx,
    );
}

public fun set_treasury_address(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
    treasury_address: address,
) {
    lock.instant(proposer_cap, role!(), b"set_treasury_address", option::none());
    registry.set_treasury_address(treasury_address, lock.deepbook_admin_cap());
}

public fun init_balance_manager_map(
    lock: &AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &mut Registry,
    ctx: &mut TxContext,
) {
    lock.instant(proposer_cap, role!(), b"init_balance_manager_map", option::none());
    registry.init_balance_manager_map(lock.deepbook_admin_cap(), ctx);
}

// === 48h Functions ===
/// Proposes turning a core version on. Aborts if it's already on, so no
/// enable can sit waiting for a pause. Ready in 6h when it re-enables the
/// newest version the lock turned on (see `admin_lock::enable_ready_ms`),
/// otherwise in 48h.
public fun propose_enable_version(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    registry: &Registry,
    upgrade_locks: &UpgradeLocks,
    version: u64,
    clock: &Clock,
): u64 {
    assert!(!registry.allowed_versions().contains(&version), EVersionAlreadyOn);
    lock.assert_upgrade_locks(upgrade_locks);
    let ready_ms = lock.enable_ready_ms(
        upgrade_locks,
        admin_lock::core_package!(),
        version,
        clock.timestamp_ms(),
    );
    lock.propose_with_ready(
        proposer_cap,
        role!(),
        vector[admin_lock::version_key(admin_lock::core_package!(), version)],
        EnableVersion { version },
        ready_ms,
        clock,
    )
}

/// The ready time is checked again here, and falls back to 48h after the
/// proposal if the 6h path no longer applies. Sweep every pool afterwards
/// with `pool::update_pool_allowed_versions`.
public fun execute_enable_version(
    lock: &mut AdminLock,
    registry: &mut Registry,
    upgrade_locks: &UpgradeLocks,
    proposal_id: u64,
    clock: &Clock,
) {
    let (EnableVersion { version }, proposed_ms) = lock.take_unchecked_time<EnableVersion>(
        proposal_id,
    );
    lock.assert_upgrade_locks(upgrade_locks);
    // Unified linkage lets a transaction run any published core at or above the
    // one this package links, so this passes only once `version` is published.
    assert!(constants::current_version() >= version, EVersionCodeMissing);
    let ready_ms = lock.enable_ready_ms(
        upgrade_locks,
        admin_lock::core_package!(),
        version,
        proposed_ms,
    );
    admin_lock::assert_runnable(proposed_ms, ready_ms, clock);
    registry.enable_version(version, lock.deepbook_admin_cap());
    lock.record_enable(upgrade_locks, admin_lock::core_package!(), version);
}

public fun propose_authorize_app<App: drop>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    clock: &Clock,
): u64 {
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::type_key<App>(app_kind!())],
        AuthorizeApp<App> {},
        clock,
    )
}

public fun execute_authorize_app<App: drop>(
    lock: &mut AdminLock,
    registry: &mut Registry,
    proposal_id: u64,
    clock: &Clock,
) {
    let AuthorizeApp {} = lock.take<AuthorizeApp<App>>(proposal_id, clock);
    registry.authorize_app<App>(lock.deepbook_admin_cap());
    lock.bump(admin_lock::type_key<App>(app_kind!()));
}

public fun propose_create_whitelisted_pool<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    tick_size: u64,
    lot_size: u64,
    min_size: u64,
    stable_pool: bool,
    clock: &Clock,
): u64 {
    lock.propose(
        proposer_cap,
        role!(),
        vector[],
        CreateWhitelistedPool<BaseAsset, QuoteAsset> { tick_size, lot_size, min_size, stable_pool },
        clock,
    )
}

public fun execute_create_whitelisted_pool<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    registry: &mut Registry,
    proposal_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    let CreateWhitelistedPool { tick_size, lot_size, min_size, stable_pool } = lock.take<
        CreateWhitelistedPool<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    pool::create_pool_admin<BaseAsset, QuoteAsset>(
        registry,
        tick_size,
        lot_size,
        min_size,
        true,
        stable_pool,
        lock.deepbook_admin_cap(),
        ctx,
    )
}

/// Proposes a new core pause cap for `recipient`, fixed in the proposal.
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
    registry: &mut Registry,
    proposal_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let MintPauseCap { recipient } = lock.take<MintPauseCap>(proposal_id, clock);
    let pause_cap = registry.mint_pause_cap(lock.deepbook_admin_cap(), ctx);
    lock.add_core_pause_cap(object::id(&pause_cap), recipient);
    transfer::public_transfer(pause_cap, recipient);
}

/// Proposes revoking a core pause cap, including the last one, which
/// `revoke_pause_cap` refuses. Any other core pause cap revoke before it runs
/// voids it.
public fun propose_revoke_pause_cap(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    pause_cap_id: ID,
    clock: &Clock,
): u64 {
    assert!(lock.core_pause_caps().contains(&pause_cap_id), ENotPauseCap);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::type_key<DeepbookCorePauseCap>(pause_cap_kind!())],
        RevokePauseCap { pause_cap_id },
        clock,
    )
}

public fun execute_revoke_pause_cap(
    lock: &mut AdminLock,
    registry: &mut Registry,
    proposal_id: u64,
    clock: &Clock,
) {
    let RevokePauseCap { pause_cap_id } = lock.take<RevokePauseCap>(proposal_id, clock);
    registry.revoke_pause_cap(lock.deepbook_admin_cap(), pause_cap_id);
    lock.remove_core_pause_cap(pause_cap_id, clock);
    lock.bump(admin_lock::type_key<DeepbookCorePauseCap>(pause_cap_kind!()));
}

/// Proposes a larger tick size. A smaller one is `lower_tick_size`.
public fun propose_raise_tick_size<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    tick_size: u64,
    clock: &Clock,
): u64 {
    let (current_tick_size, _, _) = pool.pool_book_params();
    assert!(tick_size > current_tick_size, ENotLarger);
    let pool_id = object::id(pool);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(tick_size_kind!(), pool_id)],
        RaiseTickSize<BaseAsset, QuoteAsset> { pool_id, tick_size },
        clock,
    )
}

public fun execute_raise_tick_size<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let RaiseTickSize { pool_id, tick_size } = lock.take<RaiseTickSize<BaseAsset, QuoteAsset>>(
        proposal_id,
        clock,
    );
    assert!(object::id(pool) == pool_id, EWrongPool);
    pool.adjust_tick_size_admin(tick_size, lock.deepbook_admin_cap(), clock);
    lock.bump(admin_lock::object_key(tick_size_kind!(), pool_id));
}

/// Proposes a larger minimum size. DeepBook only lets the lot size go down,
/// so `lot_size` can't be larger than the current one.
public fun propose_raise_min_size<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    pool: &Pool<BaseAsset, QuoteAsset>,
    lot_size: u64,
    min_size: u64,
    clock: &Clock,
): u64 {
    let (_, current_lot_size, current_min_size) = pool.pool_book_params();
    assert!(min_size > current_min_size && lot_size <= current_lot_size, ENotLarger);
    assert!(lot_size >= min_lot_size!(), ELotSizeTooSmall);
    let pool_id = object::id(pool);
    lock.propose(
        proposer_cap,
        role!(),
        vector[admin_lock::object_key(lot_size_kind!(), pool_id)],
        RaiseMinSize<BaseAsset, QuoteAsset> { pool_id, lot_size, min_size },
        clock,
    )
}

public fun execute_raise_min_size<BaseAsset, QuoteAsset>(
    lock: &mut AdminLock,
    pool: &mut Pool<BaseAsset, QuoteAsset>,
    proposal_id: u64,
    clock: &Clock,
) {
    let RaiseMinSize { pool_id, lot_size, min_size } = lock.take<
        RaiseMinSize<BaseAsset, QuoteAsset>,
    >(proposal_id, clock);
    assert!(object::id(pool) == pool_id, EWrongPool);
    pool.adjust_min_lot_size_admin(lot_size, min_size, lock.deepbook_admin_cap(), clock);
    lock.bump(admin_lock::object_key(lot_size_kind!(), pool_id));
}
