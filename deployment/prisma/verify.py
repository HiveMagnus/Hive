"""Verify the active Cargo graph and every shipped ELF independently."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zlib


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify_graph(pairs):
    packages = {}
    for name, version in pairs:
        packages.setdefault(name, set()).add(version)
    forbidden = {"telemetry", "zstd", "zstd-safe", "zstd-sys", "failure", "hickory-proto",
                 "hickory-resolver", "openssl-src"}
    check(not forbidden.intersection(packages), f"unsafe dependencies: {forbidden.intersection(packages)}")
    for name, expected in {
        "openssl": "0.10.82",
        "postgres-protocol": "0.6.12",
        "rustls-webpki": "0.103.17",
        "libz-sys": "1.1.33",
        "libsqlite3-sys": "0.30.1",
        "serde_json": "1.0.157",
    }.items():
        check(packages.get(name) == {expected}, f"{name}: expected only {expected}")


def inspect(path, arch, revision):
    data = path.read_bytes()
    machine = {"amd64": 62, "arm64": 183}[arch]
    check(data[:6] == b'\x7fELF\x02\x01' and int.from_bytes(data[18:20], 'little') == machine,
          f"unexpected ELF header: {path}")
    check(revision.encode() in data, "source revision missing")
    for marker in (b'ZSTD_decompress', b'zstd_decompress.c', b'zstd-sys-', b'libzstd.so',
                   b'libsqlite3.so', b'libz.so', b'3.46.0\0'):
        check(marker not in data, f"unexpected {marker!r} in {path}")
    check(b'3.55.0\0' in data, f"updated SQLite missing in {path}")
    with tempfile.TemporaryDirectory() as tmp:
        tool = 'aarch64-linux-gnu-objcopy' if arch == 'arm64' else 'objcopy'
        section = Path(tmp) / "dep"
        subprocess.run([tool, '--dump-section', f'.dep-v0={section}', path, Path(tmp) / "copy"],
                       check=True)
        packages = json.loads(zlib.decompress(section.read_bytes()))['packages']
    dynamic = subprocess.check_output(["readelf", "-d", path])
    check(all(lib in dynamic for lib in (b"[libssl.so.3]", b"[libcrypto.so.3]")),
          "engine must link OpenSSL dynamically")
    verify_graph((pkg['name'], pkg['version']) for pkg in packages if pkg.get('kind') != 'build')
    return hashlib.sha256(data).hexdigest(), packages


def active_graph(lines):
    # cargo tree inserts empty lines between the Prisma 6 CLI and Node-API roots.
    for line in lines:
        if line.strip():
            name, version, *_ = line.split()
            yield name, version.removeprefix('v')


def main():
    version = os.environ['VERSION']
    arch = os.environ['TARGETARCH']
    revision = Path('/revision').read_text().strip()
    verify_graph(active_graph(Path('/tree').read_text().splitlines()))
    files = ['schema-engine']
    if version == '6.19.3':
        files.append('libquery_engine.so.node')
    directory = Path('/engines')
    manifest = dict(version=version, revision=revision, platform=f'linux/{arch}',
                    lock=hashlib.sha256(Path('Cargo.lock').read_bytes()).hexdigest(),
                    sqlite='3.55.0', zlib='1.4', sha256={}, dependencies={})
    for filename in files:
        sha, packages = inspect(directory / filename, arch, revision)
        manifest['sha256'][filename] = sha
        manifest['dependencies'][filename] = packages
        print(sha, filename)
    (directory / 'manifest.json').write_text(json.dumps(manifest, sort_keys=True) + '\n')


if __name__ == '__main__':
    main()
