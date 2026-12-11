"""Prepare private, unconfigured copies of a verified Hive 3 backup for split rehearsal."""

import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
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


def tree_digest(root):
    if not root.is_dir():
        raise ValueError("Backup tree is incomplete")
    contents = hashlib.sha256()
    files = sorted((file for file in root.rglob("*") if file.is_file()),
                   key=lambda file: os.fsencode(file.relative_to(root)))
    for file in files:
        contents.update(digest(file).encode() + b"  ./" + os.fsencode(file.relative_to(root)) + b"\0")
    return contents.hexdigest()


def read_json(path):
    with path.open("rb") as handle:
        return json.load(handle)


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


def prepare(plan, backup, workspace):
    workspace = workspace.absolute()
    if workspace.resolve() != workspace or workspace.exists():
        raise ValueError("Rehearsal workspace must be a new canonical path")
    if not workspace.parent.is_dir() or workspace.is_relative_to(backup.absolute()):
        raise ValueError("Rehearsal workspace must have an existing parent outside the backup")
    for site in ("ops", "agents"):
        deployment = Path(plan[site]["directory"])
        if workspace.is_relative_to(deployment) or deployment.is_relative_to(workspace):
            raise ValueError("Rehearsal workspace overlaps an installation directory")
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
        if (digest(archive) != receipt["sha256"]
                or tree_digest(ops / "data") != receipt["dataSHA256"]
                or tree_digest(ops / "config") != receipt["configSHA256"]):
            raise ValueError("Restored trees do not match the backup receipt")
        archived_owner = read_json(ops / "installation.json")
        if (any(archived_owner.get(key) != value for key, value in expected_owner.items())
                or archived_owner.get("uuid") != receipt["uuid"]
                or read_json(ops / "receipt.json") != receipt["release"]):
            raise ValueError("Archived installation identity or release does not match the backup receipt")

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

        records = Path(temporary) / "bridge-records"
        records.mkdir(mode=0o700)
        for name in (*RECORDS, "releases"):
            if (ops / name).exists():
                shutil.move(ops / name, records / name)
        for path in (ops, agents, records):
            path.rename(workspace / path.name)
    result = {"schema": 1, "stage": "prepared", "archiveSHA256": receipt["sha256"],
              "sourceRelease": expected_release["release"], "targetRelease": plan["release"]["version"],
              "planDigests": {site: plan[site]["planDigest"] for site in ("ops", "agents")},
              "productsStarted": False, "placements": placements}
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
        print(json.dumps(prepare(read_json(Path(sys.argv[1])), Path(sys.argv[2]), Path(sys.argv[3]))))
    except (KeyError, OSError, ValueError, TypeError, tarfile.TarError, subprocess.SubprocessError) as error:
        sys.exit(f"Hive split rehearsal preparation: {error}")
