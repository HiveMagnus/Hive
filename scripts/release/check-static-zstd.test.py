import hashlib
import importlib.util
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("gate", Path(__file__).with_name("check-static-zstd.py"))
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

PREFIX = "ghcr.io/hivemagnus/example@sha256:"
IMAGE = PREFIX + "1" * 64


class StaticCheck(unittest.TestCase):
    def test_all_images_including_initialization(self):
        with tempfile.TemporaryDirectory() as tmp:
            ops = Path(tmp) / "test.json"
            agents = ops.parent / "agents" / ops.name
            agents.parent.mkdir()
            ops.write_text(json.dumps({"kind": "ops", "components": {"test": {"image": IMAGE}}}))
            other = PREFIX + "2" * 64
            init = PREFIX + "3" * 64
            agents.write_text(json.dumps({"kind": "agents", "components": {
                "another": {"image": other, "initialization": {"image": init}}}}))
            self.assertEqual(gate.pins(ops), [IMAGE, other, init])
            agents.write_text(agents.read_text().replace(init, "example:latest"))
            with self.assertRaises(ValueError):
                gate.pins(ops)

    def test_controller_helpers_use_verified_runtime(self):
        root = Path(__file__).resolve().parents[1] / "suite"
        for file, key in (("host-runtime.sh", "recovery_image"), ("migrate-native-host.sh", "utility_image")):
            assignments = [line for line in (root / file).read_text().splitlines() if line.startswith(key + "=")]
            self.assertEqual(assignments, [f"{key}='{gate.NODE_RUNTIME}'"])
        self.assertIn(f"'{gate.NODE_RUNTIME}', 'node'", (root / "backup-proof.mjs").read_text())

    def test_loopback_requires_private_candidate_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ops = root / "4.0.15.json"
            agents = root / "agents" / ops.name
            agents.parent.mkdir()
            pin = "127.0.0.1:14815/lab/example@sha256:" + "a"*64
            for version in ("4.0.15", "4.0.15-rc.6.0123456789ab"):
                for path, role in ((ops, "ops"), (agents, "agents")):
                    path.write_text(json.dumps({"kind": role, "version": version,
                                               "components": {"fixture": {"image": pin}}}))
                if "-rc." in version:
                    self.assertEqual(gate.pins(ops), [pin])
                else:
                    with self.assertRaises(ValueError):
                        gate.pins(ops)

    def test_digest_and_platform_closure(self):
        def verify(arches, tamper=False):
            raw = json.dumps({"manifests": [
                {"platform": {"os": "linux", "architecture": a}, "digest": "sha256:" + str(i) * 64}
                for i, a in enumerate(arches)]}).encode()
            index = PREFIX + hashlib.sha256(raw).hexdigest()
            return list(gate.children(index, raw + b" " if tamper else raw))

        self.assertEqual(verify(gate.ARCHES), [("amd64", PREFIX + "0" * 64), ("arm64", IMAGE)])
        for arches in [[], ["amd64"], ["amd64", "arm64", "arm64"]]:
            with self.assertRaises(ValueError):
                verify(arches)
        with self.assertRaises(ValueError):
            verify(gate.ARCHES, True)

    def test_stripped_engines_and_invalid_qdrant(self):
        for name in ("node", "schema-engine-linux", "libquery_engine-x.so.node", "query-engine"):
            self.assertEqual(gate.classify(name, b"", "arm64", True)["status"], "blocked")
        self.assertEqual(gate.classify("qdrant/qdrant", b"", "arm64", True)["status"],
                         "blocked")
        self.assertIsNone(gate.classify("qdrant/qdrant", b"", "arm64", False))

    def test_engine_identity_is_platform_bound(self):
        digest = next(iter(gate.ENGINE_PINS[0]["platforms"]["amd64"].values()))
        with patch.object(gate.hashlib, "sha256") as sha, patch.dict(
                gate.elf, {"cargo_metadata": lambda *_: (None, None, [], {})}):
            sha.return_value.hexdigest.return_value = digest
            self.assertEqual(gate.classify("schema-engine", b"", "amd64", False)["status"], "verified")
            self.assertEqual(gate.classify("schema-engine", b"", "arm64", False)["status"], "blocked")

    def test_exact_bytes_and_architecture(self):
        binary = b"\x7fELFtest"
        digest = hashlib.sha256(binary).hexdigest()
        with patch.dict(gate.NODE_HASHES, amd64=digest):
            self.assertEqual(gate.classify("node", binary, "amd64", False)["zstd"], "1.6.0")
            self.assertEqual(gate.classify("node", binary, "arm64", False)["status"], "blocked")
            self.assertEqual(gate.classify("node", binary + b"x", "amd64", False)["status"], "blocked")
        with patch.dict(gate.PRISMA, commit={digest}):
            self.assertEqual(gate.classify("renamed", binary, "amd64", False)["reason"],
                             "CVE-2026-124851")

    def test_static_dynamic_and_incidental_strings(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "example.so"

            def compile_elf(code, *flags):
                subprocess.run(["cc", "-shared", "-fPIC", *flags, "-o", output, "-xc", "-"],
                               input=code.encode(), check=True)
                return gate.native_evidence(output.read_bytes())

            decoder = "void ZSTD_decompress(void) {}"
            self.assertEqual(compile_elf(decoder), "defined decoder")
            self.assertEqual(compile_elf(decoder, "-Wl,-soname,libzstd.so.1"), "shared provider")
            self.assertIsNone(compile_elf("extern void ZSTD_decompress(void);"
                                          "void fn(void) { ZSTD_decompress(); }"))
            self.assertIsNone(compile_elf('char text[] = "ZSTD_decompress zstd-safe-1.5.2";'))
            self.assertEqual(compile_elf('char a[]="ZSTD_trace_decompress_begin";'
                                         'char b[]="ZSTD_trace_decompress_end";', "-s"), "trace hooks")
            self.assertEqual(compile_elf('char a[]="Unknown frame descriptor";'
                                         'char b[]="Frame requires too much memory for decoding";'
                                         'char c[]="Dictionary mismatch";', "-s"), "decoder error table")

    def test_archive_stream(self):
        stream = BytesIO()
        with tarfile.open(fileobj=stream, mode="w") as archive:
            for name, data in [("docs", b"ZSTD_decompress"), ("node", b"\x7fELFunknown")]:
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, BytesIO(data))
        stream.seek(0)
        count, results = gate.inspect_stream(stream, False, "amd64")
        self.assertEqual(count, 1)
        self.assertEqual(results[0]["status"], "blocked")

    def test_exit_and_report(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(gate, "pins", return_value=[IMAGE]), \
                patch.object(gate, "run"), patch.object(gate, "children", return_value=[("amd64", IMAGE)]), \
                patch.object(gate, "inspect") as inspect, patch.object(sys, "argv", ["check", "test", tmp]):
            for status, rc in [("blocked", 1), ("verified", 0)]:
                inspect.return_value = {"elfCount": 1, "findings": [{"status": status}]}
                self.assertEqual(gate.main(), rc)
                self.assertEqual(json.loads((Path(tmp) / "static-zstd.json").read_text())["blocked"], rc)


if __name__ == "__main__":
    unittest.main()
