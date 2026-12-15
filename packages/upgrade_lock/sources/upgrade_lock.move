// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Holds `UpgradeCap`s so that every upgrade, release or burn of a locked
/// package waits 48h after it's announced on chain.
///
/// Each locked cap has one `UpgradeProposerCap`, checked by object id, which can
/// propose and cancel actions on that cap. A proposal matures after
/// `delay_ms`, and anyone can then run it until `window_ms` later. The lock's
/// own `UpgradeCap` sits inside it, so changing these rules is itself a 48h
/// upgrade. Locking a cap needs the `UpgradeProposerCap` of the lock's own cap, so
/// nobody can fill the lock with unrelated caps.
///
/// An upgrade runs `authorize`, the upgrade and `commit` in one transaction.
/// `release` moves a cap to any address: another lock's object address, which
/// takes it in with `receive`, or an account, which takes it out of the
/// timelock. Release doesn't go through `authorize` or `commit`, so it's the
/// way out if either ever breaks. `burn` makes a package immutable.
module upgrade_lock::upgrade_lock;

use std::type_name;
use sui::{
    clock::Clock,
    dynamic_field as df,
    event,
    object_table::{Self, ObjectTable},
    package::{Self, UpgradeCap, UpgradeReceipt, UpgradeTicket},
    table::{Self, Table},
    transfer::Receiving
};

use fun df::add as UID.add;
use fun df::borrow as UID.borrow;
use fun df::exists as UID.exists;
use fun df::exists_with_type as UID.exists_with_type;
use fun df::remove as UID.remove;

// === Errors ===
const EVersionNotCurrent: u64 = 1;
const ENotOwnPackage: u64 = 2;
const EOwnCapNotFresh: u64 = 3;
const EAlreadyInstalled: u64 = 4;
const EInvalidProposerCap: u64 = 5;
const EInvalidDigest: u64 = 6;
const EActionPending: u64 = 7;
const ENoPendingAction: u64 = 8;
const ENotReady: u64 = 9;
const EWindowExpired: u64 = 10;
const ECapNotLocked: u64 = 11;
const ENotNewerVersion: u64 = 12;
const EReleaseToSelf: u64 = 13;

// === Constants ===
/// The package version this code runs as. Bump it in every upgrade of this
/// package, then run `migrate` so the older versions stop working.
macro fun current_version(): u64 { 1 }

macro fun delay(): u64 { 48 * 60 * 60 * 1000 }

macro fun window(): u64 { 72 * 60 * 60 * 1000 }

macro fun digest_length(): u64 { 32 }

// === Structs ===
public struct UpgradeLocks has key {
    id: UID,
    /// UpgradeCap id -> UpgradeCap.
    caps: ObjectTable<ID, UpgradeCap>,
    /// UpgradeCap id -> the id of the one `UpgradeProposerCap` that acts on it.
    /// Removed on release and burn, so the old `UpgradeProposerCap` stops working.
    proposers: Table<ID, ID>,
    /// The lock's own `UpgradeCap`, set once by `install`.
    own_cap_id: Option<ID>,
    /// The only package version allowed to change state. Moves up through
    /// `migrate`.
    version: u64,
}
// Pending actions sit in dynamic fields keyed by `PendingKey(UpgradeCap id)`,
// at most one per cap. One struct per kind, because an upgrade of this
// package can add structs but not enum variants.

/// Made once by `init` for the publisher, and used up by `install`.
public struct InstallCap has key {
    id: UID,
}

public struct UpgradeProposerCap has key, store {
    id: UID,
    upgrade_cap_id: ID,
}

public struct PendingKey(ID) has copy, drop, store;

public struct PendingUpgrade has drop, store {
    digest: vector<u8>,
    ready_ms: u64,
}

public struct PendingRelease has drop, store {
    to: address,
    ready_ms: u64,
}

public struct PendingBurn has drop, store {
    ready_ms: u64,
}

