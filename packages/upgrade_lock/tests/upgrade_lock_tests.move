// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

#[test_only]
module upgrade_lock::upgrade_lock_tests;

use std::{type_name, unit_test::{assert_eq, destroy}};
use sui::{clock::{Self, Clock}, package::{Self, UpgradeCap}, test_scenario::{Self, Scenario}};
use upgrade_lock::upgrade_lock::{Self, UpgradeLocks, InstallCap, ProposerCap};

const PUBLISHER: address = @0x37F187;
const CORE_PACKAGE: address = @0xC0DE;
const OTHER_PACKAGE: address = @0xBEEF;
const NEW_LOCK: address = @0xFEED;
const DIGEST: vector<u8> = x"0101010101010101010101010101010101010101010101010101010101010101";
const SHORT_DIGEST: vector<u8> = x"0102";
const COMPATIBLE_POLICY: u8 = 0;
const START_MS: u64 = 1_000_000;
// 48h and 72h in ms.
const DELAY_MS: u64 = 172_800_000;
const WINDOW_MS: u64 = 259_200_000;

fun own_package_id(): ID {
    object::id_from_address(type_name::original_id<UpgradeLocks>())
}

/// Publishes and installs a lock. Returns the scenario, the lock, its own
/// `ProposerCap` and a clock at `START_MS`.
fun setup(): (Scenario, UpgradeLocks, ProposerCap, Clock) {
    let mut scenario = test_scenario::begin(PUBLISHER);
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(PUBLISHER);
    let lock_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    let mut lock = scenario.take_shared_by_id<UpgradeLocks>(lock_id);
    let install_cap = scenario.take_from_sender<InstallCap>();
    let own_cap = package::test_publish(own_package_id(), scenario.ctx());
    let own_proposer = lock.install(install_cap, own_cap, scenario.ctx());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(START_MS);
    (scenario, lock, own_proposer, clock)
}

/// Locks a cap for `CORE_PACKAGE`. Returns its id and `ProposerCap`.
fun lock_core(
    lock: &mut UpgradeLocks,
    own_proposer: &ProposerCap,
    scenario: &mut Scenario,
): (ID, ProposerCap) {
    let cap = package::test_publish(object::id_from_address(CORE_PACKAGE), scenario.ctx());
    let cap_id = object::id(&cap);
    let proposer = lock.lock(own_proposer, cap, scenario.ctx());
    (cap_id, proposer)
}

/// Proposes a core release to `NEW_LOCK` and moves the clock to its ready time.
fun mature_core_release(lock: &mut UpgradeLocks, core_proposer: &ProposerCap, clock: &mut Clock) {
    lock.propose_release(core_proposer, NEW_LOCK, clock);
    clock.increment_for_testing(DELAY_MS);
}

// === Install ===

#[test]
fun install_locks_own_cap_and_returns_its_proposer_cap() {
    let (scenario, lock, own_proposer, clock) = setup();
    let own_cap_id = own_proposer.upgrade_cap_id();

    assert_eq!(lock.own_cap_id(), option::some(own_cap_id));
    assert!(lock.is_locked(own_cap_id));
    assert_eq!(lock.proposer_cap_id(own_cap_id), object::id(&own_proposer));
    assert_eq!(lock.cap_package(own_cap_id), own_package_id());
    assert_eq!(lock.cap_version(own_cap_id), 1);
    assert_eq!(lock.cap_policy(own_cap_id), COMPATIBLE_POLICY);
    assert_eq!(lock.version(), 1);

    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::ENotOwnPackage)]
fun install_foreign_cap_aborts() {
    let mut scenario = test_scenario::begin(PUBLISHER);
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(PUBLISHER);
    let mut lock = scenario.take_shared<UpgradeLocks>();
    let install_cap = scenario.take_from_sender<InstallCap>();
    let foreign = package::test_publish(object::id_from_address(OTHER_PACKAGE), scenario.ctx());
    let proposer = lock.install(install_cap, foreign, scenario.ctx());

    destroy(proposer);
    destroy(lock);
    abort 999
}

// `EOwnCapNotFresh` has no unit test. In a unit test the lock's own package id
// is 0x0, which `package::authorize_upgrade` reads as an upgrade already in
// flight, so an upgraded own cap can't be built here. The Testnet run covers it.

/// Two publishes give two `InstallCap`s. The second can't install a lock again.
#[test, expected_failure(abort_code = upgrade_lock::EAlreadyInstalled)]
fun install_twice_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(PUBLISHER);
    let second_install_cap = scenario.take_from_sender<InstallCap>();
    let second_own_cap = package::test_publish(own_package_id(), scenario.ctx());
    let proposer = lock.install(second_install_cap, second_own_cap, scenario.ctx());

    destroy(proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

// === Lock and receive ===

#[test]
fun lock_returns_the_new_caps_proposer_cap() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);

    assert!(lock.is_locked(core_cap_id));
    assert_eq!(core_proposer.upgrade_cap_id(), core_cap_id);
    assert_eq!(lock.proposer_cap_id(core_cap_id), object::id(&core_proposer));
    assert_eq!(lock.cap_package(core_cap_id), object::id_from_address(CORE_PACKAGE));
    assert_eq!(lock.cap_version(core_cap_id), 1);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

