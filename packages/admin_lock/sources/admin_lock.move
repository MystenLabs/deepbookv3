// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Holds DeepBook's admin caps and exposes a fixed set of typed actions on
/// them. Actions that can't hurt users run at once. Every other action is
/// proposed with its exact arguments and runs only after a public 48h delay,
/// within a 72h window, when anyone can run it.
///
/// This module owns the shared state: the caps, the three `AdminProposerCap`
/// roles, proposals and their timing, the per-setting counters that void
/// stale proposals, the lock's own copy of the pause cap lists, the 6h path
/// for undoing a false-alarm pause, and the version gate. The `spot`, `margin`
/// and `vault` modules hold the typed actions.
module admin_lock::admin_lock;

use deepbook::registry::{Registry, DeepbookAdminCap, DeepbookCorePauseCap};
use deepbook_margin::{
    margin_pool::{MarginPool, SupplierCap},
    margin_registry::{MarginRegistry, MarginAdminCap, MarginPauseCap, MaintainerCap, MarginPoolCap}
};
use margin_liquidation::liquidation_vault::LiquidationAdminCap;
use std::{string::String, type_name::{Self, TypeName}};
use sui::{
    clock::Clock,
    dynamic_field as df,
    dynamic_object_field as dof,
    event,
    table::{Self, Table},
    vec_set::{Self, VecSet}
};
use upgrade_lock::upgrade_lock::{UpgradeLocks, UpgradeProposerCap};

use fun df::add as UID.add;
use fun df::borrow as UID.borrow;
use fun df::exists_with_type as UID.exists_with_type;
use fun df::remove as UID.remove;

// === Errors ===
const EVersionNotCurrent: u64 = 1;
const ENotInstalled: u64 = 2;
const EAlreadyInstalled: u64 = 3;
const EInvalidProposerCap: u64 = 4;
const EWrongUpgradeLocks: u64 = 5;
const ENotOwnPackage: u64 = 6;
const EOwnCapNotFresh: u64 = 7;
const EIncompatiblePolicy: u64 = 8;
const EWrongCapPackage: u64 = 9;
const EVersionsMismatch: u64 = 10;
const EPauseCapsMismatch: u64 = 11;
const EMaintainersMismatch: u64 = 12;
const EWrongMarginPoolCap: u64 = 13;
const EMissingMarginPoolCap: u64 = 14;
const ENoProposal: u64 = 15;
const ENotYourProposal: u64 = 16;
const ESettingChanged: u64 = 17;
const ENotReady: u64 = 18;
const EWindowExpired: u64 = 19;
const EInvalidPauseCap: u64 = 20;
const ENotNewerVersion: u64 = 21;
const ELockNewerThanCode: u64 = 22;
const EPoolNotSeeded: u64 = 23;
const ENoPauseCaps: u64 = 24;

// === Constants ===
/// The package version this code runs as. Bump it in every upgrade of this
/// package, then run `migrate` so the older versions stop working.
macro fun current_version(): u64 { 1 }

macro fun delay(): u64 { 48 * 60 * 60 * 1000 }

macro fun fast_delay(): u64 { 6 * 60 * 60 * 1000 }

macro fun window(): u64 { 72 * 60 * 60 * 1000 }

// Roles. One `AdminProposerCap` per admin cap.
public(package) macro fun spot_role(): u8 { 0 }

public(package) macro fun margin_role(): u8 { 1 }

public(package) macro fun vault_role(): u8 { 2 }

// Packages with a version gate the lock turns versions on for.
public(package) macro fun core_package(): u8 { 0 }

public(package) macro fun margin_package(): u8 { 1 }

// === Structs ===
public struct AdminLock has key {
    id: UID,
    /// The only package version allowed to change state. Moves up through
    /// `migrate`.
    version: u64,
    installed: bool,
    /// The `UpgradeLocks` object that holds this package's and DeepBook's caps.
    upgrade_locks_id: ID,
    own_upgrade_cap_id: ID,
    core_upgrade_cap_id: ID,
    margin_upgrade_cap_id: ID,
    /// The one `AdminProposerCap` id per role, indexed by role.
    proposer_cap_ids: vector<ID>,
    next_proposal_id: u64,
    /// One counter per setting. Every change the lock makes to a setting bumps
    /// it, and a proposal can only run if the counters it recorded are unchanged.
    counters: Table<CounterKey, u64>,
    /// The lock's own copy of each registry's pause caps. Drops read it,
    /// because margin's list can't be read during a margin pause.
    core_pause_caps: VecSet<ID>,
    margin_pause_caps: VecSet<ID>,
    /// When a pause cap was last revoked. The 6h path stays closed for 48h after.
    last_revoke_ms: u64,
    /// 6h path state for core and margin, indexed by package.
    fast_paths: vector<FastPath>,
    /// The `MaintainerCap`s held here that margin still accepts.
    active_maintainers: VecSet<ID>,
}
// Caps sit in dynamic object fields under the keys below, and proposals in
// dynamic fields under `ProposalKey`. One struct per action type, because an
// upgrade of this package can add structs but not enum variants.

