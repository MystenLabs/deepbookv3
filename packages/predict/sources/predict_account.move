// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Predict's per-account state, stored as an app-data slot on a shared `Account`
/// (the `account` package).
///
/// This is Predict's account-local state: open positions and a sticky builder
/// code. The sticky code no longer affects fees: a trade names its builder and
/// fee itself (`expiry_market::admit_mint_with_builder`). USDC/PLP custody lives
/// in `Account`. The `PredictApp` witness namespaces this slot, so only Predict
/// writes it.
///
/// Position mutations are package-internal. Builder-code configuration accepts an
/// account `Auth`; the account package decides which owner or authorized
/// application may obtain that mutable borrow.
module deepbook_predict::predict_account;

use account::{account::{Account, AccountWrapper, Auth}, account_registry::AccountRegistry};
use deepbook_predict::{builder_code::BuilderCode, builder_code_events};
use std::internal::permit;
use sui::table::{Self, Table};

#[test_only]
const EPositionAlreadyExists: u64 = 0;
#[test_only]
const EPositionNotFound: u64 = 1;

/// App witness that namespaces Predict's data slot on an `Account`. Only this
/// module can construct it, so only Predict can write its own slot.
public struct PredictApp() has drop;

/// Position key binding an order ID to the expiry market that minted it.
public struct PositionKey has copy, drop, store {
    expiry_market_id: ID,
    order_id: u256,
}

/// Per-position state stored under a `PositionKey`.
public struct Position has store {
    /// Root order ID, carried forward unchanged across partial-close replacements.
    root_id: u256,
    /// On-chain time (`clock.timestamp_ms()`) the position was opened, carried
    /// forward unchanged across partial-close replacements. A live redeem in the
    /// same timestamp is rejected, blocking an atomic mint -> oracle-update ->
    /// redeem in one transaction.
    opened_at_ms: u64,
}

/// Predict's per-account state, attached to an `Account` under `PredictApp`.
public struct PredictData has store {
    /// Open positions scoped by expiry market.
    positions: Table<PositionKey, Position>,
    /// Sticky builder-code attribution for future trades, if set.
    builder_code_id: Option<ID>,
}

// === Public Functions ===

/// Return whether an account holds a position for SDK and devInspect state reads.
public fun has_position(account: &Account, expiry_market_id: ID, order_id: u256): bool {
    if (!account.has_data<PredictApp>()) return false;
    data(account).positions.contains(pos_k(expiry_market_id, order_id))
}

/// Return the sticky builder-code ID, if set.
public fun builder_code_id(account: &Account): Option<ID> {
    if (!account.has_data<PredictApp>()) return option::none();
    data(account).builder_code_id
}

/// Set the sticky builder code using valid account auth. Owner auth and
/// authorized-app auth both satisfy the account borrow boundary. Kept for
/// compatibility: it no longer affects fees, since a trade names its builder
/// and fee itself.
public fun set_builder_code(
    wrapper: &mut AccountWrapper,
    auth: Auth,
    code: &BuilderCode,
    ctx: &mut TxContext,
) {
    let account = wrapper.load_account_mut(auth);
    let builder_code_id = code.id();
    dat_mt(account, ctx).builder_code_id = option::some(builder_code_id);
    builder_code_events::cd_set(
        account.account_id(),
        account.owner(),
        option::some(builder_code_id),
    );
}

/// Clear the sticky builder code using valid owner or authorized-app auth. Kept
/// for compatibility: the code no longer affects fees.
public fun unset_builder_code(wrapper: &mut AccountWrapper, auth: Auth, ctx: &mut TxContext) {
    let account = wrapper.load_account_mut(auth);
    dat_mt(account, ctx).builder_code_id = option::none();
    builder_code_events::cd_set(
        account.account_id(),
        account.owner(),
        option::none(),
    );
}

// === Public-Package Functions ===

#[test_only]
/// Generate Predict's package-issued authority to mutably load any account.
public(package) fun generate_auth_as_app(registry: &AccountRegistry): Auth {
    registry.generate_auth_as_app<PredictApp>(permit<PredictApp>())
}

/// Return the on-chain time (`clock.timestamp_ms()`) a held position was opened.
/// Carried forward unchanged across partial-close replacements.
#[test_only]
public(package) fun position_opened_at_ms(
    account: &Account,
    expiry_market_id: ID,
    order_id: u256,
): u64 {
    let d = data(account);
    let key = pos_k(expiry_market_id, order_id);
    assert!(d.positions.contains(key), EPositionNotFound);
    d.positions[key].opened_at_ms
}

/// Add an order position keyed to its root order ID. At mint the root equals the
/// order's own ID; a partial-close replacement passes the parent's root forward.
/// `opened_at_ms` is the original open time, also carried forward unchanged.
#[test_only]
public(package) fun add_position(
    account: &mut Account,
    expiry_market_id: ID,
    order_id: u256,
    position_root_id: u256,
    opened_at_ms: u64,
    ctx: &mut TxContext,
) {
    let d = dat_mt(account, ctx);
    let key = pos_k(expiry_market_id, order_id);
    assert!(!d.positions.contains(key), EPositionAlreadyExists);
    d.positions.add(key, Position { root_id: position_root_id, opened_at_ms });
}

/// Remove an order position and return its root order ID for event attribution.
#[test_only]
public(package) fun remove_pos(
    account: &mut Account,
    expiry_market_id: ID,
    order_id: u256,
    ctx: &mut TxContext,
): u256 {
    let d = dat_mt(account, ctx);
    let key = pos_k(expiry_market_id, order_id);
    assert!(d.positions.contains(key), EPositionNotFound);
    let Position { root_id, .. } = d.positions.remove(key);
    root_id
}

// === Private Functions ===

fun data(account: &Account): &PredictData {
    account.borrow_data<PredictApp, PredictData>()
}

/// predict_data_mut
fun dat_mt(account: &mut Account, ctx: &mut TxContext): &mut PredictData {
    if (!account.has_data<PredictApp>()) {
        account.attach(permit<PredictApp>(), nw_dat(ctx));
    };
    account.borrow_data_mut<PredictApp, PredictData>(permit<PredictApp>())
}

/// new_predict_data
fun nw_dat(ctx: &mut TxContext): PredictData {
    PredictData {
        positions: table::new(ctx),
        builder_code_id: option::none(),
    }
}

/// position_key
fun pos_k(expiry_market_id: ID, order_id: u256): PositionKey {
    PositionKey { expiry_market_id, order_id }
}
