"""Exercise actual controller verification and lab isolation with disposable keys."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import candidate as rc


class CandidateTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.base = Path(cls.tmp.name)
        cls.bundle = cls.base / "bundle"
        cls.bundle.mkdir(mode=0o700)
        cls.root = cls.bundle / "controller"
        cls.root.mkdir()
        cls.key = cls.base / "keys/lab.key"
        cls.trust = cls.base / "keys/lab.pub"
        rc.keygen(cls.key.parent)
        cls.repo = cls.base / "source"
        cls.repo.mkdir()
        for args in [("init", "-q", "-b", "main"), ("remote", "add", "origin", str(cls.repo)),
                     ("-c", "user.email=test@example.com", "-c", "user.name=Fixture",
                      "commit", "-q", "--allow-empty", "-m", "fixture")]:
            rc.run("git", "-C", cls.repo, *args)
        cls.commit = rc.output("git", "-C", cls.repo, "rev-parse", "HEAD").decode()
        files = rc.output("bash", "-c", 'source "$1/scripts/suite/controller.sh"; hive_runtime_files',
                          "test", rc.ROOT)
        for name in files.decode().splitlines() + ["trust/publisher.pub"]:
            (cls.root / name).parent.mkdir(exist_ok=True, parents=True)
            shutil.copy(rc.ROOT / name, cls.root / name)
        controller = rc.output("bash", "-c",
                               'export HIVE_ROOT="$1"; source "$1/scripts/suite/controller.sh"; hive_controller_digest',
                               "test", cls.root).decode()
        cls.version = "4.0.9"
        ident = "rc.1." + cls.commit[:12]
        cls.label = cls.version + "-" + ident
        for kind in rc.KINDS:
            path = rc.manifest(cls.bundle, cls.version, kind)
            path.parent.mkdir(exist_ok=True)
            data = rc.read(rc.manifest(rc.ROOT / "releases", cls.version, kind))
            rc.write(path, dict(data, controllerSHA256=controller, version=cls.label))
            cls.seal(path)
        index = cls.bundle / "candidate.json"
        rc.write(index, dict(schema=1, id=ident, target=cls.version, commit=cls.commit,
                             controller=controller, files=rc.inventory(cls.bundle), key=rc.sha(rc.public(cls.trust))))
        cls.seal(index)

    @classmethod
    def seal(cls, path):
        rc.run("openssl", "pkeyutl", "-sign", "-inkey", cls.key, "-rawin", "-in", path,
               "-out", rc.signature(path))

    def test_reviewed_fleet_cutover(self):
        # A correctly signed lab pair may still use the wrong published tag,
        # swapped UI editions or the old native agent. Check the review separately.
        pins = rc.RELEASE / "fleet-pins/magnus-5.0.0-hivexui-0.31.0.json"
        review = rc.read(pins)
        directory = self.base / "fleet"
        shutil.copytree(self.bundle, directory)
        ops = rc.manifest(directory, self.version, "ops")
        agents = rc.manifest(directory, self.version, "agents")
        server, linked = rc.read(ops), rc.read(agents)
        native = {"name": "@hivemagnus/magnus-agent", "version": "5.0.0",
                  "integrity": review["magnus"]["agentIntegrity"]}
        server["components"]["magnus"].update(agentPackage=native, reviewedExtensions=review["reviewedExtensions"],
                                               upgrade=review["magnus"]["upgrade"])
        linked.update(agentPackage=native, reviewedExtensions=review["reviewedExtensions"])
        products = {}
        for doc, name, image, version, digest in (
                (server, "magnus", "magnus-server", "5.0.0", review["magnus"]["server"]),
                (server, "magnus-gateway", "magnus-fleet-gateway", "5.0.0", review["magnus"]["gateway"]),
                (server, "hivexui", "hivexui-ops", "0.31.0", review["hivexui"]["ops"]),
                (linked, "hivexui-agents", "hivexui-agents", "0.31.0", review["hivexui"]["agents"])):
            repo = "ghcr.io/hivemagnus/" + image
            products[name] = dict(version=version, image=repo + ":" + version,
                                  platforms=["linux/amd64", "linux/arm64"])
            doc["components"]["hivexui" if doc is linked else name].update(version=version, image=repo + "@" + digest)
        products["magnus"]["embermendProtocol"] = 1
        service = server["components"]["magnus"]
        service["initialization"]["image"] = service["image"]
        source = rc.ROOT / "releases/4.0.20.reviewed-extensions.json"
        extension = directory / (self.version + ".reviewed-extensions.json")
        shutil.copyfile(source, extension)
        self.seal(extension)
        listing = rc.read(source)
        listing.pop("schema")
        inputs = directory / "inputs.json"
        rc.write(inputs, dict(products=products, magnusAgent=native, reviewedExtensions=listing))
        ops.write_text(json.dumps(server))
        agents.write_text(json.dumps(linked))

        index = directory / "candidate.json"
        def verify():
            for file in (ops, agents):
                self.seal(file)
            index.write_text(json.dumps(dict(rc.read(index), files=rc.inventory(directory))))
            self.seal(index)
            rc.verify(directory, self.trust)
            rc.verify_fleet(directory, self.version, self.trust, pins)
        verify()
        for file, fields, wrong in (
                (ops, ["components", "magnus", "image"], "ghcr.io/hivemagnus/magnus-server@sha256:" + "0" * 64),
                (ops, ["components", "magnus-gateway", "version"], "4.8.3"),
                (ops, ["components", "magnus", "upgrade", "minUpgradeFrom"], "3.7.0"),
                (ops, ["components", "magnus", "upgrade", "removedEnvironment"], []),
                (ops, ["components", "magnus", "initialization", "image"], "wrong"),
                (ops, ["components", "magnus", "embermendProtocol"], 0),
                (agents, ["components", "hivexui", "image"], server["components"]["hivexui"]["image"]),
                (agents, ["agentPackage", "version"], "4.8.3"),
                (agents, ["agentPackage", "integrity"], "sha512-" + "A" * 86 + "=="),
                (agents, ["reviewedExtensions", "sha256"], "0" * 64),
                (inputs, ["products", "magnus", "platforms"], ["linux/amd64"]),
                (inputs, ["products", "hivexui", "image"], "ghcr.io/hivemagnus/hivexui:0.31.0"),
                (inputs, ["reviewedExtensions", "entries"], [])):
            with self.subTest(fields=fields):
                original = file.read_bytes()
                data = rc.read(file)
                parent = data
                for key in fields[:-1]:
                    parent = parent[key]
                parent[fields[-1]] = wrong
                file.write_text(json.dumps(data))
                try:
                    with self.assertRaises(ValueError):
                        verify()
                finally:
                    file.write_bytes(original)
        # Even a valid inventory signature cannot substitute for the list's own signature.
        rc.signature(extension).write_bytes(b"0" * 64)
        with self.assertRaises(subprocess.CalledProcessError):
            verify()

    def test_clean_exact_main(self):
        with patch.object(rc, "ROOT", self.repo):
            rc.source_commit(self.commit)
            with self.assertRaises(ValueError):
                rc.source_commit("0" * 40)
            dirty = self.repo / "untracked"
            dirty.touch()
            with self.assertRaises(ValueError):
                rc.source_commit(self.commit)
            dirty.unlink()
            rc.run("git", "-C", self.repo, "switch", "-qc", "topic")
            with self.assertRaises(ValueError):
                rc.source_commit(self.commit)

    def test_leave_uses_the_linked_manifest_and_keeps_confirmation(self):
        config = self.base / "leave.json"
        rc.write(config, dict(kind="agents", hosts=dict(control=dict(target="local"))))
        args = SimpleNamespace(config=config, extra=["--", "leave"], bundle=self.bundle,
                               proof=None, trust=self.trust)
        with patch.object(rc, "run") as runner:
            rc.invoke(args, rc.read(self.bundle / "candidate.json"))
            command = runner.call_args.args
            self.assertEqual(command[1], "leave")
            self.assertNotIn("--yes", command)
            self.assertIn(self.bundle / "agents/4.0.9.json", command)
            args.extra.append("--purge")
            with self.assertRaises(ValueError):
                rc.invoke(args, rc.read(self.bundle / "candidate.json"))
            runner.assert_called_once()

    def test_emberfold_route_uses_only_the_linked_candidate_and_exact_confirmation(self):
        config = self.base / "route.json"
        args = SimpleNamespace(config=config, bundle=self.bundle, proof=None, trust=self.trust)
        for kind in ("agents", "ops"):
            config.unlink(missing_ok=True)
            rc.write(config, dict(kind=kind, hosts=dict(control=dict(target="local"))))
            for flags in ([], ["--apply-plan", "a" * 64], ["--yes"], ["--apply-plan", "invalid"]):
                args.extra = ["emberfold-route", *flags]
                with patch.object(rc, "run") as runner:
                    if kind == "agents" and (not flags or flags[-1] == "a" * 64):
                        rc.invoke(args, rc.read(self.bundle / "candidate.json"))
                        self.assertIn(self.bundle / "agents/4.0.9.json", runner.call_args.args)
                    else:
                        with self.assertRaises(ValueError):
                            rc.invoke(args, rc.read(self.bundle / "candidate.json"))
                        runner.assert_not_called()

    def test_detached_extension_approval_requires_exact_publisher_and_bytes(self):
        with tempfile.TemporaryDirectory() as scratch:
            folder = Path(scratch)
            listing = folder / "4.0.9.reviewed-extensions.json"
            listing.write_text("fixture")
            rc.sign(self.key, listing)
            rc.signature(listing).chmod(0o600)
            rc.verify_list_approval(folder, "4.0.9", self.trust, rc.signature(listing))
            self.assertIn(listing.name + ".publisher.sig", rc.inventory(folder))
            with self.assertRaises(subprocess.CalledProcessError):
                rc.verify_list_approval(folder, "4.0.9", self.root / "trust/publisher.pub")
            listing.write_text("changed")
            with self.assertRaises(subprocess.CalledProcessError):
                rc.verify_list_approval(folder, "4.0.9", self.trust)

    def test_wrong_key_and_modified_pair(self):
        rc.verify(self.bundle, self.trust)
        wrong = self.base / "wrong"
        rc.keygen(wrong)
        with self.assertRaises(subprocess.CalledProcessError):
            rc.verify(self.bundle, wrong / "lab.pub")
        with self.assertRaises(ValueError):
            rc.lab_key(self.trust, self.trust)
        for path in [self.root / "hive.sh", self.bundle / "agents/4.0.9.json",
                     self.bundle / "4.0.9.json.sig"]:
            original = path.read_bytes()
            try:
                path.write_bytes(original + b" ")
                with self.assertRaises(ValueError):
                    rc.verify(self.bundle, self.trust)
            finally:
                path.write_bytes(original)
        link = self.bundle / "link"
        link.symlink_to(self.trust)
        try:
            with self.assertRaises(ValueError):
                rc.verify(self.bundle, self.trust)
        finally:
            link.unlink()

    def test_guided_selects_the_verified_role_in_a_terminal(self):
        meta = rc.verify(self.bundle, self.trust)
        args = SimpleNamespace(bundle=self.bundle, trust=self.trust, kind="agents")
        with patch.object(rc.os, "isatty", return_value=False), patch.object(rc, "run") as runner:
            with self.assertRaisesRegex(ValueError, "requires a terminal"):
                rc.guided(args, meta)
            runner.assert_not_called()
        with patch.object(rc.os, "isatty", return_value=True), patch.object(rc, "run") as runner:
            rc.guided(args, meta)
            command = runner.call_args.args
            self.assertEqual(command[1:4], ("install", "--kind", "agents"))
            self.assertIn(rc.manifest(self.bundle, self.version, "agents"), command)
            self.assertIn(self.trust, command)
            self.assertNotIn("--config", command)
            self.assertEqual(runner.call_args.kwargs["env"]["HIVE_SETUP_CANDIDATE"], "yes")

    def test_guided_preparation_requires_a_matching_signed_controller(self):
        file = rc.manifest(self.bundle, self.version, "ops")
        script = ('HIVE_ROOT=$1; source "$1/scripts/suite/controller.sh"; '
                  'source "$1/scripts/suite/guided-setup.sh"; shift; '
                  'hive_setup_verify_candidate "$@"')
        command = ["bash", "-c", script, "test", self.root, self.label]
        rc.run(*command, "ops", file, rc.signature(file), self.trust)
        mismatched = self.base / "other-controller.json"
        rc.write(mismatched, dict(rc.read(file), controllerSHA256="0" * 64))
        self.seal(mismatched)
        for kind, candidate_file, sigfile in (
            ("agents", file, rc.signature(file)),
            ("ops", mismatched, rc.signature(mismatched)),
            ("ops", file, rc.signature(mismatched)),
        ):
            self.assertNotEqual(subprocess.call(command + [kind, candidate_file, sigfile, self.trust]), 0)

    def test_native_upgrade_only_updates_an_existing_candidate_binding(self):
        meta = rc.verify(self.bundle, self.trust)
        folder = self.base / "active"
        folder.mkdir()
        args = SimpleNamespace(bundle=self.bundle, trust=self.trust, config=folder / "installation.json",
                               extra=["magnus-agent", "upgrade", "--yes"], proof=None)
        origin = "https://ops.example.test"
        config = dict(kind="agents", release=self.label, installation="agents", ops=dict(url=origin),
                      console=dict(host="local"), hosts=dict(local=dict(target="local", directory=str(folder))))
        rc.write(args.config, config)
        file = rc.manifest(self.bundle, self.version, "agents")
        rc.write(folder / "transaction.json", dict(phase="complete"))
        rc.write(folder / "receipt.json", dict(version=self.label, controllerSourceSHA256=meta["controller"],
                                               installation="agents", digest=rc.digest(file), plan="1"*64))
        identity = dict(state="bound", nodeId="fixture", keyFingerprint="fixture")
        before = dict(installedVersion="4.5.0", service="active", controlApiUrl=origin, nodeCredential=identity)
        after = dict(before, installedVersion=rc.read(file)["agentPackage"]["version"])
        link = dict(status="active", serverId="agents")

        def trial(old=before, new=after, plan="1"*64, connection=link):
            results = [dict(planDigest=plan), connection, old, {}, new]
            return patch.object(rc, "run", side_effect=[SimpleNamespace(stdout=json.dumps(x)) for x in results])

        with trial() as commands:
            rc.invoke(args, meta)
            self.assertEqual(commands.call_count, 5)
            change = commands.call_args_list[3]
            self.assertEqual(change.args[1:5], ("magnus-agent", "install", "--yes", "--non-interactive"))
            self.assertIn(file, change.args)
            self.assertIn(self.trust, change.args)
            self.assertEqual(change.kwargs["stdin"], subprocess.DEVNULL)
        for options in (dict(plan="2"*64), dict(connection=dict(link, status="pending")),
                        dict(connection=dict(link, serverId="other")), dict(old=dict(before, service="inactive")),
                        dict(old=dict(before, nodeCredential=dict(identity, state="unbound"))),
                        dict(old=dict(before, controlApiUrl="https://other.example.test")),
                        dict(old=after), dict(old=dict(before, installedVersion="4.9.0")),
                        dict(old=dict(before, installedVersion="3.5.0"))):
            with self.subTest(options=options), trial(**options) as commands, self.assertRaises(ValueError):
                try:
                    rc.invoke(args, meta)
                finally:
                    self.assertLessEqual(commands.call_count, 3)
        for changed in (before, dict(after, nodeCredential=dict(identity, nodeId="different")),
                        dict(after, nodeCredential=dict(identity, keyFingerprint="different"))):
            with trial(new=changed), self.assertRaises(ValueError):
                rc.invoke(args, meta)
        for flags in ([], ["--yes", "--host", "other"], ["--yes", "--enrollment-token-file", "secret"]):
            args.extra = ["magnus-agent", "upgrade", *flags]
            with trial() as commands, self.assertRaises(ValueError):
                rc.invoke(args, meta)
            commands.assert_not_called()

    def test_controller_plans_and_stable_isolation(self):
        for kind in rc.KINDS:
            path = rc.manifest(self.bundle, self.version, kind)
            config = self.base / (kind + ".json")
            helper = rc.RELEASE / "check-suite-release.sh"
            template = helper.read_text().split("installation() {", 1)[1].split("\n}", 1)[0]
            config.write_bytes(rc.output("bash", "-ec", 'root=$1; target=$2; installation() {' +
                                         template + '\n}\ninstallation "$3" core', "test", rc.ROOT, self.label, path))
            doc = rc.read(config)
            doc["hosts"]["control"]["target"] = "local"
            config.write_text(json.dumps(doc))
            cmd = [rc.RELEASE / "candidate.py", "run", "--config", config, "--trust",
                   self.trust, self.bundle, "--", "plan", "--non-interactive"]
            plan = json.loads(rc.output(*cmd))
            self.assertEqual((kind, self.label), (plan["kind"], plan["release"]))
            for override in [("--release", "latest"), ("--trust-key", str(self.trust))]:
                self.assertNotEqual(subprocess.call(cmd + list(override), stderr=subprocess.DEVNULL), 0)
            for args in (["install", "--enrollment-token-file", "unexpected"],
                         ["issue-node-token", "recipient", "server"],
                         ["install", "--migrate-magnus-port", "4000", "--host", "other"]):
                rejected = subprocess.run(cmd[:-2] + ["magnus-agent", *args], capture_output=True)
                self.assertNotEqual(rejected.returncode, 0)
                self.assertIn(b"candidate", rejected.stderr.lower())
            result = subprocess.run([self.root / "hive.sh", "plan", "--config", config, "--non-interactive",
                                     "--manifest", path, "--release", self.label], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"signature verification failed", result.stderr.lower())

    def test_acceptance_binds_both_manifests(self):
        meta = rc.verify(self.bundle, self.trust)
        proofs = {kind: dict(kind=kind, candidate=rc.digest(self.bundle / "candidate.json"),
                             manifest=rc.digest(rc.manifest(self.bundle, self.version, kind)),
                             plan="1" * 64, receipt="2" * 64) for kind in rc.KINDS}
        rc.check_proofs(self.bundle, meta, proofs)
        proofs["agents"]["manifest"] = proofs["ops"]["manifest"]
        with self.assertRaises(ValueError):
            rc.check_proofs(self.bundle, meta, proofs)

    def test_retention_is_opt_in_and_skips_deployments(self):
        store = self.base / "retention"
        store.mkdir()
        for number in range(1, 5):
            copy = store / self.label.replace("-rc.1.", f"-rc.{number}.")
            shutil.copytree(self.bundle, copy)
            index = copy / "candidate.json"
            doc = rc.read(index)
            doc["id"] = doc["id"].replace("rc.1.", f"rc.{number}.")
            for kind in rc.KINDS:
                path = rc.manifest(copy, self.version, kind)
                path.write_text(json.dumps(dict(rc.read(path), version=copy.name)))
                self.seal(path)
            index.write_text(json.dumps(dict(doc, files=rc.inventory(copy))))
            self.seal(index)
            os.utime(copy, (number, number))
            if number == 2:
                (store / (copy.name + ".state")).mkdir()
            elif number == 3:
                (store / (copy.name + ".keep")).touch()
        options = SimpleNamespace(trust=self.trust, store=store, apply=False, keep=1)
        rc.prune(options)
        self.assertTrue((store / self.label).exists())
        options.apply = True
        rc.prune(options)
        self.assertFalse((store / self.label).exists())
        self.assertEqual(len(list(store.glob("*/candidate.json"))), 3)

    def test_promotion_keeps_dependency_digest(self):
        inputs = {"products": {"example": {"image": "ghcr.io/example/example:1.2.3"}}}
        image = "registry.example.com:5000/team/example@sha256:" + "a" * 64
        stable = rc.normalized({"image": image, "version": self.label}, self.version, inputs, {"example": image}, {})
        self.assertEqual(stable["image"], "ghcr.io/example/example@sha256:" + "a" * 64)
        self.assertNotEqual(stable["image"], "ghcr.io/example/example@sha256:" + "b" * 64)

    def test_promotion_keeps_datastore_digest_and_contract(self):
        tested = "registry.example.com/team/hive-redis@sha256:" + "a" * 64
        stable = "ghcr.io/example/hive-redis@sha256:" + "b" * 64
        data = {"version": self.label, "components": {"example-redis": {
            "image": tested, "storageFormat": "redis-aof-v1",
        }}}
        expected = {"components": {"example-redis": {"image": stable}}}
        images = {"datastore:redis": tested}
        promoted = rc.normalized(data, self.version, {}, images, expected)
        self.assertEqual(promoted["components"]["example-redis"], {
            "image": "ghcr.io/example/hive-redis@sha256:" + "a" * 64,
            "storageFormat": "redis-aof-v1",
        })
        other_role = {"version": self.label, "components": {}}
        self.assertEqual(rc.normalized(other_role, self.version, {}, images, other_role),
                         {"version": self.version, "components": {}})


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
