#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
fixture="$temporary/fixture"
manifest="$ROOT/releases/agents/4.0.1.json"
bridge="$ROOT/releases/3.25.9.json"
python3 - "$fixture" "$manifest" "$bridge" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import stat
import sys

fixture, manifest, bridge = map(Path, sys.argv[1:])
root = fixture / "agent"
base = root / "config"
evidence = base / ".agent-adoption"
initializer = base / ".initializer"
link_dir = base / "agent-link"
data = root / "data"
products = {"emberpath", "hivemem", "hivemem-qdrant"}
apps = products - {"hivemem-qdrant"}
for directory in (evidence, initializer, link_dir, base / "ingress", data,
                  *(base / name for name in products), *(data / name for name in products)):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def write(path, value):
    if not isinstance(value, str):
        value = json.dumps(value)
    path.write_text(value + "\n")
    return path

manifest_data = json.loads(manifest.read_text())
plan = "a" * 64
archive = "b" * 64
review = "c" * 64
server = "fixture-agent"
host = "control"
origin = "https://agents.example.com"
ops = "https://ops.example.com"
issuer = ops + "/api/oathweave"
fingerprint = "01:23:45:67:89:ab:cd:ef"
bootstrap = {}
for name in ("runtime.json", "ingress.env", "ingress/Caddyfile", "ingress/console.crt", "ingress/console.key",
             "ingress/backend-ca.pem", "ingress/link-agent-ca.pem", "hivemem/initial-account.json",
             "hivemem-qdrant/qdrant.yaml", *(f"{app}/{leaf}" for app in apps
                                           for leaf in ("authority.pem", "tls.crt", "tls.key")),
             *(f"{app}.env" for app in apps)):
    path = write(base / name, "initialized output")
    bootstrap[str(path)] = digest(path)
init = write(initializer / "receipt.json",
             {"schema":1,"phase":"complete","installation":server,"host":host,"files":bootstrap,
              "version":"4.0.1","manifestSHA256":digest(manifest),
              "controllerSourceSHA256":manifest_data["controllerSHA256"]})
ops_ca = write(fixture / "ops-ca.pem", "fixture public authority")
audiences = {app:app + "@" + server for app in apps}
endpoints = {part:issuer + "/oauth/" + part for part in ("jwks", "userinfo")}
link = write(link_dir / "bootstrap-link.json", {"serverId":server,"issuer":issuer,"linkProtocol":1,
             "audiences":audiences,"endpoints":endpoints,"clientIds":{"browser":"fixture-browser"}})
state = write(link_dir / "agent-link.json", {"serverId":server,"opsOrigin":ops,"origin":origin,"products":sorted(apps)})
for app in sorted(apps):
    lines = [f"OATHWEAVE_ISSUER={issuer}", f"OATHWEAVE_JWKS_URL={endpoints['jwks']}",
             f"OATHWEAVE_USERINFO_URL={endpoints['userinfo']}", f"OATHWEAVE_AUDIENCE={audiences[app]}",
             "NODE_EXTRA_CA_CERTS=/config/authority.pem"]
    if app=="emberpath":
        lines += ["EMBERPATH_IAM_BRIDGE=off","EMBERPATH_STEP_UP_AUDIENCES=fixture-browser"]
    write(base / (app + ".env"), "\n".join(lines))
qdrant = write(base / "hivemem-qdrant/qdrant.yaml", "service:\n  api_key: fixture-local-key")
for name in products:
    write(data / name / "retained", "fixture prior data")

source = {"installationUUID":"fixture-source-uuid","manifestDigest":digest(bridge),"installedPlanDigest":"d" * 64}
held = write(evidence / "held.json", {"stage":"bridge-held","qualified":True,"archive":"before-split-20260101000000-aabbccdd",
               "archiveSHA256":archive,"sourceBridge":source})
rehearsal = write(evidence / "rehearsal.json", {"schema":1,"stage":"stores-verified","archiveSHA256":archive,
                  "sourceBridge":source,"isolated":True,"agents":{"migrations":[],"services":sorted(products)},
                  "identity":{"stage":"identity-verified","archiveSHA256":archive}})
signed_plan = write(evidence / "plan.json", {"planDigest":plan,"manifestDigest":digest(manifest),
                     "controllerSourceSHA256":manifest_data["controllerSHA256"],"kind":"agents","release":"4.0.1",
                     "installation":server,"origin":origin,"tenant":"fixture-ops","ops":{"installation":"fixture-ops",
                     "url":ops,"agentServerId":server,"linkProtocol":1}})
inventory = {}
for path in (base, data, qdrant.parent, qdrant, *(base / (app + ".env") for app in apps), *data.rglob("*")):
    meta = path.stat()
    entry = {"uid":meta.st_uid,"gid":meta.st_gid,"mode":stat.S_IMODE(meta.st_mode)}
    if path.is_file():
        entry.update({"sha256":digest(path),"bytes":meta.st_size})
    inventory[str(path.relative_to(root))] = entry
