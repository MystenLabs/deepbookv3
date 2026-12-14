"""Prepare reviewed Sui release dependency updates; never deploy or merge."""
import argparse
import hashlib
import html
import json
import os
from pathlib import Path
import re
import subprocess
import tomllib
import urllib.request

SUI = "https://github.com/MystenLabs/sui.git"
SDK = "https://github.com/MystenLabs/sui-rust-sdk.git"
SHA = re.compile(r"[0-9a-f]{40}")
VERSION_FILE = "crates/sui-protocol-config/src/lib.rs"
VERSION = re.compile(r"const MAX_PROTOCOL_VERSION: u64 = (\d+);")
FORMAT_FILES = (
    # Advisory triage only, never a skip condition: the snapshot registers
    # the serialized transaction, effects, event and checkpoint types (it
    # moves for Sui f0cc912) but records GenericSignature as opaque bytes,
    # so scheme dispatch and the flag-byte enum are digested too (passkey,
    # Sui 9b8a5ae). Decoding still also lives in per-scheme modules and
    # dependency crates: Sui 9b79eb3 changed passkey challenge parsing in
    # passkey_authenticator.rs alone, invisible to any such file list.
    "crates/sui-types/tests/snapshots/format__sui.yaml.snap",
    "crates/sui-types/src/signature.rs",
    "crates/sui-types/src/crypto.rs",
)
HERE = Path(__file__).resolve().parent


def canonical(url):
    """Git hosts treat owner-name case and a .git suffix as the same repository."""
    return (url or "").rstrip("/").removesuffix(".git").lower()


