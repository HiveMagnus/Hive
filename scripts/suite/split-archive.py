"""Prepare private, unconfigured copies of a verified Hive 3 backup for split rehearsal."""

import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile


DIRECTORIES = {"data", "config", "releases", "agents", "agent-profiles", "native-profiles"}
RECORDS = {"compose.json", "receipt.json", "installation.json", "data-formats.json"}
MODEL_SUFFIXES = {".gguf", ".ggml", ".safetensors", ".pt", ".pth"}


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


def tree_checksums(root):
    if not root.is_dir():
        raise ValueError("Backup tree is incomplete")
    return {b"./" + os.fsencode(file.relative_to(root)): digest(file).encode()
            for file in root.rglob("*") if file.is_file()}


def tree_digest(checksums, environment):
    contents = hashlib.sha256()
    paths = b"".join(path + b"\0" for path in checksums)
    ordered = subprocess.run(["sort", "-z"], input=paths, stdout=subprocess.PIPE, check=True, env=environment)
    for relative in ordered.stdout.split(b"\0")[:-1]:
        contents.update(checksums[relative] + b"  " + relative + b"\0")
    return contents.hexdigest()


def legacy_tree_environments():
    # Keep the capture order in historical receipts. In addition to the current locale, try the
    # two legacy orders used by split operators, just as the shell promotion verifier does.
    yield None
    yield dict(os.environ, LC_ALL="C")
    try:
        locales = subprocess.check_output(["locale", "-a"], env=dict(os.environ, LC_ALL="C"))
    except (OSError, subprocess.CalledProcessError):
        return
    for name in locales.splitlines():
        if re.fullmatch(rb"en_US\.(utf8|utf-8)", name, flags=re.IGNORECASE):
            yield dict(os.environ, LC_ALL=name.decode("ascii"))
            return


def trees_match_receipt(root, receipt):
    trees = [(tree_checksums(root / name), receipt[f"{name}SHA256"]) for name in ("data", "config")]
    return any(all(tree_digest(checksums, environment) == expected for checksums, expected in trees)
               for environment in legacy_tree_environments())


def read_json(path):
    with path.open("rb") as handle:
        return json.load(handle)


def identity_baseline(ops):
    database = ops / "data" / "oathweave" / "iam" / "iam.db"
    if not database.is_file():
        return None
    if database.resolve() != database:
        raise ValueError("Unsafe restored Oathweave database path")
    connection = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)
    try:
        connection.execute("BEGIN")
        if connection.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError("The restored Oathweave database did not pass its integrity check")
        checksum = hashlib.sha256()
        counts = {}
        checks = {
            "accounts": "SELECT id, email, username, passwordHash, active FROM users ORDER BY id",
            "passkeys": "SELECT id, userId, credentialId, publicKey FROM webauthn_credentials ORDER BY id",
        }
        for name, statement in checks.items():
            checksum.update(name.encode() + b"\0")
            count = 0
            for row in connection.execute(statement):
                checksum.update(json.dumps(row, ensure_ascii=True, separators=(",", ":")).encode() + b"\n")
                count += 1
            counts[name] = count
        return {**counts, "identitySHA256": checksum.hexdigest()}
    finally:
        connection.close()


def validate_members(archive):
    seen = set()
    with tarfile.open(archive, mode="r|gz") as stream:
        for item in stream:
            path = PurePosixPath(item.name)
            if (not path.parts or path.is_absolute() or ".." in path.parts or "\\" in item.name
                    or path.as_posix() != item.name.rstrip("/") or path in seen
                    or any(ord(character) < 32 for character in item.name)):
                raise ValueError("Unsafe or duplicate archive path")
            if not (item.isfile() or item.isdir()) or item.mode & 0o7000:
                raise ValueError("Archive contains a link, special file or unsafe mode")
            if path.parts[0] not in DIRECTORIES and path.as_posix() not in RECORDS:
                raise ValueError("Archive contains an unexpected member")
            if path.suffix.lower() in MODEL_SUFFIXES:
                raise ValueError("Archive contains an externally managed model")
            seen.add(path)