formats = {name:manifest_data["components"][name]["storageFormat"] for name in products}
staged = write(evidence / "staged.json", {"schema":1,"stage":"agent-adoption-staged","activated":False,
               "targetPlanSHA256":digest(signed_plan),"targetPlanDigest":plan,"targetManifestSHA256":digest(manifest),
               "archiveSHA256":archive,"reviewSHA256":review,"sourceBridge":source,"targetDirectory":str(root),
               "targetInitializerSHA256":digest(init),"targetLinkSHA256":digest(link),
               "targetLinkStateSHA256":digest(state),"targetOpsCASHA256":digest(ops_ca),
               "formats":formats,"files":inventory})
approval = {"schema":1,"planDigest":plan,"manifestSHA256":digest(manifest),"reviewSHA256":review,
            "heldReceiptSHA256":digest(held),"rehearsalReceiptSHA256":digest(rehearsal),
            "stagedReceiptSHA256":digest(staged),"targetPlanSHA256":digest(signed_plan),"linkKeyFingerprint":fingerprint}
write(fixture / "approval.json", approval)
write(fixture / "request.json",{"directory":str(root),"installation":server,"host":host,"action":"prepare",
      "plan":plan,"version":"4.0.1","digest":digest(manifest),"controllerSourceSHA256":manifest_data["controllerSHA256"],
      "kind":"agents","operation":"install","bootstrap":None,"allowMigrations":False,"origin":origin,
      "opsOrigin":ops,"opsCaFile":str(ops_ca),"agentServerId":server,
      "placements":{service:{} for service in products | {"ingress","hivexui"}},
      "agentAdoption":{"approval":approval,"sourceManifest":digest(bridge),"formats":{
          name:{"format":value,"user":f"{os.getuid()}:{os.getgid()}"} for name,value in formats.items()}}})
components = {}
for name in products | {"hivexui","ingress"}:
    item = {"host":host}
    if name!="hivexui":
        item["configDirectory"]=str(base/name)
    if name in apps | {"ingress"}:
        item["envFile"]=str(base/(name+".env"))
    components[name]=item
write(fixture / "config.json", {"schema":1,"installation":server,"kind":"agents","tenant":"fixture-ops",
      "release":"4.0.1","profile":"custom","origin":origin,"ops":{"url":ops,"installation":"fixture-ops",
      "agentServerId":server,"linkProtocol":1,"caFile":"/run/hive/ops-ca.pem"},
      "hosts":{host:{"target":"local","directory":str(root)}},"components":components,
      "console":{"host":host,"httpsPort":443,"bindAddress":"127.0.0.1","runtimeFile":str(base/"runtime.json")},
      "agents":[],"inference":[],"firewall":{"operators":["127.0.0.1/32"]}})
PY
mock="$temporary/bin"
mkdir "$mock"
cat > "$mock/docker" <<'DOCKER'
#!/usr/bin/env bash
set -Eeuo pipefail
case "$*" in
  'context show') printf 'default\n';;
  '--host unix:///var/run/docker.sock ps -aq --filter label=com.docker.compose.project=fixture-agent-control')
    if [[ "${FIXTURE_RUNNING:-false}" == true ]]; then printf 'existing-container\n'; fi;;
  *) printf 'Unexpected Docker operation: %s\n' "$*" >&2; exit 1;;
