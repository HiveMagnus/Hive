"""Verify the shipped Qdrant ELF without running untrusted or foreign code."""
import argparse
import hashlib
import json
import re
import struct
import subprocess
import tempfile
import zlib
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate(packages, machine, code):
    # The pinned toolchains emit mov eax,10600; ret or mov w0,#10600; ret.
    # Check native implementation independently from Cargo's inventory.
    expected = {62: bytes.fromhex("b868290000c3"), 183: struct.pack("<II", 0x52800000 | (10600 << 5), 0xd65f03c0)}
    require(machine in expected and code == expected[machine], "unexpected ZSTD_versionNumber implementation")
    versions = [p["version"] for p in packages if p["name"] == "zstd-sys"]
    require(versions == ["2.2.0+zstd.1.6.0"], "missing, duplicate or unreviewed static Zstandard")
    require(any(p.get("root") and p["name"] == "qdrant" and p["version"] == "1.18.3" for p in packages),
            "unexpected Qdrant source")
    reviewed = {"quinn-proto": "0.11.19", "quinn-udp": "0.5.16", "pulldown-cmark": "0.13.6"}
    for p in packages:
        require(p["name"] != "pyo3", "unexpected Python runtime")
        if p["name"] in reviewed:
            require(p["version"] == reviewed[p["name"]], "unreviewed optional dependency")


def cargo_metadata(path, arch):
    def readelf(flag):
        return subprocess.check_output(["readelf", "-W", flag, str(path)], text=True, env={"LC_ALL": "C"})

    data = path.read_bytes()
    require(data[:6] == b"\x7fELF\x02\x01", "expected little endian ELF64")
    machine, = struct.unpack_from("<H", data, 18)
    require(machine == {"amd64": 62, "arm64": 183}[arch], "wrong architecture")
    require("libzstd" not in readelf("-d"), "unexpected dynamic Zstandard")
    sections = {}
    for line in readelf("-S").splitlines():
        m = re.match(r"\s*\[\s*(\d+)\]\s+(\S+)\s+PROGBITS\s+(\w+)\s+(\w+)\s+(\w+)", line)
        if m:
            idx, name, addr, offset, size = m.groups()
            sections[idx] = (name, int(addr, 16), int(offset, 16), int(size, 16))
    (_, _, start, length), = [s for s in sections.values() if s[0] == ".dep-v0"]
    decoder = zlib.decompressobj()
    inventory = decoder.decompress(data[start:start+length], 4*1024*1024)
    require(decoder.eof and not decoder.unused_data, "invalid Cargo inventory")
    packages = json.loads(inventory)["packages"]
    return data, machine, packages, sections


def inspect(path, arch):
    data, machine, packages, sections = cargo_metadata(path, arch)
    symbols = subprocess.check_output(["readelf", "-Ws", str(path)], text=True, env={"LC_ALL": "C"})
    symbol, = [line.split() for line in symbols.splitlines() if line.endswith(" ZSTD_versionNumber")]
    _, addr, offset, _ = sections[symbol[6]]
    start = offset + int(symbol[1], 16) - addr
    validate(packages, machine, data[start:start+int(symbol[2])])
    require(b"Hive Qdrant supports standalone storage only" in data, "missing standalone guard")
    return {"sha256": hashlib.sha256(data).hexdigest(), "arch": arch, "zstd": "1.6.0", "packages": packages}


def check_image(image, arch):
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "qdrant"
        container = subprocess.check_output(["docker", "create", "--platform", "linux/" + arch, image], text=True).strip()
        try:
            subprocess.run(["docker", "cp", container + ":/qdrant/qdrant", str(binary)], check=True)
            return inspect(binary, arch)
        finally:
            subprocess.run(["docker", "rm", container], stdout=subprocess.DEVNULL, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image")
    parser.add_argument("arch", choices=["arm64", "amd64"])
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    result = check_image(args.image, args.arch)
    args.report.write_text(json.dumps({"image": args.image, **result}, indent=2) + "\n")
    print(args.arch, result["sha256"], "Qdrant 1.18.3 standalone, native Zstandard", result["zstd"])