def private_file(path):
    metadata = path.lstat()
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_mode & 0o077:
        raise ValueError("Backup receipts and archive must be private regular files")


def isolated_workspace(plan, workspace):
    workspace = workspace.absolute()
    if workspace.resolve() != workspace:
        raise ValueError("Rehearsal workspace must have a canonical path")
    for site in ("ops", "agents"):
        deployment = Path(plan[site]["directory"])
        if workspace.is_relative_to(deployment) or deployment.is_relative_to(workspace):
            raise ValueError("Rehearsal workspace overlaps an installation directory")
    return workspace


def plan_digests(plan):
    return {site: plan[site]["planDigest"] for site in ("ops", "agents")}


def source_bridge(plan, owner, release):
    bridge = plan["bridge"]
    uuid, installed_plan = owner.get("uuid"), release.get("plan")
    if (owner.get("schema") != 1
            or any(owner.get(key) != plan["ops"][key] for key in ("installation", "host"))
            or not isinstance(uuid, str) or not uuid
            or release.get("version") != bridge["release"] or release.get("digest") != bridge["manifestDigest"]
            or not isinstance(installed_plan, str) or not re.fullmatch(r"[a-f0-9]{64}", installed_plan)):
        raise ValueError("Recorded bridge ownership or installed plan differs from the signed split source")
    return {"installationUUID": uuid, "manifestDigest": release["digest"], "installedPlanDigest": installed_plan}


def verified_preparation(plan, workspace):
    workspace = isolated_workspace(plan, workspace)
    metadata = workspace.stat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_mode & 0o077 or metadata.st_uid != os.geteuid():
        raise ValueError("The existing rehearsal workspace must be private and operator-owned")
    receipt = workspace / "prepared.json"
    private_file(receipt)
    prepared = read_json(receipt)
    if (prepared.get("stage") != "prepared" or prepared.get("schema") != 1
            or prepared.get("planDigests") != plan_digests(plan)
            or prepared.get("sourceRelease") != plan["bridge"]["release"]
            or prepared.get("targetRelease") != plan["release"]["version"]):
        raise ValueError("Rehearsal receipt does not match the signed split plan")
    if (not isinstance(prepared.get("archiveSHA256"), str)
            or not re.fullmatch(r"[a-f0-9]{64}", prepared["archiveSHA256"])):
        raise ValueError("Rehearsal receipt has no valid archive digest")
    records = workspace / "bridge-records"
    record_metadata = records.lstat()
    if (not stat.S_ISDIR(record_metadata.st_mode) or record_metadata.st_mode & 0o077
            or record_metadata.st_uid != os.geteuid()):
        raise ValueError("Rehearsal bridge records must be a private workspace directory")
    owner, release = records / "installation.json", records / "receipt.json"
    private_file(owner)
    private_file(release)
    bridge = source_bridge(plan, read_json(owner), read_json(release))
    if prepared.get("sourceBridge", bridge) != bridge:
        raise ValueError("Rehearsal source differs from the prepared bridge receipt")
    prepared["sourceBridge"] = bridge
    return workspace, prepared


def verify_identity(plan, workspace):
    workspace, prepared = verified_preparation(plan, workspace)
    before = prepared.get("oathweaveBaseline")
    if before is None:
        raise ValueError("The rehearsal has no archived Oathweave identity baseline")
    after = identity_baseline(workspace / "ops")
    if before != after:
        raise ValueError("Restored Oathweave accounts or passkeys differ from the archived baseline")
    return {"schema": 1, "stage": "identity-verified", "archiveSHA256": prepared["archiveSHA256"],
            "planDigests": plan_digests(plan), "accounts": after["accounts"], "passkeys": after["passkeys"]}