/// Whether a version can be turned back on in 6h. Only the newest version the
/// lock turned on qualifies, only while its package's `UpgradeCap` is still in
/// the upgrade lock at `cap_version`, and only while no pause cap holder has
/// closed it.
public struct FastPath has copy, drop, store {
    newest: u64,
    cap_version: u64,
    closed: bool,
}

/// Made once by `init` for the publisher, and used up by `finish_install`.
public struct InstallCap has key {
    id: UID,
}

public struct AdminProposerCap has key, store {
    id: UID,
    role: u8,
}

/// A setting, named by its kind and the objects, number or type it belongs to.
public struct CounterKey has copy, drop, store {
    kind: u8,
    object_id: ID,
    other_id: ID,
    number: u64,
    type_name: Option<TypeName>,
}

public struct Snapshot has copy, drop, store {
    key: CounterKey,
    value: u64,
}

public struct ProposalKey(u64) has copy, drop, store;

public struct Proposal<Action: copy + drop + store> has drop, store {
    role: u8,
    proposer_cap_id: ID,
    proposed_ms: u64,
    /// When it can run, as worked out at the proposal: 48h after it, or
    /// sooner for a re-enable on the 6h path. A re-enable's execute works the
    /// time out again and can push it later.
    ready_ms: u64,
    snapshots: vector<Snapshot>,
    action: Action,
}

public struct DeepbookAdminKey() has copy, drop, store;

public struct MarginAdminKey() has copy, drop, store;

public struct LiquidationAdminKey() has copy, drop, store;

public struct MarginPoolCapKey(ID) has copy, drop, store;

public struct MaintainerCapKey(ID) has copy, drop, store;

public struct SeedKey(ID) has copy, drop, store;

// === Events ===
public struct LockInstalledEvent has copy, drop {
    lock_id: ID,
    proposer_cap_ids: vector<ID>,
    core_newest_version: u64,
    margin_newest_version: u64,
}

public struct ProposedEvent<Action: copy + drop> has copy, drop {
    lock_id: ID,
    proposal_id: u64,
    role: u8,
    proposed_ms: u64,
    ready_ms: u64,
    action: Action,
}

public struct ExecutedEvent has copy, drop {
    lock_id: ID,
    proposal_id: u64,
}

public struct CancelledEvent has copy, drop {
    lock_id: ID,
    proposal_id: u64,
}

/// An instant action ran. `action` names it, and `object_id` is the object
/// it changed, when there is one.
public struct InstantActionEvent has copy, drop {
    lock_id: ID,
    role: u8,
    action: String,
    object_id: Option<ID>,
}

/// The lock minted a pause cap. `package` is 0 for core and 1 for margin.
public struct PauseCapMintedEvent has copy, drop {
    lock_id: ID,
    package: u8,
    pause_cap_id: ID,
    recipient: address,
}

public struct EnablesDroppedEvent has copy, drop {
    lock_id: ID,
    package: u8,
    version: u64,
    fast_path_closed: bool,
}

public struct LockMigratedEvent has copy, drop {
    lock_id: ID,
    from_version: u64,
    to_version: u64,
}

// The publisher is the multisig that will hold the `AdminProposerCap`s.
fun init(ctx: &mut TxContext) {
    transfer::share_object(AdminLock {
        id: object::new(ctx),
        version: current_version!(),
        installed: false,
        upgrade_locks_id: object::id_from_address(@0x0),
        own_upgrade_cap_id: object::id_from_address(@0x0),
        core_upgrade_cap_id: object::id_from_address(@0x0),
        margin_upgrade_cap_id: object::id_from_address(@0x0),
        proposer_cap_ids: vector[],
        next_proposal_id: 0,
        counters: table::new(ctx),
        core_pause_caps: vec_set::empty(),
        margin_pause_caps: vec_set::empty(),
        last_revoke_ms: 0,
        fast_paths: vector[],
        active_maintainers: vec_set::empty(),
    });
    transfer::transfer(InstallCap { id: object::new(ctx) }, ctx.sender());
}

// === Public View Functions ===
// None of these check the lock's version, so monitors and tooling can always
// read the lock.

public fun delay_ms(): u64 { delay!() }

public fun fast_delay_ms(): u64 { fast_delay!() }

public fun window_ms(): u64 { window!() }

public fun version(self: &AdminLock): u64 { self.version }

public fun installed(self: &AdminLock): bool { self.installed }

public fun upgrade_locks_id(self: &AdminLock): ID { self.upgrade_locks_id }