/// Only the lock's own `ProposerCap` can lock caps, not another cap's.
#[test, expected_failure(abort_code = upgrade_lock::EInvalidProposerCap)]
fun lock_with_another_caps_proposer_cap_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    let junk = package::test_publish(object::id_from_address(OTHER_PACKAGE), scenario.ctx());
    let junk_proposer = lock.lock(&core_proposer, junk, scenario.ctx());

    destroy(junk_proposer);
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::EInvalidProposerCap)]
fun receive_with_another_caps_proposer_cap_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    let lock_id = object::id(&lock);
    test_scenario::return_shared(lock);
    let sent = package::test_publish(object::id_from_address(OTHER_PACKAGE), scenario.ctx());
    let sent_id = object::id(&sent);
    transfer::public_transfer(sent, lock_id.to_address());
    scenario.next_tx(PUBLISHER);

    let mut lock = scenario.take_shared_by_id<UpgradeLocks>(lock_id);
    let ticket = test_scenario::receiving_ticket_by_id<UpgradeCap>(sent_id);
    let proposer = lock.receive(&core_proposer, ticket, scenario.ctx());

    destroy(proposer);
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

// === Upgrade ===

/// Propose, wait exactly 48h, then authorize, upgrade and commit. The ticket
/// carries exactly the proposed digest under the cap's own policy.
#[test]
fun upgrade_runs_exactly_the_proposed_digest_once_ready() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);

    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    assert!(lock.has_pending(core_cap_id));
    let (pending_digest, ready_ms) = lock.pending_upgrade(core_cap_id);
    assert_eq!(pending_digest, DIGEST);
    assert_eq!(ready_ms, START_MS + DELAY_MS);

    clock.increment_for_testing(DELAY_MS);
    let ticket = lock.authorize(core_cap_id, &clock);
    assert_eq!(*ticket.ticket_digest(), DIGEST);
    assert_eq!(ticket.ticket_policy(), COMPATIBLE_POLICY);
    assert_eq!(ticket.ticket_package(), object::id_from_address(CORE_PACKAGE));
    assert!(!lock.has_pending(core_cap_id));

    lock.commit(package::test_upgrade(ticket));
    assert_eq!(lock.cap_version(core_cap_id), 2);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test]
fun authorize_works_in_the_last_ms_of_the_window() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);

    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS - 1);
    let ticket = lock.authorize(core_cap_id, &clock);
    lock.commit(package::test_upgrade(ticket));
    assert_eq!(lock.cap_version(core_cap_id), 2);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::ENotReady)]
fun authorize_one_ms_early_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    clock.increment_for_testing(DELAY_MS - 1);
    let ticket = lock.authorize(core_cap_id, &clock);

    lock.commit(package::test_upgrade(ticket));
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::EWindowExpired)]
fun authorize_after_the_window_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS);
    let ticket = lock.authorize(core_cap_id, &clock);

    lock.commit(package::test_upgrade(ticket));
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun authorize_a_pending_release_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    mature_core_release(&mut lock, &core_proposer, &mut clock);
    let ticket = lock.authorize(core_cap_id, &clock);

    lock.commit(package::test_upgrade(ticket));
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::EInvalidDigest)]
fun propose_upgrade_with_a_short_digest_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, SHORT_DIGEST, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

/// A receipt for a cap that isn't in this lock.
#[test, expected_failure(abort_code = upgrade_lock::ECapNotLocked)]
fun commit_a_foreign_receipt_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let mut foreign = package::test_publish(object::id_from_address(OTHER_PACKAGE), scenario.ctx());
    let ticket = foreign.authorize_upgrade(COMPATIBLE_POLICY, DIGEST);
    lock.commit(package::test_upgrade(ticket));

    destroy(foreign);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

// === One pending action per cap ===

#[test, expected_failure(abort_code = upgrade_lock::EActionPending)]
fun propose_while_another_is_live_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    // Last ms the first proposal can still run.
    clock.increment_for_testing(DELAY_MS + WINDOW_MS - 1);
    lock.propose_burn(&core_proposer, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test]
fun a_lapsed_proposal_is_replaced() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS);

    lock.propose_release(&core_proposer, NEW_LOCK, &clock);
    let (to, ready_ms) = lock.pending_release(core_cap_id);
    assert_eq!(to, NEW_LOCK);
    assert_eq!(ready_ms, START_MS + DELAY_MS + WINDOW_MS + DELAY_MS);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test]
