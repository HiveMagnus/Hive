#!/usr/bin/env bash
# Definitions only. The existing host transaction lock is held by the caller.

hive_verify_agent_adoption() {
  local checks binding product file expected mode
  [[ "${DOCKER_HOST:-unix:///var/run/docker.sock}" == unix:///var/run/docker.sock &&
     "${DOCKER_CONTEXT:-default}" == default && $(docker context show) == default ]] ||
    die 'Agent adoption must use the host Docker socket'
  checks=$(docker --host unix:///var/run/docker.sock ps -aq --filter "label=com.docker.compose.project=$installation-$host") ||
    die 'The target Agent Docker project could not be inspected'
  [[ -z "$checks" ]] || die 'The target Agent Docker project must be empty'
  command -v python3 >/dev/null || die 'Agent adoption requires Python 3 on the Agent host'
  python3 - "$directory" 3<<<"$input" <<'PY' || return 1
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys

class Refused(ValueError):
    pass

def verify(condition, message):
    if not condition:
        raise Refused(message)

def pairs(entries):
    value = {}
    for key, item in entries:
        verify(key not in value, "Evidence contains a duplicate JSON key")
        value[key] = item
    return value

def read(path, private=True):
    info = path.lstat()
    verify(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and path.resolve() == path
           and (not private or not info.st_mode & 0o077), "Unsafe Agent adoption file")
    with path.open("rb") as file:
        return file.read(64 * 1024 * 1024 + 1)

def document(path, expected=None):
    raw = read(path)
    verify(len(raw) <= 64 * 1024 * 1024
           and (expected is None or hashlib.sha256(raw).hexdigest() == expected),
           "Agent adoption evidence checksum differs")
    return json.loads(raw, object_pairs_hook=pairs)

def checksum(path):
    info = path.lstat()
    verify(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and path.resolve() == path,
           "Unsafe Agent adoption payload file")
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()

def paths(root):
    result = set()
    verify(root.is_dir() and root.resolve() == root, "Unsafe Agent adoption payload directory")
    for path in root.rglob("*"):
        info = path.lstat()
        verify(stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode),
               "Agent adoption payload contains a link or special file")
        result.add(path)
    return result

def payload_path(name, products, apps):
    path = PurePosixPath(name)
    parts = path.parts
    verify(parts and not path.is_absolute() and path.as_posix() == name
           and all(part not in {".", ".."} and "\\" not in part and not re.search(r"[\x00-\x1f\x7f]", part)
                   for part in parts), "Unsafe path in Agent adoption inventory")
    if name in {"data", "config"}:
        return
    if len(parts) >= 2 and parts[0] == "data" and parts[1] in products:
        return
    if name in {f"config/{app}.env" for app in apps} or name in {
            "config/hivemem-qdrant", "config/hivemem-qdrant/qdrant.yaml"}:
        return
    if len(parts) >= 2 and parts[0] == "config" and parts[1] in apps:
        verify(all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", part) for part in parts[2:])
               and (len(parts) == 2 or not re.search(
                   r"(?i)(?:authority|secret|certificate|link|token|tls|identity|initial-account|runtime|^key)",
                   parts[-1])), "Product overlay overlaps its initialized identity")
        return
    raise Refused("Agent adoption inventory contains an unrelated file")

def validate(root, request):
    base = root / "config"
    evidence = base / ".agent-adoption"
    initializer = base / ".initializer"
    link_dir = base / "agent-link"
    adoption = request["agentAdoption"]
    approval = adoption["approval"]
    products = {"emberpath", "hivemem", "hivemem-qdrant"}
    apps = products - {"hivemem-qdrant"}
    verify(root.resolve() == root and request["kind"] == "agents" and request["operation"] == "install"
           and request["bootstrap"] is None and not request["allowMigrations"]
           and set(request["placements"]) == products | {"ingress", "hivexui"}
           and approval["planDigest"] == request["plan"] and approval["manifestSHA256"] == request["digest"],
           "Agent adoption request differs from the reviewed signed plan")
    with Path("/proc/self/mountinfo").open() as mounts:
        for line in mounts:
            mount = Path(re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), line.split()[4]))
            verify(mount == root or not mount.is_relative_to(root), "Agent adoption crosses a nested mount")
    for path in (evidence, initializer, link_dir):
        info = path.lstat()
        verify(stat.S_ISDIR(info.st_mode) and not info.st_mode & 0o077 and path.resolve() == path,
               "Agent adoption evidence must use private canonical directories")
    verify({path.name for path in evidence.iterdir()} == {"held.json", "rehearsal.json", "staged.json", "plan.json"},
           "Agent adoption evidence directory has unexpected files")
    held = document(evidence / "held.json", approval["heldReceiptSHA256"])
    rehearsed = document(evidence / "rehearsal.json", approval["rehearsalReceiptSHA256"])
    staged = document(evidence / "staged.json", approval["stagedReceiptSHA256"])
    planned = document(evidence / "plan.json", approval["targetPlanSHA256"])
    bridge = held["sourceBridge"]
    archive = held["archiveSHA256"]
    verify(held["stage"] == "bridge-held" and held["qualified"] is True
           and re.fullmatch(r"before-split-[0-9]{14}-[a-f0-9]{8}", held["archive"])
           and re.fullmatch(r"[a-f0-9]{64}", archive) and bridge["manifestDigest"] == adoption["sourceManifest"]
           and re.fullmatch(r"[a-f0-9]{64}", bridge["installedPlanDigest"])
           and isinstance(bridge["installationUUID"], str) and bridge["installationUUID"]
           and all(item["archiveSHA256"] == archive and item["sourceBridge"] == bridge
                   for item in (rehearsed, staged))
           and rehearsed["schema"] == 1 and rehearsed["stage"] == "stores-verified" and rehearsed["isolated"] is True
           and rehearsed["identity"]["stage"] == "identity-verified" and rehearsed["identity"]["archiveSHA256"] == archive
           and set(rehearsed["agents"]["services"]) == products and rehearsed["agents"]["migrations"] == [],
           "Agent recovery evidence does not qualify this held source and store set")
    verify(staged["schema"] == 1 and staged["stage"] == "agent-adoption-staged" and staged["activated"] is False
           and staged["reviewSHA256"] == approval["reviewSHA256"] and staged["targetPlanSHA256"] == approval["targetPlanSHA256"]
           and staged["targetDirectory"] == str(root) and staged["targetPlanDigest"] == request["plan"]
           and staged["targetManifestSHA256"] == request["digest"]
           and staged["formats"] == {name: spec["format"] for name, spec in adoption["formats"].items()}
           and planned["planDigest"] == request["plan"] and planned["manifestDigest"] == request["digest"]
           and planned["controllerSourceSHA256"] == request["controllerSourceSHA256"]
           and planned["release"] == request["version"] and planned["kind"] == "agents"
           and planned["installation"] == request["installation"] and planned["origin"] == request["origin"]
           and planned["ops"]["installation"] == planned["tenant"] and planned["ops"]["url"] == request["opsOrigin"]
           and planned["ops"].get("agentServerId", planned["installation"]) == request["agentServerId"],
           "Agent staging receipt and target plan differ")
    init = document(initializer / "receipt.json", staged["targetInitializerSHA256"])
    link = document(link_dir / "bootstrap-link.json", staged["targetLinkSHA256"])
    state = document(link_dir / "agent-link.json", staged["targetLinkStateSHA256"])
    verify(checksum(Path(request["opsCaFile"])) == staged["targetOpsCASHA256"],
           "The approved Ops CA file changed")
    verify(init["version"] == request["version"] and init["manifestSHA256"] == request["digest"]
           and init["controllerSourceSHA256"] == request["controllerSourceSHA256"],
           "Agent adoption requires fresh initialization from this signed release")
    verify(init["schema"] == 1 and init["phase"] == "complete" and init["installation"] == request["installation"]
           and init["host"] == request["host"] and not (link_dir / "left.json").exists()
           and {path.name for path in link_dir.iterdir()} == {"agent-link.json", "bootstrap-link.json"}
           and state["serverId"] == link["serverId"] == request["agentServerId"]
           and state["opsOrigin"] == request["opsOrigin"] and state["origin"] == request["origin"]
           and link["linkProtocol"] == planned["ops"]["linkProtocol"]
           and set(state["products"]) == apps and link["issuer"] == request["opsOrigin"] + "/api/oathweave"
           and link["audiences"] == {app: f"{app}@{request['agentServerId']}" for app in apps},
           "Initialized Agent or its approved Ops link differs")
    required_init = {"runtime.json", "ingress.env", "ingress/Caddyfile", "ingress/console.crt",
                     "ingress/console.key", "ingress/backend-ca.pem", "ingress/link-agent-ca.pem",
                     "hivemem/initial-account.json", "hivemem-qdrant/qdrant.yaml",
                     *(f"{app}.env" for app in apps),
                     *(f"{app}/{item}" for app in apps for item in ("authority.pem", "tls.crt", "tls.key"))}
    verify({str(base / name) for name in required_init}.issubset(init["files"]),
           "The exact fresh initializer file set is incomplete")
    inventory = staged["files"]
    verify(isinstance(inventory, dict) and 0 < len(inventory) <= 200000, "Invalid staged Agent inventory")
    required = {"data", "config", "config/hivemem-qdrant", "config/hivemem-qdrant/qdrant.yaml",
                *(f"data/{name}" for name in products), *(f"config/{app}.env" for app in apps)}
    verify(required.issubset(inventory), "Staged Agent lacks required product mounts")
    for name, entry in inventory.items():
        payload_path(name, products, apps)
        path = root / name
        info = path.lstat()
        verify(path.resolve() == path and 0 <= entry["mode"] <= 0o777,
               "Unsafe initialized Agent payload path")
        if name in {"data", "config"}:
            verify(stat.S_ISDIR(info.st_mode), "Missing staged Agent root")
            continue
        verify(info.st_mode & 0o7777 == entry["mode"] and info.st_uid == entry["uid"] and info.st_gid == entry["gid"],
               "Staged Agent payload permissions or ownership differ")
        if name in {f"data/{product}" for product in products}:
            verify(f"{info.st_uid}:{info.st_gid}" == adoption["formats"][path.name]["user"],
                   "Staged Agent data owner differs from the signed service user")
        if "sha256" in entry:
            verify(info.st_size == entry["bytes"] and checksum(path) == entry["sha256"],
                   "Staged Agent payload bytes differ")
        else:
            verify(stat.S_ISDIR(info.st_mode), "Staged Agent directory differs")
    verify(paths(root / "data") == {root / name for name in inventory if name.startswith("data/")},
           "Agent data contains files outside the reviewed payload")
    expected = {root / name for name in inventory if name.startswith("config/")}
    trusted = set()
    for filename, digest in init["files"].items():
        path = Path(filename)
        verify(path.is_relative_to(base) and path.resolve() == path, "Unsafe initializer artifact path")
        if path in expected:
            verify(path.name in {"emberpath.env", "hivemem.env", "qdrant.yaml"},
                   "Staged payload overlaps an initialized authority file")
        else:
            verify(checksum(path) == digest, "An untouched initialized file changed")
        trusted.add(path)
    for name in products | {"ingress"}:
        config_dir = base / name
        approved = expected | trusted
        parents = {parent for path in approved for parent in path.parents if parent.is_relative_to(config_dir)}
        verify(paths(config_dir) == ({path for path in approved if path.is_relative_to(config_dir)} | parents) - {config_dir},
               "Agent config contains files outside the reviewed initialization and payload")
    verify({path.name for path in base.iterdir()} == products | {
               "emberpath.env", "hivemem.env", "ingress", "ingress.env", "runtime.json",
               ".initializer", "agent-link", ".agent-adoption"},
           "Unexpected files at the Agent config root")