/// The `UpgradeCap` ids of this package, core and margin.
public fun upgrade_cap_ids(self: &AdminLock): (ID, ID, ID) {
    (self.own_upgrade_cap_id, self.core_upgrade_cap_id, self.margin_upgrade_cap_id)
}

/// The `AdminProposerCap` ids for the spot, margin and vault roles.
public fun proposer_cap_ids(self: &AdminLock): vector<ID> { self.proposer_cap_ids }

/// An `AdminProposerCap`'s role: 0 spot, 1 margin, 2 vault.
public fun role(proposer_cap: &AdminProposerCap): u8 { proposer_cap.role }

public fun core_pause_caps(self: &AdminLock): VecSet<ID> { self.core_pause_caps }

public fun margin_pause_caps(self: &AdminLock): VecSet<ID> { self.margin_pause_caps }

public fun last_revoke_ms(self: &AdminLock): u64 { self.last_revoke_ms }

/// The 6h path for `package` (0 core, 1 margin): the newest version the lock
/// turned on, the `UpgradeCap` version when it did, and whether it's closed.
public fun fast_path(self: &AdminLock, package: u8): (u64, u64, bool) {
    let fast_path = self.fast_paths[package as u64];
    (fast_path.newest, fast_path.cap_version, fast_path.closed)
}

public fun active_maintainers(self: &AdminLock): VecSet<ID> { self.active_maintainers }

public fun has_margin_pool_cap(self: &AdminLock, margin_pool_id: ID): bool {
    dof::exists(&self.id, MarginPoolCapKey(margin_pool_id))
}

/// Whether the lock holds a permanent seed supply in `margin_pool_id`.
public fun is_seeded(self: &AdminLock, margin_pool_id: ID): bool {
    dof::exists(&self.id, SeedKey(margin_pool_id))
}

public fun next_proposal_id(self: &AdminLock): u64 { self.next_proposal_id }

public fun has_proposal<Action: copy + drop + store>(self: &AdminLock, proposal_id: u64): bool {
    self.id.exists_with_type<ProposalKey, Proposal<Action>>(ProposalKey(proposal_id))
}

/// Whether every setting a pending proposal recorded is still unchanged, so
/// it can run once it's ready. Monitors read it to spot a voided proposal.
public fun proposal_settings_unchanged<Action: copy + drop + store>(
    self: &AdminLock,
    proposal_id: u64,
): bool {
    let key = ProposalKey(proposal_id);
    assert!(self.id.exists_with_type<ProposalKey, Proposal<Action>>(key), ENoProposal);
    let proposal: &Proposal<Action> = self.id.borrow(key);
    proposal.snapshots.all!(|snapshot| self.counter(snapshot.key) == snapshot.value)
}

/// A pending proposal's role, proposer, proposal time, earliest ready time
/// and action.
public fun proposal<Action: copy + drop + store>(
    self: &AdminLock,
    proposal_id: u64,
): (u8, ID, u64, u64, Action) {
    let key = ProposalKey(proposal_id);
    assert!(self.id.exists_with_type<ProposalKey, Proposal<Action>>(key), ENoProposal);
    let proposal: &Proposal<Action> = self.id.borrow(key);
    (
        proposal.role,
        proposal.proposer_cap_id,
        proposal.proposed_ms,
        proposal.ready_ms,
        proposal.action,
    )
}

// === Public Functions ===
/// Takes in the admin caps and checks the live registries against the
/// install plan. Returns the spot, margin and vault `AdminProposerCap`s. The same
/// transaction deposits every `MarginPoolCap` and `MaintainerCap`, then calls
/// `finish_install`.
public fun install(
    self: &mut AdminLock,
    install_cap: &InstallCap,
    upgrade_locks: &UpgradeLocks,
    own_upgrade_cap_id: ID,
    core_upgrade_cap_id: ID,
    margin_upgrade_cap_id: ID,
    vault_upgrade_cap_id: ID,
    core_registry: &Registry,
    margin_registry: &MarginRegistry,
    expected_core_versions: vector<u64>,
    expected_margin_versions: vector<u64>,
    expected_core_pause_caps: vector<ID>,
    expected_margin_pause_caps: vector<ID>,
    deepbook_admin_cap: DeepbookAdminCap,
    margin_admin_cap: MarginAdminCap,
    liquidation_admin_cap: LiquidationAdminCap,
    ctx: &mut TxContext,
): (AdminProposerCap, AdminProposerCap, AdminProposerCap) {
    // Checks on chain that each `UpgradeCap` controls the package it's named
    // for. Its native needs packages published on chain, so unit tests call
    // `install_unchecked`.
    assert!(
        upgrade_locks.cap_original_package(core_upgrade_cap_id) == original_package<Registry>(),
        EWrongCapPackage,
    );
    assert!(
        upgrade_locks.cap_original_package(margin_upgrade_cap_id)
            == original_package<MarginRegistry>(),
        EWrongCapPackage,
    );
    assert!(
        upgrade_locks.cap_original_package(vault_upgrade_cap_id)
            == original_package<LiquidationAdminCap>(),
        EWrongCapPackage,
    );
    self.install_unchecked(
        install_cap,
        upgrade_locks,
        own_upgrade_cap_id,
        core_upgrade_cap_id,
        margin_upgrade_cap_id,
        vault_upgrade_cap_id,
        core_registry,
        margin_registry,
        expected_core_versions,
        expected_margin_versions,
        expected_core_pause_caps,
        expected_margin_pause_caps,
        deepbook_admin_cap,
        margin_admin_cap,
        liquidation_admin_cap,
        ctx,
    )
}