def extend_authority(approved, restored):
    certificate = re.compile(rb"-----BEGIN CERTIFICATE-----\s+([A-Za-z0-9+/=\s]+?)-----END CERTIFICATE-----")
    new = approved.read_bytes()
    old = restored.read_bytes() if restored.exists() else b""
    if certificate.sub(b"", new).strip() or certificate.sub(b"", old).strip():
        raise ValueError("The Agent CA bundle must contain only public certificates")
    new_certificates = certificate.findall(new)
    if len(new_certificates) != 1:
        raise ValueError("The approved Ops CA must be one public certificate")
    normalized = b"".join(new_certificates[0].split())
    if any(b"".join(cert.split()) == normalized for cert in certificate.findall(old)):
        return old
    return (old.rstrip() + b"\n" if old.strip() else b"") + new.strip() + b"\n"


def normalize_promotion_ownership(plan, workspace, kind, compose):
    if kind not in ("ops", "agents"):
        raise ValueError("Invalid split promotion role")
    site = isolated_workspace(plan, workspace) / kind
    installation = Path(plan[kind]["directory"])
    packaged = (installation / "data", installation / "config")
    owners = {}
    for service in compose["services"].values():
        for volume in service.get("volumes", []):
            target = volume["target"]
            if target not in ("/data", "/config"):
                continue
            owner = service["user"]
            if (not re.fullmatch(r"[1-9][0-9]{0,9}:[1-9][0-9]{0,9}", owner)
                    or any(int(identifier) >= 2**32 - 1 for identifier in owner.split(":"))):
                raise ValueError("A promoted service needs a numeric non-root owner")
            source = Path(volume["source"])
            if (volume["type"] != "bind" or str(source) != volume["source"] or ".." in source.parts
                    or not any(source != tree and source.is_relative_to(tree) for tree in packaged)):
                raise ValueError("A promoted bind mount is outside the packaged data and configuration trees")
            restored = site / source.relative_to(installation)
            if restored.resolve() != restored or (restored.exists() and not restored.is_dir()):
                raise ValueError("A promoted bind mount is not a canonical workspace directory")
            if target == "/config" and not restored.is_dir():
                raise ValueError("A promoted configuration directory is missing from its workspace")
            if owners.setdefault(restored, owner) != owner:
                raise ValueError("Promoted service mounts share a directory with different owners")

    # Check the entire claim set before changing any owner. An enclosing claim
    # with the same owner already covers a nested directory.
    shared = set()
    for path, owner in owners.items():
        for parent in path.parents:
            if parent not in owners:
                continue
            if owners[parent] != owner:
                raise ValueError("Promoted service mounts overlap with different owners")
            shared.add(path)
    for path in sorted(owners.keys() - shared):
        # Activation creates empty data directories for genuinely new services.
        if path.is_dir():
            uid, gid = owners[path].split(":")
            subprocess.run(["chown", "-hR", "--", f"+{uid}:+{gid}", str(path)], check=True)