fun cancel_removes_the_pending_action() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_burn(&core_proposer, &clock);
    assert_eq!(lock.pending_burn(core_cap_id), START_MS + DELAY_MS);

    lock.cancel(&core_proposer);
    assert!(!lock.has_pending(core_cap_id));
    // A new proposal starts a fresh 48h.
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    let (_, ready_ms) = lock.pending_upgrade(core_cap_id);
    assert_eq!(ready_ms, START_MS + DELAY_MS);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun cancel_with_nothing_pending_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.cancel(&core_proposer);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun pending_getter_of_another_kind_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    lock.pending_burn(core_cap_id);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

// === Release ===

/// A matured release moves the cap to another lock, which takes it in with
/// its own `ProposerCap` and hands back a new `ProposerCap` for it.
#[test]
fun release_then_receive_moves_the_cap_to_a_new_lock() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    let old_lock_id = object::id(&lock);
    test_scenario::return_shared(lock);

    upgrade_lock::init_for_testing(scenario.ctx());
    scenario.next_tx(PUBLISHER);
    let new_lock_id = test_scenario::most_recent_id_shared<UpgradeLocks>().destroy_some();
    let mut new_lock = scenario.take_shared_by_id<UpgradeLocks>(new_lock_id);
    let new_own_proposer = new_lock.install(
        scenario.take_from_sender<InstallCap>(),
        package::test_publish(own_package_id(), scenario.ctx()),
        scenario.ctx(),
    );

    let mut lock = scenario.take_shared_by_id<UpgradeLocks>(old_lock_id);
    lock.propose_release(&core_proposer, new_lock_id.to_address(), &clock);
    clock.increment_for_testing(DELAY_MS);
    lock.release(core_cap_id, &clock);
    assert!(!lock.is_locked(core_cap_id));
    test_scenario::return_shared(lock);
    test_scenario::return_shared(new_lock);
    scenario.next_tx(PUBLISHER);

    let mut new_lock = scenario.take_shared_by_id<UpgradeLocks>(new_lock_id);
    let ticket = test_scenario::receiving_ticket_by_id<UpgradeCap>(core_cap_id);
    let new_core_proposer = new_lock.receive(&new_own_proposer, ticket, scenario.ctx());
    assert!(new_lock.is_locked(core_cap_id));
    assert_eq!(new_lock.proposer_cap_id(core_cap_id), object::id(&new_core_proposer));
    assert_eq!(new_core_proposer.upgrade_cap_id(), core_cap_id);

    destroy(new_core_proposer);
    destroy(new_own_proposer);
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(new_lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::EInvalidProposerCap)]
fun proposer_cap_stops_working_after_release() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    mature_core_release(&mut lock, &core_proposer, &mut clock);
    lock.release(core_cap_id, &clock);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENotReady)]
fun release_one_ms_early_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_release(&core_proposer, NEW_LOCK, &clock);
    clock.increment_for_testing(DELAY_MS - 1);
    lock.release(core_cap_id, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::EWindowExpired)]
fun release_after_the_window_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    mature_core_release(&mut lock, &core_proposer, &mut clock);
    clock.increment_for_testing(WINDOW_MS);
    lock.release(core_cap_id, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

// === Burn ===

#[test]
fun burn_removes_the_cap_and_its_proposer_cap() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_burn(&core_proposer, &clock);
    clock.increment_for_testing(DELAY_MS);
    lock.burn(core_cap_id, &clock);

    assert!(!lock.is_locked(core_cap_id));
    assert!(!lock.has_pending(core_cap_id));

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::ENotReady)]
fun burn_one_ms_early_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_burn(&core_proposer, &clock);
    clock.increment_for_testing(DELAY_MS - 1);
    lock.burn(core_cap_id, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::EWindowExpired)]
fun burn_after_the_window_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_burn(&core_proposer, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS);
    lock.burn(core_cap_id, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

/// Once the lock's own cap is burned, nothing else can be locked.
#[test, expected_failure(abort_code = upgrade_lock::EInvalidProposerCap)]
fun lock_after_burning_own_cap_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let own_cap_id = own_proposer.upgrade_cap_id();
    lock.propose_burn(&own_proposer, &clock);
    clock.increment_for_testing(DELAY_MS);
    lock.burn(own_cap_id, &clock);
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

// === Version gate and migrate ===

#[test]
fun migrate_moves_an_older_lock_to_this_version() {
    let (scenario, mut lock, own_proposer, clock) = setup();
    lock.set_version_for_testing(0);
    lock.migrate(&own_proposer);
    assert_eq!(lock.version(), 1);

    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::ENotNewerVersion)]