public fun deposit_margin_pool_cap<Asset>(
    self: &mut AdminLock,
    _install_cap: &InstallCap,
    margin_pool_cap: MarginPoolCap,
    margin_pool: &MarginPool<Asset>,
) {
    assert!(margin_pool_cap.margin_pool_id() == margin_pool.id(), EWrongMarginPoolCap);
    dof::add(&mut self.id, MarginPoolCapKey(margin_pool.id()), margin_pool_cap);
}

public fun deposit_maintainer_cap(
    self: &mut AdminLock,
    _install_cap: &InstallCap,
    maintainer_cap: MaintainerCap,
) {
    self.add_maintainer_cap(maintainer_cap);
}

/// Checks the lock holds every `MaintainerCap` margin accepts, and the
/// `MarginPoolCap` and a seed of every margin pool margin has registered, then
/// uses up the `InstallCap`. Nothing else in the lock works until this runs.
/// The caller lists the margin pools, because the lock can't list its own
/// fields.
public fun finish_install(
    self: &mut AdminLock,
    install_cap: InstallCap,
    margin_registry: &MarginRegistry,
    margin_pool_ids: vector<ID>,
) {
    assert!(self.fast_paths.length() == 2, ENotInstalled);
    let allowed = margin_registry.allowed_maintainers();
    assert!(
        allowed.length() == self.active_maintainers.length()
            && self.active_maintainers.keys().all!(|id| allowed.contains(id)),
        EMaintainersMismatch,
    );
    // Each margin pool has exactly one `MarginPoolCap`, which can't be revoked.
    // `from_keys` rejects a repeated id.
    let margin_pool_ids = vec_set::from_keys(margin_pool_ids);
    assert!(margin_pool_ids.length() == margin_registry.margin_pool_count(), EMissingMarginPoolCap);
    margin_pool_ids.keys().do_ref!(|margin_pool_id| {
        assert!(self.has_margin_pool_cap(*margin_pool_id), EMissingMarginPoolCap);
        assert!(self.is_seeded(*margin_pool_id), EPoolNotSeeded);
    });
    let InstallCap { id } = install_cap;
    id.delete();
    self.installed = true;
}

/// Cancels a pending proposal. Only the `AdminProposerCap` that made it.
public fun cancel<Action: copy + drop + store>(
    self: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    proposal_id: u64,
) {
    self.assert_active();
    let key = ProposalKey(proposal_id);
    assert!(self.id.exists_with_type<ProposalKey, Proposal<Action>>(key), ENoProposal);
    let proposal: Proposal<Action> = self.id.remove(key);
    assert!(proposal.proposer_cap_id == object::id(proposer_cap), ENotYourProposal);
    event::emit(CancelledEvent { lock_id: object::id(self), proposal_id });
}

/// A core pause cap holder voids every pending enable of `version` and, if
/// it's the newest version the lock turned on, closes its 6h path until a
/// newer version is turned on. Works during a pause and between an upgrade of
/// this package and its `migrate`.
public fun drop_pending_core_enables(
    self: &mut AdminLock,
    pause_cap: &DeepbookCorePauseCap,
    version: u64,
) {
    assert!(self.core_pause_caps.contains(&object::id(pause_cap)), EInvalidPauseCap);
    self.drop_pending_enables(core_package!(), version);
}

/// The margin twin of `drop_pending_core_enables`.
public fun drop_pending_margin_enables(
    self: &mut AdminLock,
    pause_cap: &MarginPauseCap,
    version: u64,
) {
    assert!(self.margin_pause_caps.contains(&object::id(pause_cap)), EInvalidPauseCap);
    self.drop_pending_enables(margin_package!(), version);
}

