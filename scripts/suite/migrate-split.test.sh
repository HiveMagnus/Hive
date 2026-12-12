#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
source "$ROOT/scripts/suite/controller.sh"
source "$ROOT/scripts/suite/test-catalog.sh"
source "$ROOT/scripts/suite/initialize-full-host.sh"
controller="$temporary/controller"
mkdir -p "$controller"/{trust,releases/agents}
(cd "$ROOT"; hive_runtime_files | xargs -d '\n' cp --parents -t "$controller" --)
openssl genpkey -algorithm ED25519 -out "$temporary/publisher.key" >/dev/null 2>&1
openssl pkey -in "$temporary/publisher.key" -pubout -out "$controller/trust/publisher.pub" >/dev/null 2>&1
digest=$(HIVE_ROOT=$controller hive_controller_digest)
fixture_uid=$(id -u)
fixture_gid=$(id -g)
[[ "$fixture_uid" != 0 ]] || fixture_uid=1000
[[ "$fixture_gid" != 0 ]] || fixture_gid=1000
fixture_service_owner="$fixture_uid:$fixture_gid"

jq '
  .installation="fixture-ops" | .origin="https://ops.example.com" | .release="3.90.0" | .profile="custom" |
  .hosts.control.target="local" | .hosts.control.directory="/opt/fixture-ops" | del(.bootstrap) |
  walk(if type=="string" and startswith("/opt/hive/") then "/opt/fixture-ops/"+ltrimstr("/opt/hive/") else . end) |
  reduce ("chattermost", "emberfold", "magnus", "cindertrace", "ardentstudio") as $name
    (. ; .components[$name]={host:"control",envFile:("/opt/fixture-ops/config/"+$name+".env"),
      configDirectory:("/opt/fixture-ops/config/"+$name)}) |
  reduce ("chattermost-postgres", "magnus-postgres", "magnus-redis") as $name
    (. ; .components[$name]={host:"control",configDirectory:("/opt/fixture-ops/config/"+$name)})
' "$ROOT/examples/installation.json" > "$temporary/bridge.json"
jq '
  .kind="ops" | .tenant="fixture" | .release="4.0.0" |
  del(.components.emberpath,.components.hivemem,.components["hivemem-qdrant"],.components.hiveskills,
    .components.chattermost,.components["chattermost-postgres"],.components.emberfold)
' "$temporary/bridge.json" > "$temporary/ops.json"
jq --arg ca "$temporary/staged-ops-anchor.pem" '
  .kind="agents" | .installation="fixture-agents" | .origin="https://agents.example.com" | .tenant="fixture" |
  .release="4.0.0" | .ops={url:"https://ops.example.com",installation:"fixture-ops",linkProtocol:1,caFile:$ca} |
  .hosts.control.directory="/opt/fixture-agents" |
  walk(if type=="string" and startswith("/opt/fixture-ops/") then "/opt/fixture-agents/"+ltrimstr("/opt/fixture-ops/") else . end) |
  del(.components.oathweave,.components["oathweave-redis"],.components["hive-registry"],
    .components.magnus,.components["magnus-postgres"],.components["magnus-redis"],.components.cindertrace,.components.ardentstudio)
' "$temporary/bridge.json" > "$temporary/agents.json"

make_release() {
  local config=$1 output=$2
  jq -nc --slurpfile c "$config" --arg controller "$digest" --arg user "$fixture_service_owner" '
    $c[0] as $c | ($c.components|keys) as $names |
    {schema:1,version:$c.release,controllerSHA256:(if $c.kind then $controller else "b"*64 end),profiles:{core:$names,full:$names},
     components:($names|map({key:.,value:{
       kind:(if .=="hivexui" then "static-ui" elif .=="ingress" then "ingress" elif test("-(qdrant|redis|postgres)$") then "datastore" else "application" end),
       version:"1.9.0",image:("registry.example.com/"+.+"@sha256:"+("a"*64)),service:{user:$user,healthcheck:{test:["CMD","true"]}}
     }})|from_entries)} +
    (if $c.kind then {kind:$c.kind,link:{protocol:1,accepts:[1],toolImage:("registry.example.com/hive-registry@sha256:"+("a"*64))},
      upgrade:{minSuiteFrom:"3.90.0"}} else {} end)
  ' > "$output"
  hive_test_catalog "$output"
  if jq -e '.kind=="ops"' "$output" >/dev/null; then
    jq '.components.oathweave += {storageFormat:"fixture-2",requiresLocal:["oathweave-redis"],migration:{from:"fixture-1",command:["migrate","--fixture"]}} |
      .components.oathweave.service.depends_on={"oathweave-redis":{condition:"service_healthy"}} |
      .components.ardentstudio += {storageFormat:"ardentstudio-schema-18",migration:{from:"studio-17",command:["migrate","--fixture-studio"]}} |
      .components.ardentstudio.service.depends_on=["magnus"] |
      .components.magnus |= .+{storageFormat:"magnus-v2",readableFormats:["magnus-v2"],requiresLocal:["magnus-postgres","magnus-redis"],
        migration:{from:"magnus-v1",command:["migrate"]},
        initialization:{image:.image,command:["migrate"],verificationCommand:["verify-initialization"]}} |
      .components.magnus.service.depends_on={"magnus-postgres":{condition:"service_healthy"},"magnus-redis":{condition:"service_healthy"}}' \
      "$output" > "$output.tmp"; mv "$output.tmp" "$output"
  fi
  if jq -e '.kind=="agents"' "$output" >/dev/null; then
    jq 'del(.components["hive-registry"])' "$output" > "$output.tmp"; mv "$output.tmp" "$output"
  fi
  openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$output" -out "$output.sig"
}
make_release "$temporary/bridge.json" "$controller/releases/3.90.0.json"
make_release "$temporary/ops.json" "$controller/releases/4.0.0.json"
make_release "$temporary/agents.json" "$controller/releases/agents/4.0.0.json"

plan() {
  "$controller/hive.sh" migrate-split plan --release 3.90.0 --config "$temporary/bridge.json" --ops-config "$1" --agents-config "$2" --non-interactive
}
plan "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
# A rehearsal can consume the production bridge with the original publisher while its
# disposable targets are signed by the isolated lab publisher.
openssl genpkey -algorithm ED25519 -out "$temporary/bridge.key" >/dev/null 2>&1
openssl pkey -in "$temporary/bridge.key" -pubout -out "$temporary/bridge.pub" >/dev/null 2>&1
openssl pkeyutl -sign -inkey "$temporary/bridge.key" -rawin -in "$controller/releases/3.90.0.json" -out "$temporary/bridge.sig"
"$controller/hive.sh" migrate-split plan --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
  --agents-config "$temporary/agents.json" --manifest "$controller/releases/3.90.0.json" \
  --signature "$temporary/bridge.sig" --trust-key "$temporary/bridge.pub" --non-interactive > "$temporary/cross-publisher-plan.json"
cmp "$temporary/plan.json" "$temporary/cross-publisher-plan.json"
jq -e '
  .stage=="plan" and .bridge.release=="3.90.0" and .release.version=="4.0.0" and
  .ops.origin=="https://ops.example.com" and .agents.origin=="https://agents.example.com" and
  ((.placements | map({key:.component,value:.action}) | from_entries) as $actions |
    $actions.oathweave=="retain-ops" and $actions.hivemem=="transfer-to-agents" and
    $actions.ingress=="retain-ops-recreate-agents") and
  all(.ops.planDigest,.agents.planDigest,.bridge.planDigest;test("^[a-f0-9]{64}$"))
' "$temporary/plan.json" >/dev/null || fail 'The split plan does not identify installation ownership'

reject_plan() {
  if plan "$1" "$2" > "$temporary/rejected" 2>&1; then fail "A split accepted $3"; fi
  grep -Fq "$3" "$temporary/rejected" || { cat "$temporary/rejected" >&2; fail 'The split refusal did not identify its cause'; }
}
jq '.origin="https://elsewhere.example.com"' "$temporary/ops.json" > "$temporary/moved-ops.json"
reject_plan "$temporary/moved-ops.json" "$temporary/agents.json" 'Ops must retain'
jq 'del(.components.hiveskills)' "$temporary/agents.json" > "$temporary/missing.json"
reject_plan "$temporary/ops.json" "$temporary/missing.json" 'No split target claims the data for hiveskills'
jq '.hosts.control.directory="/opt/fixture-ops/copy" | .console.runtimeFile="/opt/fixture-ops/copy/config/runtime.json"' "$temporary/agents.json" > "$temporary/overlap.json"
reject_plan "$temporary/ops.json" "$temporary/overlap.json" 'non-overlapping installation directory'
jq '.ops.installation="wrong-ops"' "$temporary/agents.json" > "$temporary/other-ops.json"
reject_plan "$temporary/ops.json" "$temporary/other-ops.json" 'an Ops link to the retained installation'
jq '.origin="https://OPS.example.com:9443"' "$temporary/agents.json" > "$temporary/shared-hostname.json"
reject_plan "$temporary/ops.json" "$temporary/shared-hostname.json" 'must use distinct hostnames'