def run(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def config():
    return json.loads((HERE / "config.json").read_text())


def locked_revisions(text):
    sources = [p.get("source", "") for p in tomllib.loads(text)["package"]]
    revs = {s.rsplit("#", 1)[-1] for s in sources
            if canonical(s.split("?", 1)[0].split("#", 1)[0]) == canonical("git+" + SUI)}
    if not revs or any(not SHA.fullmatch(r) for r in revs):
        raise ValueError("Missing or invalid locked Sui revision")
    return sorted(revs)


def dependencies(data):
    """Read dependency tables, including workspace, target and patch tables."""
    for key, value in data.items():
        if isinstance(value, dict):
            if canonical(value.get("git")) in (canonical(SUI), canonical(SDK)):
                yield key, value
            else:
                yield from dependencies(value)


def rewrite(text, latest, sdk_rev):
    expected = list(dependencies(tomllib.loads(text)))
    count = 0

    def replace(match):
        nonlocal count
        table = match.group(0)
        spec = tomllib.loads("dep = " + table)["dep"]
        if canonical(spec.get("git")) not in (canonical(SUI), canonical(SDK)):
            return table
        target = latest if canonical(spec["git"]) == canonical(SUI) else sdk_rev
        if not SHA.fullmatch(target or ""):
            raise ValueError("Upstream dependency must have a full SHA")
        selectors = [k for k in ("branch", "tag", "rev") if k in spec]
        if len(selectors) != 1:
            raise ValueError("Expected exactly one git selector")
        count += 1
        return re.sub(r'\b(?:branch|tag|rev)\s*=\s*"[^"]*"',
                      f'rev = "{target}"', table)

    updated = re.sub(r"\{[^{}\n]*\}", replace, text)
    if count != len(expected):
        raise ValueError("Unsupported dependency layout; update the rewriter explicitly")
    for _, spec in dependencies(tomllib.loads(updated)):
        target = latest if canonical(spec["git"]) == canonical(SUI) else sdk_rev
        if spec.get("rev") != target or "branch" in spec or "tag" in spec:
            raise ValueError("Unsupported selector syntax; dependency was not rewritten")
    return updated


def decision(statuses):
    # A shared source tree may already contain the older mainnet release.
    # Do not undo a testnet upgrade merely because mainnet's SHA differs.
    if all(s in ("identical", "behind") for s in statuses):
        return "covered"
    if any(s == "behind" for s in statuses):
        raise ValueError("Mixed Sui pins would downgrade a workspace; reconcile manually")
    if any(s not in ("ahead", "identical", "diverged") for s in statuses):
        raise ValueError("Unknown upstream comparison status")
    return "candidate"


def protocol_version(sha):
    try:
        with urllib.request.urlopen(f"https://raw.githubusercontent.com/MystenLabs/sui/{sha}/{VERSION_FILE}", timeout=30) as response:
            text = response.read().decode()
    except OSError:
        return None
    found = VERSION.search(text)
    return int(found.group(1)) if found else None


def wire_format(sha):
    """A joint digest of Sui's wire-format surface at a commit, or None."""
    digest = hashlib.sha256()
    for name in FORMAT_FILES:
        try:
            with urllib.request.urlopen(f"https://raw.githubusercontent.com/MystenLabs/sui/{sha}/{name}", timeout=30) as response:
                digest.update(response.read())
        except OSError:
            return None
        digest.update(b"\x00")
    return digest.hexdigest()


def format_change(digests, latest):
    """Whether the wire-format surface moved between the pins and the head.

    Unreadable digests count as moved. Draft triage information only; a
    False never suppresses a proposal, because FORMAT_FILES cannot bound
    decoder impact."""
    head = digests[latest]
    pins = [d for sha, d in digests.items() if sha != latest]
    if head is None or any(d is None for d in pins):
        return True
    return any(head != d for d in pins)


def downgrade(versions, latest):
    """A diverged head whose MAX_PROTOCOL_VERSION is below a pin's is an
    older release (the mainnet branch, once the pin has adopted a newer
    testnet release); proposing it would move the workspace backward. This
    is a direction guard, not a format gate: same-version and newer heads
    always propose, and unknown versions do not skip."""
    head = versions[latest]
    pins = [v for sha, v in versions.items() if sha != latest]
    if head is None or any(v is None for v in pins):
        return False
    return any(head < v for v in pins)


def paths():
    """The dependency files a proposal may change: used by the workflow to
    refuse publishing when main moved past the validated base."""
    cfg = config()
    return cfg["manifests"] + [str(Path(w, "Cargo.lock")) for w in cfg["workspaces"]]


def pr_decision(prs, latest):
    marker = f"<!-- sui-deps:{latest} -->"
    for pr in prs:
        if pr["state"] == "OPEN":
            if marker not in (pr.get("body") or ""):
                raise ValueError(f"PR #{pr['number']} is open for an older release; merge or close it")
            return "existing"
    if any(marker in (p.get("body") or "") for p in prs):
        return "previously-proposed"
    return "new"


def output(**values):
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            for key, value in values.items():
                out.write(f"{key}={value}\n")


def prepare(network, check_only=False):
    cfg = config()
    latest = run("git", "ls-remote", "--exit-code", SUI, f"refs/heads/{network}").split()[0]
    if not SHA.fullmatch(latest):
        raise ValueError("Invalid upstream SHA")
    pins = {w: locked_revisions(Path(w, "Cargo.lock").read_text()) for w in cfg["workspaces"]}
    statuses = {p: json.loads(run("gh", "api", f"repos/MystenLabs/sui/compare/{p}...{latest}"))["status"]
                for p in sorted({p for values in pins.values() for p in values})}
    state = decision(list(statuses.values()))
    print(json.dumps({"network": network, "latest": latest, "pins": pins, "comparisons": statuses, "decision": state}, indent=2))
    output(changed="false", base=run("git", "rev-parse", "HEAD"), latest=latest)
    if check_only or state == "covered":
        return
    versions = {sha: protocol_version(sha) for sha in (latest, *statuses)}
    if downgrade(versions, latest):
        print(f"MAX_PROTOCOL_VERSION at the head is below a pin's ({json.dumps(versions)}); not proposing an older release")
        return
    digests = {sha: wire_format(sha) for sha in (latest, *statuses)}
    if any(d is None for d in digests.values()):
        surface = "unreadable"
    else:
        surface = "changed" if format_change(digests, latest) else "unchanged"
    print(f"wire-format surface: {surface}")
    branch = f"automation/sui-deps-{network}"
    prs = json.loads(run("gh", "pr", "list", "--head", branch, "--state", "all", "--limit", "1000", "--json", "number,state,body"))
    state = pr_decision(prs, latest)
    print(state)
    if state != "new":
        return
    # Depend on the upstream manifest's layout only when a direct git SDK
    # dependency actually needs aligning; this repository may have none.
    sdk_rev = None
    if any(canonical(spec.get("git")) == canonical(SDK) for name in cfg["manifests"]
           for _, spec in dependencies(tomllib.loads(Path(name).read_text()))):
        with urllib.request.urlopen(f"https://raw.githubusercontent.com/MystenLabs/sui/{latest}/Cargo.toml", timeout=30) as response:
            upstream = tomllib.loads(response.read().decode())
        sdk_rev = upstream["workspace"]["dependencies"]["sui-rpc"]["rev"]
    for name in cfg["manifests"]:
        path = Path(name)
        path.write_text(rewrite(path.read_text(), latest, sdk_rev))
    # Resolution does not execute dependency build scripts. Preserve the proposed
    # manifest edits even if resolution fails, so humans get a repairable draft.
    failures = []
    with open("resolution.log", "w") as log:
        for workspace in cfg["workspaces"]:
            log.write(f"\n## {workspace}\n")
            log.flush()
            try:
                result = subprocess.run(["cargo", "update", "-p", "sui-types"], cwd=workspace,
                                        stdout=log, stderr=subprocess.STDOUT, timeout=900)
                if result.returncode:
                    failures.append(workspace)
                elif locked_revisions(Path(workspace, "Cargo.lock").read_text()) != [latest]:
                    failures.append(workspace)
                    log.write("Resolved Sui revisions do not match the candidate\n")
            except subprocess.TimeoutExpired:
                failures.append(workspace)
                log.write("Dependency resolution timed out\n")
    metadata = {"network": network, "latest": latest, "pins": pins, "comparisons": statuses,
                "resolution": "failure" if failures else "success", "sdk_rev": sdk_rev,
                "protocol_versions": versions, "wire_format": surface,
                "base": run("git", "rev-parse", "HEAD")}
    Path("candidate.json").write_text(json.dumps(metadata, indent=2) + "\n")
    output(changed="true", resolution=metadata["resolution"])


def test():
    failures = []
    for workspace in config()["workspaces"]:
        print(f"Testing {workspace}", flush=True)
        result = subprocess.run(["cargo", "test", "--workspace", "--all-targets", "--locked"], cwd=workspace)
        if result.returncode:
            failures.append(workspace)
    return int(bool(failures))


def body():
    meta = json.loads(Path("candidate.json").read_text())
    outcome = os.environ["TEST_RESULT"]
    good = meta["resolution"] == "success" and outcome == "success"
    title = f"chore(deps): Sui {meta['network']} {meta['latest'][:12]}"
    if not good:
        title = "[validation failing] " + title
    lines = [f"<!-- sui-deps:{meta['latest']} -->", "## Summary", "",
             f"Update the indexer workspace dependencies to Sui `{meta['network']}` at `{meta['latest']}`."]
    if meta.get("sdk_rev"):
        lines.append(f"Rust SDK revision from that exact Sui commit: `{meta['sdk_rev']}`.")
    versions = meta.get("protocol_versions") or {}
    if versions:
        pinned = sorted({str(v) for sha, v in versions.items() if sha != meta["latest"]})
        lines.append(f"`MAX_PROTOCOL_VERSION`: {', '.join(pinned)} at the pins, {versions.get(meta['latest'])} at the release.")
    surface_notes = {
        "changed": "decoder-visible changes are likely.",
        "unchanged": "advisory only; decoding also lives in per-scheme modules and dependency crates, so this does not prove compatibility.",
        "unreadable": "it could not be compared at every commit."}
    if meta.get("wire_format") in surface_notes:
        lines.append(f"Wire-format surface (BCS snapshot and signature dispatch): **{meta['wire_format']}** — {surface_notes[meta['wire_format']]}")
    lines += ["", "## Upstream changes", ""]
    for workspace, pins in meta["pins"].items():
        for pin in pins:
            lines.append(f"- `{workspace}`: [{pin[:12]} → {meta['latest'][:12]}](https://github.com/MystenLabs/sui/compare/{pin}...{meta['latest']}) ({meta['comparisons'][pin]}).")
    if "diverged" in meta["comparisons"].values():
        lines += ["", "**Release histories diverge. Review backports and retained testnet compatibility before merging; this is not a proven forward-only upgrade.**"]
    run_url = f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
    lines += ["", "## Test plan", "", f"- Application base tested: `{meta.get('base', 'unknown')}`. Revalidate if main changes.",
              f"- Lockfile resolution: **{meta['resolution']}**.",
              f"- `cargo test --workspace --all-targets --locked` in each configured workspace: **{outcome}**.",
              f"- [Workflow results and logs]({run_url}). Build toolchain: Rust 1.96.1, matching the indexer images.",
              "- GITHUB_TOKEN-created PRs do not trigger ordinary PR CI. Push a reviewed commit to trigger it before merging.",
              "", "## Breaking changes", "", "Not yet assessed: review the upstream diff, API/compiler errors and schema compatibility. This is a draft dependency proposal.",
              "", "## Rollout", "", "Merging does not deploy. Review both networks' compatibility, build an image from the accepted application commit, then update the appropriate image pin in sui-operations and verify checkpoint progress. Review application migrations before promoting to mainnet.",
              "", "This monitors release branch movement, not scheduled activation or deployed images; a covered source pin does not prove deployment readiness."]
    # test-log/ keeps the test job's output outside the publishing checkout.
    for filename in ("resolution.log", "test-log/test.log"):
        if not good and Path(filename).exists():
            # Treat log contents as literal text, never shell or Markdown instructions.
            tail = "\n".join(Path(filename).read_text(errors="replace").splitlines()[-35:])[-6000:]
            lines += ["", f"### {Path(filename).name}", "", "<pre>", html.escape(tail), "</pre>"]
    Path("pr-body.md").write_text("\n".join(lines) + "\n")
    output(title=title)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["prepare", "test", "body", "paths"])
    parser.add_argument("--network", choices=["testnet", "mainnet"])
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    if args.command == "prepare":
        if not args.network:
            parser.error("prepare requires --network")
        prepare(args.network, args.check_only)
    elif args.command == "test":
        raise SystemExit(test())
    elif args.command == "paths":
        print("\n".join(paths()))
    else:
        body()