def prepare(plan, backup, workspace):
    workspace = isolated_workspace(plan, workspace)
    if workspace.exists():
        raise ValueError("Rehearsal workspace must be new")
    if not workspace.parent.is_dir() or workspace.is_relative_to(backup.absolute()):
        raise ValueError("Rehearsal workspace must have an existing parent outside the backup")
    if backup.resolve() != backup.absolute() or not backup.is_dir():
        raise ValueError("Backup directory must be a canonical directory")
    receipt_path, archive = backup / "receipt.json", backup / "state.tar.gz"
    private_file(receipt_path)
    private_file(archive)
    receipt = read_json(receipt_path)
    expected_release = plan["bridge"]
    expected_owner = {key: plan["ops"][key] for key in ("installation", "host")}
    if (receipt.get("schema") != 1 or receipt.get("verified") is not True
            or any(receipt.get(key) != value for key, value in expected_owner.items())
            or receipt["release"]["version"] != expected_release["release"]
            or receipt["release"]["digest"] != expected_release["manifestDigest"]
            or not re.fullmatch(r"[a-f0-9]{64}", receipt["sha256"])):
        raise ValueError("Backup receipt does not match the verified source bridge and installation")
    # Legacy stopped receipts omit the mode. A verified online snapshot is still
    # unsuitable for rehearsing the stopped source of a split cutover.
    if receipt.get("mode", "stopped") != "stopped":
        raise ValueError("Split rehearsal requires a stopped bridge backup")
    if digest(archive) != receipt["sha256"]:
        raise ValueError("Backup archive checksum differs")
    validate_members(archive)

    # Keep this directory isolated from either live installation. No archived Compose file,
    # environment file or product is executed by this preparation step.
    workspace.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix=".restore-", dir=workspace) as temporary:
        ops = Path(temporary) / "ops"
        agents = Path(temporary) / "agents"
        ops.mkdir(mode=0o700)
        (agents / "data").mkdir(mode=0o700, parents=True)
        (agents / "config").mkdir(mode=0o700)
        subprocess.run(["tar", "-xzf", str(archive.absolute()), "-C", str(ops),
                        "--no-same-owner", "--no-same-permissions"], check=True)
        if digest(archive) != receipt["sha256"] or not trees_match_receipt(ops, receipt):
            raise ValueError("Restored trees do not match the backup receipt")
        archived_owner = read_json(ops / "installation.json")
        archived_release = read_json(ops / "receipt.json")
        if (any(archived_owner.get(key) != value for key, value in expected_owner.items())
                or archived_owner.get("uuid") != receipt["uuid"]
                or archived_release != receipt["release"]):
            raise ValueError("Archived installation identity or release does not match the backup receipt")
        provenance = source_bridge(plan, archived_owner, archived_release)

        placements = {entry["component"]: entry["action"] for entry in plan["placements"]}
        data = ops / "data"
        archived_services = read_json(ops / "compose.json")["services"]
        if set(archived_services) != placements.keys() or any(
                directory.name not in placements or not directory.is_dir() for directory in data.iterdir()):
            raise ValueError("Archived service or data has no placement in the signed split plan")
        for component, action in placements.items():
            if action != "transfer-to-agents":
                continue
            for path in (Path("data") / component, Path("config") / component,
                         Path("config") / f"{component}.env"):
                if (ops / path).exists():
                    shutil.move(ops / path, agents / path)
        for name in ("agents", "agent-profiles", "native-profiles"):
            if (ops / name).exists():
                shutil.move(ops / name, agents / name)

        identity = identity_baseline(ops)
        records = Path(temporary) / "bridge-records"
        records.mkdir(mode=0o700)
        for name in (*RECORDS, "releases"):
            if (ops / name).exists():
                shutil.move(ops / name, records / name)
        for path in (ops, agents, records):
            path.rename(workspace / path.name)
    result = {"schema": 1, "stage": "prepared", "archiveSHA256": receipt["sha256"],
              "sourceRelease": expected_release["release"], "targetRelease": plan["release"]["version"],
              "planDigests": plan_digests(plan),
              "sourceBridge": provenance, "productsStarted": False, "placements": placements, "oathweaveBaseline": identity}
    staging = workspace / ".prepared.pending"
    with staging.open("x", encoding="utf-8") as handle:
        json.dump(result, handle)
        handle.write("\n")
        handle.flush()
        os.fsync(handle.fileno())
    staging.rename(workspace / "prepared.json")
    return result


if __name__ == "__main__":
    os.umask(0o077)
    try:
        command, plan_file, workspace, *options = sys.argv[1:]
        if command == "extend-authority":
            sys.stdout.buffer.write(extend_authority(Path(plan_file), Path(workspace)))
        else:
            plan = read_json(Path(plan_file))
            if command == "verify-identity":
                result = verify_identity(plan, Path(workspace))
            elif command == "verify-preparation":
                _, result = verified_preparation(plan, Path(workspace))
            elif command == "normalize-promotion-ownership":
                kind, compose = options
                normalize_promotion_ownership(plan, Path(workspace), kind, read_json(Path(compose)))
                result = None
            elif command == "prepare":
                result = prepare(plan, Path(options[0]), Path(workspace))
            else:
                raise ValueError("Unknown split rehearsal action")
            if result is not None:
                print(json.dumps(result))
    except (KeyError, OSError, ValueError, TypeError, sqlite3.Error, tarfile.TarError, subprocess.SubprocessError) as error:
        sys.exit(f"Hive split rehearsal: {error}")