live="$temporary/live-bridge"
destination="$temporary/agent-target"
mkdir -p "$live/config/ingress" "$temporary/preflight-bin"
for entry in "bridge:$live" "ops:$live" "agents:$destination"; do
  kind=${entry%%:*} path=${entry#*:}
  jq --arg path "$path" '
    .hosts.control.directory as $old | .hosts.control.minimumFreeMiB=1 |
    walk(if type=="string" and (.==$old or startswith($old+"/")) then $path+ltrimstr($old) else . end)
  ' "$temporary/$kind.json" > "$temporary/$kind-live.json"
done
ops_certificate="$live/config/ingress/console.crt"
agent_certificate="$temporary/agent.crt"
agent_key="$temporary/agent.key"
openssl req -x509 -newkey ed25519 -nodes -subj /CN=ops.example.com -days 3 \
  -keyout "$live/config/ingress/console.key" -out "$ops_certificate" >/dev/null 2>&1
chmod 644 "$ops_certificate"
cp "$ops_certificate" "$temporary/staged-ops-anchor.pem"
openssl req -x509 -newkey ed25519 -nodes -subj /CN=agents.example.com -days 3 \
  -keyout "$agent_key" -out "$agent_certificate" >/dev/null 2>&1
jq --arg cert "$agent_certificate" --arg key "$agent_key" --arg ca "$ops_certificate" '
  .console.httpsPort=9443 | .bootstrap={adminUsername:"admin",adminEmail:"admin@example.com",certificateFile:$cert,privateKeyFile:$key} |
  .ops.caFile=$ca
' "$temporary/agents-live.json" > "$temporary/agents-cutover.json"
jq -n '{schema:1,installation:"fixture-ops",host:"control",uuid:"fixture-uuid"}' > "$live/installation.json"
installed_bridge_plan=$(printf 'a%.0s' {1..64})
jq -n --arg digest "$(jq -r '.bridge.manifestDigest' "$temporary/plan.json")" --arg plan "$installed_bridge_plan" \
  '{version:"3.90.0",$digest,$plan}' > "$live/receipt.json"
jq '{services:(.components|map_values({}))} |
  .services.ingress.ports=[{target:8443,published:"8443",host_ip:"127.0.0.1",protocol:"tcp"}]' \
  "$temporary/bridge-live.json" > "$live/compose.json"
cat > "$temporary/preflight-bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$1 $2" == '--host unix:///var/run/docker.sock' ]]
shift 2
case "$1 ${2:-}" in
  'info ') ;;
  'compose -f') [[ "$4 $5 $6" == 'ps -q ingress' ]]; printf 'a%.0s' {1..12}; echo;;
  'ps -aq') [[ "$3" == --filter ]]; if [[ ${FIXTURE_AGENT_PROJECT:-} == occupied ]]; then printf 'b%.0s' {1..12}; echo; fi;;
  'ps -q') printf 'a%.0s' {1..12}; echo; printf 'c%.0s' {1..12}; echo;;
  'inspect -f')
    printf '%s\n' "$FIXTURE_BRIDGE_PORTS"
    if (($#==5)); then printf '%s\n' "$FIXTURE_PUBLISHED_PORTS"; fi;;
  *) exit 16;;
esac
DOCKER
cat > "$temporary/preflight-bin/ss" <<'SS'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$1 $2 $3" == '-H -ltn sport = :9443' ]]
if [[ -n ${FIXTURE_LISTENER:-} ]]; then printf 'LISTEN 0 128 %s:9443 0.0.0.0:*\n' "$FIXTURE_LISTENER"; fi
SS
chmod 700 "$temporary/preflight-bin/docker" "$temporary/preflight-bin/ss"
preflight() {
  PATH="$temporary/preflight-bin:$PATH" FIXTURE_LISTENER="${fixtureListener:-}" \
    FIXTURE_BRIDGE_PORTS="${fixtureBridgePorts:-$bridgePublished}" FIXTURE_PUBLISHED_PORTS="${fixturePublished:-$noPublished}" \
    FIXTURE_AGENT_PROJECT="${fixtureAgentProject:-}" \
    "$controller/hive.sh" migrate-split preflight --release 3.90.0 --config "$temporary/bridge-live.json" \
      --ops-config "$temporary/ops-live.json" --agents-config "$1" --non-interactive
}
refuse_preflight() {
  if preflight "$1" > "$temporary/preflight-refusal" 2>&1; then fail "Preflight accepted $2"; fi
  grep -Fq "$2" "$temporary/preflight-refusal" || { cat "$temporary/preflight-refusal" >&2; fail 'Cutover preflight refused for another reason'; }
}
bridgePublished='{"8443/tcp":[{"HostIp":"127.0.0.1","HostPort":"8443"}]}'
noPublished='{}'
preflight "$temporary/agents-cutover.json" > "$temporary/cutover-preflight.json"
jq -e --arg plan "$installed_bridge_plan" '.stage=="preflight-passed" and .bridge.version=="3.90.0" and
  .sourceBridge=={installationUUID:"fixture-uuid",manifestDigest:.bridge.digest,installedPlanDigest:$plan}' \
  "$temporary/cutover-preflight.json" >/dev/null
[[ ! -e "$destination" && ! -e "$live/controller.lock" ]] || fail 'Preflight mutated the host'
(
  mode_ca="$temporary/ops-bind-ca.pem"
  cp "$ops_certificate" "$mode_ca"
  if ((EUID == 0)); then chown "$fixture_service_owner" "$mode_ca"; fi
  jq --arg ca "$mode_ca" '.ops.caFile=$ca' "$temporary/agents-cutover.json" > "$temporary/agents-ca-mode.json"
  agent_manifest="$controller/releases/agents/4.0.0.json"
  cp "$agent_manifest" "$temporary/agent-original.json"
  cp "$agent_manifest.sig" "$temporary/agent-original.sig"
  sign_ingress_user() {
    jq --arg user "$1" '.components.ingress.service.user=$user' "$temporary/agent-original.json" > "$agent_manifest"
    openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$agent_manifest" -out "$agent_manifest.sig"
  }
  chmod 600 "$mode_ca"
  preflight "$temporary/agents-ca-mode.json" >/dev/null
  sign_ingress_user "$((fixture_uid + 1)):$fixture_gid"
  chmod 640 "$mode_ca"
  preflight "$temporary/agents-ca-mode.json" >/dev/null
  chmod 604 "$mode_ca"
  refuse_preflight "$temporary/agents-ca-mode.json" 'ops.caFile must be readable by the signed ingress UID:GID'
  sign_ingress_user "$((fixture_uid + 1)):$((fixture_gid + 1))"
  chmod 600 "$mode_ca"
  before=$(stat -c '%a:%u:%g' "$mode_ca")
  refuse_preflight "$temporary/agents-ca-mode.json" 'ops.caFile must be readable by the signed ingress UID:GID'
  [[ $(stat -c '%a:%u:%g' "$mode_ca") == "$before" ]] || fail 'Preflight changed the Ops CA permissions'
  chmod 644 "$mode_ca"
  [[ $(stat -c %a "$temporary") == 700 ]]
  preflight "$temporary/agents-ca-mode.json" >/dev/null
  [[ $(stat -c %a "$mode_ca") == 644 && ! -e "$live/transaction.json" && ! -e "$live/controller.lock" ]] ||
    fail 'The Ops CA check modified metadata or bridge state'
  cmp "$ops_certificate" "$mode_ca"
  cp "$temporary/agent-original.json" "$agent_manifest"
  cp "$temporary/agent-original.sig" "$agent_manifest.sig"
)
fixtureListener=192.0.2.8 preflight "$temporary/agents-cutover.json" >/dev/null
fixtureListener=0.0.0.0 refuse_preflight "$temporary/agents-cutover.json" 'conflicts with a host listener'
fixturePublished='{"443/tcp":[{"HostIp":"127.0.0.1","HostPort":"9443"}]}' \
  refuse_preflight "$temporary/agents-cutover.json" 'conflicts with a published container port'
fixtureAgentProject=occupied refuse_preflight "$temporary/agents-cutover.json" 'already uses the Agent Compose project'
fixtureBridgePorts="$noPublished" refuse_preflight "$temporary/agents-cutover.json" 'does not publish the retained listeners'
cp "$live/compose.json" "$temporary/verified-live-compose.json"
jq '.services.ingress.ports[0].published="8444"' "$temporary/verified-live-compose.json" > "$live/compose.json"
refuse_preflight "$temporary/agents-cutover.json" 'installed bridge Compose listeners differ'
cp "$temporary/verified-live-compose.json" "$live/compose.json"
cp "$live/receipt.json" "$temporary/verified-live-receipt.json"
jq '.digest="fixture-wrong-release"' "$temporary/verified-live-receipt.json" > "$live/receipt.json"
refuse_preflight "$temporary/agents-cutover.json" 'active bridge ownership, release or service set differs'
jq 'del(.plan)' "$temporary/verified-live-receipt.json" > "$live/receipt.json"
refuse_preflight "$temporary/agents-cutover.json" 'active bridge ownership, release or service set differs'
cp "$temporary/verified-live-receipt.json" "$live/receipt.json"
jq --arg ca "$agent_certificate" '.ops.caFile=$ca' "$temporary/agents-cutover.json" > "$temporary/agents-wrong-ca.json"
refuse_preflight "$temporary/agents-wrong-ca.json" 'does not chain to the configured link CA'
jq '.hosts.control.target="deploy@agents.example.com"' "$temporary/agents-cutover.json" > "$temporary/agents-remote.json"
refuse_preflight "$temporary/agents-remote.json" 'same host transport'
printf '{"phase":"recovery-required"}\n' > "$live/transaction.json"
refuse_preflight "$temporary/agents-cutover.json" 'another transaction requiring completion or recovery'
unlink "$live/transaction.json"
mkdir -p "$destination"; touch "$destination/existing"
refuse_preflight "$temporary/agents-cutover.json" 'already contains files'
[[ -f "$destination/existing" ]]

backup="$temporary/backup"; restored="$temporary/fixture"; work="$temporary/rehearsal"
mkdir -p "$backup" "$restored"/{data/{hivemem,oathweave},config/hivemem,native-profiles,releases}
mkdir -p "$restored/data/oathweave/iam"
while IFS= read -r component; do
  mkdir -p "$restored/data/$component" "$restored/config/$component"
  if jq -e --arg name "$component" '.components[$name].envFile!=null' "$temporary/bridge.json" >/dev/null; then
    printf 'FIXTURE_VALUE=archive\n' > "$restored/config/$component.env"
  fi
done < <(jq -r '.components|keys[]' "$temporary/bridge.json")
printf '{"oathweave":"fixture-1","hive-registry":"hive-registry-v1","ardentstudio":"studio-17","magnus":"magnus-v1"}\n' > "$restored/data-formats.json"
python3 - "$restored/data/oathweave/iam/iam.db" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as database:
    database.executescript("""
        CREATE TABLE users (id TEXT, email TEXT, username TEXT, passwordHash TEXT, active INTEGER);
        CREATE TABLE webauthn_credentials (id TEXT, userId TEXT, credentialId TEXT, publicKey TEXT);
        INSERT INTO users VALUES ('fixture', 'alice@example.com', 'alice', 'synthetic-hash', 1);
        INSERT INTO webauthn_credentials VALUES ('fixture-passkey', 'fixture', 'synthetic-id', 'synthetic-key');
    """)
PY
printf 'fixture memory\n' > "$restored/data/hivemem/record"
printf 'fixture identity\n' > "$restored/data/oathweave/record"
printf 'fixture fleet\n' > "$restored/data/magnus/record"
printf '# fixture setting\nFIXTURE_VALUE=archive\n' > "$restored/config/hivemem.env"
printf 'HIVE_SKILLS_MAGNUS_EXECUTOR_JSON={}\nHIVE_SKILLS_DEPLOY_SCRIPT=/old-worker\nHIVE_SKILLS_DEPLOYMENT_WORKER_ENABLED=true\n' >> "$restored/config/hiveskills.env"
printf 'EMBERPATH_PASSWORD_RELAY=true\nHIVE_ROUTER_AUTH_MODE=iam-oidc\nHIVE_ROUTER_IAM_CLIENT_SECRET=synthetic-bridge-secret\n' >> "$restored/config/emberpath.env"
printf 'CHATTERMOST_ENV_FILE=/config/runtime.env\nCOOKIE_SECRET=synthetic-chat-cookie\n' >> "$restored/config/chattermost.env"
printf 'COOKIE_SECRET=synthetic-runtime-cookie\n' > "$restored/config/chattermost/runtime.env"
printf 'EMBERFOLD_API_TOKEN=synthetic-context-token\n' >> "$restored/config/emberfold.env"
jq -n '{providers:[{name:"fixture"}],oathweave:{issuer:"https://old.example.com",timeout_ms:2000}}' > "$restored/config/emberfold/service.json"
cp "$ops_certificate" "$restored/config/ingress/console.crt"
cp "$ops_certificate" "$restored/config/ingress/backend-ca.pem"
policies=$(jq -cn --argjson magnus "$(hive_full_machine_clients magnus)" --argjson studio "$(hive_full_machine_clients ardentstudio)" '
  (($magnus+$studio)|map_values(.policy))+{"unrelated-client":{audience:"oathweave",permissions:["iam:users:read"]}} |
  .["magnus-hivemem"].lifetimeSeconds=120 | .["magnus-hivemem"].permissions|=reverse')
printf 'IAM_MACHINE_CLIENT_POLICIES=%s\n' "$policies" >> "$restored/config/oathweave.env"
printf '%s\n' 'IAM_MACHINE_CLIENT_SECRETS={"magnus-hivemem":"fixture-memory-secret","ardentstudio-magnus":"fixture-studio-magnus-secret","ardentstudio-hivemem":"fixture-studio-memory-secret","unrelated-client":"fixture-other-secret"}' \
  'JWT_ISSUER=https://identity.example.com' 'IAM_BROWSER_ISSUER=https://ops.example.com/api/oathweave' \
  'COOKIE_SECRET=fixture-identity-cookie' 'SEED_ADMIN_PASSWORD=fixture-administrator-password' >> "$restored/config/oathweave.env"
printf '%s\n' 'MAGNUS_ARDENT_HIVEMEM_CLIENT_ID=magnus-hivemem' 'MAGNUS_ARDENT_HIVEMEM_CLIENT_SECRET=fixture-memory-secret' \
  'MAGNUS_ARDENT_HIVEMEM_WORKSPACE_ID=fixture-workspace' 'JWT_SECRET=fixture-fleet-jwt' >> "$restored/config/magnus.env"
printf '%s\n' 'ARDENT_STUDIO_HIVEMEM_CLIENT_ID=ardentstudio-hivemem' 'ARDENT_STUDIO_HIVEMEM_CLIENT_SECRET=fixture-studio-memory-secret' \
  'ARDENT_STUDIO_HIVEMEM_URL=https://hivemem:18790' 'ARDENT_STUDIO_OATHWEAVE_TOKEN_URL=https://old-oathweave.example.com/api/v1/oauth/token' >> "$restored/config/ardentstudio.env"
jq -n '{schema:1,enrollmentInstallationId:"fixture-ops",products:{oathweave:"/api/oathweave",hivemem:"/api/hivemem",magnus:"/api/magnus"},
  identity:{issuer:"https://ops.example.com/api/oathweave",apiPrefix:"/api/oathweave",
    clients:{oathweave:"hivexui-oathweave",hivemem:"hivexui-hivemem",magnus:"hivexui-magnus"}}}' > "$restored/config/runtime.json"
printf 'fixture profile\n' > "$restored/native-profiles/profile"
jq '{services:(.components|map_values({}))}' "$temporary/bridge.json" > "$restored/compose.json"
cp "$temporary/verified-live-receipt.json" "$restored/receipt.json"
jq -n '{schema:1,installation:"fixture-ops",host:"control",uuid:"fixture-uuid"}' > "$restored/installation.json"
test_tree_digest() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 -r sha256sum --zero) | sha256sum | cut -d ' ' -f1; }
write_fixture_backup() {
  tar -czf "$backup/state.tar.gz" -C "$restored" data config releases native-profiles compose.json receipt.json installation.json data-formats.json
  jq -n --slurpfile receipt "$restored/receipt.json" --slurpfile owner "$restored/installation.json" \
    --arg sha256 "$(sha256sum "$backup/state.tar.gz" | cut -d ' ' -f1)" \
    --arg dataSHA256 "$(test_tree_digest "$restored/data")" --arg configSHA256 "$(test_tree_digest "$restored/config")" \
    '$owner[0]+{verified:true,release:$receipt[0],$sha256,$dataSHA256,$configSHA256}' > "$backup/receipt.json"
}
prepare() {
  "$controller/hive.sh" migrate-split prepare-rehearsal --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
    --agents-config "$temporary/agents.json" --backup-directory "$backup" --workspace "$1" --non-interactive "${@:2}"
}
write_fixture_backup
source_sum=$(sha256sum "$backup/state.tar.gz")
jq '.mode="online"' "$backup/receipt.json" > "$backup/online.json"
mv -T "$backup/receipt.json" "$backup/stopped.json"
mv -T "$backup/online.json" "$backup/receipt.json"
if prepare "$temporary/online-rehearsal" > "$temporary/online-refusal" 2>&1; then fail 'A verified online snapshot was accepted for cutover'; fi
grep -Fq 'requires a stopped bridge backup' "$temporary/online-refusal"
[[ ! -e "$temporary/online-rehearsal" ]] || fail 'Refusing an online backup created a rehearsal workspace'
mv -T "$backup/stopped.json" "$backup/receipt.json"
prepare "$work" | jq -e --slurpfile preflight "$temporary/cutover-preflight.json" '
  .stage=="prepared" and .productsStarted==false and .placements.hivemem=="transfer-to-agents" and
  .sourceBridge==$preflight[0].sourceBridge and
  .oathweaveBaseline.accounts==1 and .oathweaveBaseline.passkeys==1 and
  (.oathweaveBaseline.identitySHA256|test("^[a-f0-9]{64}$"))' >/dev/null
