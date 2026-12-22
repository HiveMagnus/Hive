#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
HIVE_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$HIVE_ROOT/scripts/suite/controller.sh"
source "$HIVE_ROOT/scripts/suite/guided-setup.sh"
source "$HIVE_ROOT/scripts/suite/guided-v4.sh"
source "$HIVE_ROOT/scripts/suite/registry.sh"
source "$HIVE_ROOT/scripts/suite/adapters.sh"
source "$HIVE_ROOT/scripts/suite/skills-integration.sh"
source "$HIVE_ROOT/scripts/suite/initialize.sh"
fixture_root=$(mktemp -d)
trap 'rm -rf -- "$fixture_root"' EXIT
export XDG_CONFIG_HOME="$fixture_root/settings"
HIVE_VERSION=4.0.0
HIVE_TRUST_KEY="$fixture_root/publisher.pub"
openssl genpkey -algorithm ED25519 -out "$fixture_root/publisher.key"
openssl pkey -in "$fixture_root/publisher.key" -pubout -out "$HIVE_TRUST_KEY"
digest=$(hive_controller_digest)
for kind in ops agents; do
  jq --arg kind "$kind" --arg digest "$digest" '
    .components["hive-registry"].image as $tool |
    .version="4.0.0" | .kind=$kind | .controllerSHA256=$digest |
    .link={toolImage:$tool,protocol:1,accepts:[1]} | .upgrade={minSuiteFrom:"3.25.9"} |
    (if $kind=="ops" then ["magnus","magnus-postgres","magnus-redis","hive-registry","hivexui","ingress","oathweave","oathweave-redis"]
     else ["emberpath","hivemem","hivemem-qdrant","hiveskills","hivexui","ingress"] end) as $names |
    .profiles={core:$names,full:$names} |
    .components|=with_entries(.key as $name|select($names|index($name)!=null))
  ' "$HIVE_ROOT/releases/3.25.9.json" > "$fixture_root/$kind.json"
  openssl pkeyutl -sign -inkey "$fixture_root/publisher.key" -rawin \
    -in "$fixture_root/$kind.json" -out "$fixture_root/$kind.json.sig"
done
hive_setup_directory() { mkdir -m 700 "$1"; }
hive_setup_origin() { HIVE_SETUP_ORIGIN="https://$test_kind.example.com:65447"; }
hive_setup_certificate() {
  HIVE_SETUP_CERTIFICATE="$fixture_root/$test_kind.crt"
  HIVE_SETUP_PRIVATE_KEY="$fixture_root/$test_kind.key"
}
hive_guided_join_token() {
  HIVE_GUIDED_JOIN_TOKEN="hjt_1.$(printf '%s' 'https://ops.example.com:65447' | base64 -w0 | tr '+/' '-_' | tr -d '=').$(openssl rand -hex 32).$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
}
hive_prompt() {
  local variable=$1 label=$2 value=${3:-}
  case "$label" in
    'Console HTTPS origin') value=${origin_override:-$value};;
    'HTTPS bind address') value=${bind_override:-$value};;
    'Operator source CIDRs (comma separated)') value=${sources_override:-$value};;
    'Installation name') value="fixture-$test_kind";;
    'Installation directory on this host') value="$fixture_root/$test_kind";;
    'Bootstrap account email') value='admin@example.com';;
    'Verified Ops HTTPS origin'|'Magnus API listener port'*) exit 10;;
    'Public CA certificate pinned by the Ops join token') value="$fixture_root/ops-ca.pem";;
    'Additional browser sign-in source CIDRs (blank for none)') value='192.0.2.10/32';;
    'Ops control-plane source CIDRs for a local Magnus agent (blank for none)') value='192.0.2.12/32';;
    'Linked Agent server source CIDRs (blank for none)'|'Ops source CIDRs for product access (blank for none)') value='192.0.2.11/32';;
  esac
  printf -v "$variable" '%s' "$value"
}
for test_kind in ops agents; do
  HIVE_MANIFEST="$fixture_root/$test_kind.json"
  HIVE_SIGNATURE="$HIVE_MANIFEST.sig"
  HIVE_INSTALL_KIND=$test_kind
  hive_configure_v4
  jq -e --arg kind "$test_kind" --arg dir "$fixture_root" '
    .kind==$kind and .hosts.control.target=="local" and .console.httpsPort==65447 and
    .firewall.operators==["127.0.0.1/32","::1/128"] and
    (if $kind=="agents" then
      .ops.url=="https://ops.example.com:65447" and .ops.caFile==($dir+"/ops-ca.pem") and .ops.agentServerId=="fixture-agents" and
      .firewall.ops==["192.0.2.11/32"] and .components["hive-registry"]==null
     else (.console|has("nativeListeners")|not) and .bootstrap.opsLinkCaFile==($dir+"/ops.crt") and
      .firewall.ops==["192.0.2.12/32"] and .firewall.links==["192.0.2.11/32"] and .firewall.signIn==["192.0.2.10/32"] end)
  ' "$HIVE_CONFIG" >/dev/null
  [[ $(stat -c %a "$HIVE_CONFIG") == 600 ]]