// === Events ===
public struct LockInstalledEvent has copy, drop {
    lock_id: ID,
    own_cap_id: ID,
    proposer_cap_id: ID,
}

public struct CapLockedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
    version: u64,
    policy: u8,
    proposer_cap_id: ID,
}

public struct CapReceivedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
    version: u64,
    policy: u8,
    proposer_cap_id: ID,
}

public struct UpgradeProposedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
    digest: vector<u8>,
    ready_ms: u64,
}

public struct ReleaseProposedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
    to: address,
    ready_ms: u64,
}

public struct BurnProposedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
    ready_ms: u64,
}

public struct ProposalCancelledEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
}

public struct UpgradeAuthorizedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    digest: vector<u8>,
}

public struct UpgradeCommittedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
    version: u64,
}

public struct CapReleasedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    to: address,
}

public struct CapBurnedEvent has copy, drop {
    lock_id: ID,
    upgrade_cap_id: ID,
    package: ID,
}

public struct LockMigratedEvent has copy, drop {
    lock_id: ID,
    from_version: u64,
    to_version: u64,
}

// The publisher is the multisig that will hold the `UpgradeProposerCap`s, so no
// deployer key ever holds the lock's own cap.
fun init(ctx: &mut TxContext) {
    transfer::share_object(UpgradeLocks {
        id: object::new(ctx),
        caps: object_table::new(ctx),
        proposers: table::new(ctx),
        own_cap_id: option::none(),
        version: current_version!(),
    });
    transfer::transfer(InstallCap { id: object::new(ctx) }, ctx.sender());
}

// === Public View Functions ===
// None of these check the lock's version, so monitors and packages that link
// an older version of this one can always read them.

/// How long a proposal waits before anyone can run it.
public fun delay_ms(): u64 { delay!() }

/// How long a matured proposal stays runnable.
public fun window_ms(): u64 { window!() }

public fun version(self: &UpgradeLocks): u64 { self.version }

public fun own_cap_id(self: &UpgradeLocks): Option<ID> { self.own_cap_id }

public fun is_locked(self: &UpgradeLocks, upgrade_cap_id: ID): bool {
    self.caps.contains(upgrade_cap_id)
}

/// The newest package the locked cap has upgraded to.
public fun cap_package(self: &UpgradeLocks, upgrade_cap_id: ID): ID {
    self.locked_cap(upgrade_cap_id).upgrade_package()
}

/// The locked cap's current version. Packages that check a version number
/// against the newest code on chain read it here.
public fun cap_version(self: &UpgradeLocks, upgrade_cap_id: ID): u64 {
    self.locked_cap(upgrade_cap_id).version()
}

public fun cap_policy(self: &UpgradeLocks, upgrade_cap_id: ID): u8 {
    self.locked_cap(upgrade_cap_id).upgrade_policy()
}

/// The original id of the locked cap's package, which never changes across
/// upgrades. Lets another package check on chain which locked cap controls
/// which package. Unit tests can't call it, because its native needs a
/// package published on chain.
public fun cap_original_package(self: &UpgradeLocks, upgrade_cap_id: ID): ID {
    self.locked_cap(upgrade_cap_id).original_package_id()
}

/// The id of the one `UpgradeProposerCap` that acts on the locked cap.
public fun proposer_cap_id(self: &UpgradeLocks, upgrade_cap_id: ID): ID {
    assert!(self.proposers.contains(upgrade_cap_id), ECapNotLocked);
    *self.proposers.borrow(upgrade_cap_id)
}

/// The `UpgradeCap` an `UpgradeProposerCap` acts on.
public fun upgrade_cap_id(proposer_cap: &UpgradeProposerCap): ID { proposer_cap.upgrade_cap_id }

public fun has_pending(self: &UpgradeLocks, upgrade_cap_id: ID): bool {
    self.id.exists(PendingKey(upgrade_cap_id))
}