! grep -Eq 'alice@example\.com|synthetic-hash|synthetic-key' "$work/prepared.json"
verify_identity() {
  "$controller/hive.sh" migrate-split verify-identity --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
    --agents-config "$temporary/agents.json" --workspace "$work" --non-interactive
}
verify_identity | jq -e '.stage=="identity-verified" and .accounts==1 and .passkeys==1' >/dev/null
cp "$work/bridge-records/receipt.json" "$temporary/archived-bridge-receipt.json"
jq '.plan=("b"*64)' "$temporary/archived-bridge-receipt.json" > "$work/bridge-records/receipt.json"
if verify_identity > "$temporary/bridge-proof-refusal" 2>&1; then fail 'A changed installed bridge plan passed rehearsal verification'; fi
grep -Fq 'Rehearsal source differs from the prepared bridge receipt' "$temporary/bridge-proof-refusal"
cp "$temporary/archived-bridge-receipt.json" "$work/bridge-records/receipt.json"
mv "$work/bridge-records" "$temporary/bridge-records"
ln -s "$temporary/bridge-records" "$work/bridge-records"
if verify_identity > "$temporary/bridge-proof-refusal" 2>&1; then fail 'Rehearsal accepted an alias for archived bridge records'; fi
grep -Fq 'Rehearsal bridge records must be a private workspace directory' "$temporary/bridge-proof-refusal"
unlink "$work/bridge-records"
mv "$temporary/bridge-records" "$work/bridge-records"
cp "$work/prepared.json" "$temporary/bridge-prepared.json"
jq 'del(.sourceBridge)' "$temporary/bridge-prepared.json" > "$work/prepared.json"
verify_identity | jq -e '.stage=="identity-verified"' >/dev/null
cp "$temporary/bridge-prepared.json" "$work/prepared.json"
runtime="$temporary/isolated-runtime"
prepare "$runtime" --allow-migrations >/dev/null
mkdir "$temporary/bin"
cat > "$temporary/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "$1" == run ]]; then
  [[ "${*: -3:2}" == 'agent-link describe' ]]
  cat "$FIXTURE_APPROVED_LINK"
  exit