try:
    with os.fdopen(3) as request_file:
        validate(Path(sys.argv[1]), json.load(request_file, object_pairs_hook=pairs))
except Refused as failure:
    print(f"Hive Agent adoption: {failure}", file=sys.stderr)
    sys.exit(1)
except (AttributeError, OSError, TypeError, ValueError, KeyError):
    print("Hive Agent adoption: inaccessible or malformed protected evidence", file=sys.stderr)
    sys.exit(1)
PY
  binding="$directory/config/agent-link/bootstrap-link.json"
  for product in emberpath hivemem; do
    file="$directory/config/$product.env"
    hive_env_check_file "$file" >/dev/null || die 'Staged Agent environment is invalid'
    [[ $(hive_env_get "$file" OATHWEAVE_ISSUER) == "$(jq -er .issuer "$binding")" &&
       $(hive_env_get "$file" OATHWEAVE_JWKS_URL) == "$(jq -er .endpoints.jwks "$binding")" &&
       $(hive_env_get "$file" OATHWEAVE_USERINFO_URL) == "$(jq -er .endpoints.userinfo "$binding")" &&
       $(hive_env_get "$file" OATHWEAVE_AUDIENCE) == "$(jq -er --arg product "$product" '.audiences[$product]' "$binding")" &&
       $(hive_env_get "$file" NODE_EXTRA_CA_CERTS) == /config/authority.pem ]] ||
      die 'Staged Agent environment does not enforce the approved identity binding'
  done
  file="$directory/config/emberpath.env"
  expected=$(jq -er .clientIds.browser "$binding")
  mode=$(hive_env_get "$file" HIVE_ROUTER_AUTH_MODE)
  [[ $(hive_env_get "$file" EMBERPATH_IAM_BRIDGE) == off &&
     $(hive_env_get "$file" EMBERPATH_STEP_UP_AUDIENCES) == "$expected" &&
     ( -z "$mode" || "$mode" == os ) ]] &&
     ! hive_env_has "$file" HIVE_ROUTER_IAM_CLIENT_SECRET &&
     ! hive_env_has "$file" EMBERPATH_HIVEMEM_CLIENT_ID &&
     ! hive_env_has "$file" EMBERPATH_HIVEMEM_CLIENT_SECRET &&
     ! hive_env_has "$directory/config/hivemem.env" HIVEMEM_INITIAL_ACCOUNT_FILE ||
    die 'Staged Agent environment enables legacy authority or first-store initialization'
}