/// Switches the lock to this package version after an upgrade of the lock.
/// Only the `UpgradeProposerCap` for this package's own `UpgradeCap`, and
/// only upward.
public fun migrate(
    self: &mut AdminLock,
    upgrade_locks: &UpgradeLocks,
    own_proposer_cap: &UpgradeProposerCap,
) {
    assert!(self.installed, ENotInstalled);
    assert!(object::id(upgrade_locks) == self.upgrade_locks_id, EWrongUpgradeLocks);
    assert!(own_proposer_cap.upgrade_cap_id() == self.own_upgrade_cap_id, EInvalidProposerCap);
    assert!(
        upgrade_locks.proposer_cap_id(self.own_upgrade_cap_id) == object::id(own_proposer_cap),
        EInvalidProposerCap,
    );
    let from_version = self.version;
    assert!(from_version < current_version!(), ENotNewerVersion);
    self.version = current_version!();
    event::emit(LockMigratedEvent {
        lock_id: object::id(self),
        from_version,
        to_version: current_version!(),
    });
}

// === Public-Package Functions ===

/// Aborts unless the lock is installed and this code is the lock's version.
public(package) fun assert_active(self: &AdminLock) {
    assert!(self.installed, ENotInstalled);
    assert!(self.version == current_version!(), EVersionNotCurrent);
}

/// Aborts unless the lock is active and `proposer_cap` is the current one
/// for `role`.
public(package) fun assert_proposer(self: &AdminLock, proposer_cap: &AdminProposerCap, role: u8) {
    self.assert_active();
    assert!(
        proposer_cap.role == role
            && object::id(proposer_cap) == self.proposer_cap_ids[role as u64],
        EInvalidProposerCap,
    );
}

public(package) fun assert_upgrade_locks(self: &AdminLock, upgrade_locks: &UpgradeLocks) {
    assert!(object::id(upgrade_locks) == self.upgrade_locks_id, EWrongUpgradeLocks);
}

public(package) fun deepbook_admin_cap(self: &AdminLock): &DeepbookAdminCap {
    dof::borrow(&self.id, DeepbookAdminKey())
}

public(package) fun margin_admin_cap(self: &AdminLock): &MarginAdminCap {
    dof::borrow(&self.id, MarginAdminKey())
}

public(package) fun liquidation_admin_cap(self: &AdminLock): &LiquidationAdminCap {
    dof::borrow(&self.id, LiquidationAdminKey())
}

/// After the install the lock holds every margin pool's cap.
public(package) fun margin_pool_cap(self: &AdminLock, margin_pool_id: ID): &MarginPoolCap {
    dof::borrow(&self.id, MarginPoolCapKey(margin_pool_id))
}

public(package) fun maintainer_cap(self: &AdminLock, maintainer_cap_id: ID): &MaintainerCap {
    dof::borrow(&self.id, MaintainerCapKey(maintainer_cap_id))
}

public(package) fun seed_supplier_cap(self: &AdminLock, margin_pool_id: ID): &SupplierCap {
    dof::borrow(&self.id, SeedKey(margin_pool_id))
}

public(package) fun counter_key(
    kind: u8,
    object_id: ID,
    other_id: ID,
    number: u64,
    type_name: Option<TypeName>,
): CounterKey {
    CounterKey { kind, object_id, other_id, number, type_name }
}

/// A setting that belongs to one object.
public(package) fun object_key(kind: u8, object_id: ID): CounterKey {
    counter_key(kind, object_id, no_id(), 0, option::none())
}

/// A setting that belongs to a pair of objects.
public(package) fun pair_key(kind: u8, object_id: ID, other_id: ID): CounterKey {
    counter_key(kind, object_id, other_id, 0, option::none())
}

/// A setting that belongs to a type.
public(package) fun type_key<T>(kind: u8): CounterKey {
    counter_key(kind, no_id(), no_id(), 0, option::some(type_name::with_original_ids<T>()))
}

/// A version of core (package 0) or margin (package 1). Each package has its
/// own counter per version, so a core drop never voids a margin enable.
public(package) fun version_key(package: u8, version: u64): CounterKey {
    let kind = if (package == core_package!()) 1 else 2;
    counter_key(kind, no_id(), no_id(), version, option::none())
}

/// A setting's counter. Zero until the lock first changes it.
public(package) fun counter(self: &AdminLock, key: CounterKey): u64 {
    if (self.counters.contains(key)) *self.counters.borrow(key) else 0
}

/// The ready time for turning `version` of `package` back on. On the 6h path
/// it's `min(proposed + 48h, max(proposed + 6h, last revoke + 48h))`, and
/// otherwise the normal 48h.
public(package) fun enable_ready_ms(
    self: &AdminLock,
    upgrade_locks: &UpgradeLocks,
    package: u8,
    version: u64,
    proposed_ms: u64,
): u64 {
    let normal = proposed_ms + delay!();
    if (!self.fast_path_open(upgrade_locks, package, version)) return normal;
    let fast = (proposed_ms + fast_delay!()).max(self.last_revoke_ms + delay!());
    fast.min(normal)
}