done

# Signed but incompatible inputs must name the two protocols separately.
(
  jq '.ops.linkProtocol=2' "$HIVE_CONFIG" > "$fixture_root/skew.json"
  if (HIVE_CONFIG="$fixture_root/skew.json"; hive_validate; hive_manifest) > "$fixture_root/reason" 2>&1; then exit 1; fi
  grep -Fq 'Agent link protocol 1 does not accept Ops protocol 2' "$fixture_root/reason" || { cat "$fixture_root/reason"; exit 1; }
  jq 'del(.controllerSHA256)' "$HIVE_MANIFEST" > "$fixture_root/bad-digest.json"
  HIVE_MANIFEST=$fixture_root/bad-digest.json
  HIVE_SIGNATURE=$HIVE_MANIFEST.sig
  openssl pkeyutl -sign -inkey "$fixture_root/publisher.key" -rawin -in "$HIVE_MANIFEST" -out "$HIVE_SIGNATURE"
  if (hive_validate; hive_manifest) > "$fixture_root/reason" 2>&1; then exit 1; fi
  grep -Fq 'Invalid controller digest' "$fixture_root/reason" || { cat "$fixture_root/reason"; exit 1; }
)

# Use the real origin selection and prompts with a deterministic local Tailscale identity.
(
  source "$HIVE_ROOT/scripts/suite/guided-setup.sh"
  HIVE_GUIDED_SETUP=true HIVE_SETUP_LOCAL=yes
  hive_setup_directory() { mkdir -p "$1"; }
  hive_setup_certificate() { HIVE_SETUP_CERTIFICATE="$fixture_root/console.crt"; HIVE_SETUP_PRIVATE_KEY="$fixture_root/console.key"; }
  tailscale() {
    case "$*" in
      'status --json') echo '{"Self":{"DNSName":"console.example.com."},"CertDomains":["console.example.com"]}';;
      'ip -4') echo "${test_ip:-100.90.1.2}";;
      *) return 1;;
    esac
  }
  for test_kind in ops agents; do
    HIVE_MANIFEST="$fixture_root/$test_kind.json"
    HIVE_SIGNATURE="$HIVE_MANIFEST.sig"
    HIVE_INSTALL_KIND=$test_kind
    for scenario in defaults local restricted invalid other remote; do
      XDG_CONFIG_HOME="$fixture_root/$scenario-settings"
      bind_override='' sources_override='' test_ip='' origin_override=''
      expected_bind=100.90.1.2 expected_sources=100.64.0.0/10
      case "$scenario" in
        local) bind_override=127.0.0.1; expected_bind=127.0.0.1; expected_sources=127.0.0.1/32,::1/128;;
        restricted) sources_override=100.100.10.10/32; expected_sources=$sources_override;;
        other) origin_override=https://other.example.com; expected_bind=127.0.0.1; expected_sources=127.0.0.1/32,::1/128;;
        remote) bind_override=192.0.2.4; sources_override=192.0.2.0/24; expected_bind=$bind_override; expected_sources=$sources_override;;
        invalid) test_ip=192.0.2.1; expected_bind=127.0.0.1; expected_sources=127.0.0.1/32,::1/128;;
      esac
      hive_configure_v4
      jq -e --arg bind "$expected_bind" --arg sources "$expected_sources" '
        .console.bindAddress==$bind and .firewall.operators==($sources|split(",")) and
        .firewall.nodes==[] and (.firewall.links // .firewall.ops)==["192.0.2.11/32"]
      ' "$HIVE_CONFIG" >/dev/null
    done
  done
)