/// The pending upgrade's digest and ready time.
public fun pending_upgrade(self: &UpgradeLocks, upgrade_cap_id: ID): (vector<u8>, u64) {
    let key = PendingKey(upgrade_cap_id);
    assert!(self.id.exists_with_type<PendingKey, PendingUpgrade>(key), ENoPendingAction);
    let pending: &PendingUpgrade = self.id.borrow(key);
    (pending.digest, pending.ready_ms)
}

/// The pending release's recipient and ready time.
public fun pending_release(self: &UpgradeLocks, upgrade_cap_id: ID): (address, u64) {
    let key = PendingKey(upgrade_cap_id);
    assert!(self.id.exists_with_type<PendingKey, PendingRelease>(key), ENoPendingAction);
    let pending: &PendingRelease = self.id.borrow(key);
    (pending.to, pending.ready_ms)
}

/// The pending burn's ready time.
public fun pending_burn(self: &UpgradeLocks, upgrade_cap_id: ID): u64 {
    let key = PendingKey(upgrade_cap_id);
    assert!(self.id.exists_with_type<PendingKey, PendingBurn>(key), ENoPendingAction);
    let pending: &PendingBurn = self.id.borrow(key);
    pending.ready_ms
}

// === Public Functions ===
/// Locks the lock's own `UpgradeCap`, fresh from the publish, and returns its
/// `UpgradeProposerCap`. Runs once.
public fun install(
    self: &mut UpgradeLocks,
    install_cap: InstallCap,
    own_cap: UpgradeCap,
    ctx: &mut TxContext,
): UpgradeProposerCap {
    self.assert_current_version();
    assert!(self.own_cap_id.is_none(), EAlreadyInstalled);
    // An upgrade moves the cap to a new package id, so check the version first:
    // an upgraded own cap would otherwise fail the package check instead.
    assert!(own_cap.version() == 1, EOwnCapNotFresh);
    assert!(own_cap.upgrade_package() == own_package_id(), ENotOwnPackage);
    let InstallCap { id } = install_cap;
    id.delete();

    let own_cap_id = object::id(&own_cap);
    self.own_cap_id = option::some(own_cap_id);
    let proposer_cap = self.add_cap(own_cap, ctx);
    event::emit(LockInstalledEvent {
        lock_id: object::id(self),
        own_cap_id,
        proposer_cap_id: object::id(&proposer_cap),
    });
    self.emit_cap_locked(own_cap_id, object::id(&proposer_cap));

    proposer_cap
}

/// Locks another `UpgradeCap` and returns its `UpgradeProposerCap`.
public fun lock(
    self: &mut UpgradeLocks,
    own_proposer_cap: &UpgradeProposerCap,
    cap: UpgradeCap,
    ctx: &mut TxContext,
): UpgradeProposerCap {
    self.assert_current_version();
    self.assert_own_proposer(own_proposer_cap);
    let upgrade_cap_id = object::id(&cap);
    let proposer_cap = self.add_cap(cap, ctx);
    self.emit_cap_locked(upgrade_cap_id, object::id(&proposer_cap));

    proposer_cap
}

/// Takes in an `UpgradeCap` another lock released to this lock's object
/// address, and returns its new `UpgradeProposerCap` to the caller. Anyone can send
/// an `UpgradeCap` here, so only the lock's own `UpgradeProposerCap` can take one in.
public fun receive(
    self: &mut UpgradeLocks,
    own_proposer_cap: &UpgradeProposerCap,
    cap: Receiving<UpgradeCap>,
    ctx: &mut TxContext,
): UpgradeProposerCap {
    self.assert_current_version();
    self.assert_own_proposer(own_proposer_cap);
    let cap = transfer::public_receive(&mut self.id, cap);
    let upgrade_cap_id = object::id(&cap);
    let package = cap.upgrade_package();
    let version = cap.version();
    let policy = cap.upgrade_policy();
    let proposer_cap = self.add_cap(cap, ctx);
    event::emit(CapReceivedEvent {
        lock_id: object::id(self),
        upgrade_cap_id,
        package,
        version,
        policy,
        proposer_cap_id: object::id(&proposer_cap),
    });

    proposer_cap
}

