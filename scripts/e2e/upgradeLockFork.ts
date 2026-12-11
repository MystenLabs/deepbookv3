// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

// End-to-end run of the upgrade lock on a local fork of Mainnet.
//
// Unit tests can't run a real package upgrade, where Sui checks the package
// against the digest in the ticket, and they use stand-in caps instead of
// core's and margin's. This script runs real upgrades of the real caps on a
// throwaway fork made by `sui-fork`, which ships in the Sui release tarball. The fork reads Mainnet
// state on demand, runs transactions as their declared sender without
// signatures, and can move its clock, so the 48h delay passes in one call.
// Nothing is sent to Mainnet.
//
// It builds this branch's upgrade lock, core and margin, publishes the lock,
// checks that its install refuses a cap that isn't fresh or isn't its own,
// locks the real core and margin `UpgradeCap`s as the address that owns them,
// and then:
//   1. Upgrades core through the lock. Running it before the delay, with a
//      package that doesn't match the proposed digest, or a second time all
//      fail.
//   2. Releases the margin cap to a second lock, which takes it in with
//      `receive` and upgrades margin. The old `UpgradeProposerCap` stops working.
//   3. Upgrades the first lock itself and runs `migrate`. The old code stops
//      working and the new code works.
//   4. Reads `cap_original_package`, whose native needs packages published
//      on chain.
// Every matured step runs as a fresh address that holds no cap, because
// anyone can run a matured action.
//
// Run from `scripts/`:
//   SUI_FORK_BIN=/path/to/sui-fork pnpm tsx e2e/upgradeLockFork.ts
// `SUI_FORK_BIN` defaults to `sui-fork` on PATH, and `SUI_BINARY` picks the
// sui CLI for the builds (default: `sui` on PATH). Both need to support
// Mainnet's current protocol version. `SUI_FORK_RPC_ADDR` sets the fork's
// address, which must be on 127.0.0.1 (default: a free port there).