/// Aborts unless now is within `[ready_ms, proposed_ms + 48h + 72h)`.
public(package) fun assert_runnable(proposed_ms: u64, ready_ms: u64, clock: &Clock) {
    let now = clock.timestamp_ms();
    assert!(now >= ready_ms, ENotReady);
    assert!(now < proposed_ms + delay!() + window!(), EWindowExpired);
}

public(package) fun add_margin_pool_cap(self: &mut AdminLock, margin_pool_cap: MarginPoolCap) {
    let margin_pool_id = margin_pool_cap.margin_pool_id();
    dof::add(&mut self.id, MarginPoolCapKey(margin_pool_id), margin_pool_cap);
}

public(package) fun add_maintainer_cap(self: &mut AdminLock, maintainer_cap: MaintainerCap) {
    let maintainer_cap_id = object::id(&maintainer_cap);
    self.active_maintainers.insert(maintainer_cap_id);
    dof::add(&mut self.id, MaintainerCapKey(maintainer_cap_id), maintainer_cap);
}

/// A revoked `MaintainerCap` stays inside, because margin can't destroy one.
public(package) fun forget_maintainer_cap(self: &mut AdminLock, maintainer_cap_id: ID) {
    self.active_maintainers.remove(&maintainer_cap_id);
}

public(package) fun add_seed(self: &mut AdminLock, margin_pool_id: ID, supplier_cap: SupplierCap) {
    dof::add(&mut self.id, SeedKey(margin_pool_id), supplier_cap);
}

/// Records a pause cap the lock minted and emits its id and recipient, which
/// core's own mint doesn't.
public(package) fun add_core_pause_cap(self: &mut AdminLock, pause_cap_id: ID, recipient: address) {
    self.core_pause_caps.insert(pause_cap_id);
    self.emit_pause_cap_minted(core_package!(), pause_cap_id, recipient);
}

public(package) fun add_margin_pause_cap(
    self: &mut AdminLock,
    pause_cap_id: ID,
    recipient: address,
) {
    self.margin_pause_caps.insert(pause_cap_id);
    self.emit_pause_cap_minted(margin_package!(), pause_cap_id, recipient);
}

/// Records a revoke, which closes every 6h path for the next 48h. The lock's
/// list matches the registry's, whose revoke already checked the id.
public(package) fun remove_core_pause_cap(self: &mut AdminLock, pause_cap_id: ID, clock: &Clock) {
    self.core_pause_caps.remove(&pause_cap_id);
    self.last_revoke_ms = clock.timestamp_ms();
}

public(package) fun remove_margin_pause_cap(self: &mut AdminLock, pause_cap_id: ID, clock: &Clock) {
    self.margin_pause_caps.remove(&pause_cap_id);
    self.last_revoke_ms = clock.timestamp_ms();
}

/// Aborts unless `proposer_cap` is the current one for `role`, then emits the
/// instant action's event. `object_id` is the object it changes, when there is one.
public(package) fun instant(
    self: &AdminLock,
    proposer_cap: &AdminProposerCap,
    role: u8,
    action: vector<u8>,
    object_id: Option<ID>,
) {
    self.assert_proposer(proposer_cap, role);
    self.emit_instant(role, action, object_id);
}

public(package) fun emit_instant(
    self: &AdminLock,
    role: u8,
    action: vector<u8>,
    object_id: Option<ID>,
) {
    event::emit(InstantActionEvent {
        lock_id: object::id(self),
        role,
        action: action.to_string(),
        object_id,
    });
}

public(package) fun bump(self: &mut AdminLock, key: CounterKey) {
    if (self.counters.contains(key)) {
        let value = self.counters.borrow_mut(key);
        *value = *value + 1;
    } else {
        self.counters.add(key, 1);
    }
}

/// Stores a 48h proposal that records the counters of the settings it changes.
public(package) fun propose<Action: copy + drop + store>(
    self: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    role: u8,
    keys: vector<CounterKey>,
    action: Action,
    clock: &Clock,
): u64 {
    let ready_ms = clock.timestamp_ms() + delay!();
    self.propose_with_ready(proposer_cap, role, keys, action, ready_ms, clock)
}

public(package) fun propose_with_ready<Action: copy + drop + store>(
    self: &mut AdminLock,
    proposer_cap: &AdminProposerCap,
    role: u8,
    keys: vector<CounterKey>,
    action: Action,
    ready_ms: u64,
    clock: &Clock,
): u64 {
    self.assert_proposer(proposer_cap, role);
    let snapshots = keys.map!(|key| Snapshot { key, value: self.counter(key) });
    let proposal_id = self.next_proposal_id;
    self.next_proposal_id = proposal_id + 1;
    let proposed_ms = clock.timestamp_ms();
    self
        .id
        .add(
            ProposalKey(proposal_id),
            Proposal {
                role,
                proposer_cap_id: object::id(proposer_cap),
                proposed_ms,
                ready_ms,
                snapshots,
                action,
            },
        );
    event::emit(ProposedEvent {
        lock_id: object::id(self),
        proposal_id,
        role,
        proposed_ms,
        ready_ms,
        action,
    });
    proposal_id
}