hive_confirm() { return 0; }
hive_agent_link() {
  case "$1" in
    read) [[ -f "$fixture_root/joined" ]] && printf '{"status":"active"}\n';;
    join)
      IFS= read -r supplied
      [[ "$supplied" == "$HIVE_GUIDED_JOIN_TOKEN" && $HIVE_AGENT_JOIN_TOKEN_FILE == - && $HIVE_AGENT_JOIN_CA_FILE == "$fixture_root/agents.crt" ]]
      touch "$fixture_root/joined"
      printf '{"serverId":"fixture-agents","status":"pending","keyFingerprint":"sha256:fixture"}\n';;
  esac
}
hive_guided_agent_join | grep -Fq 'Approve fingerprint sha256:fixture'
source "$HIVE_ROOT/scripts/suite/guided-setup.sh"
HIVE_GUIDED_SETUP=true HIVE_SETUP_LOCAL=yes
jq '.agentPackage={name:"@hivemagnus/magnus-agent",version:"4.5.5",integrity:"fixture"}' "$HIVE_MANIFEST" > "$fixture_root/native-agents.json"
HIVE_MANIFEST="$fixture_root/native-agents.json"
hive_setup_ask() { [[ "$1" == 'Install the linked Magnus host agent and its Node.js runtime on this Agent server?' ]]; }
hive_checklist_supported() { return 1; }
steps=$(hive_setup_next_steps)
grep -Fq 'https://ops.example.com:65447' <<< "$steps"
grep -Fq 'magnus-agent install' <<< "$steps"
if grep -Fq 'initial-credentials.env' <<< "$steps"; then exit 1; fi
if grep -Fq "$HIVE_GUIDED_JOIN_TOKEN" "$HIVE_CONFIG"; then exit 1; fi
HIVE_GUIDED_JOIN_TOKEN=invalid
if hive_guided_token_origin; then exit 1; fi
ops_steps=$(HIVE_CONFIG="$fixture_root/settings/hive/fixture-ops/installation.json" hive_setup_next_steps)
for product in ardentstudio cindertrace embermend; do grep -Fq "hive.sh add $product" <<< "$ops_steps"; done
hive_setup_next_steps() { :; }
bash() {
  [[ "$1" == "$HIVE_ROOT/hive.sh" && "$2" == magnus-agent && "$3" == install ]]
  printf '%s\n' "${@:4}" > "$fixture_root/native-invocation"
}
jq '.firewall.ops=[]' "$HIVE_CONFIG" > "$fixture_root/no-callback.json"
HIVE_CONFIG=$fixture_root/no-callback.json hive_setup_finish > "$fixture_root/skipped"
grep -Fq 'firewall.ops' "$fixture_root/skipped"
[[ ! -e "$fixture_root/native-invocation" ]]
hive_setup_finish
grep -Fxq -- "$HIVE_CONFIG" "$fixture_root/native-invocation"
grep -Fxq -- "$HIVE_MANIFEST" "$fixture_root/native-invocation"
if grep -Fxq -- --magnus-port "$fixture_root/native-invocation"; then exit 1; fi
grep -Fxq -- --install-node "$fixture_root/native-invocation"
! grep -Fq -- --enrollment-token-file "$fixture_root/native-invocation"
printf 'Passed: separate guided configurations, Agent join approval and optional signed native enrollment.\n'
