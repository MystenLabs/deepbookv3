// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Liquidation vault actions on the lock's `LiquidationAdminCap`.
#[test_only]
module admin_lock::vault_tests;

use admin_lock::{admin_lock::{Self, AdminLock, InstantActionEvent}, test_env::{Self, Caps}, vault};
use deepbook_margin::test_constants::{USDC, USDT};
use margin_liquidation::liquidation_vault::{Self, LiquidationVault};
use std::unit_test::assert_eq;
use sui::{coin::{Self, Coin}, event, test_scenario::{Self, Scenario, return_shared}};

const DELAY_MS: u64 = 172_800_000;
const DEPOSIT: u64 = 1_000_000;
const WITHDRAWAL: u64 = 400_000;
const TRADER: address = @0x7AD;
const RECIPIENT: address = @0xBEEF;

/// Creates a vault through the lock and takes it. Ends the transaction.
fun create_vault(lock: &AdminLock, caps: &Caps, scenario: &mut Scenario): LiquidationVault {
    vault::create_liquidation_vault(lock, caps.vault(), scenario.ctx());
    scenario.next_tx(test_env::publisher());
    let vault_id = test_scenario::most_recent_id_shared<LiquidationVault>().destroy_some();
    scenario.take_shared_by_id(vault_id)
}

fun deposit(lock: &AdminLock, caps: &Caps, vault: &mut LiquidationVault, scenario: &mut Scenario) {
    let coin = coin::mint_for_testing<USDC>(DEPOSIT, scenario.ctx());
    vault::deposit(lock, caps.vault(), vault, coin);
}

fun authorize(
    lock: &mut AdminLock,
    caps: &Caps,
    vault: &mut LiquidationVault,
    clock: &mut sui::clock::Clock,
) {
    let proposal_id = vault::propose_authorize_trader(lock, caps.vault(), vault, TRADER, clock);
    clock.increment_for_testing(DELAY_MS);
    vault::execute_authorize_trader(lock, vault, proposal_id, clock);
}

#[test]
fun create_and_deposit_run_at_once() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut vault = create_vault(&lock, &caps, &mut scenario);
    deposit(&lock, &caps, &mut vault, &mut scenario);
    assert_eq!(vault.balance<USDC>(), DEPOSIT);
    assert_eq!(event::events_by_type<InstantActionEvent>().length(), 1);
    return_shared(vault);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test]
fun withdraw_pays_the_proposed_recipient_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut vault = create_vault(&lock, &caps, &mut scenario);
    deposit(&lock, &caps, &mut vault, &mut scenario);
    let proposal_id = vault::propose_withdraw<USDC>(
        &mut lock,
        caps.vault(),
        &vault,
        WITHDRAWAL,
        RECIPIENT,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    vault::execute_withdraw<USDC>(&mut lock, &mut vault, proposal_id, &clock, scenario.ctx());
    assert_eq!(vault.balance<USDC>(), DEPOSIT - WITHDRAWAL);
    scenario.next_tx(test_env::publisher());
    let paid = scenario.take_from_address<Coin<USDC>>(RECIPIENT);
    assert_eq!(paid.value(), WITHDRAWAL);
    test_scenario::return_to_address(RECIPIENT, paid);
    return_shared(vault);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = admin_lock::ENoProposal)]
fun withdraw_of_another_coin_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    let mut vault = create_vault(&lock, &caps, &mut scenario);
    deposit(&lock, &caps, &mut vault, &mut scenario);
    let proposal_id = vault::propose_withdraw<USDC>(
        &mut lock,
        caps.vault(),
        &vault,
        WITHDRAWAL,
        RECIPIENT,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    vault::execute_withdraw<USDT>(&mut lock, &mut vault, proposal_id, &clock, scenario.ctx());
    abort 999
}

#[test, expected_failure(abort_code = vault::EWrongVault)]
fun withdraw_from_another_vault_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    let proposed_vault = create_vault(&lock, &caps, &mut scenario);
    let mut other_vault = create_vault(&lock, &caps, &mut scenario);
    deposit(&lock, &caps, &mut other_vault, &mut scenario);
    let proposal_id = vault::propose_withdraw<USDC>(
        &mut lock,
        caps.vault(),
        &proposed_vault,
        WITHDRAWAL,
        RECIPIENT,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    vault::execute_withdraw<USDC>(&mut lock, &mut other_vault, proposal_id, &clock, scenario.ctx());
    abort 999
}

#[test]
fun authorized_trader_can_trade_after_48h() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, upgrade_locks, registry, margin_registry) = test_env::take(&scenario, &ids);
    let mut vault = create_vault(&lock, &caps, &mut scenario);
    authorize(&mut lock, &caps, &mut vault, &mut clock);
    scenario.next_tx(TRADER);
    vault.assert_trader_for_testing(scenario.ctx());
    assert_eq!(scenario.ctx().sender(), TRADER);
    return_shared(vault);
    test_env::finish(scenario, clock, caps, lock, upgrade_locks, registry, margin_registry);
}

#[test, expected_failure(abort_code = liquidation_vault::ETraderNotAuthorized)]
fun deauthorized_trader_cant_trade() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    let mut vault = create_vault(&lock, &caps, &mut scenario);
    authorize(&mut lock, &caps, &mut vault, &mut clock);
    vault::deauthorize_trader(&mut lock, caps.vault(), &mut vault, TRADER);
    scenario.next_tx(TRADER);
    vault.assert_trader_for_testing(scenario.ctx());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::ESettingChanged)]
fun deauthorize_voids_a_pending_authorize() {
    // Authorize, propose a second authorize, deauthorize, then run the second.
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    let mut vault = create_vault(&lock, &caps, &mut scenario);
    authorize(&mut lock, &caps, &mut vault, &mut clock);
    let proposal_id = vault::propose_authorize_trader(
        &mut lock,
        caps.vault(),
        &vault,
        TRADER,
        &clock,
    );
    vault::deauthorize_trader(&mut lock, caps.vault(), &mut vault, TRADER);
    clock.increment_for_testing(DELAY_MS);
    vault::execute_authorize_trader(&mut lock, &mut vault, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = vault::EWrongVault)]
fun authorize_on_another_vault_aborts() {
    let (mut scenario, mut clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    let proposed_vault = create_vault(&lock, &caps, &mut scenario);
    let mut other_vault = create_vault(&lock, &caps, &mut scenario);
    let proposal_id = vault::propose_authorize_trader(
        &mut lock,
        caps.vault(),
        &proposed_vault,
        TRADER,
        &clock,
    );
    clock.increment_for_testing(DELAY_MS);
    vault::execute_authorize_trader(&mut lock, &mut other_vault, proposal_id, &clock);
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun vault_action_with_the_spot_cap_aborts() {
    let (mut scenario, _clock, ids, caps) = test_env::setup();
    let (lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    vault::create_liquidation_vault(&lock, caps.spot(), scenario.ctx());
    abort 999
}

#[test, expected_failure(abort_code = admin_lock::EInvalidProposerCap)]
fun proposal_with_the_spot_cap_aborts() {
    let (mut scenario, clock, ids, caps) = test_env::setup();
    let (mut lock, _upgrade_locks, _registry, _margin_registry) = test_env::take(&scenario, &ids);
    let vault = create_vault(&lock, &caps, &mut scenario);
    vault::propose_withdraw<USDC>(&mut lock, caps.spot(), &vault, WITHDRAWAL, RECIPIENT, &clock);
    abort 999
}
