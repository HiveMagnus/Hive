#!/usr/bin/env python3
"""Private Hive lab candidates. No stable signing, tagging or publishing commands."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
RELEASE = ROOT / "scripts/release"
KINDS = ("ops", "agents")
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(*cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


def output(*cmd):
    return run(*cmd, stdout=subprocess.PIPE).stdout.strip()


def git(*args):
    return output("git", "-C", ROOT, *args).decode()


def source_commit(commit):
    require(re.fullmatch("[0-9a-f]{40}", commit), "Supply the full main commit SHA")
    require(git("branch", "--show-current") == "main" and git("rev-parse", "HEAD") == commit,
            "Check out the requested commit on main")
    require(not git("status", "--porcelain", "--untracked-files=all"), "Dirty source checkout")
    require(git("ls-remote", "--exit-code", "origin", "refs/heads/main").split()[0] == commit,
            "Commit is not the current origin/main tip")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(path):
    return sha(path.read_bytes())


def read(path):
    return json.loads(path.read_bytes())


def write(path, data):
    with path.open("x") as f:
        json.dump(data, f, indent=2, sort_keys=True)
        f.write("\n")


def protected(path):
    s = path.stat()
    require(not path.is_symlink() and s.st_uid == os.getuid() and not s.st_mode & 0o077,
            f"Expected an owner-only path: {path}")


def outside(path, directory):
    require(not path.resolve().is_relative_to(directory.resolve()), f"Keep {path} outside {directory}")


def public(path, private=False):
    require(path.is_file() and not path.is_symlink(), "Expected a regular Ed25519 key file")
    der = run("openssl", "pkey", *([] if private else ["-pubin"]), "-in", path,
                 "-pubout", "-outform", "DER", stdout=subprocess.PIPE).stdout
    require(der.startswith(bytes.fromhex("302a300506032b6570032100")), "Ed25519 required")
    return der


def keygen(directory):
    outside(directory, ROOT)
    directory.mkdir(mode=0o700, parents=True)
    key = directory / "lab.key"
    run("openssl", "genpkey", "-algorithm", "ED25519", "-out", key)
    run("openssl", "pkey", "-in", key, "-pubout", "-out", directory / "lab.pub")
    print("Lab key SHA-256", sha(public(directory / "lab.pub")))


def lab_key(trust, publisher, key=None):
    protected(trust)
    lab = public(trust)
    require(lab != public(publisher), "A stable publisher key cannot be a lab key")
    if key:
        protected(key)
        outside(key, ROOT)
        require(public(key, True) == lab, "Lab key mismatch")
    return sha(lab)


def signature(path):
    return path.with_name(path.name + ".sig")


def sign(key, path):
    # Only the signer sees the private key. No network, candidate code or writable source.
    sig = run("bwrap", "--unshare-net", "--unshare-pid", "--die-with-parent",
              "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib",
              "--symlink", "usr/lib64", "/lib64", "--dev", "/dev",
              "--ro-bind", key, "/key", "--ro-bind", path, "/data",
              "--chdir", "/", "--clearenv", "/usr/bin/openssl", "pkeyutl", "-sign",
              "-inkey", "/key", "-rawin", "-in", "/data", stdout=subprocess.PIPE).stdout
    with signature(path).open("xb") as f:
        f.write(sig)


def check_sig(trust, path):
    run("openssl", "pkeyutl", "-verify", "-pubin", "-inkey", trust, "-rawin",
        "-in", path, "-sigfile", signature(path), stdout=subprocess.DEVNULL)


def verify_list_approval(bundle, target, publisher, supplied=None):
    """Only an independent publisher signature can authorize native trust."""
    listing = bundle / (target + ".reviewed-extensions.json")
    approval = listing.with_name(listing.name + ".publisher.sig")
    if supplied is not None:
        protected(supplied)
        outside(supplied, ROOT)
        require(supplied.is_file() and supplied.stat().st_size == 64, "Expected a detached publisher signature")
        with approval.open("xb") as stream:
            stream.write(supplied.read_bytes())
    if approval.exists():
        require(listing.is_file() and not listing.is_symlink(), "Missing reviewed list")
        run("openssl", "pkeyutl", "-verify", "-pubin", "-inkey", publisher, "-rawin",
            "-in", listing, "-sigfile", approval, stdout=subprocess.DEVNULL)


def inventory(directory):
    result = {}
    for path in directory.rglob("*"):
        require(not path.is_symlink(), "Symlink in candidate")
        if path.is_dir():
            continue
        require(path.is_file() and path.stat().st_nlink == 1, "Unsafe candidate file")
        name = path.relative_to(directory).as_posix()
        if name not in ("candidate.json", "candidate.json.sig"):
            result[name] = digest(path)
    return result


def manifest(directory, version, kind):
    return directory / ("agents" if kind == "agents" else ".") / (version + ".json")


def verify(directory, trust):
    protected(directory)
    outside(trust, directory)
    index = directory / "candidate.json"
    protected(trust)
    require(index.is_file() and signature(index).is_file() and not index.is_symlink()
            and not signature(index).is_symlink(), "Missing signed candidate inventory")
    check_sig(trust, index)
    meta = read(index)
    require(meta["schema"] == 1 and re.fullmatch("[0-9a-f]{40}", meta["commit"]) and
            re.fullmatch(VERSION, meta["target"]) and
            re.fullmatch(r"rc\.[1-9][0-9]{0,8}\." + meta["commit"][:12], meta["id"]),
            "Invalid candidate identity")
    require(inventory(directory) == meta["files"], "Candidate files differ from signed inventory")
    controller = directory / "controller"
    require(lab_key(trust, controller / "trust/publisher.pub") == meta["key"], "Wrong trust anchor")
    verify_list_approval(directory, meta["target"], controller / "trust/publisher.pub")
    for kind in KINDS:
        file = manifest(directory, meta["target"], kind)
        check_sig(trust, file)
        data = read(file)
        require(data["version"] == meta["target"] + "-" + meta["id"] and data["kind"] == kind
                and data["controllerSHA256"] == meta["controller"], "Wrong candidate pair")
    require(output("bash", "-c", 'cd "$1"; export HIVE_ROOT=$PWD; source scripts/suite/controller.sh; hive_controller_digest',
                   "verify", controller).decode() == meta["controller"], "Controller digest mismatch")
    return meta


def verify_fleet(directory, version, trust, pins):
    """Compare an already verified candidate to independently reviewed public fleet artifacts."""
    outside(pins, directory)
    review = read(pins)
    require(review["schema"] == 1, "Unknown fleet review format")
    magnus, ui = review["magnus"], review["hivexui"]
    require(all(re.fullmatch(VERSION, value) for value in
                (magnus["version"], magnus["upgrade"]["minUpgradeFrom"], ui["version"])), "Expected exact fleet versions")
    require(ui["agents"] != ui["ops"], "The UI editions need different digests")
    inputs = read(directory / "inputs.json")
    ops = read(manifest(directory, version, "ops"))["components"]
    linked = read(manifest(directory, version, "agents"))
    for source, component, repo, release, digest_key in (
            ("magnus", ops["magnus"], "magnus-server", magnus, "server"),
            ("magnus-gateway", ops["magnus-gateway"], "magnus-fleet-gateway", magnus, "gateway"),
            ("hivexui", ops["hivexui"], "hivexui-ops", ui, "ops"),
            ("hivexui-agents", linked["components"]["hivexui"], "hivexui-agents", ui, "agents")):
        product = inputs["products"][source]
        image = "ghcr.io/hivemagnus/" + repo
        require(product["version"] == component["version"] == release["version"] and
                product["image"] == image + ":" + release["version"] and
                sorted(product["platforms"]) == ["linux/amd64", "linux/arm64"] and
                re.fullmatch("sha256:[0-9a-f]{64}", release[digest_key]) and
                component["image"] == image + "@" + release[digest_key],
                "Candidate differs from reviewed " + source)
    server = ops["magnus"]
    require(server["initialization"]["image"] == server["image"], "Wrong Magnus migration image")
    require(server["upgrade"] == magnus["upgrade"], "Wrong Magnus upgrade floor or environment changes")
    require(server["embermendProtocol"] == inputs["products"]["magnus"]["embermendProtocol"] == 1,
            "Expected Embermend protocol 1")
    # This check is for the exact published combination, including the server's
    # own native agent. The separate lab patch exception never applies here.
    package = dict(name="@hivemagnus/magnus-agent", version=magnus["version"], integrity=magnus["agentIntegrity"])
    require(re.fullmatch("sha512-[A-Za-z0-9+/]{86}==", package["integrity"]) and
            package == inputs["magnusAgent"] == server["agentPackage"] == linked["agentPackage"],
            "Candidate differs from reviewed native agent")
    listing = directory / (version + ".reviewed-extensions.json")
    check_sig(trust, listing)
    data = read(listing)
    require(data.pop("schema") == 1 and data == inputs["reviewedExtensions"] and
            dict(version=data["version"], sha256=digest(listing)) == review["reviewedExtensions"] ==
            server["reviewedExtensions"] == linked["reviewedExtensions"], "Wrong reviewed-extension list")


def build(args):
    source_commit(args.commit)
    require(re.fullmatch(VERSION, args.version) and 0 < args.number < 10**9, "Invalid version or sequence")
    store = args.store.resolve()
    outside(store, ROOT)
    store.mkdir(mode=0o700, parents=True, exist_ok=True)
    protected(store)
    outside(args.key, store)
    outside(args.trust, store)
    fingerprint = lab_key(args.trust, ROOT / "trust/publisher.pub", args.key)
    releases = ROOT / "releases"
    parts = lambda v: tuple(map(int, v.split(".")))
    latest = max((p.stem for p in releases.glob("*.json") if re.fullmatch(VERSION, p.stem)), key=parts)
    require(parts(args.version) > parts(latest), "Choose the intended next stable version")
    check_sig(ROOT / "trust/publisher.pub", releases / (latest + ".json"))
    inputs = read(args.inputs or releases / (latest + ".inputs.json"))
    require("link" in inputs and "upgrade" in inputs, "Paired Hive 4 inputs required")
    if args.inputs:
        require(inputs["version"] == args.version, "Inputs do not match target")
    inputs["version"] = args.version
    if isinstance(inputs.get("reviewedExtensions"), str):
        raise ValueError("Inline reviewed extensions with a fixed issued date")
    if "reviewedExtensions" in inputs:
        require(inputs["reviewedExtensions"].get("issued"), "Pin the reviewed list issue time")
    ident = f"rc.{args.number}.{args.commit[:12]}"
    name = args.version + "-" + ident
    require(len(name) <= 64, "Candidate version is too long")
    destination = store / name
    require(not destination.exists() and not (store / (name + ".scan")).exists(),
            "Candidate or scan exists; increment --number")
    with tempfile.TemporaryDirectory(dir=store) as temp:
        bundle = Path(temp) / "bundle"
        bundle.mkdir(mode=0o700)
        source = bundle / "controller"
        source.mkdir()
        # Export only tracked bytes, never build logs, lab settings or the Git database.
        archive = Path(temp) / "source.tar"
        run("git", "-C", ROOT, "archive", "--output", archive, args.commit)
        run("tar", "-xf", archive, "-C", source)
        inputs_file = bundle / "inputs.json"
        write(inputs_file, inputs)
        images = bundle / "images.json"
        write(images, read(args.images) if args.images else {})
        ops = manifest(bundle, args.version, "ops")
        cmd = ["node", RELEASE / "build-suite-manifest.mjs", "--version", args.version,
               "--inputs", inputs_file, "--output", ops, "--lab-images", images, "--lab-id", ident]
        run(*cmd, cwd=ROOT)
        scan = store / (name + ".scan")
        scan.mkdir(mode=0o700)
        run(RELEASE / "scan-suite-images.sh", ops, scan,
            env={**os.environ, "HIVE_IMAGE_SECURITY_MODE": "all"})
        source_commit(args.commit)
        for path in [ops, manifest(bundle, args.version, "agents"), *bundle.glob("*.reviewed-extensions.json")]:
            sign(args.key, path)
        run(RELEASE / "check-suite-release.sh", args.version, "--registry", "--lab-images", images, ident,
            env={**os.environ, "HIVE_RELEASE_MANIFEST": str(ops), "HIVE_RELEASE_INPUTS": str(inputs_file),
                 "HIVE_RELEASE_TRUST": str(args.trust.resolve())})
        verify_list_approval(bundle, args.version, source / "trust/publisher.pub", args.publisher_list_signature)
        index = bundle / "candidate.json"
        write(index, dict(schema=1, commit=args.commit, id=ident, target=args.version,
                          controller=read(ops)["controllerSHA256"], key=fingerprint,
                          files=inventory(bundle), scans=inventory(scan)))
        source_commit(args.commit)
        sign(args.key, index)
        verify(bundle, args.trust)
        bundle.rename(destination)
    print(destination)


def candidate_environment(bundle):
    # Keep recorded candidate controllers separate from regular installations.
    state = bundle.parent / (bundle.name + ".state")
    state.mkdir(mode=0o700, exist_ok=True)
    protected(state)
    env = dict(os.environ, XDG_STATE_HOME=str(state))
    env.pop("HIVE_ALLOW_WITHDRAWN_RELEASE", None)
    env.pop("HIVE_SETUP_CANDIDATE", None)
    return env


def guided(args, meta):
    require(os.isatty(0), "Guided installation requires a terminal")
    bundle = args.bundle.resolve()
    version = meta["target"] + "-" + meta["id"]
    file = manifest(bundle, meta["target"], args.kind)
    env = dict(candidate_environment(bundle), HIVE_SETUP_CANDIDATE="yes")
    run(bundle / "controller/hive.sh", "install", "--kind", args.kind,
        "--release", version, "--manifest", file, "--signature", signature(file),
        "--trust-key", args.trust.resolve(), env=env)


def upgrade_native(bundle, meta, config, file, options, env):
    """Update the package on an existing bound node without admitting enrollment options."""
    version = meta["target"] + "-" + meta["id"]
    require(config["kind"] == "agents" and config["release"] == version and len(config["hosts"]) == 1,
            "Use the active Agent candidate configuration")
    require(not env.get("HIVE_LINKED_NODE_TOKEN_FILE"), "Candidate upgrade cannot enroll a node")
    package = read(file)["agentPackage"]
    server = read(manifest(bundle, meta["target"], "ops"))["components"]["magnus"]
    target = package["version"]
    require(package == server["agentPackage"] and package["name"] == "@hivemagnus/magnus-agent"
            and target == server["version"] and re.fullmatch(VERSION, target)
            and re.fullmatch(r"sha512-[A-Za-z0-9+/]{86}==", package["integrity"]),
            "Expected the matching signed native package")

    def inspect(*action):
        result = run(bundle / "controller/hive.sh", *action, "--non-interactive", *options, env=env,
                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
        return json.loads(result.stdout)

    base = Path(config["hosts"][config["console"]["host"]]["directory"])
    receipt = read(base / "receipt.json")
    require(receipt["version"] == version and receipt["installation"] == config["installation"]
            and receipt["controllerSourceSHA256"] == meta["controller"] and receipt["digest"] == digest(file)
            and read(base / "transaction.json")["phase"] == "complete"
            and receipt["plan"] == inspect("plan")["planDigest"], "Expected the active signed Agent plan")
    link = inspect("link", "status")
    require(link["status"] == "active" and link["serverId"] == config["ops"].get("agentServerId", config["installation"]),
            "Expected an active link to Ops")

    def status():
        node = inspect("magnus-agent", "status")
        identity = node["nodeCredential"]
        require(node["service"] == "active" and identity["state"] == "bound" and identity["nodeId"]
                and identity["keyFingerprint"] and node["controlApiUrl"] == config["ops"]["url"],
                "Expected a running bound agent on the configured Ops origin")
        return node["installedVersion"], identity

    installed, identity = status()
    require(re.fullmatch(VERSION, installed) and installed.split(".")[0] == target.split(".")[0]
            and tuple(map(int, installed.split("."))) < tuple(map(int, target.split("."))),
            "Expected an older native agent in the same major version")
    run(bundle / "controller/hive.sh", "magnus-agent", "install", "--yes", "--non-interactive",
        *options, env=env, stdin=subprocess.DEVNULL)
    require(status() == (target, identity), "Native agent version or binding differs after upgrade")


def invoke(args, meta):
    bundle = args.bundle.resolve()
    config = read(args.config)
    kind = config["kind"]
    require(kind in KINDS and all(h.get("target") == "local" for h in config["hosts"].values()),
            "Use a local lab installation file on its own host")
    extra = args.extra
    if extra[:1] == ["--"]:
        extra = extra[1:]
    if extra and extra[0] == "magnus-agent":
        require(len(extra) > 1 and extra[1] in (
            "status", "prepare-relay", "cutover-relay", "rollback-relay", "reopen-relay", "install", "upgrade"
        ), "Unknown candidate node operation")
        if extra[1] == "install":
            require(kind == "agents" and len(extra) >= 4 and extra[2] in
                    ("--migrate-magnus-port", "--rollback-magnus-port") and
                    re.fullmatch("[1-9][0-9]{0,4}", extra[3]) and
                    all(flag in ("--yes", "--non-interactive") for flag in extra[4:]),
                    "Only an existing linked node endpoint can change during candidate verification")
    if extra[:1] == ["emberfold-route"]:
        require(kind == "agents" and (len(extra) == 1 or (len(extra) == 3 and extra[1] == "--apply-plan"
                and re.fullmatch("[a-f0-9]{64}", extra[2]))), "Use the linked Agent route preview or its exact plan")
    require(extra and extra[0] in ("magnus-agent", "emberfold-route", "install", "init", "plan", "join", "leave", "link", "status", "doctor", "add",
            "upgrade", "rollback", "backup", "rehearse", "restore", "post-upgrade", "setup", "agent-servers", "uninstall"),
            "Specify a lab lifecycle command after --")
    forbidden = {"--release", "--manifest", "--signature", "--trust-key", "--config", "--kind",
                 "--relax-auth-limits", "--purge", "--delete-agent-profiles"}
    require(not any(x.split("=")[0] in forbidden for x in extra), "Candidate options cannot be overridden")
    version = meta["target"] + "-" + meta["id"]
    file = manifest(bundle, meta["target"], kind)
    options = ["--config", args.config.resolve(),
               "--release", version, "--manifest", file, "--signature", signature(file),
               "--trust-key", args.trust.resolve()]
    env = candidate_environment(bundle)
    if args.proof:
        require(extra[0] == "doctor", "Only doctor produces an installation proof")
        outside(args.proof, ROOT)
        outside(args.proof, bundle)
    for i, arg in enumerate(extra):
        if arg == "--ops-config":
            require(kind == "agents" and i + 1 < len(extra) and
                    read(Path(extra[i+1]))["release"] == version, "Supply the paired Ops lab config")
    if extra[:2] == ["magnus-agent", "upgrade"]:
        require(extra == ["magnus-agent", "upgrade", "--yes"], "Use candidate magnus-agent upgrade --yes")
        return upgrade_native(bundle, meta, config, file, options, env)
    run(bundle / "controller/hive.sh", *extra, *options, env=env)
    if args.proof:
        base = Path(config["hosts"][config["console"]["host"]]["directory"])
        receipt = read(base / "receipt.json")
        require(receipt["version"] == version and receipt["installation"] == config["installation"]
                and receipt["digest"] == digest(file) and receipt["controllerSourceSHA256"] == meta["controller"]
                and read(base / "transaction.json")["phase"] == "complete", "Unexpected installation receipt")
        write(args.proof, dict(candidate=digest(bundle / "candidate.json"), kind=kind,
              installation=config["installation"], origin=config["console"].get("managementOrigin", config["origin"]),
              manifest=receipt["digest"], plan=receipt["plan"], receipt=digest(base / "receipt.json")))


def check_proofs(bundle, meta, proofs):
    for kind in KINDS:
        proof = proofs[kind]
        require(proof["kind"] == kind and proof["candidate"] == digest(bundle / "candidate.json")
                and proof["manifest"] == digest(manifest(bundle, meta["target"], kind))
                and all(re.fullmatch("[0-9a-f]{64}", proof[k]) for k in ("plan", "receipt")),
                "Doctor evidence does not match this candidate")


def accept(args, meta):
    protected(args.browser)
    outside(args.key, args.bundle)
    lab_key(args.trust, ROOT / "trust/publisher.pub", args.key)
    proofs = {k: read(getattr(args, k)) for k in KINDS}
    check_proofs(args.bundle, meta, proofs)
    # The browser configuration explicitly pins the two credential destinations.
    request = {"proofs": proofs, "settings": read(args.browser)}
    result = run("node", RELEASE / "candidate-browser.mjs", input=json.dumps(request).encode(),
                 stdout=subprocess.PIPE)
    browser = json.loads(result.stdout)
    require(browser == {"ops": True, "agents": True, "callback": True, "scopedCookie": True},
            "Browser checks failed")
    outside(args.evidence, ROOT)
    outside(args.evidence, args.bundle)
    write(args.evidence, dict(candidate=digest(args.bundle / "candidate.json"), commit=meta["commit"],
                              tested=int(time.time()), proofs=proofs, browser=browser))
    sign(args.key, args.evidence)
    print("Signed browser and doctor acceptance", args.evidence)


def normalized(data, target, inputs, images, stable):
    # Only the RC suffix and explicitly mapped registry locations may change.
    # All digest bytes, init images, contract fields and controller pins survive.
    replacements = {}
    for name, ref in images.items():
        if name.startswith("datastore:"):
            components = [key for key, spec in data["components"].items() if spec.get("image") == ref]
            if not components:
                continue
            repositories = {stable["components"][key]["image"].split("@", 1)[0] for key in components}
            require(len(repositories) == 1, f"Inconsistent stable repository for {name}")
            repository = repositories.pop()
        else:
            repository = inputs["products"][name]["image"].rsplit(":", 1)[0]
        replacements[ref] = repository + "@" + ref.split("@", 1)[1]

    def replace(value):
        if isinstance(value, list):
            return [replace(v) for v in value]
        if isinstance(value, dict):
            return {k: replace(v) for k, v in value.items()}
        return replacements.get(value, value)

    return {**replace(data), "version": target}


def promote(args, meta):
    check_sig(args.trust, args.evidence)
    evidence = read(args.evidence)
    check_proofs(args.bundle, meta, evidence["proofs"])
    require(evidence["commit"] == meta["commit"] and evidence["candidate"] == digest(args.bundle / "candidate.json")
            and all(evidence["browser"][k] is True for k in ("ops", "agents", "callback", "scopedCookie")),
            "Missing acceptance for this candidate")
    head = git("rev-parse", "HEAD")
    source_commit(head)
    git("merge-base", "--is-ancestor", meta["commit"], "HEAD")
    dest = args.output.resolve()
    outside(dest, ROOT)
    outside(dest, args.bundle)
    version = meta["target"]
    inputs = read(args.bundle / "inputs.json")
    images = read(args.bundle / "images.json")
    require(not dest.exists(), "Choose a new promotion directory")
    require(not (ROOT / "releases" / (version + ".json")).exists(), "Stable version already exists")
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        staged = Path(tmp) / "release"
        staged.mkdir()
        path = staged / (version + ".inputs.json")
        write(path, inputs)
        run("node", RELEASE / "build-suite-manifest.mjs", "--version", version, "--inputs", path,
            "--output", manifest(staged, version, "ops"), cwd=ROOT)
        for kind in KINDS:
            stable = read(manifest(staged, version, kind))
            tested = normalized(read(manifest(args.bundle, version, kind)), version, inputs, images, stable)
            require(tested == stable, f"Untested {kind} release drift")
        source_commit(head)
        write(staged / "comparison.json", dict(source=meta["commit"], candidate=evidence["candidate"],
              acceptance=digest(args.evidence), controller=meta["controller"], release=inventory(staged)))
        staged.rename(dest)
    print("Unsigned stable inputs and matching manifests only", dest)


def prune(args):
    store = args.store.resolve()
    outside(store, ROOT)
    protected(store)
    require(args.keep >= 1, "Retain at least the newest candidate")
    bundles = []
    for path in store.iterdir():
        if not re.fullmatch(VERSION + r"-rc\.[0-9]+\.[0-9a-f]{12}", path.name):
            continue
        meta = verify(path, args.trust)
        require(path.name == meta["target"] + "-" + meta["id"], "Renamed bundle")
        bundles.append(path)
    for path in sorted(bundles, key=lambda p: p.stat().st_mtime_ns, reverse=True)[args.keep:]:
        if (store / (path.name + ".state")).exists() or (store / (path.name + ".keep")).exists():
            continue
        scan = store / (path.name + ".scan")
        if scan.exists():
            protected(scan)
            require(inventory(scan) == read(path / "candidate.json")["scans"], "Changed scan evidence")
        print("Removing" if args.apply else "Would remove", path)
        if args.apply:
            if scan.exists():
                shutil.rmtree(scan)
            shutil.rmtree(path)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("keygen").add_argument("directory", type=Path)
    for name in ("build", "verify", "guided", "run", "accept", "promote", "prune"):
        p = commands.add_parser(name, allow_abbrev=False)
        p.add_argument("--trust", type=Path, required=True, help="independently pinned lab public key")
        if name in ("build", "prune"):
            p.add_argument("--store", type=Path, required=True)
        else:
            p.add_argument("bundle", type=Path)
        if name in ("build", "accept"):
            p.add_argument("--key", type=Path, required=True)
        if name in ("accept", "promote"):
            p.add_argument("--evidence", type=Path, required=True)
        if name == "verify":
            p.add_argument("--fleet-pins", type=Path, help="Compare the signed pair with reviewed Magnus and HiveXUI pins")
        if name == "build":
            p.add_argument("--commit", required=True)
            p.add_argument("--version", required=True, help="intended next stable version")
            p.add_argument("--number", type=int, required=True)
            p.add_argument("--inputs", type=Path)
            p.add_argument("--images", type=Path)
            p.add_argument("--publisher-list-signature", type=Path,
                           help="Detached stable signature for the exact reviewed extension list")
        if name == "run":
            p.add_argument("--config", type=Path, required=True)
            p.add_argument("--proof", type=Path)
            p.add_argument("extra", nargs=argparse.REMAINDER)
        if name == "guided":
            p.add_argument("--kind", choices=KINDS, required=True)
        if name == "accept":
            for option in (*KINDS, "browser"):
                p.add_argument("--" + option, type=Path, required=True)
        if name == "promote":
            p.add_argument("--output", type=Path, required=True)
        if name == "prune":
            p.add_argument("--keep", type=int, default=3)
            p.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    if args.action == "keygen":
        return keygen(args.directory)
    if args.action == "build":
        return build(args)
    if args.action == "prune":
        return prune(args)
    meta = verify(args.bundle, args.trust)
    if args.action == "verify":
        if args.fleet_pins:
            verify_fleet(args.bundle, meta["target"], args.trust, args.fleet_pins)
            print("Verified reviewed Magnus, native agent, extension list and both HiveXUI editions", file=sys.stderr)
        print(meta["commit"], meta["target"] + "-" + meta["id"], digest(args.bundle / "candidate.json"))
    else:
        {"guided": guided, "run": invoke, "accept": accept, "promote": promote}[args.action](args, meta)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Candidate failed: {error}")