fi
[[ "$1" == --host && "$2" == unix:///var/run/docker.sock ]]
shift 2
if [[ "$1" == ps ]]; then
  [[ "$2" == -q && "$3" == --filter && "$4" =~ ^label=com.docker.compose.project=split-[a-f0-9]{12}-(ops|agents)$ ]]
  printf '%s\n' "$*" >> "$FIXTURE_DOCKER_LOG"
  if [[ "$4" == "label=com.docker.compose.project=${FIXTURE_RUNNING_PROJECT:-}" ]]; then printf 'fixture-container\n'; fi
  exit
fi
[[ "$1" == compose ]]
shift
project=''
if [[ "$1" == --project-name ]]; then
  project=$2
  [[ "$3" == --project-directory && -d "$4" ]]
  shift 4
fi
[[ "$1" == -f ]]
spec=$2
shift 2
# Compose v2.38 reads every service env_file before it selects services for a command.
env_files=$(jq -r '.services[].env_file[]?' "$spec")
while IFS= read -r path; do
  if [[ -n "$path" && ! -f "$path" ]]; then printf 'env file %s not found\n' "$path" >&2; exit 17; fi
done <<< "$env_files"
[[ "$project" == "$(jq -er .name "$spec")" ]]
jq -e '
  .services as $services |
  all($services[]; all((.depends_on // {}|if type=="array" then . else keys end)[]; $services[.]!=null)) and
  (if $services.ardentstudio then $services.ardentstudio.depends_on==null else true end) and
  (if $services.oathweave then $services.oathweave.depends_on["oathweave-redis"].condition=="service_healthy" else true end) and
  (if $services.magnus then
    $services.magnus.depends_on==null and $services["magnus-postgres"]!=null and $services["magnus-redis"]!=null
    else true end) and
  ($services.ingress==null and $services.hivexui==null)
' "$spec" >/dev/null
printf '%s\n' "$*" >> "$FIXTURE_DOCKER_LOG"
case "$1" in
  up) [[ " $* " != *" magnus "* ]];;
  run) [[ "$*" != 'run --pull never --no-deps --rm -T magnus verify-initialization' || "${FIXTURE_BAD_MAGNUS_SCHEMA:-}" != true ]];;
  down) ;;
  *) exit 16;;
esac
DOCKER
cat > "$temporary/bin/chown" <<'CHOWN'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ -n "${FIXTURE_PROMOTION_CHOWN_LOG:-}" && "$3" == +* ]]; then
  [[ "$1" == -hR && "$2" == -- && "$3" == "+${FIXTURE_SERVICE_OWNER/:/:+}" && -d "$4" ]]
  printf '%s\n' "$4" >> "$FIXTURE_PROMOTION_CHOWN_LOG"
  exec /usr/bin/chown "$@"
fi
[[ "$1" == -hR && "$2" == -- && "$3" == "$FIXTURE_SERVICE_OWNER" && -d "$4" ]]
CHOWN
chmod 700 "$temporary/bin/docker" "$temporary/bin/chown"
mkdir "$temporary/linked-bin"
ln -s "$temporary/bin/docker" "$temporary/linked-bin/docker"
rehearse() {
  PATH="$temporary/bin:$PATH" FIXTURE_DOCKER_LOG="$temporary/docker.log" FIXTURE_SERVICE_OWNER="$fixture_service_owner" \
    "$controller/hive.sh" migrate-split rehearse \
    --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" --agents-config "${rehearsal_agents_config:-$temporary/agents.json}" \
    --workspace "$runtime" --non-interactive "$@"
}
prepare "$temporary/invalid-formats-runtime" --allow-migrations >/dev/null
printf '[]\n' > "$temporary/invalid-formats-runtime/bridge-records/data-formats.json"
if runtime="$temporary/invalid-formats-runtime" rehearse --allow-migrations > "$temporary/invalid-formats.log" 2>&1; then
  fail 'The rehearsal accepted an invalid archived storage format map'
fi
grep -Fq 'archived storage formats cannot be used' "$temporary/invalid-formats.log"
[[ ! -s "$temporary/docker.log" ]] || fail 'The rehearsal contacted Docker with an invalid storage format map'
prepare "$temporary/unapproved-runtime" >/dev/null
if runtime="$temporary/unapproved-runtime" rehearse > "$temporary/unapproved-migrations.log" 2>&1; then
  fail 'A storage migration ran without approval'
fi
grep -Fq 'needs --allow-migrations' "$temporary/unapproved-migrations.log"
if grep -q '^run ' "$temporary/docker.log"; then fail 'An unapproved storage migration ran'; fi
agent_spec="$runtime/agents/compose.rehearsal.json"
deferred_env=$(jq -er '.services.ingress.env_file[]' "$agent_spec")
[[ ! -e "$deferred_env" ]]
if FIXTURE_DOCKER_LOG="$temporary/docker.log" "$temporary/bin/docker" --host unix:///var/run/docker.sock \
    compose -f "$agent_spec" ps -q > "$temporary/eager-env.log" 2>&1; then
  fail 'The full pre-link candidate did not reproduce eager Compose env loading'