/// Removes a matured 48h proposal, checks every counter it recorded and
/// returns its action. Anyone can call the execute that uses it.
public(package) fun take<Action: copy + drop + store>(
    self: &mut AdminLock,
    proposal_id: u64,
    clock: &Clock,
): Action {
    let (action, proposed_ms) = self.take_unchecked_time<Action>(proposal_id);
    assert_runnable(proposed_ms, proposed_ms + delay!(), clock);
    action
}

/// `take` without the time check, for an execute that decides its own ready
/// time (the 6h path). It returns the proposal time.
public(package) fun take_unchecked_time<Action: copy + drop + store>(
    self: &mut AdminLock,
    proposal_id: u64,
): (Action, u64) {
    self.assert_active();
    let key = ProposalKey(proposal_id);
    assert!(self.id.exists_with_type<ProposalKey, Proposal<Action>>(key), ENoProposal);
    let Proposal {
        role: _,
        proposer_cap_id: _,
        proposed_ms,
        ready_ms: _,
        snapshots,
        action,
    } = self.id.remove(key);
    snapshots.do!(|snapshot| {
        assert!(self.counter(snapshot.key) == snapshot.value, ESettingChanged);
    });
    event::emit(ExecutedEvent { lock_id: object::id(self), proposal_id });
    (action, proposed_ms)
}

/// After `version` of `package` is turned on: moves the 6h path up when it's
/// newer than any version the lock turned on, and bumps its counter.
public(package) fun record_enable(
    self: &mut AdminLock,
    upgrade_locks: &UpgradeLocks,
    package: u8,
    version: u64,
) {
    let newest = self.fast_paths[package as u64].newest;
    if (version > newest) {
        // Once the package's `UpgradeCap` is burned or released, nothing shows
        // whether its code moved, so the new version's 6h path starts closed.
        let upgrade_cap_id = self.upgrade_cap_id(package);
        let locked = upgrade_locks.is_locked(upgrade_cap_id);
        let cap_version = if (locked) upgrade_locks.cap_version(upgrade_cap_id) else 0;
        *&mut self.fast_paths[package as u64] =
            FastPath { newest: version, cap_version, closed: !locked };
    };
    self.bump(version_key(package, version));
}

/// `install` without the on-chain package check. Only `install` and unit
/// tests call it, because that check's native needs packages published on
/// chain.
public(package) fun install_unchecked(
    self: &mut AdminLock,
    _install_cap: &InstallCap,
    upgrade_locks: &UpgradeLocks,
    own_upgrade_cap_id: ID,
    core_upgrade_cap_id: ID,
    margin_upgrade_cap_id: ID,
    vault_upgrade_cap_id: ID,
    core_registry: &Registry,
    margin_registry: &MarginRegistry,
    expected_core_versions: vector<u64>,
    expected_margin_versions: vector<u64>,
    expected_core_pause_caps: vector<ID>,
    expected_margin_pause_caps: vector<ID>,
    deepbook_admin_cap: DeepbookAdminCap,
    margin_admin_cap: MarginAdminCap,
    liquidation_admin_cap: LiquidationAdminCap,
    ctx: &mut TxContext,
): (AdminProposerCap, AdminProposerCap, AdminProposerCap) {
    assert!(self.version == current_version!(), EVersionNotCurrent);
    assert!(self.fast_paths.is_empty(), EAlreadyInstalled);

    // This package's own cap: locked, fresh, and really this package's.
    assert!(upgrade_locks.cap_version(own_upgrade_cap_id) == 1, EOwnCapNotFresh);
    assert!(
        upgrade_locks.cap_package(own_upgrade_cap_id)
            == object::id_from_address(type_name::original_id<AdminLock>()),
        ENotOwnPackage,
    );
    vector[
        own_upgrade_cap_id,
        core_upgrade_cap_id,
        margin_upgrade_cap_id,
        vault_upgrade_cap_id,
    ].do!(
        |cap_id| assert!(
            upgrade_locks.cap_policy(cap_id) == compatible_policy(),
            EIncompatiblePolicy,
        ),
    );

    let core_versions = core_registry.allowed_versions();
    let margin_versions = margin_registry.allowed_versions();
    assert!(same_set(core_versions.keys(), expected_core_versions), EVersionsMismatch);
    assert!(same_set(margin_versions.keys(), expected_margin_versions), EVersionsMismatch);
    // Without a pause cap nobody could pause or drop a pending enable.
    assert!(
        !expected_core_pause_caps.is_empty() && !expected_margin_pause_caps.is_empty(),
        ENoPauseCaps,
    );
    assert!(
        same_set(core_registry.allowed_pause_caps().keys(), expected_core_pause_caps),
        EPauseCapsMismatch,
    );
    assert!(
        same_set(margin_registry.allowed_pause_caps().keys(), expected_margin_pause_caps),
        EPauseCapsMismatch,
    );

    self.upgrade_locks_id = object::id(upgrade_locks);
    self.own_upgrade_cap_id = own_upgrade_cap_id;
    self.core_upgrade_cap_id = core_upgrade_cap_id;
    self.margin_upgrade_cap_id = margin_upgrade_cap_id;
    self.core_pause_caps = vec_set::from_keys(expected_core_pause_caps);
    self.margin_pause_caps = vec_set::from_keys(expected_margin_pause_caps);
    // The newest version is the highest one on, never `current_version()`.
    // Unified linkage lets a transaction run any published core or margin at or
    // above the linked one, including a version that was never turned on.
    let core_newest = max_of(core_versions.keys());
    let margin_newest = max_of(margin_versions.keys());
    self.fast_paths = vector[
        FastPath {
            newest: core_newest,
            cap_version: upgrade_locks.cap_version(core_upgrade_cap_id),
            closed: false,
        },
        FastPath {
            newest: margin_newest,
            cap_version: upgrade_locks.cap_version(margin_upgrade_cap_id),
            closed: false,
        },
    ];

    dof::add(&mut self.id, DeepbookAdminKey(), deepbook_admin_cap);
    dof::add(&mut self.id, MarginAdminKey(), margin_admin_cap);
    dof::add(&mut self.id, LiquidationAdminKey(), liquidation_admin_cap);

    let spot = AdminProposerCap { id: object::new(ctx), role: spot_role!() };
    let margin = AdminProposerCap { id: object::new(ctx), role: margin_role!() };
    let vault = AdminProposerCap { id: object::new(ctx), role: vault_role!() };
    self.proposer_cap_ids = vector[object::id(&spot), object::id(&margin), object::id(&vault)];
    event::emit(LockInstalledEvent {
        lock_id: object::id(self),
        proposer_cap_ids: self.proposer_cap_ids,
        core_newest_version: core_newest,
        margin_newest_version: margin_newest,
    });
    (spot, margin, vault)
}