fun migrate_at_the_current_version_aborts() {
    let (scenario, mut lock, own_proposer, clock) = setup();
    lock.migrate(&own_proposer);

    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::EInvalidProposerCap)]
fun migrate_with_another_caps_proposer_cap_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.set_version_for_testing(0);
    lock.migrate(&core_proposer);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

/// After a newer package migrates the lock, this version's state-changing
/// functions stop working.
#[test, expected_failure(abort_code = upgrade_lock::EVersionNotCurrent)]
fun old_version_after_migrate_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (_, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.set_version_for_testing(2);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

/// Reads skip the version gate, so packages linking an older version of the
/// lock can still read it.
#[test]
fun getters_work_after_migrate() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    lock.set_version_for_testing(2);

    assert_eq!(lock.cap_version(core_cap_id), 1);
    assert_eq!(lock.proposer_cap_id(core_cap_id), object::id(&core_proposer));
    let (pending_digest, _) = lock.pending_upgrade(core_cap_id);
    assert_eq!(pending_digest, DIGEST);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

#[test, expected_failure(abort_code = upgrade_lock::ECapNotLocked)]
fun cap_version_of_an_unknown_cap_aborts() {
    let (scenario, lock, own_proposer, clock) = setup();
    lock.cap_version(object::id_from_address(OTHER_PACKAGE));

    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
    abort 999
}

#[test]
fun delay_and_window_are_48h_and_72h() {
    assert_eq!(upgrade_lock::delay_ms(), DELAY_MS);
    assert_eq!(upgrade_lock::window_ms(), WINDOW_MS);
}

#[test, expected_failure(abort_code = upgrade_lock::ECapNotLocked)]
fun proposer_cap_id_of_an_unknown_cap_aborts() {
    let (scenario, lock, own_proposer, clock) = setup();
    lock.proposer_cap_id(object::id_from_address(OTHER_PACKAGE));

    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun pending_upgrade_with_nothing_pending_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.pending_upgrade(core_cap_id);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun pending_release_with_nothing_pending_aborts() {
    let (mut scenario, mut lock, own_proposer, clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.pending_release(core_cap_id);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun release_a_pending_burn_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_burn(&core_proposer, &clock);
    clock.increment_for_testing(DELAY_MS);
    lock.release(core_cap_id, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

#[test, expected_failure(abort_code = upgrade_lock::ENoPendingAction)]
fun burn_a_pending_upgrade_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);
    clock.increment_for_testing(DELAY_MS);
    lock.burn(core_cap_id, &clock);

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}

/// Lapsed releases and burns are replaced too, and a pending release can be
/// cancelled.
#[test]
fun lapsed_release_and_burn_are_replaced_and_release_cancels() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);

    lock.propose_release(&core_proposer, NEW_LOCK, &clock);
    clock.increment_for_testing(DELAY_MS + WINDOW_MS);
    lock.propose_burn(&core_proposer, &clock);
    assert_eq!(lock.pending_burn(core_cap_id), START_MS + DELAY_MS + WINDOW_MS + DELAY_MS);

    clock.increment_for_testing(DELAY_MS + WINDOW_MS);
    lock.propose_release(&core_proposer, NEW_LOCK, &clock);
    lock.cancel(&core_proposer);
    assert!(!lock.has_pending(core_cap_id));

    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    scenario.end();
}

/// A cap released away and later received back gets a new `ProposerCap`.
/// The one it had before leaving stays dead.
#[test, expected_failure(abort_code = upgrade_lock::EInvalidProposerCap)]
fun old_proposer_cap_of_a_cap_received_back_aborts() {
    let (mut scenario, mut lock, own_proposer, mut clock) = setup();
    let (core_cap_id, core_proposer) = lock_core(&mut lock, &own_proposer, &mut scenario);
    let lock_id = object::id(&lock);

    // Release to this lock's own address, which stands in for a round trip
    // through another lock: the cap comes back under a new ProposerCap.
    lock.propose_release(&core_proposer, lock_id.to_address(), &clock);
    clock.increment_for_testing(DELAY_MS);
    lock.release(core_cap_id, &clock);
    test_scenario::return_shared(lock);
    scenario.next_tx(PUBLISHER);

    let mut lock = scenario.take_shared_by_id<UpgradeLocks>(lock_id);
    let ticket = test_scenario::receiving_ticket_by_id<UpgradeCap>(core_cap_id);
    let new_core_proposer = lock.receive(&own_proposer, ticket, scenario.ctx());
    assert_eq!(lock.proposer_cap_id(core_cap_id), object::id(&new_core_proposer));
    lock.propose_upgrade(&core_proposer, DIGEST, &clock);

    destroy(new_core_proposer);
    destroy(core_proposer);
    destroy(own_proposer);
    destroy(lock);
    destroy(clock);
    abort 999
}