fi
grep -Fq "env file $deferred_env not found" "$temporary/eager-env.log"
if FIXTURE_RUNNING_PROJECT=$(jq -er .name "$agent_spec") rehearse --allow-migrations > "$temporary/running.log" 2>&1; then
  fail 'Storage rehearsal ignored a running container in the Agent project'
fi
grep -Fq 'The rehearsal project already has running services' "$temporary/running.log"
if FIXTURE_BAD_MAGNUS_SCHEMA=true rehearse --allow-migrations > "$temporary/magnus-verifier.log" 2>&1; then
  fail 'An unverified Magnus schema qualified for promotion'
fi
grep -Fq 'The restored Magnus schema did not pass its signed verifier' "$temporary/magnus-verifier.log"
[[ ! -e "$runtime/storage-rehearsal.json" ]] || fail 'A failed Magnus verifier wrote a completed storage receipt'
: > "$temporary/docker.log"
rehearse --allow-migrations | jq -e '.stage=="stores-verified" and .ops.migrations==["oathweave","ardentstudio","magnus"] and
  (.ops.services|index("ardentstudio")==null and index("magnus")==null) and
  .identity.accounts==1 and .identity.passkeys==1 and (.agents.services|index("hivemem")!=null)' >/dev/null
grep -Fxq 'run --pull never --no-deps --rm -T oathweave migrate --fixture' "$temporary/docker.log"
grep -Fxq 'run --pull never --no-deps --rm -T ardentstudio migrate --fixture-studio --hivemem-agent-server fixture-agents' "$temporary/docker.log"
grep -Fxq 'up -d --pull never --wait --wait-timeout 150 oathweave-redis' "$temporary/docker.log"
grep -A2 -Fx 'up -d --pull never --wait --wait-timeout 150 magnus-postgres magnus-redis' "$temporary/docker.log" | cmp - <(printf '%s\n' \
  'up -d --pull never --wait --wait-timeout 150 magnus-postgres magnus-redis' \
  'run --pull never --no-deps --rm -T magnus migrate' \
  'run --pull never --no-deps --rm -T magnus verify-initialization')
[[ ! -e "$deferred_env" ]] || fail 'Storage rehearsal wrote the deferred Agent ingress environment'
package_promotion() (
  local kind=$1 workspace=$2 agents_config=$3 output=$4 verified="$temporary/promotion-$1"
  local config="$temporary/ops.json" manifest="$controller/releases/4.0.0.json"
  HIVE_ROOT=$controller
  source "$ROOT/scripts/suite/migrate-split.sh"
  source "$ROOT/scripts/suite/split-cutover.sh"
  mkdir "$verified" "$output"
  "$controller/hive.sh" migrate-split plan --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
    --agents-config "$agents_config" --allow-migrations --non-interactive > "$verified/plan.json"
  if [[ "$kind" == agents ]]; then
    config="$agents_config"
    manifest="$controller/releases/agents/4.0.0.json"
  fi
  jq -n --arg kind "$kind" --slurpfile config "$config" --slurpfile manifest "$manifest" --slurpfile plan "$verified/plan.json" '
    {config:$config[0],manifest:$manifest[0],planDigest:$plan[0][$kind].planDigest}
  ' > "$verified/$kind.json"
  PATH="$temporary/bin:$PATH" FIXTURE_PROMOTION_CHOWN_LOG="$temporary/promotion-chown.log" FIXTURE_SERVICE_OWNER="$fixture_service_owner" \
    hive_split_package_promotion "$kind" "$verified" "$workspace" "$output"
)
ops_payload="$temporary/ops-payload"
package_promotion ops "$runtime" "$temporary/agents.json" "$ops_payload"
tar -xOzf "$ops_payload/stores.tar.gz" data-formats.json | jq -e '.magnus=="magnus-v2"' >/dev/null
jq -e '.magnus=="magnus-v1"' "$runtime/bridge-records/data-formats.json" >/dev/null
for member in data/ingress data/magnus data/cindertrace config/ingress config/magnus config/cindertrace; do
  grep -Fxq "$runtime/ops/$member" "$temporary/promotion-chown.log" ||
    fail "The Ops promotion did not normalize $member"
done
tar --numeric-owner -tvzf "$ops_payload/stores.tar.gz" |
  awk -v owner="${fixture_service_owner/:/\/}" '$6=="data/magnus/record" && $2==owner {found=1} END {exit !found}' ||
    fail 'A restored optional service file was packed with the wrong owner'
normalize_ownership() {
  PATH="$temporary/bin:$PATH" FIXTURE_PROMOTION_CHOWN_LOG="$temporary/conflict-chown.log" FIXTURE_SERVICE_OWNER="$fixture_service_owner" \
    python3 "$controller/scripts/suite/split-archive.py" normalize-promotion-ownership \
    "$temporary/promotion-ops/plan.json" "$runtime" ops "$1"
}
mkdir "$runtime/ops/config/magnus/shared"
jq '
  .services.cindertrace.volumes |= map(if .target=="/config" then .source="/opt/fixture-ops/config/magnus/shared" else . end)
' "$ops_payload/compose.json" > "$temporary/shared-mounts.json"
normalize_ownership "$temporary/shared-mounts.json"
if grep -Fxq "$runtime/ops/config/magnus/shared" "$temporary/conflict-chown.log"; then
  fail 'A nested mount with the same owner was normalized twice'
fi
mkdir "$runtime/ops/data/magnus/shared"
jq '
  .services.cindertrace.volumes |= map(if .target=="/config" then .source="/opt/fixture-ops/data/magnus/shared" else . end)
' "$ops_payload/compose.json" > "$temporary/shared-data-mounts.json"
normalize_ownership "$temporary/shared-data-mounts.json"
if grep -Fxq "$runtime/ops/data/magnus/shared" "$temporary/conflict-chown.log"; then
  fail 'A configuration directory stored inside an owned data directory was normalized twice'
fi
for source in /opt/fixture-ops/config/magnus /opt/fixture-ops/config/magnus/shared; do
  jq --arg source "$source" --arg owner "$((fixture_uid + 1)):$fixture_gid" '
    .services.cindertrace.user=$owner |
    .services.cindertrace.volumes |= map(if .target=="/config" then .source=$source else . end)
  ' "$ops_payload/compose.json" > "$temporary/conflicting-owners.json"
  : > "$temporary/conflict-chown.log"
  if normalize_ownership "$temporary/conflicting-owners.json" > "$temporary/rejected" 2>&1; then
    fail 'Conflicting promotion owners were accepted'
  fi
  grep -Fq 'different owners' "$temporary/rejected"
  [[ ! -s "$temporary/conflict-chown.log" ]] || fail 'Conflicting promotion owners altered the workspace'
done
jq '
  .services.cindertrace.volumes |= map(if .target=="/config" then .source="/opt/fixture-ops/config/missing" else . end)
' "$ops_payload/compose.json" > "$temporary/missing-mount.json"
if normalize_ownership "$temporary/missing-mount.json" > "$temporary/rejected" 2>&1; then
  fail 'A missing configuration directory was promoted'
fi
grep -Fq 'promoted configuration directory is missing' "$temporary/rejected"
[[ ! -s "$temporary/conflict-chown.log" ]] || fail 'A missing promotion mount altered the workspace'
ln -s "$restored/config/cindertrace" "$runtime/ops/config/missing"
if normalize_ownership "$temporary/missing-mount.json" > "$temporary/rejected" 2>&1; then
  fail 'A linked promotion mount redirected normalization outside the workspace'
fi
grep -Fq 'promoted bind mount is not a canonical workspace directory' "$temporary/rejected"
[[ ! -s "$temporary/conflict-chown.log" ]] || fail 'A linked promotion mount altered the workspace'
unlink "$runtime/ops/config/missing"
linked_root="$temporary/joined-agents"
linked_workspace="$temporary/linked-rehearsal"
mkdir -p "$linked_root/config/agent-link"
openssl req -x509 -newkey ed25519 -nodes -days 1 -subj '/CN=ops.example.com' \
  -keyout "$temporary/ops-fixture.key" -out "$temporary/ops-fixture.pem" >/dev/null 2>&1
