"""Check embedded libzstd in release ELFs without executing image code.

Run alongside the package scanner and Qdrant's separate build verification.
Input is the verified Ops manifest. Requires Docker with buildx, jq and readelf.
Only paths, identities and evidence are reported. No filesystem is extracted.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tarfile
import tempfile

ARCHES = ("amd64", "arm64")
DIGEST = r"sha256:[a-f0-9]{64}"
HERE = Path(__file__).resolve().parent
# Match actual embedded Node bytes and the separately reviewed PostgreSQL engines.
elf = runpy.run_path(str(HERE / "check-qdrant.py"))
ENGINE_PINS = json.loads((HERE / "prisma-binaries.json").read_text())
# On each architecture of the pinned hive-node-runtime compare process.versions.zstd
# and SHA-256 of process.execPath in an isolated container before adding a new pin.
NODE_RUNTIME = "ghcr.io/hivemagnus/hive-node-runtime:26.15.1-1@sha256:14e2fc452bcad0b0a343da1286384710b0046c3911e6e09202ff632e410ef2cc"
NODE_HASHES = {
    "amd64": "8d6c23efd53826dd23137d83c44b504c0909357067947bfc3245513ad42027c6",
    "arm64": "0a641ff36b2298049753e28ff4b53a89d94d2047eff914307920861278f21ce3",
}
# These identities are evidence of affected copies, never exceptions.
# Check zstd-sys (not zstd-safe's version suffix) in prisma/prisma-engines
# at the engine commit reported by the schema CLI or query library.
PRISMA = {
    "c2990dca591cba766e3b7ef5d9e8a84796e47ab7": {
        "a2924eab1c78a0a7bb67edac5738939fa10589ef073af5542f53812a22e4a7d8",
        "3de76598179b95c6910e28547ee3af9236d978cd3e0917b63a3b531f84bfb8d0",
        "5d42b181631fd20bb0ecc5abcdba72575e7f467a0d52f4d5ef1ff28f0c74e6e9",
        "95ebf7a1c1b2378d66c9e0974e929736344381f82e0a1fb1b9a7e7fef91cef22",
    },
    "d1b3f377ca835d73fd50954a5e22128b9ebdd6b8": {
        "7116e00278a793ee13db6f0a732c1aaec10f795a37bc02e3a7df3b06b2f1311f",
        "81d8f205f0e6ed3240d0bebf2e45a85646dca2c8acb2679781832d5ace7876ce",
    },
    "3c6e192761c0362d496ed980de936e2f3cebcd3a": {
        "94eeddaaa41a25561feeefa56c054c95bc59cf0b219a86189afccf400adf8a8e",
        "5161008220716d697e81f4b7132a0a4b4be6e5be5675a94e937c24b279e637f8",
    },
}


def run(*args):
    return subprocess.check_output(args)


def pins(manifest):
    paths = run("bash", HERE / "release-manifests.sh", "list", manifest).decode().splitlines()
    images = set()
    for path in paths:
        document = json.loads(Path(path).read_bytes())
        for component in document["components"].values():
            images.add(component["image"])
            if "initialization" in component:
                images.add(component["initialization"]["image"])
    # Private candidate images use the release builder's registry grammar.
    # Public releases must always resolve under the organization namespace.
    lab = re.fullmatch(r"[0-9]+[.][0-9]+[.][0-9]+-rc[.][1-9][0-9]{0,8}[.][a-f0-9]{12}",
                       json.loads(Path(manifest).read_bytes()).get("version", ""))
    prefix = (r"[a-z0-9][a-z0-9.-]*(?::[0-9]{1,5})?/(?:[a-z0-9][a-z0-9._-]*/)*"
              if lab else r"ghcr\.io/hivemagnus/")
    if not images or not all(re.fullmatch(prefix + r"[a-z0-9-]+@" + DIGEST, i) for i in images):
        raise ValueError("Expected pinned suite image indexes")
    return sorted(images)


def children(image, raw):
    name, digest = image.split("@")
    if digest != "sha256:" + hashlib.sha256(raw).hexdigest():
        raise ValueError("Release index digest mismatch")
    for arch in ARCHES:
        matches = [m["digest"] for m in json.loads(raw)["manifests"]
                   if m.get("platform", {}).get("os") == "linux"
                   and m["platform"].get("architecture") == arch]
        if len(matches) != 1 or not re.fullmatch(DIGEST, matches[0]):
            raise ValueError(f"Expected one pinned linux/{arch} manifest")
        yield arch, name + "@" + matches[0]


def native_evidence(data):
    """Distinguish linked code from ordinary imports and incidental text."""
    traces = all(b"ZSTD_trace_decompress_" + s in data for s in (b"begin", b"end"))
    errors = (b"Unknown frame descriptor\0" in data
              and b"Frame requires too much memory for decoding\0" in data
              and b"Dictionary mismatch\0" in data)
    if not (traces or errors or b"ZSTD_decompress" in data):
        return None
    with tempfile.NamedTemporaryFile() as binary:
        binary.write(data)
        binary.flush()
        dynamic = run("readelf", "-Wd", binary.name)
        if b"(SONAME)" in dynamic and re.search(rb"\(SONAME\).*\[libzstd\.so(\.\d+)*\]", dynamic):
            return "shared provider"
        if traces or errors:
            return "trace hooks" if traces else "decoder error table"
        symbols = run("readelf", "-Ws", binary.name)
        for line in symbols.splitlines():
            cols = line.split()
            if (len(cols) >= 8 and cols[3] == b"FUNC" and cols[6] != b"UND"
                    and b"ZSTD_decompress" in cols[7]):
                return "defined decoder"
    return None


def classify(path, data, arch, qdrant):
    sha = hashlib.sha256(data).hexdigest()
    if qdrant and path == "qdrant/qdrant":
        try:
            with tempfile.NamedTemporaryFile() as binary:
                binary.write(data)
                binary.flush()
                result = elf["inspect"](Path(binary.name), arch)
            return {"status": "verified", "sha256": sha, "zstd": result["zstd"],
                    "packages": result["packages"]}
        except (ValueError, subprocess.CalledProcessError):
            return {"status": "blocked", "sha256": sha, "reason": "missing or invalid Qdrant evidence"}
    for release in ENGINE_PINS:
        if sha in release["platforms"][arch].values():
            if native_evidence(data):
                raise ValueError("Contradictory Prisma Zstandard evidence")
            with tempfile.NamedTemporaryFile() as binary:
                binary.write(data)
                binary.flush()
                packages = elf["cargo_metadata"](Path(binary.name), arch)[2]
            if any(p["name"] == "zstd-sys" for p in packages):
                raise ValueError("Unexpected Prisma Zstandard dependency")
            return {"status": "verified", "sha256": sha, "zstd": "absent",
                    "source": release["image"], "packages": packages}
    if sha == NODE_HASHES[arch]:
        return {"status": "verified", "sha256": sha, "zstd": "1.6.0", "source": NODE_RUNTIME}
    for commit, hashes in PRISMA.items():
        if sha in hashes:
            return {"status": "blocked", "sha256": sha, "zstd": "1.5.6",
                    "reason": "CVE-2026-124851", "prismaEngines": commit}
    # Recognizable engines must have reviewable provenance even if stripped.
    name = Path(path).name
    if name in ("node", "nodejs") or name.startswith(("schema-engine", "libquery_engine", "query-engine")):
        evidence = "unreviewed native engine"
    else:
        evidence = native_evidence(data)
    if evidence == "shared provider":
        return {"status": "shared package scan", "sha256": sha}
    if evidence:
        return {"status": "blocked", "sha256": sha, "zstd": "unknown", "reason": evidence}
    return None


def inspect_stream(stream, qdrant, arch):
    count, results = 0, []
    with tarfile.open(fileobj=stream, mode="r|", bufsize=1024 * 1024) as archive:
        for item in archive:
            if not item.isfile() or item.size < 4:
                continue
            file = archive.extractfile(item)
            head = file.read(4)
            if head != b"\x7fELF":
                continue
            count += 1
            if item.size > 512 * 1024 * 1024:
                raise ValueError("Oversized ELF needs manual review")
            result = classify(item.name, head + file.read(), arch, qdrant)
            if result:
                results.append({"path": item.name, **result})
    if not count:
        raise ValueError("No ELF binaries in exported image")
    return count, results


def inspect(image, arch, ref):
    platform = "linux/" + arch
    run("docker", "pull", "--quiet", "--platform", platform, ref)
    container = run("docker", "create", "--network", "none", "--platform", platform,
                    ref, "true").decode().strip()
    if not re.fullmatch("[0-9a-f]{64}", container):
        raise ValueError("Invalid container ID")
    try:
        with subprocess.Popen(["docker", "export", container], stdout=subprocess.PIPE) as proc:
            with proc.stdout:
                count, results = inspect_stream(proc.stdout, image.startswith(
                    "ghcr.io/hivemagnus/hive-qdrant@"), arch)
                while proc.stdout.read(1024 * 1024):
                    pass
            if proc.wait():
                raise ValueError("Docker export failed")
    finally:
        run("docker", "rm", "-v", container)
    if image.startswith("ghcr.io/hivemagnus/hive-qdrant@"):
        if sum(f["path"] == "qdrant/qdrant" for f in results) != 1:
            raise ValueError("Qdrant executable missing from index")
    return {"index": image, "platform": platform, "image": ref, "elfCount": count,
            "findings": results}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("report_dir", type=Path)
    args = parser.parse_args()
    args.report_dir.mkdir(parents=True, exist_ok=True)
    report = args.report_dir / "static-zstd.json"
    report.unlink(missing_ok=True)
    records = []
    for image in pins(args.manifest):
        raw = run("docker", "buildx", "imagetools", "inspect", "--raw", image)
        for arch, ref in children(image, raw):
            record = inspect(image, arch, ref)
            records.append(record)
            print(ref, arch, record["elfCount"], "ELFs", flush=True)
    blocked = sum(f["status"] == "blocked" for r in records for f in r["findings"])
    dependencies = {}
    for record in records:
        for finding in record["findings"]:
            if "packages" in finding:
                dependencies[finding["sha256"]] = finding.pop("packages")
    report.write_text(json.dumps({"blocked": blocked, "images": records, "dependencies": dependencies}, indent=2) + "\n")
    print(f"Static Zstd check blocked {blocked} files across {len(records)} platform images. See {report}")
    return int(bool(blocked))


if __name__ == "__main__":
    sys.exit(main())
