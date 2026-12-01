// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Margin liquidation vault actions on the lock's `LiquidationAdminCap`, for
/// the vault `ProposerCap`. Adding capital, creating a vault and removing a
/// trader are instant. Withdrawing and adding a trader are 48h proposals that
/// anyone can run once they mature.
module admin_lock::vault;

use admin_lock::admin_lock::{Self, AdminLock, ProposerCap};
use margin_liquidation::liquidation_vault::{Self, LiquidationVault};
use sui::{clock::Clock, coin::Coin};

// === Errors ===
const EWrongVault: u64 = 1;

// === Constants ===
// Counter kind for a vault's trader list. Kinds are unique across the package.
macro fun trader_kind(): u8 { 40 }

// === Structs ===
/// A withdrawal of exactly `amount` of `T` from one vault to `recipient`, all
/// fixed in the proposal.
public struct Withdraw<phantom T> has copy, drop, store {
    vault_id: ID,
    amount: u64,
    recipient: address,
}

public struct AuthorizeTrader has copy, drop, store {
    vault_id: ID,
    trader: address,
}

// === Instant Functions ===
public fun deposit<T>(
    lock: &AdminLock,
    proposer_cap: &ProposerCap,
    vault: &mut LiquidationVault,
    coin: Coin<T>,
) {
    lock.assert_proposer(proposer_cap, admin_lock::vault_role!());
    vault.deposit(lock.liquidation_admin_cap(), coin);
    lock.emit_instant(admin_lock::vault_role!(), b"deposit", option::some(object::id(vault)));
}

/// Creates an empty vault, shared by the vault package. It does nothing until
/// it's funded.
public fun create_liquidation_vault(
    lock: &AdminLock,
    proposer_cap: &ProposerCap,
    ctx: &mut TxContext,
) {
    lock.assert_proposer(proposer_cap, admin_lock::vault_role!());
    liquidation_vault::create_liquidation_vault(lock.liquidation_admin_cap(), ctx);
    lock.emit_instant(admin_lock::vault_role!(), b"create_liquidation_vault", option::none());
}

public fun deauthorize_trader(
    lock: &mut AdminLock,
    proposer_cap: &ProposerCap,
    vault: &mut LiquidationVault,
    trader: address,
) {
    lock.assert_proposer(proposer_cap, admin_lock::vault_role!());
    vault.deauthorize_trader(lock.liquidation_admin_cap(), trader);
    let vault_id = object::id(vault);
    lock.bump(trader_key(vault_id, trader));
    lock.emit_instant(admin_lock::vault_role!(), b"deauthorize_trader", option::some(vault_id));
}

// === 48h Functions ===
public fun propose_withdraw<T>(
    lock: &mut AdminLock,
    proposer_cap: &ProposerCap,
    vault: &LiquidationVault,
    amount: u64,
    recipient: address,
    clock: &Clock,
): u64 {
    lock.propose(
        proposer_cap,
        admin_lock::vault_role!(),
        vector[],
        Withdraw<T> { vault_id: object::id(vault), amount, recipient },
        clock,
    )
}

/// Sends exactly the proposed amount of `T` to the proposed recipient. A
/// different coin type finds no proposal.
public fun execute_withdraw<T>(
    lock: &mut AdminLock,
    vault: &mut LiquidationVault,
    proposal_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let Withdraw { vault_id, amount, recipient } = lock.take<Withdraw<T>>(proposal_id, clock);
    assert!(object::id(vault) == vault_id, EWrongVault);
    let coin: Coin<T> = vault.withdraw(lock.liquidation_admin_cap(), amount, ctx);
    transfer::public_transfer(coin, recipient);
}

public fun propose_authorize_trader(
    lock: &mut AdminLock,
    proposer_cap: &ProposerCap,
    vault: &LiquidationVault,
    trader: address,
    clock: &Clock,
): u64 {
    let vault_id = object::id(vault);
    lock.propose(
        proposer_cap,
        admin_lock::vault_role!(),
        vector[trader_key(vault_id, trader)],
        AuthorizeTrader { vault_id, trader },
        clock,
    )
}

public fun execute_authorize_trader(
    lock: &mut AdminLock,
    vault: &mut LiquidationVault,
    proposal_id: u64,
    clock: &Clock,
) {
    let AuthorizeTrader { vault_id, trader } = lock.take<AuthorizeTrader>(proposal_id, clock);
    assert!(object::id(vault) == vault_id, EWrongVault);
    vault.authorize_trader(lock.liquidation_admin_cap(), trader);
    lock.bump(trader_key(vault_id, trader));
}

// === Private Functions ===
/// A trader's authorization on one vault.
fun trader_key(vault_id: ID, trader: address): admin_lock::CounterKey {
    admin_lock::pair_key(trader_kind!(), vault_id, object::id_from_address(trader))
}