jq --arg base "$linked_root" --arg ca "$temporary/ops-fixture.pem" '
  walk(if type=="string" and startswith("/opt/fixture-agents") then $base + ltrimstr("/opt/fixture-agents") else . end) |
  .ops.caFile=$ca
' "$temporary/agents.json" > "$temporary/agents-linked.json"
"$controller/hive.sh" migrate-split prepare-rehearsal --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
  --agents-config "$temporary/agents-linked.json" --backup-directory "$backup" --workspace "$linked_workspace" --non-interactive --allow-migrations >/dev/null
jq -n --rawfile ca "$temporary/ops-fixture.pem" '{
  agentOrigin:"https://agents.example.com",opsOrigin:"https://ops.example.com",opsCa:$ca,
  link:{serverId:"fixture-agents",linkProtocol:1,issuer:"https://ops.example.com/api/oathweave",
    audiences:{emberpath:"emberpath@fixture-agents",hivemem:"hivemem@fixture-agents",hiveskills:"hiveskills@fixture-agents",
      chattermost:"chattermost@fixture-agents",emberfold:"emberfold@fixture-agents"},
    endpoints:{jwks:"https://ops.example.com/api/oathweave/jwks",userinfo:"https://ops.example.com/api/oathweave/userinfo"},
    clientIds:{browser:"hivexui-agents--fixture-agents"}}
}' > "$temporary/approved.json"
configure_agents() {
  PATH="$temporary/linked-bin:$PATH" FIXTURE_DOCKER_LOG="$temporary/docker.log" FIXTURE_APPROVED_LINK="$1" \
    "$controller/hive.sh" migrate-split configure-agents --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
      --agents-config "${2:-$temporary/agents-linked.json}" --workspace "${3:-$linked_workspace}" --non-interactive --allow-migrations
}
jq '.link.serverId="foreign-agents"' "$temporary/approved.json" > "$temporary/rejected-link.json"
if configure_agents "$temporary/rejected-link.json" > "$temporary/rejected" 2>&1; then fail 'A foreign link configured restored products'; fi
grep -Fq 'approved link does not match' "$temporary/rejected" ||
  { cat "$temporary/rejected" >&2; fail 'The foreign link was refused for another reason'; }
cmp "$linked_workspace/agents/config/emberpath.env" "$restored/config/emberpath.env"
cmp "$linked_workspace/agents/config/emberfold/service.json" "$restored/config/emberfold/service.json"
linked_config="$linked_workspace/agents/config"
jq '.link.clientIds.browser="hivexui-agents--foreign-agents"' "$temporary/approved.json" > "$temporary/wrong-browser.json"
if configure_agents "$temporary/wrong-browser.json" > "$temporary/rejected" 2>&1; then fail 'A foreign Agent browser client was staged'; fi
grep -Fq 'restored Agent browser client does not match' "$temporary/rejected"
[[ ! -e "$linked_config/runtime.json" && ! -e "$linked_config/rehearsal-ops-ca.pem" ]]
cmp "$linked_config/emberpath.env" "$restored/config/emberpath.env"
if ((EUID == 0)); then
  chown 1234:1234 "$linked_config/emberfold/service.json" "$linked_config/chattermost/runtime.env"
fi
config_owners=$(stat -c '%u:%g' "$linked_config/emberfold/service.json" "$linked_config/chattermost/runtime.env")
configure_agents "$temporary/approved.json" | jq -e '.stage=="agent-products-configured" and
  .products==["emberpath","hivemem","hiveskills","chattermost","emberfold"]' >/dev/null
source "$ROOT/scripts/suite/env-file-host.sh"
[[ $(hive_env_get "$linked_workspace/agents/config/emberpath.env" HIVE_ROUTER_AUTH_MODE) == os &&
   $(hive_env_get "$linked_workspace/agents/config/emberpath.env" EMBERPATH_IAM_BRIDGE) == off &&
   $(hive_env_get "$linked_workspace/agents/config/hivemem.env" OATHWEAVE_AUDIENCE) == hivemem@fixture-agents &&
   $(hive_env_get "$linked_workspace/agents/config/hiveskills.env" HIVE_SKILLS_EXECUTOR_MODE) == pull &&
   $(hive_env_get "$linked_workspace/agents/config/hivemem.env" FIXTURE_VALUE) == archive ]]
[[ $(hive_env_get "$linked_workspace/agents/config/emberpath.env" EMBERPATH_PASSWORD_RELAY) == false ]]
for retired in HIVE_SKILLS_MAGNUS_EXECUTOR_JSON HIVE_SKILLS_DEPLOY_SCRIPT HIVE_SKILLS_DEPLOYMENT_WORKER_ENABLED; do
  if hive_env_has "$linked_workspace/agents/config/hiveskills.env" "$retired"; then exit 1; fi
done
! hive_env_has "$linked_workspace/agents/config/emberpath.env" HIVE_ROUTER_IAM_CLIENT_SECRET
cmp "$linked_workspace/agents/config/hivemem/authority.pem" "$temporary/ops-fixture.pem"
[[ $(stat -c '%u:%g' "$linked_config/emberfold/service.json" "$linked_config/chattermost/runtime.env") == "$config_owners" ]]
for chat_env in "$linked_config/chattermost.env" "$linked_config/chattermost/runtime.env"; do
  [[ $(hive_env_get "$chat_env" SERVER_URL) == https://agents.example.com &&
     $(hive_env_get "$chat_env" OATHWEAVE_BROWSER_ORIGINS_JSON) == '["https://agents.example.com"]' &&
     $(hive_env_get "$chat_env" OATHWEAVE_AUDIENCE) == chattermost@fixture-agents ]]
done
[[ $(hive_env_get "$linked_config/chattermost.env" COOKIE_SECRET) == synthetic-chat-cookie &&
   $(hive_env_get "$linked_config/chattermost/runtime.env" COOKIE_SECRET) == synthetic-runtime-cookie &&
   $(hive_env_get "$linked_config/emberfold.env" EMBERFOLD_API_TOKEN) == synthetic-context-token &&
   $(hive_env_get "$linked_config/emberfold.env" NODE_EXTRA_CA_CERTS) == /config/authority.pem ]]
jq -e '.providers==[{name:"fixture"}] and .oathweave=={issuer:"https://ops.example.com/api/oathweave",
  audience:"emberfold@fixture-agents",jwks_url:"https://ops.example.com/api/oathweave/jwks",timeout_ms:2000}' \
  "$linked_config/emberfold/service.json" >/dev/null
configure_agents "$temporary/approved.json" >/dev/null
cmp "$linked_workspace/agents/config/hivemem/authority.pem" "$temporary/ops-fixture.pem"
cmp "$linked_config/emberfold/authority.pem" "$temporary/ops-fixture.pem"

ops_stage="$temporary/ops-link-rehearsal"
prepare "$ops_stage" --allow-migrations >/dev/null
configure_ops() {
  PATH="$temporary/linked-bin:$PATH" FIXTURE_DOCKER_LOG="$temporary/docker.log" \
    "$controller/hive.sh" migrate-split configure-ops --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
      --agents-config "$temporary/agents.json" --workspace "$ops_stage" --non-interactive --allow-migrations
}
ops_config="$ops_stage/ops/config"
if FIXTURE_RUNNING_PROJECT=$(jq -er .name "$ops_stage/ops/compose.rehearsal.json") configure_ops > "$temporary/rejected" 2>&1; then
  fail 'Ops link configuration ignored a running container in the rehearsal project'