import { execFileSync, spawn } from "node:child_process";
import { type AddressInfo, connect, createServer } from "node:net";
import {
  cpSync,
  mkdtempSync,
  openSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { bcs } from "@mysten/sui/bcs";
import { SimulationError, type SuiClientTypes } from "@mysten/sui/client";
import { SuiGrpcClient } from "@mysten/sui/grpc";
import { Ed25519Keypair } from "@mysten/sui/keypairs/ed25519";
import { Transaction } from "@mysten/sui/transactions";
import { normalizeSuiAddress } from "@mysten/sui/utils";
import { marginUpgradeCapID, upgradeCapID } from "../config/constants.js";

const SUI = process.env.SUI_BINARY ?? "sui";
const SUI_FORK = process.env.SUI_FORK_BIN ?? "sui-fork";
const MAINNET_RPC = "https://fullnode.mainnet.sui.io:443";
const MAINNET_CHAIN_ID = "35834a8a";
// One minute past the 48h delay, still inside the 72h window.
const WAIT_MS = 48n * 60n * 60n * 1000n + 60_000n;
const EXECUTOR_FUNDING = 10_000_000_000n;

// upgrade_lock's abort codes.
const E = {
  versionNotCurrent: 1,
  notOwnPackage: 2,
  ownCapNotFresh: 3,
  invalidProposerCap: 5,
  noPendingAction: 8,
  notReady: 9,
};

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const work = mkdtempSync(join(tmpdir(), "upgrade-lock-e2e-"));

type Build = { modules: string[]; dependencies: string[]; digest: number[] };
type Published = {
  pkg: string;
  locks: string;
  installCap: string;
  ownCap: string;
};
type Lock = { pkg: string; locks: string; ownCap: string; ownPc: string };
type Outcome =
  | { ok: true; tx: any }
  | {
      ok: false;
      error: SuiClientTypes.ExecutionError | undefined;
      message: string;
    };

// === Builds ===

// The builds run on a copy, so they never rewrite a tracked Move.lock.
function copyPackages() {
  for (const name of ["deepbook", "deepbook_margin", "token", "upgrade_lock"]) {
    cpSync(join(repo, "packages", name), join(work, "packages", name), {
      recursive: true,
      filter: (src) => !src.split(sep).includes("build"),
    });
  }
  writeFileSync(join(work, "sui.keystore"), "[]\n");
  writeFileSync(
    join(work, "client.yaml"),
    [
      "keystore:",
      `  File: ${join(work, "sui.keystore")}`,
      "envs:",
      "  - alias: mainnet",
      `    rpc: "${MAINNET_RPC}"`,
      "    ws: ~",
      "    basic_auth: ~",
      "active_env: mainnet",
      "active_address: ~",
      "",
    ].join("\n"),
  );
}

// Compiles against Mainnet's published dependencies and returns the modules,
// dependencies and digest an upgrade or publish needs.
function build(dir: string): Build {
  const out = execFileSync(
    SUI,
    [
      "move",
      "--client.config",
      join(work, "client.yaml"),
      "build",
      "--path",
      join(work, "packages", dir),
      "--dump-bytecode-as-base64",
      "--build-env",
      "mainnet",
    ],
    {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      maxBuffer: 256 << 20,
    },
  );
  return JSON.parse(out);
}

// The lock at `current_version` 2, compiled as an upgrade of `lock`.
function buildLockV2(lock: Lock): Build {
  const dir = join(work, "packages", "upgrade_lock_v2");
  cpSync(join(work, "packages", "upgrade_lock"), dir, {
    recursive: true,
    filter: (src) => !src.split(sep).includes("build"),
  });
  const source = join(dir, "sources", "upgrade_lock.move");
  const before = readFileSync(source, "utf8");
  const after = before.replace(
    "macro fun current_version(): u64 { 1 }",
    "macro fun current_version(): u64 { 2 }",
  );
  if (after === before)
    throw new Error("current_version() not found in upgrade_lock.move");
  writeFileSync(source, after);
  writeFileSync(
    join(dir, "Published.toml"),
    [
      "[published.mainnet]",
      `chain-id = "${MAINNET_CHAIN_ID}"`,
      `published-at = "${lock.pkg}"`,
      `original-id = "${lock.pkg}"`,
      "version = 1",
      'build-config = { flavor = "sui", edition = "2024" }',
      "",
    ].join("\n"),
  );
  return build("upgrade_lock_v2");
}

function originalId(pkg: string): string {
  const toml = readFileSync(
    join(repo, "packages", pkg, "Published.toml"),
    "utf8",
  );
  const section = toml.split("[published.mainnet]")[1] ?? "";
  const match = section.match(/original-id = "(0x[0-9a-f]+)"/);
  if (!match)
    throw new Error(`no Mainnet original-id in packages/${pkg}/Published.toml`);
  return normalizeSuiAddress(match[1]);
}

// === Fork ===

let client: SuiGrpcClient;

// A loopback address nothing is listening on: the one in SUI_FORK_RPC_ADDR,
// or a free port. The script must only ever drive the fork it started.
async function forkAddress(): Promise<string> {
  const requested = process.env.SUI_FORK_RPC_ADDR;
  const [host, port] = requested
    ? [
        requested.slice(0, requested.lastIndexOf(":")),
        Number(requested.slice(requested.lastIndexOf(":") + 1)),
      ]
    : ["127.0.0.1", 0];
  if (host !== "127.0.0.1") {
    throw new Error(`SUI_FORK_RPC_ADDR must be on 127.0.0.1, got ${requested}`);
  }
  const free = await new Promise<number>((resolve, reject) => {
    const server = createServer();
    server.once("error", (e: any) =>
      reject(
        e.code === "EADDRINUSE"
          ? new Error(
              `${requested} is already in use, possibly by another fork`,
            )
          : e,
      ),
    );
    server.listen(port, host, () => {
      const { port: picked } = server.address() as AddressInfo;
      server.close(() => resolve(picked));
    });
  });
  // On macOS a bind can succeed while another process listens on 0.0.0.0, so
  // also refuse a port where something already answers.
  const answers = await new Promise<boolean>((resolve) => {
    const socket = connect({ host, port: free });
    socket.once("connect", () => {
      socket.destroy();
      resolve(true);
    });
    socket.once("error", () => resolve(false));
  });
  if (answers) {
    throw new Error(`${host}:${free} already answers, possibly another fork`);
  }
  return `${host}:${free}`;
}

async function startFork(seed: string): Promise<() => Promise<void>> {
  const rpcAddr = await forkAddress();
  const logFile = join(work, "fork.log");
  const log = openSync(logFile, "a");
  const child = spawn(
    SUI_FORK,
    [
      "start",
      "--network",
      "mainnet",
      "--data-dir",
      join(work, "fork"),
      "--rpc-addr",
      rpcAddr,
      "--address",
      seed,
    ],
    { stdio: ["ignore", log, log] },
  );
  let exited: number | null = null;
  child.on("exit", (code) => {
    exited = code ?? -1;
  });
  // Waits for the fork to exit, so its data dir can be removed after.
  const stop = async () => {
    if (exited !== null) return;
    const gone = new Promise<void>((r) => child.once("exit", () => r()));
    child.kill("SIGTERM");
    const force = setTimeout(() => child.kill("SIGKILL"), 10_000);
    await gone;
    clearTimeout(force);
  };
  process.once("exit", () => {
    if (exited === null) child.kill("SIGKILL");
  });
  for (const signal of ["SIGINT", "SIGTERM"] as const) {
    process.once(signal, () => {
      if (exited === null) child.kill("SIGKILL");
      process.exit(1);
    });
  }

  client = new SuiGrpcClient({
    network: "mainnet",
    baseUrl: `http://${rpcAddr}`,
  });
  const deadline = Date.now() + 180_000;
  for (;;) {
    if (exited !== null)
      throw new Error(`sui-fork exited with ${exited}, see ${logFile}`);
    try {
      const { response } = await client.forkingService.getStatus({});
      // A child that lost the address to another process exits at once.
      await new Promise((r) => setTimeout(r, 2000));
      if (exited !== null) {
        throw new Error(`sui-fork exited with ${exited}, see ${logFile}`);
      }
      console.log(
        `forked Mainnet at checkpoint ${response.forkedAtCheckpoint} on ${rpcAddr}`,
      );
      return stop;
    } catch {
      if (Date.now() > deadline) {
        await stop();
        throw new Error(`sui-fork not ready after 180s, see ${logFile}`);
      }
      await new Promise((r) => setTimeout(r, 1000));
    }
  }
}

async function waitOutDelay() {
  const { response } = await client.forkingService.advanceClock({
    durationMs: WAIT_MS,
  });
  console.log(`      clock moved 48h, now ${response.timestampMs}`);
}

// Runs `tx` on the fork as `sender`, unsigned. A transaction that would abort
// fails in the build's dry run and is reported, not sent.
async function run(tx: Transaction, sender: string): Promise<Outcome> {
  tx.setSender(sender);
  let bytes: Uint8Array;
  try {
    bytes = await tx.build({ client });
  } catch (e) {
    if (e instanceof SimulationError) {
      return { ok: false, error: e.executionError, message: e.message };
    }
    throw e;
  }
  const result: any = await client.core.executeTransaction({
    transaction: bytes,
    signatures: [],
    include: { effects: true, events: true, objectTypes: true },
  });
  if (result.$kind === "FailedTransaction") {
    const error = result.FailedTransaction.status?.error;
    return { ok: false, error, message: error?.message ?? "failed" };
  }
  return { ok: true, tx: result.Transaction };
}

// === Checks ===

let checks = 0;

function pass(label: string, detail = "") {
  checks += 1;
  console.log(`ok    ${label}${detail ? `  ${detail}` : ""}`);
}

function expectOk(label: string, outcome: Outcome): any {
  if (!outcome.ok)
    throw new Error(`${label}: expected success, got ${outcome.message}`);
  pass(label, outcome.tx.digest);
  return outcome.tx;
}

function expectAbort(label: string, outcome: Outcome, code: number) {
  const error = outcome.ok ? undefined : outcome.error;
  const abort = error?.$kind === "MoveAbort" ? error.MoveAbort : undefined;
  if (
    !abort ||
    abort.abortCode !== String(code) ||
    abort.location?.module !== "upgrade_lock"
  ) {
    const got = outcome.ok ? "success" : outcome.message;
    throw new Error(
      `${label}: expected upgrade_lock abort ${code}, got ${got}`,
    );
  }
  pass(label, `aborted with upgrade_lock code ${code}`);
}

function expectDigestMismatch(label: string, outcome: Outcome) {
  const error = outcome.ok ? undefined : outcome.error;
  const name =
    error?.$kind === "PackageUpgradeError"
      ? error.PackageUpgradeError.name
      : "";
  // The node may report it as a structured error or only in the message.
  const mismatch =
    name.replace(/_/g, "").toLowerCase() === "digestdoesnotmatch" ||
    (!outcome.ok && /DigestDoesNotMatch/.test(outcome.message));
  if (!mismatch) {
    const got = outcome.ok ? "success" : outcome.message;
    throw new Error(`${label}: expected a digest mismatch, got ${got}`);
  }
  pass(label, "rejected by Sui: digest does not match");
}

function check(label: string, ok: boolean, detail: string) {
  if (!ok) throw new Error(`${label}: ${detail}`);
  pass(label, detail);
}

function created(tx: any, typeSuffix: string): string[] {
  const types: Record<string, string> = tx.objectTypes ?? {};
  return (tx.effects?.changedObjects ?? [])
    .filter(
      (c: any) =>
        c.idOperation === "Created" &&
        (types[c.objectId] ?? "").endsWith(typeSuffix),
    )
    .map((c: any) => c.objectId);
}

function single<T>(items: T[], what: string): T {
  if (items.length !== 1)
    throw new Error(`expected one ${what}, found ${items.length}`);
  return items[0];
}

// Reads one of the lock's views. They skip the version gate, so any version
// of the lock's code reads the same state.
async function view(
  lock: Lock,
  name: string,
  capId?: string,
): Promise<Uint8Array> {
  const tx = new Transaction();
  tx.moveCall({
    target: `${lock.pkg}::upgrade_lock::${name}`,
    arguments: capId
      ? [tx.object(lock.locks), tx.pure.id(capId)]
      : [tx.object(lock.locks)],
  });
  tx.setSender(viewer);
  const result: any = await client.core.simulateTransaction({
    transaction: tx,
    include: { commandResults: true },
  });
  const bytes = result.commandResults?.[0]?.returnValues?.[0]?.bcs;
  if (!bytes)
    throw new Error(
      `${name} returned nothing: ${JSON.stringify(result.FailedTransaction?.status)}`,
    );
  return bytes;
}

const viewId = async (lock: Lock, name: string, capId?: string) =>
  normalizeSuiAddress(bcs.Address.parse(await view(lock, name, capId)));

const viewU64 = async (lock: Lock, name: string, capId?: string) =>
  BigInt(bcs.u64().parse(await view(lock, name, capId)));

async function lockedCap(lock: Lock, capId: string) {
  return {
    package: await viewId(lock, "cap_package", capId),
    version: await viewU64(lock, "cap_version", capId),
  };
}

// === Transactions ===

async function publishLock(name: string, owner: string): Promise<Published> {
  const publish = new Transaction();
  const upgradeCap = publish.publish({
    modules: lockBuild.modules,
    dependencies: lockBuild.dependencies,
  });
  publish.transferObjects([upgradeCap], owner);
  const published = expectOk(`publish lock ${name}`, await run(publish, owner));
  const locks = single(
    created(published, "::upgrade_lock::UpgradeLocks"),
    "UpgradeLocks",
  );
  const pkg = normalizeSuiAddress(published.objectTypes[locks].split("::")[0]);
  const installCap = single(
    created(published, "::upgrade_lock::InstallCap"),
    "InstallCap",
  );
  const ownCap = single(
    created(published, "::package::UpgradeCap"),
    "UpgradeCap",
  );
  return { pkg, locks, installCap, ownCap };
}

// Sui can't call a package in the transaction that publishes it, so the
// install is its own transaction.
function installTx(lock: Published, cap: string, owner: string) {
  const install = new Transaction();
  const ownPc = install.moveCall({
    target: `${lock.pkg}::upgrade_lock::install`,
    arguments: [
      install.object(lock.locks),
      install.object(lock.installCap),
      install.object(cap),
    ],
  });
  install.transferObjects([ownPc], owner);
  return install;
}

async function installLock(
  name: string,
  lock: Published,
  owner: string,
): Promise<Lock> {
  const installed = expectOk(
    `install lock ${name}`,
    await run(installTx(lock, lock.ownCap, owner), owner),
  );
  return {
    pkg: lock.pkg,
    locks: lock.locks,
    ownCap: lock.ownCap,
    ownPc: single(
      created(installed, "::upgrade_lock::UpgradeProposerCap"),
      "UpgradeProposerCap",
    ),
  };
}

function proposeUpgradeTx(
  target: string,
  locks: string,
  pc: string,
  digest: number[],
) {
  const tx = new Transaction();
  tx.moveCall({
    target: `${target}::upgrade_lock::propose_upgrade`,
    arguments: [
      tx.object(locks),
      tx.object(pc),
      tx.pure.vector("u8", digest),
      tx.object.clock(),
    ],
  });
  return tx;
}

// `authorize`, the upgrade and `commit`, in one transaction.
function upgradeTx(
  lock: Lock,
  capId: string,
  currentPackage: string,
  payload: Build,
) {
  const tx = new Transaction();
  const ticket = tx.moveCall({
    target: `${lock.pkg}::upgrade_lock::authorize`,
    arguments: [tx.object(lock.locks), tx.pure.id(capId), tx.object.clock()],
  });
  const receipt = tx.upgrade({
    modules: payload.modules,
    dependencies: payload.dependencies,
    package: currentPackage,
    ticket,
  });
  tx.moveCall({
    target: `${lock.pkg}::upgrade_lock::commit`,
    arguments: [tx.object(lock.locks), receipt],
  });
  return tx;
}

// Checks the cap moved one version up to a new package that's on chain, and
// returns that package.
async function committed(
  lock: Lock,
  capId: string,
  before: { package: string; version: bigint },
  label: string,
) {
  const after = await lockedCap(lock, capId);
  const { object } = await client.core.getObject({ objectId: after.package });
  check(
    label,
    after.version === before.version + 1n &&
      after.package !== before.package &&
      object.objectId === after.package,
    `cap version ${before.version} -> ${after.version}, package ${after.package}`,
  );
  return after.package;
}

// === Run ===

let lockBuild: Build;
let viewer: string;

async function main() {
  const coreCap = normalizeSuiAddress(upgradeCapID.mainnet);
  const marginCap = normalizeSuiAddress(marginUpgradeCapID.mainnet);

  // The address that owns both caps on Mainnet is the one that locks them.
  const mainnet = new SuiGrpcClient({
    network: "mainnet",
    baseUrl: MAINNET_RPC,
  });
  const owners = await Promise.all(
    [coreCap, marginCap].map(async (objectId) => {
      const { object } = await mainnet.core.getObject({ objectId });
      const owner: any = object.owner;
      if (owner?.$kind !== "AddressOwner")
        throw new Error(`${objectId} is not address-owned`);
      return normalizeSuiAddress(owner.AddressOwner);
    }),
  );
  if (owners[0] !== owners[1])
    throw new Error("the core and margin caps have different owners");
  const operator = owners[0];
  const executor = Ed25519Keypair.generate().toSuiAddress();
  console.log(
    `cap owner ${operator}\nexecutor ${executor} (holds no cap)\nwork dir ${work}`,
  );

  console.log(
    `building with ${execFileSync(SUI, ["--version"], { encoding: "utf8" }).trim()}`,
  );
  copyPackages();
  lockBuild = build("upgrade_lock");
  const coreBuild = build("deepbook");
  const marginBuild = build("deepbook_margin");

  viewer = operator;
  const stop = await startFork(operator);
  try {
    const fund = new Transaction();
    const [coin] = fund.splitCoins(fund.gas, [EXECUTOR_FUNDING]);
    fund.transferObjects([coin], executor);
    expectOk("fund the executor", await run(fund, operator));

    console.log("\n1. Core upgrade through lock A");
    const publishedA = await publishLock("A", operator);
    const publishedB = await publishLock("B", operator);
    expectAbort(
      "install lock A with core's cap, which isn't fresh",
      await run(installTx(publishedA, coreCap, operator), operator),
      E.ownCapNotFresh,
    );
    expectAbort(
      "install lock A with lock B's fresh cap",
      await run(installTx(publishedA, publishedB.ownCap, operator), operator),
      E.notOwnPackage,
    );
    const a = await installLock("A", publishedA, operator);
    for (const cap of [coreCap, marginCap]) {
      const lock = new Transaction();
      const pc = lock.moveCall({
        target: `${a.pkg}::upgrade_lock::lock`,
        arguments: [
          lock.object(a.locks),
          lock.object(a.ownPc),
          lock.object(cap),
        ],
      });
      lock.transferObjects([pc], operator);
      expectOk(
        `lock ${cap === coreCap ? "core" : "margin"}'s cap`,
        await run(lock, operator),
      );
    }
    const corePc = await viewId(a, "proposer_cap_id", coreCap);
    const marginPc = await viewId(a, "proposer_cap_id", marginCap);

    const core = await lockedCap(a, coreCap);
    expectOk(
      "propose the core upgrade",
      await run(
        proposeUpgradeTx(a.pkg, a.locks, corePc, coreBuild.digest),
        operator,
      ),
    );
    expectAbort(
      "run it before the delay",
      await run(upgradeTx(a, coreCap, core.package, coreBuild), executor),
      E.notReady,
    );
    await waitOutDelay();
    const wrong = { ...coreBuild, modules: coreBuild.modules.slice(0, -1) };
    expectDigestMismatch(
      "run it with a package that doesn't match the digest",
      await run(upgradeTx(a, coreCap, core.package, wrong), executor),
    );
    expectOk(
      "authorize, upgrade core and commit",
      await run(upgradeTx(a, coreCap, core.package, coreBuild), executor),
    );
    const newCore = await committed(
      a,
      coreCap,
      core,
      "core cap moved to the new package",
    );
    expectAbort(
      "run the used proposal again",
      await run(upgradeTx(a, coreCap, newCore, coreBuild), executor),
      E.noPendingAction,
    );

    console.log("\n2. Release the margin cap to lock B, which upgrades margin");
    const b = await installLock("B", publishedB, operator);
    const margin = await lockedCap(a, marginCap);
    const proposeRelease = new Transaction();
    proposeRelease.moveCall({
      target: `${a.pkg}::upgrade_lock::propose_release`,
      arguments: [
        proposeRelease.object(a.locks),
        proposeRelease.object(marginPc),
        proposeRelease.pure.address(b.locks),
        proposeRelease.object.clock(),
      ],
    });
    expectOk(
      "propose releasing the margin cap to lock B",
      await run(proposeRelease, operator),
    );
    await waitOutDelay();
    const release = new Transaction();
    release.moveCall({
      target: `${a.pkg}::upgrade_lock::release`,
      arguments: [
        release.object(a.locks),
        release.pure.id(marginCap),
        release.object.clock(),
      ],
    });
    expectOk("release", await run(release, executor));
    const { object: sent } = await client.core.getObject({
      objectId: marginCap,
    });
    const sentOwner: any = sent.owner;
    check(
      "margin cap is waiting at lock B",
      normalizeSuiAddress(sentOwner?.AddressOwner ?? "0x0") === b.locks,
      `owner ${sentOwner?.AddressOwner}`,
    );
    expectAbort(
      "old margin UpgradeProposerCap in lock A",
      await run(
        proposeUpgradeTx(a.pkg, a.locks, marginPc, marginBuild.digest),
        operator,
      ),
      E.invalidProposerCap,
    );

    const receive = new Transaction();
    const receivedPc = receive.moveCall({
      target: `${b.pkg}::upgrade_lock::receive`,
      arguments: [
        receive.object(b.locks),
        receive.object(b.ownPc),
        receive.receivingRef({
          objectId: sent.objectId,
          version: sent.version,
          digest: sent.digest,
        }),
      ],
    });
    receive.transferObjects([receivedPc], operator);
    expectOk(
      "lock B takes the cap in with receive",
      await run(receive, operator),
    );
    const marginPcB = await viewId(b, "proposer_cap_id", marginCap);
    check(
      "lock B holds the cap at the same version",
      (await viewU64(b, "cap_version", marginCap)) === margin.version,
      `version ${margin.version}`,
    );

    expectOk(
      "propose the margin upgrade in lock B",
      await run(
        proposeUpgradeTx(b.pkg, b.locks, marginPcB, marginBuild.digest),
        operator,
      ),
    );
    await waitOutDelay();
    expectOk(
      "authorize, upgrade margin and commit from lock B",
      await run(upgradeTx(b, marginCap, margin.package, marginBuild), executor),
    );
    await committed(
      b,
      marginCap,
      margin,
      "margin cap moved to the new package",
    );

    console.log("\n3. Lock A upgrades itself and migrates");
    const v2 = buildLockV2(a);
    const own = await lockedCap(a, a.ownCap);
    expectOk(
      "propose lock A's own upgrade",
      await run(proposeUpgradeTx(a.pkg, a.locks, a.ownPc, v2.digest), operator),
    );
    await waitOutDelay();
    expectOk(
      "authorize, upgrade lock A and commit",
      await run(upgradeTx(a, a.ownCap, a.pkg, v2), executor),
    );
    const a2 = await committed(
      a,
      a.ownCap,
      own,
      "lock A's own cap moved to the new package",
    );
    const migrate = new Transaction();
    migrate.moveCall({
      target: `${a2}::upgrade_lock::migrate`,
      arguments: [migrate.object(a.locks), migrate.object(a.ownPc)],
    });
    expectOk("migrate with the new code", await run(migrate, operator));
    const version = await viewU64(a, "version");
    check("lock A is at version 2", version === 2n, `version ${version}`);
    expectAbort(
      "old lock code after migrate",
      await run(
        proposeUpgradeTx(a.pkg, a.locks, corePc, coreBuild.digest),
        operator,
      ),
      E.versionNotCurrent,
    );
    const proposeWithNew = proposeUpgradeTx(
      a2,
      a.locks,
      corePc,
      coreBuild.digest,
    );
    proposeWithNew.moveCall({
      target: `${a2}::upgrade_lock::cancel`,
      arguments: [
        proposeWithNew.object(a.locks),
        proposeWithNew.object(corePc),
      ],
    });
    expectOk(
      "new lock code proposes and cancels",
      await run(proposeWithNew, operator),
    );

    console.log("\n4. cap_original_package on chain");
    const coreOriginal = await viewId(a, "cap_original_package", coreCap);
    check(
      "core cap's original package",
      coreOriginal === originalId("deepbook"),
      coreOriginal,
    );
    const marginOriginal = await viewId(b, "cap_original_package", marginCap);
    check(
      "margin cap's original package",
      marginOriginal === originalId("deepbook_margin"),
      marginOriginal,
    );

    console.log(`\nPASS: ${checks} checks`);
  } finally {
    await stop();
  }
}

let passed = false;
try {
  await main();
  passed = true;
} catch (e) {
  console.error(
    `\nFAIL: ${e instanceof Error ? e.message : e}\nwork dir kept at ${work}`,
  );
  process.exitCode = 1;
}
if (passed) {
  try {
    rmSync(work, { recursive: true, force: true });
  } catch (e) {
    console.warn(`couldn't remove ${work}: ${e}`);
  }
}