esac
DOCKER
chmod 700 "$mock/docker"
export PATH="$mock:$PATH"
unset DOCKER_HOST DOCKER_CONTEXT
request="$fixture/request.json"
root="$fixture/agent"
verifier() (
  set -Eeuo pipefail
  source "$ROOT/scripts/suite/env-file-host.sh"
  source "$ROOT/scripts/suite/agent-adoption-host.sh"
  die() { printf '%s\n' "$*" >&2; exit 1; }
  directory=$root
  installation=fixture-agent
  host=control
  input=$(cat "$request")
  hive_verify_agent_adoption
)
refuses() {
  local needle=$1
  shift
  if ( "$@" ) > "$temporary/log" 2>&1; then fail "Unexpected success: $needle"; fi
  rg -Fq -- "$needle" "$temporary/log" || { cat "$temporary/log" >&2; fail "Wrong refusal: $needle"; }
}
verifier || fail 'Fresh initialized target rejected'
printf 'changed authority\n' > "$fixture/ops-ca.pem"
refuses 'approved Ops CA file changed' verifier
printf 'fixture public authority\n' > "$fixture/ops-ca.pem"
(
  initializer="$root/config/.initializer/receipt.json"
  staged="$root/config/.agent-adoption/staged.json"
  request="$temporary/stale-request.json"
  cp "$initializer" "$temporary/current-initializer.json"
  cp "$staged" "$temporary/current-stage.json"
  jq '.version="4.0.0"' "$initializer" > "$temporary/old-init.json"
  cp "$temporary/old-init.json" "$initializer"
  jq --arg old "$(sha256sum "$initializer" | cut -d ' ' -f1)" '.targetInitializerSHA256=$old' \
    "$staged" > "$temporary/old-stage.json"
  cp "$temporary/old-stage.json" "$staged"
  jq -c --arg old "$(sha256sum "$staged" | cut -d ' ' -f1)" '.agentAdoption.approval.stagedReceiptSHA256=$old' \
    "$fixture/request.json" > "$request"
  refuses 'fresh initialization from this signed release' verifier
  cp "$temporary/current-initializer.json" "$initializer"
  cp "$temporary/current-stage.json" "$staged"
)
FIXTURE_RUNNING=true refuses 'Docker project must be empty' verifier
chmod 644 "$root/data/hivemem/retained"
refuses 'permissions or ownership' verifier
chmod 600 "$root/data/hivemem/retained"
printf 'unreviewed\n' > "$root/config/ingress/unreviewed.caddy"
refuses 'files outside the reviewed initialization' verifier
rm -- "$root/config/ingress/unreviewed.caddy"
printf 'changed\n' > "$root/config/runtime.json"
refuses 'untouched initialized file changed' verifier
printf 'initialized output\n' > "$root/config/runtime.json"
printf '{"revoked":true}\n' > "$root/config/agent-link/left.json"
refuses 'approved Ops link differs' verifier
rm -- "$root/config/agent-link/left.json"
(
  source "$ROOT/scripts/suite/registry.sh"
  source "$ROOT/scripts/suite/agent-adoption.sh"
  die() { printf '%s\n' "$*" >&2; exit 1; }
  hive_die() { die "$@"; }
  HIVE_ROOT=$ROOT
  HIVE_CONFIG="$fixture/config.json"
  HIVE_MANIFEST=$manifest
  HIVE_MANIFEST_DIGEST=$(sha256sum "$manifest" | cut -d ' ' -f1)
  HIVE_PLAN_DIGEST=$(jq -er .plan "$request")
  HIVE_TRUST_KEY="$ROOT/trust/publisher.pub"
  refuses 'needs fresh bootstrap configuration' hive_registry_configuration install
  jq '.bootstrap={}' "$HIVE_CONFIG" > "$fixture/fresh-bootstrap.json"
  HIVE_CONFIG="$fixture/fresh-bootstrap.json" hive_registry_configuration install
  HIVE_AGENT_ADOPTION_FILE="$fixture/approval.json"
  hive_registry_configuration install
  calls="$temporary/calls"
  hive_agent_link() {
    printf '%s\n' "$1" >> "$calls"
    if [[ "$1" == read ]]; then
      jq -nc --arg key "${FIXTURE_FINGERPRINT:-01:23:45:67:89:ab:cd:ef}" \
        '{status:"active",serverId:"fixture-agent",keyFingerprint:$key}'
    fi
  }
  FIXTURE_FINGERPRINT=aa:bb:cc:dd:ee:ff:11:22 refuses 'link is not live and approved' hive_agent_adoption_prepare
  [[ $(cat "$calls") == read ]] || fail 'A wrong live link got as far as describe'
  : > "$calls"
  hive_agent_adoption_prepare
  [[ $(cat "$calls") == $'read\ndescribe' ]] || fail 'Live approval was not checked before refreshing the receipt'
  jq -e --arg source "$(sha256sum "$bridge" | cut -d ' ' -f1)" \
    '.sourceManifest==$source and (.formats|keys)==["emberpath","hivemem","hivemem-qdrant"]' \
    <<< "$HIVE_AGENT_ADOPTION_INPUT" >/dev/null
)
host_runtime() {
  cat "$ROOT/scripts/suite/env-file-host.sh" "$ROOT/scripts/suite/agent-adoption-host.sh" \
      "$ROOT/scripts/suite/host-runtime.sh" | bash -c 'source /dev/fd/3' 3<&0 < "$1"
}
printf 'changed\n' > "$root/data/emberpath/retained"
refuses 'Staged Agent payload bytes differ' host_runtime "$request"
[[ ! -e "$root/installation.json" && ! -e "$root/transaction.json" ]] || fail 'Refused prepare created ownership'
printf 'fixture prior data\n' > "$root/data/emberpath/retained"
host_runtime "$request"
jq -e '.operation=="install" and .phase=="prepared"' "$root/transaction.json" >/dev/null
[[ -f "$root/agent-adoption.$(jq -r .plan "$request").json" ]] || fail 'Approved adoption evidence was not retained'
host_runtime "$request"
jq -c '.action="activate"' "$request" > "$temporary/activate.json"
printf 'late write\n' >> "$root/data/hivemem/retained"
refuses 'Staged Agent payload bytes differ' host_runtime "$temporary/activate.json"
jq -e '.phase=="prepared"' "$root/transaction.json" >/dev/null || fail 'Dirty activation reached the activation phase'
printf '%s\n' 'Passed: explicit Agent adoption binds the live link and signed recovery evidence, preserves the fresh install guard, and refuses dirty prepare and activation.'