// === Private Functions ===
fun drop_pending_enables(self: &mut AdminLock, package: u8, version: u64) {
    assert!(self.installed, ENotInstalled);
    // Any lock version at least as new as the object, so a pause cap holder
    // can drop between an upgrade of this package and its `migrate`.
    assert!(self.version <= current_version!(), ELockNewerThanCode);
    self.bump(version_key(package, version));
    let fast_path = &mut self.fast_paths[package as u64];
    let fast_path_closed = version == fast_path.newest;
    if (fast_path_closed) fast_path.closed = true;
    event::emit(EnablesDroppedEvent {
        lock_id: object::id(self),
        package,
        version,
        fast_path_closed,
    });
}

fun emit_pause_cap_minted(self: &AdminLock, package: u8, pause_cap_id: ID, recipient: address) {
    event::emit(PauseCapMintedEvent {
        lock_id: object::id(self),
        package,
        pause_cap_id,
        recipient,
    });
}

fun fast_path_open(
    self: &AdminLock,
    upgrade_locks: &UpgradeLocks,
    package: u8,
    version: u64,
): bool {
    let fast_path = self.fast_paths[package as u64];
    let upgrade_cap_id = self.upgrade_cap_id(package);
    version == fast_path.newest
        && !fast_path.closed
        && upgrade_locks.is_locked(upgrade_cap_id)
        && upgrade_locks.cap_version(upgrade_cap_id) == fast_path.cap_version
}

fun upgrade_cap_id(self: &AdminLock, package: u8): ID {
    if (package == core_package!()) self.core_upgrade_cap_id else self.margin_upgrade_cap_id
}

fun no_id(): ID { object::id_from_address(@0x0) }

fun compatible_policy(): u8 { 0 }

fun original_package<T>(): ID { object::id_from_address(type_name::original_id<T>()) }

/// Whether `expected` holds exactly the items in `actual`, which has no
/// repeats. `from_keys` aborts on a repeated expected item.
fun same_set<T: copy + drop>(actual: &vector<T>, expected: vector<T>): bool {
    let expected = vec_set::from_keys(expected);
    actual.length() == expected.length() && expected.keys().all!(|item| actual.contains(item))
}

fun max_of(values: &vector<u64>): u64 {
    let mut max: u64 = 0;
    values.do_ref!(|value| max = max.max(*value));
    max
}

// === Test Functions ===
#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}

/// Stands in for a newer package having migrated the lock.
#[test_only]
public fun set_version_for_testing(self: &mut AdminLock, version: u64) {
    self.version = version;
}