/// Proposes an upgrade to exactly `digest`, under the cap's own policy.
/// Replaces a lapsed proposal, but aborts while another is pending.
public fun propose_upgrade(
    self: &mut UpgradeLocks,
    proposer_cap: &UpgradeProposerCap,
    digest: vector<u8>,
    clock: &Clock,
) {
    self.assert_current_version();
    self.assert_proposer(proposer_cap);
    assert!(digest.length() == digest_length!(), EInvalidDigest);
    let upgrade_cap_id = proposer_cap.upgrade_cap_id;
    self.clear_lapsed(upgrade_cap_id, clock);
    let ready_ms = clock.timestamp_ms() + delay!();
    self.id.add(PendingKey(upgrade_cap_id), PendingUpgrade { digest, ready_ms });
    event::emit(UpgradeProposedEvent {
        lock_id: object::id(self),
        upgrade_cap_id,
        package: self.cap_package(upgrade_cap_id),
        digest,
        ready_ms,
    });
}

/// Proposes moving the cap to `to`, which can be any address. To hand it to
/// another lock, use that lock's object address, and that lock takes it in with
/// `receive`. An account address takes the cap out of the timelock. The lock
/// can't tell which `to` is, so reviewers check it during the 48h.
public fun propose_release(
    self: &mut UpgradeLocks,
    proposer_cap: &UpgradeProposerCap,
    to: address,
    clock: &Clock,
) {
    self.assert_current_version();
    self.assert_proposer(proposer_cap);
    // The cap would land back here with its `UpgradeProposerCap` already dead, and
    // only the lock's own `UpgradeProposerCap` can take it in, which for the lock's
    // own cap is the one just killed.
    assert!(to != object::id(self).to_address(), EReleaseToSelf);
    let upgrade_cap_id = proposer_cap.upgrade_cap_id;
    self.clear_lapsed(upgrade_cap_id, clock);
    let ready_ms = clock.timestamp_ms() + delay!();
    self.id.add(PendingKey(upgrade_cap_id), PendingRelease { to, ready_ms });
    event::emit(ReleaseProposedEvent {
        lock_id: object::id(self),
        upgrade_cap_id,
        package: self.cap_package(upgrade_cap_id),
        to,
        ready_ms,
    });
}

/// Proposes making the cap's package immutable.
public fun propose_burn(self: &mut UpgradeLocks, proposer_cap: &UpgradeProposerCap, clock: &Clock) {
    self.assert_current_version();
    self.assert_proposer(proposer_cap);
    let upgrade_cap_id = proposer_cap.upgrade_cap_id;
    self.clear_lapsed(upgrade_cap_id, clock);
    let ready_ms = clock.timestamp_ms() + delay!();
    self.id.add(PendingKey(upgrade_cap_id), PendingBurn { ready_ms });
    event::emit(BurnProposedEvent {
        lock_id: object::id(self),
        upgrade_cap_id,
        package: self.cap_package(upgrade_cap_id),
        ready_ms,
    });
}

/// Cancels the cap's pending action, matured or not.
public fun cancel(self: &mut UpgradeLocks, proposer_cap: &UpgradeProposerCap) {
    self.assert_current_version();
    self.assert_proposer(proposer_cap);
    let upgrade_cap_id = proposer_cap.upgrade_cap_id;
    assert!(self.has_pending(upgrade_cap_id), ENoPendingAction);
    self.remove_pending(upgrade_cap_id);
    event::emit(ProposalCancelledEvent { lock_id: object::id(self), upgrade_cap_id });
}