fi
grep -Fq 'Stop the restored Ops services' "$temporary/rejected"
cp "$temporary/ops-fixture.pem" "$temporary/staged-ops-anchor.pem"
if configure_ops > "$temporary/rejected" 2>&1; then fail 'A different authority configured the archived Ops origin'; fi
grep -Fq 'archived Ops certificate does not verify' "$temporary/rejected"
cp "$ops_certificate" "$temporary/staged-ops-anchor.pem"
cmp "$ops_config/oathweave.env" "$restored/config/oathweave.env"
ln -s "$temporary/staged-ops-anchor.pem" "$ops_config/ingress/Caddyfile"
if configure_ops > "$temporary/rejected" 2>&1; then fail 'A symlink redirected the signed Ops ingress template'; fi
grep -Fq 'restored Ops ingress template is unsafe' "$temporary/rejected"
unlink "$ops_config/ingress/Caddyfile"
hive_env_render_set "$ops_config/magnus.env" MAGNUS_ARDENT_HIVEMEM_CLIENT_SECRET <(printf 'fixture-conflicting-secret') > "$temporary/conflict-env"
cp "$temporary/conflict-env" "$ops_config/magnus.env"
if configure_ops > "$temporary/rejected" 2>&1; then fail 'A mismatched restored machine credential was replaced'; fi
grep -Fq 'restored service credential for magnus-hivemem differs' "$temporary/rejected"
cmp "$ops_config/oathweave.env" "$restored/config/oathweave.env"
cp "$restored/config/magnus.env" "$ops_config/magnus.env"
configure_ops | jq -e '.stage=="ops-products-configured" and .products==["oathweave","magnus","cindertrace","ardentstudio","hivexui"]' >/dev/null
expected_ca=$(openssl x509 -in "$ops_certificate" -outform DER | sha256sum | cut -d ' ' -f1)
[[ $(hive_env_get "$ops_config/oathweave.env" IAM_LINK_CA_SHA256) == "$expected_ca" &&
   $(hive_env_get "$ops_config/oathweave.env" IAM_PUBLIC_URL) == https://ops.example.com/api/oathweave &&
   $(hive_env_get "$ops_config/oathweave.env" IAM_BROWSER_ISSUER) == https://ops.example.com/api/oathweave &&
   $(hive_env_get "$ops_config/oathweave.env" COOKIE_SECRET) == fixture-identity-cookie &&
   $(hive_env_get "$ops_config/oathweave.env" SEED_ADMIN_PASSWORD) == fixture-administrator-password &&
   $(hive_env_get "$ops_config/magnus.env" JWT_SECRET) == fixture-fleet-jwt &&
   $(hive_env_get "$ops_config/magnus.env" MAGNUS_ARDENT_HIVEMEM_WORKSPACE_ID) == fixture-workspace &&
   $(hive_env_get "$ops_config/magnus.env" MAGNUS_INSTALLATION_KIND) == ops &&
   $(hive_env_get "$ops_config/ardentstudio.env" ARDENT_STUDIO_AGENT_DIRECTORY_URL) == https://oathweave:4200/api/v1 &&
   $(hive_env_get "$ops_config/ardentstudio.env" ARDENT_STUDIO_OATHWEAVE_TOKEN_URL) == https://oathweave:4200/api/v1/oauth/token ]]
if grep -q '^ARDENT_STUDIO_HIVEMEM_URL=' "$ops_config/ardentstudio.env"; then
  fail 'Linked Studio retained its standalone HiveMem endpoint'
fi
hive_env_get "$ops_config/oathweave.env" IAM_MACHINE_CLIENT_POLICIES | jq -e '
  .["magnus-agent-directory"].audience=="oathweave" and .["magnus-hivemem"].issuer=="browser" and
  .["magnus-hivemem"].lifetimeSeconds==120 and
  .["ardentstudio-hivemem"].permissions==["iam:installations:read"] and .["unrelated-client"].permissions==["iam:users:read"]
' >/dev/null
hive_env_get "$ops_config/oathweave.env" IAM_LINK_OPS_GRANTS_JSON | jq -e '
  .["magnus-agent-directory"].hiveskills==["hiveskills:deployments:execute"] and
  .["ardentstudio-hivemem"].hivemem==["hivemem:workspaces:write","hivemem:memories:write"] and
  .["cindertrace-audit-linked"].emberfold==["emberfold:audit:read"]
' >/dev/null
ops_secrets=$(hive_env_get "$ops_config/oathweave.env" IAM_MACHINE_CLIENT_SECRETS)
jq -e '.["magnus-hivemem"]=="fixture-memory-secret" and .["ardentstudio-hivemem"]=="fixture-studio-memory-secret" and
  .["unrelated-client"]=="fixture-other-secret" and (.["magnus-agent-directory"]|test("^[a-f0-9]{64}$"))' <<< "$ops_secrets" >/dev/null
[[ $(hive_env_get "$ops_config/magnus.env" MAGNUS_AGENT_DIRECTORY_CLIENT_SECRET) == "$(jq -er '.["magnus-agent-directory"]' <<< "$ops_secrets")" &&
   $(cat "$ops_config/cindertrace/linked-audit-client-secret") == "$(jq -er '.["cindertrace-audit-linked"]' <<< "$ops_secrets")" &&
   $(stat -c %a "$ops_config/cindertrace/linked-audit-client-secret") == 600 ]]
audit_owner=$(jq -er '.services.cindertrace.user' "$ops_stage/ops/compose.rehearsal.json")
[[ $(stat -c '%u:%g' "$ops_config/cindertrace/linked-audit-client-secret") == "$audit_owner" ]]
jq -e '.edition=="ops" and (has("enrollmentInstallationId")|not) and
  (.products|keys)==["magnus","oathweave"] and .identity.issuer=="https://ops.example.com/api/oathweave"' "$ops_config/runtime.json" >/dev/null
HIVE_ROOT="$controller" HIVE_CONFIG="$temporary/ops.json" hive_ingress_template | base64 -d > "$temporary/expected-ops-caddyfile"
cmp "$temporary/expected-ops-caddyfile" "$ops_config/ingress/Caddyfile"
configured_sum=$(test_tree_digest "$ops_config")
configure_ops >/dev/null
[[ "$(test_tree_digest "$ops_config")" == "$configured_sum" ]] || fail 'A retry changed the Ops credentials or configuration bytes'
cmp "$ops_stage/ops/data/oathweave/iam/iam.db" "$restored/data/oathweave/iam/iam.db"

cmp "$linked_config/rehearsal-ops-ca.pem" "$temporary/ops-fixture.pem"
[[ $(stat -c %a "$linked_config/runtime.json") == 644 && $(stat -c %a "$linked_config/rehearsal-ops-ca.pem") == 644 ]]
jq -e '.edition=="agents" and (.products|keys)==["chattermost","emberpath","hivemem","hiveskills"] and
  .identity.issuer=="https://ops.example.com/api/oathweave" and .identity.linkedInstallationId=="fixture-agents" and
  all(.identity.clients[];.=="hivexui-agents--fixture-agents")' "$linked_config/runtime.json" >/dev/null
jq '.console.runtimeFile=.components.emberpath.envFile' "$temporary/agents-linked.json" > "$temporary/agents-runtime-conflict.json"
conflicting_workspace="$temporary/agent-runtime-conflict"
"$controller/hive.sh" migrate-split prepare-rehearsal --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
  --agents-config "$temporary/agents-runtime-conflict.json" --backup-directory "$backup" --workspace "$conflicting_workspace" \
  --non-interactive --allow-migrations >/dev/null
if configure_agents "$temporary/approved.json" "$temporary/agents-runtime-conflict.json" "$conflicting_workspace" > "$temporary/rejected" 2>&1; then
  fail 'The browser runtime overwrote a protected product environment file'
fi
grep -Fq 'runtime path already holds other configuration' "$temporary/rejected"
cmp "$conflicting_workspace/agents/config/emberpath.env" "$restored/config/emberpath.env"
jq --arg certificate "$agent_certificate" --arg key "$agent_key" '
  .bootstrap={adminUsername:"admin",adminEmail:"admin@example.com",certificateFile:$certificate,privateKeyFile:$key}
' "$temporary/agents-linked.json" > "$temporary/agents-console.json"
console_workspace="$temporary/agent-console"
"$controller/hive.sh" migrate-split prepare-rehearsal --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
  --agents-config "$temporary/agents-console.json" --backup-directory "$backup" --workspace "$console_workspace" \
  --non-interactive --allow-migrations >/dev/null
jq --rawfile anchor "$temporary/ops-fixture.pem" '.agentCa=$anchor' "$temporary/approved.json" > "$temporary/wrong-console-ca.json"
if configure_agents "$temporary/wrong-console-ca.json" "$temporary/agents-console.json" "$console_workspace" > "$temporary/rejected" 2>&1; then
  fail 'The Agent console accepted an authority that did not issue its certificate'
fi
grep -Fq 'Agent console certificate does not verify against its approved authority' "$temporary/rejected"
[[ ! -e "$console_workspace/agents/config/ingress" && ! -e "$console_workspace/agents/config/runtime.json" ]]
jq --rawfile anchor "$agent_certificate" '.agentCa=$anchor' "$temporary/approved.json" > "$temporary/console-approved.json"
if FIXTURE_RUNNING_PROJECT=$(jq -er .name "$console_workspace/agents/compose.rehearsal.json") \
    configure_agents "$temporary/console-approved.json" "$temporary/agents-console.json" "$console_workspace" > "$temporary/rejected" 2>&1; then
  fail 'Agent link configuration ignored a running container in the rehearsal project'
fi
grep -Fq 'Stop the restored Agent services' "$temporary/rejected"
[[ ! -e "$console_workspace/agents/config/ingress.env" ]]
configure_agents "$temporary/console-approved.json" "$temporary/agents-console.json" "$console_workspace" >/dev/null
console_dir="$console_workspace/agents/config"
HIVE_ROOT="$controller" HIVE_CONFIG="$temporary/agents-console.json" hive_ingress_template | base64 -d > "$temporary/expected-agent-caddyfile"
cmp "$temporary/expected-agent-caddyfile" "$console_dir/ingress/Caddyfile"
cmp "$agent_certificate" "$console_dir/ingress/console.crt"
cmp "$agent_key" "$console_dir/ingress/console.key"
cmp "$ops_certificate" "$console_dir/ingress/backend-ca.pem"
[[ $(stat -c '%a %u:%g' "$console_dir/ingress/console.key") == "600 $fixture_service_owner" &&
   $(stat -c '%a %u:%g' "$console_workspace/agents/data/ingress") == "700 $fixture_service_owner" ]]
[[ $(hive_env_get "$console_dir/ingress.env" HIVE_CONSOLE_HOST) == agents.example.com &&
   $(hive_env_get "$console_dir/ingress.env" EMBERPATH_ENDPOINT) == https://emberpath:9443 &&
   $(hive_env_get "$console_dir/ingress.env" HIVEMEM_ENDPOINT) == https://hivemem:18790 &&
   -z $(hive_env_get "$console_dir/ingress.env" OATHWEAVE_ENDPOINT) ]]
configured_console=$(test_tree_digest "$console_dir")
configure_agents "$temporary/console-approved.json" "$temporary/agents-console.json" "$console_workspace" >/dev/null
[[ $(test_tree_digest "$console_dir") == "$configured_console" ]]
runtime="$console_workspace" rehearsal_agents_config="$temporary/agents-console.json" rehearse --allow-migrations >/dev/null
agents_payload="$temporary/agents-payload"
package_promotion agents "$console_workspace" "$temporary/agents-console.json" "$agents_payload"
for member in data/ingress data/chattermost data/emberfold config/ingress config/chattermost config/emberfold; do
  grep -Fxq "$console_workspace/agents/$member" "$temporary/promotion-chown.log" ||
    fail "The Agent promotion did not normalize $member"
done
tar --numeric-owner -tvzf "$agents_payload/stores.tar.gz" |
  awk -v owner="${fixture_service_owner/:/\/}" '$6=="config/ingress/console.key" && $2==owner {found=1} END {exit !found}' ||
    fail 'The newly configured Agent ingress was packed with the wrong owner'
jq '.components.ingress.configDirectory=.components.emberpath.configDirectory' \
  "$temporary/agents-console.json" > "$temporary/agents-shared-console.json"
shared_console="$temporary/agent-console-shared-with-product"
"$controller/hive.sh" migrate-split prepare-rehearsal --config "$temporary/bridge.json" --ops-config "$temporary/ops.json" \
  --agents-config "$temporary/agents-shared-console.json" --backup-directory "$backup" --workspace "$shared_console" \
  --non-interactive --allow-migrations >/dev/null
if configure_agents "$temporary/console-approved.json" "$temporary/agents-shared-console.json" "$shared_console" > "$temporary/rejected" 2>&1; then
  fail 'The Agent ingress wrote its private key into a product configuration directory'
fi
grep -Fq 'Agent ingress shares its protected files with another service' "$temporary/rejected"
[[ ! -e "$shared_console/agents/config/emberpath/console.key" ]]
jq '.services.oathweave.ports=["4200:4200"]' "$runtime/ops/compose.rehearsal.json" > "$runtime/ops/modified.json"
mv -T "$runtime/ops/modified.json" "$runtime/ops/compose.rehearsal.json"
if rehearse --allow-migrations > "$temporary/drift.log" 2>&1; then fail 'The altered rehearsal Compose file was accepted'; fi
grep -Fq 'Compose file differs' "$temporary/drift.log"
sqlite="$work/ops/data/oathweave/iam/iam.db"
python3 - "$sqlite" <<'PYTHON'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as database:
    database.execute("UPDATE webauthn_credentials SET publicKey='different-synthetic-key'")
PYTHON
if verify_identity > "$temporary/rejected" 2>&1; then fail 'A changed restored passkey was accepted'; fi
grep -Fq 'accounts or passkeys differ from the archived baseline' "$temporary/rejected"
! grep -Fq 'different-synthetic-key' "$temporary/rejected"
cmp "$work/ops/data/oathweave/record" "$restored/data/oathweave/record"
cmp "$work/agents/data/hivemem/record" "$restored/data/hivemem/record"
cmp "$work/agents/config/hivemem.env" "$restored/config/hivemem.env"
cmp "$work/ops/config/runtime.json" "$restored/config/runtime.json"
[[ $(stat -c %a "$work/ops/config/runtime.json") == 644 &&
   $(stat -c %a "$work/agents/config/hivemem.env") == 600 ]] || fail 'Public runtime or protected environment mode is incorrect'
cmp "$work/agents/native-profiles/profile" "$restored/native-profiles/profile"
for kind in ops agents; do
  jq -e --arg base "$work/$kind/" '
    (.name|startswith("split-")) and all(.networks[]; .internal==true) and
    all(.services[]; .ports==null and .restart==null and .environment.HIVE_REHEARSAL=="true" and
      all(.volumes[];.source|startswith($base)) and all(.env_file[]?;startswith($base)))
  ' "$work/$kind/compose.rehearsal.json" >/dev/null
done
[[ ! -e "$work/ops/data/hivemem" && ! -e "$work/agents/data/oathweave" &&
   ! -e "$work/ops/compose.json" && -f "$work/bridge-records/compose.json" &&
   $(stat -c %a "$work") == 700 && $(sha256sum "$backup/state.tar.gz") == "$source_sum" ]] ||
  fail 'Archive preparation does not preserve isolation and source bytes'
if prepare "$work" > "$temporary/rejected" 2>&1; then fail 'Existing rehearsal workspace was reused'; fi
if locale -a | grep -iqEx 'en_US\.(utf8|utf-8)'; then
  (
    for root in data config; do
      for file in Z-record a-record a_b a-b; do
        printf '%s\n' "$file" > "$restored/$root/hivemem/$file"
      done
    done
    LC_ALL=en_US.UTF-8 write_fixture_backup
    [[ $(LC_ALL=C.UTF-8 test_tree_digest "$restored/data") != "$(jq -er .dataSHA256 "$backup/receipt.json")" ]] ||
      fail 'The legacy archive fixture does not distinguish file collation'
    local_archive=$(sha256sum "$backup/state.tar.gz" "$backup/receipt.json")
    LC_ALL=C.UTF-8 prepare "$temporary/locale-rehearsal" | jq -e '.stage=="prepared"' >/dev/null
    [[ "$(sha256sum "$backup/state.tar.gz" "$backup/receipt.json")" == "$local_archive" ]] ||
      fail 'Cross-locale preparation changed the source evidence'
    cp "$backup/receipt.json" "$temporary/legacy-receipt.json"
    printf 'different file contents\n' > "$restored/data/hivemem/Z-record"
    tar -czf "$backup/state.tar.gz" -C "$restored" data config releases native-profiles compose.json receipt.json installation.json data-formats.json
    jq --arg sha "$(sha256sum "$backup/state.tar.gz" | cut -d ' ' -f1)" '.sha256=$sha' \
      "$temporary/legacy-receipt.json" > "$backup/receipt.json"
    if LC_ALL=C.UTF-8 prepare "$temporary/locale-damaged" > "$temporary/rejected" 2>&1; then
      fail 'A different backup tree was accepted by legacy collation verification'
    fi
    grep -Fq 'Restored trees do not match the backup receipt' "$temporary/rejected"
  )
fi
printf x >> "$backup/state.tar.gz"
if prepare "$temporary/damaged" > "$temporary/rejected" 2>&1; then fail 'Corrupt archive was accepted'; fi
grep -Fq 'Backup archive checksum differs' "$temporary/rejected"
ln -s record "$restored/data/hivemem/linked"
write_fixture_backup
if prepare "$temporary/unsafe" > "$temporary/rejected" 2>&1; then fail 'Archive with link was accepted'; fi
grep -Fq 'Archive contains a link' "$temporary/rejected"

printf '\n' >> "$controller/releases/agents/4.0.0.json"
reject_plan "$temporary/ops.json" "$temporary/agents.json" 'signature'
printf 'Passed: signed split plans preserve Ops identity and prepare private restored copies without starting services.\n'