/// Anyone, once the upgrade has matured. Returns the ticket for exactly the
/// proposed digest. The same transaction runs the upgrade and then `commit`.
/// Sui runs `init` in each module the upgrade adds as this transaction's
/// sender, who can be anyone, so such an `init` must not trust `ctx.sender()`.
public fun authorize(self: &mut UpgradeLocks, upgrade_cap_id: ID, clock: &Clock): UpgradeTicket {
    self.assert_current_version();
    let key = PendingKey(upgrade_cap_id);
    assert!(self.id.exists_with_type<PendingKey, PendingUpgrade>(key), ENoPendingAction);
    let PendingUpgrade { digest, ready_ms } = self.id.remove(key);
    assert_runnable(ready_ms, clock);
    event::emit(UpgradeAuthorizedEvent { lock_id: object::id(self), upgrade_cap_id, digest });

    let cap = self.caps.borrow_mut(upgrade_cap_id);
    let policy = cap.upgrade_policy();
    cap.authorize_upgrade(policy, digest)
}

/// Anyone, with the receipt from the upgrade `authorize` started.
public fun commit(self: &mut UpgradeLocks, receipt: UpgradeReceipt) {
    self.assert_current_version();
    let upgrade_cap_id = receipt.receipt_cap();
    assert!(self.caps.contains(upgrade_cap_id), ECapNotLocked);
    let cap = self.caps.borrow_mut(upgrade_cap_id);
    cap.commit_upgrade(receipt);
    let package = cap.upgrade_package();
    let version = cap.version();
    event::emit(UpgradeCommittedEvent {
        lock_id: object::id(self),
        upgrade_cap_id,
        package,
        version,
    });
}

/// Anyone, once the release has matured. Sends the cap to the proposed
/// address, and its `UpgradeProposerCap` stops working here.
public fun release(self: &mut UpgradeLocks, upgrade_cap_id: ID, clock: &Clock) {
    self.assert_current_version();
    let key = PendingKey(upgrade_cap_id);
    assert!(self.id.exists_with_type<PendingKey, PendingRelease>(key), ENoPendingAction);
    let PendingRelease { to, ready_ms } = self.id.remove(key);
    assert_runnable(ready_ms, clock);

    self.proposers.remove(upgrade_cap_id);
    let cap = self.caps.remove(upgrade_cap_id);
    event::emit(CapReleasedEvent { lock_id: object::id(self), upgrade_cap_id, to });
    transfer::public_transfer(cap, to);
}

/// Anyone, once the burn has matured. Makes the cap's package immutable.
/// Burning the lock's own cap also ends `lock`, `receive` and `migrate`.
public fun burn(self: &mut UpgradeLocks, upgrade_cap_id: ID, clock: &Clock) {
    self.assert_current_version();
    let key = PendingKey(upgrade_cap_id);
    assert!(self.id.exists_with_type<PendingKey, PendingBurn>(key), ENoPendingAction);
    let PendingBurn { ready_ms } = self.id.remove(key);
    assert_runnable(ready_ms, clock);

    self.proposers.remove(upgrade_cap_id);
    let cap = self.caps.remove(upgrade_cap_id);
    let package = cap.upgrade_package();
    event::emit(CapBurnedEvent { lock_id: object::id(self), upgrade_cap_id, package });
    package::make_immutable(cap);
}

/// Switches the lock to this package version, after an upgrade of the lock
/// itself. Only the lock's own `UpgradeProposerCap`, and only upward, so a broken
/// new version can't be switched on by anyone right after its upgrade.
public fun migrate(self: &mut UpgradeLocks, own_proposer_cap: &UpgradeProposerCap) {
    self.assert_own_proposer(own_proposer_cap);
    let from_version = self.version;
    assert!(from_version < current_version!(), ENotNewerVersion);
    self.version = current_version!();
    event::emit(LockMigratedEvent {
        lock_id: object::id(self),
        from_version,
        to_version: current_version!(),
    });
}

// === Private Functions ===
fun assert_current_version(self: &UpgradeLocks) {
    assert!(self.version == current_version!(), EVersionNotCurrent);
}

fun assert_own_proposer(self: &UpgradeLocks, proposer_cap: &UpgradeProposerCap) {
    self.assert_proposer(proposer_cap);
    assert!(self.own_cap_id == option::some(proposer_cap.upgrade_cap_id), EInvalidProposerCap);
}

fun assert_proposer(self: &UpgradeLocks, proposer_cap: &UpgradeProposerCap) {
    let upgrade_cap_id = proposer_cap.upgrade_cap_id;
    assert!(self.proposers.contains(upgrade_cap_id), EInvalidProposerCap);
    assert!(
        *self.proposers.borrow(upgrade_cap_id) == object::id(proposer_cap),
        EInvalidProposerCap,
    );
}

/// This package's original id, read at run time. `@upgrade_lock` can't be
/// used here: a package's address literal for itself stays 0x0 after publish.
fun own_package_id(): ID {
    object::id_from_address(type_name::original_id<UpgradeLocks>())
}

fun add_cap(self: &mut UpgradeLocks, cap: UpgradeCap, ctx: &mut TxContext): UpgradeProposerCap {
    let upgrade_cap_id = object::id(&cap);
    let proposer_cap = UpgradeProposerCap { id: object::new(ctx), upgrade_cap_id };
    self.proposers.add(upgrade_cap_id, object::id(&proposer_cap));
    self.caps.add(upgrade_cap_id, cap);
    proposer_cap
}

fun emit_cap_locked(self: &UpgradeLocks, upgrade_cap_id: ID, proposer_cap_id: ID) {
    let cap = self.locked_cap(upgrade_cap_id);
    event::emit(CapLockedEvent {
        lock_id: object::id(self),
        upgrade_cap_id,
        package: cap.upgrade_package(),
        version: cap.version(),
        policy: cap.upgrade_policy(),
        proposer_cap_id,
    });
}

fun locked_cap(self: &UpgradeLocks, upgrade_cap_id: ID): &UpgradeCap {
    assert!(self.caps.contains(upgrade_cap_id), ECapNotLocked);
    self.caps.borrow(upgrade_cap_id)
}

/// Clears a proposal whose window has passed. Aborts while one is still live.
fun clear_lapsed(self: &mut UpgradeLocks, upgrade_cap_id: ID, clock: &Clock) {
    if (!self.has_pending(upgrade_cap_id)) return;
    let key = PendingKey(upgrade_cap_id);
    let ready_ms = if (self.id.exists_with_type<PendingKey, PendingUpgrade>(key)) {
        let pending: &PendingUpgrade = self.id.borrow(key);
        pending.ready_ms
    } else if (self.id.exists_with_type<PendingKey, PendingRelease>(key)) {
        let pending: &PendingRelease = self.id.borrow(key);
        pending.ready_ms
    } else {
        let pending: &PendingBurn = self.id.borrow(key);
        pending.ready_ms
    };
    assert!(clock.timestamp_ms() >= ready_ms + window!(), EActionPending);
    self.remove_pending(upgrade_cap_id);
}

fun remove_pending(self: &mut UpgradeLocks, upgrade_cap_id: ID) {
    let key = PendingKey(upgrade_cap_id);
    if (self.id.exists_with_type<PendingKey, PendingUpgrade>(key)) {
        let _: PendingUpgrade = self.id.remove(key);
    } else if (self.id.exists_with_type<PendingKey, PendingRelease>(key)) {
        let _: PendingRelease = self.id.remove(key);
    } else {
        let _: PendingBurn = self.id.remove(key);
    }
}

fun assert_runnable(ready_ms: u64, clock: &Clock) {
    let now = clock.timestamp_ms();
    assert!(now >= ready_ms, ENotReady);
    assert!(now < ready_ms + window!(), EWindowExpired);
}

// === Test Functions ===
#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}

/// Stands in for a newer package having migrated the lock, which a unit test
/// can't publish.
#[test_only]
public fun set_version_for_testing(self: &mut UpgradeLocks, version: u64) {
    self.version = version;
}
