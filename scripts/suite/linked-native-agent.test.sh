#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
HIVE_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$HIVE_ROOT/scripts/suite/controller.sh"
source "$HIVE_ROOT/scripts/suite/magnus-agent.sh"
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
HIVE_VERSION=4.0.0
HIVE_MANIFEST="$fixture/manifest.json"
HIVE_CONFIG="$fixture/installation.json"
HIVE_LINKED_NODE_PORT=''
HIVE_LINKED_NODE_TOKEN_FILE="$fixture/node-token"
HIVE_CONFIRMED=true
jq -n --arg dir "$fixture/install" '
  {installation:"fixture-agent",kind:"agents",origin:"https://agents.example.com",
   ops:{url:"https://ops.example.com",agentServerId:"fixture-agent"},hosts:{control:{directory:$dir}},
   console:{host:"control"},bootstrap:{certificateFile:"/opt/example/console.crt",privateKeyFile:"/opt/example/console.key"}}
' > "$HIVE_CONFIG"
jq -n '{kind:"agents",agentPackage:{name:"@hivemagnus/magnus-agent",version:"1.0.0",integrity:("sha512-"+("a"*86)+"==")}}' > "$HIVE_MANIFEST"
printf 'mne_%043d\n' 0 > "$HIVE_LINKED_NODE_TOKEN_FILE"
hive_agent_link() {
  [[ "$1" == describe ]]
  jq -n --arg server "${test_server:-fixture-agent}" --arg origin "$(jq -r .ops.url "$HIVE_CONFIG")" '{opsOrigin:$origin,agentOrigin:"https://agents.example.com",opsCa:"fixture CA",link:{serverId:$server}}'
}
hive_magnus_agent_action() {
  [[ "$1" == control ]]
  jq -e '.root=="/opt/magnus-agent"' <<< "$3" >/dev/null
  case "$2" in
    magnus-agent-preflight)
      printf '{"systemd":true,"port":{"state":"free"},"node":{"ok":true},"installedVersion":"","service":"active"}\n';;
    magnus-agent-identity)
      printf '{"installedVersion":"1.0.0","unit":true,"identity":{"state":"bound","nodeId":"fixture-node","keyFingerprint":"fixture-key"}}\n';;
    magnus-agent-install)
      jq -e --arg expected "${expected_control:-$(jq -r .ops.url "$HIVE_CONFIG")}" '
        .controlApiUrl==$expected and .hostFqdn=="agents.example.com" and
        .nodeKeysOnly and .linkedControlCa=="fixture CA" and .package.version=="1.0.0"
      ' <<< "$3" >/dev/null
      if [[ -n "${HIVE_LINKED_NODE_TOKEN_FILE:-}" ]]; then
        jq -e '.nodeCredentials=="token"' <<< "$3" >/dev/null
        [[ "$(stat -c %a "$HIVE_HOST_SECRET_FILE")" == 600 && "$3" != *mne_* ]]
        jq -e '.enrollmentToken|test("^mne_0{43}$")' "$HIVE_HOST_SECRET_FILE" >/dev/null
      else
        [[ -z "$HIVE_HOST_SECRET_FILE" ]]
        jq -e '.nodeCredentials==null' <<< "$3" >/dev/null
      fi
      jq -c '{service:"active",nodeCredential:{state:"bound",nodeId:"fixture-node",keyFingerprint:"fixture-key"},controlApiUrl,endpointTransition,legacyControlApiUrl,heartbeatAcceptedAt:"2026-01-01T00:00:00.000Z"}' <<< "$3";;
    *) return 1;;
  esac
}
hive_magnus_agent status | jq -e '
  .installedVersion=="1.0.0" and .service=="active" and .nodeCredential.state=="bound"
' >/dev/null
hive_magnus_agent install | jq -e '.nodeCredential.state=="bound"' >/dev/null
HIVE_LINKED_NODE_TOKEN_FILE='' hive_magnus_agent install | jq -e '.nodeCredential.state=="bound"' >/dev/null
jq '.ops.url="https://ops.example.com:8443"' "$HIVE_CONFIG" > "$fixture/custom"
mv "$fixture/custom" "$HIVE_CONFIG"
hive_magnus_agent install | jq -e '.nodeCredential.state=="bound"' >/dev/null
HIVE_LINKED_NODE_PORT=8443 hive_magnus_agent install | jq -e '.nodeCredential.state=="bound"' >/dev/null
if HIVE_LINKED_NODE_PORT=4400 hive_magnus_agent install > "$fixture/refusal" 2>&1; then
  echo 'Fresh linked enrollment accepted an unapproved port' >&2; exit 1
fi
HIVE_LINKED_NODE_PORT=4400 HIVE_LINKED_NODE_TOKEN_FILE='' expected_control=https://ops.example.com:4400 hive_magnus_agent install |
  jq -e '.endpointTransition==null and .legacyControlApiUrl=="https://ops.example.com:4400"' >/dev/null
HIVE_MIGRATE_MAGNUS_PORT=4400 HIVE_LINKED_NODE_TOKEN_FILE='' hive_magnus_agent install |
  jq -e '.endpointTransition=="migrate" and .controlApiUrl=="https://ops.example.com:8443" and .legacyControlApiUrl=="https://ops.example.com:4400"' >/dev/null
HIVE_ROLLBACK_MAGNUS_PORT=4400 HIVE_LINKED_NODE_TOKEN_FILE='' expected_control=https://ops.example.com:4400 hive_magnus_agent install |
  jq -e '.endpointTransition=="rollback" and .controlApiUrl=="https://ops.example.com:4400"' >/dev/null
if HIVE_MIGRATE_MAGNUS_PORT=4400 hive_magnus_agent install > "$fixture/refusal" 2>&1; then
  echo 'Migration accepted a replacement enrollment token' >&2; exit 1
fi
if HIVE_MIGRATE_MAGNUS_PORT=8443 HIVE_LINKED_NODE_TOKEN_FILE='' hive_magnus_agent install > "$fixture/refusal" 2>&1; then
  echo 'Accepted a migration with no endpoint change' >&2; exit 1
fi
if test_server=foreign-agent hive_magnus_agent install > "$fixture/refusal" 2>&1; then
  printf 'Accepted a foreign Agent installation\n' >&2; exit 1
fi
grep -Fq 'approved link does not match' "$fixture/refusal"
chmod 644 "$HIVE_LINKED_NODE_TOKEN_FILE"
if hive_magnus_agent install > "$fixture/refusal" 2>&1; then
  printf 'Accepted an exposed enrollment token\n' >&2; exit 1
fi
grep -Fq 'must be owner-only' "$fixture/refusal"

jq -n --arg directory "$fixture/ops" '
  {kind:"ops",components:{magnus:{host:"control"}},hosts:{control:{$directory}}}
' > "$HIVE_CONFIG"
HIVE_LINKED_NODE_TOKEN_OUTPUT="$fixture/issued-token"
issued_calls="$fixture/issued-calls"
hive_magnus_agent_action() {
  [[ "$1" == control && "$2" == magnus-agent-linked-node-token ]]
  jq -e '.nodeId=="fixture-node" and .agentServerId=="fixture-agent"' <<< "$3" >/dev/null
  printf 'call\n' >> "$issued_calls"
  printf 'mne_%043d\n' 0
}
hive_magnus_agent issue-node-token fixture-node fixture-agent > "$fixture/notice"
[[ $(stat -c %a "$HIVE_LINKED_NODE_TOKEN_OUTPUT") == 600 ]]
LC_ALL=C grep -xqE 'mne_0{43}' "$HIVE_LINKED_NODE_TOKEN_OUTPUT"
! grep -q 'mne_' "$fixture/notice"
if hive_magnus_agent issue-node-token fixture-node fixture-agent > "$fixture/refusal" 2>&1; then
  printf 'Existing node token file was overwritten\n' >&2; exit 1
fi
[[ $(wc -l < "$issued_calls") == 1 ]]
printf 'Passed: protected node enrollment uses the approved Agent link and its signed package.\n'

# Exercise the actual container-side response parser without issuing any tokens.
cat > "$fixture/reply.mjs" <<'JS'
globalThis.fetch = async () => Response.json(
  {error:{code:process.env.TEST_CODE,message:"private upstream detail"}},
  {status:409},
);
JS
docker() {
  node --import "$fixture/reply.mjs" --input-type=module -e "${!#}"
}
export fixture
export -f docker
for code in AGENT_SERVER_UNAVAILABLE AGENT_SERVER_BINDING_CONFLICT; do
  if TEST_CODE=$code bash "$HIVE_ROOT/scripts/suite/magnus-agent-host.sh" >"$fixture/result" 2>"$fixture/error" <<'JSON'
{"action":"magnus-agent-linked-node-token","magnusAgent":{"compose":"/fixture/compose.json","nodeId":"fixture-node","agentServerId":"agents"}}
JSON
  then echo 'Refusal returned success' >&2; exit 1; fi
  [[ ! -s "$fixture/result" && $(cat "$fixture/error") != *"private upstream detail"* ]]
  if [[ $code == AGENT_SERVER_UNAVAILABLE ]]; then
    grep -Fq 'agent-servers reconcile' "$fixture/error"
  else
    grep -Fq 'HTTP 409' "$fixture/error"
    if grep -Fq 'reconcile' "$fixture/error"; then exit 1; fi
  fi
done

# The host script runs against a disposable bound node. Stub only system services,
# TLS and the installed binary. Preserve the actual file replacement and journal.
(
  root=$fixture/node
  export MAGNUS_AGENT_UNIT="$fixture/agent.service"
  mkdir -p "$root/identity" "$root/node_modules/@hivemagnus/magnus-agent/dist" "$fixture/bin"
  printf '{"version":"5.0.0"}\n' > "$root/node_modules/@hivemagnus/magnus-agent/package.json"
  touch "$root/node_modules/@hivemagnus/magnus-agent/dist/index.js" "$MAGNUS_AGENT_UNIT" "$root/identity/node.key"
  printf '{"installation":"fixture-agent","phase":"complete","schema":1}\n' > "$root.native-owner.json"
  key=$(printf 'a%.0s' {1..64})
  jq -nc --arg key "$key" '{keyId:$key,nodeId:"fixture-node",serverKeys:[{keyId:"server",publicKey:"public"}]}' > "$root/identity/binding-${key:0:16}.json"
  openssl req -x509 -newkey ed25519 -nodes -days 1 -subj /CN=ops.example.com \
    -keyout "$fixture/ca.key" -out "$fixture/ca.pem" 2>/dev/null
  ca="$root/ops-ca-$(openssl x509 -in "$fixture/ca.pem" -outform DER | sha256sum | cut -d ' ' -f1).pem"
  cp "$fixture/ca.pem" "$ca"
  printf '%s\n' CONTROL_API_URL=https://ops.example.com:4400 HOST_FQDN=agents.example.com \
    "CONTROL_API_CA_PATH=$ca" "NODE_EXTRA_CA_CERTS=$ca" MAGNUS_AGENT_INSTALLATION_KIND=agents \
    NODE_MANAGER_PORT=4100 OPERATOR_SETTING=preserved > "$root/.env"
  cp "$root/.env" "$fixture/original"
  cat > "$fixture/bin/id" <<'STUB'
#!/bin/bash
echo 0
STUB
  cat > "$fixture/bin/systemctl" <<'STUB'
#!/bin/bash
case "$1" in
  show) echo "$fixture/node";;
  is-active) echo active;;
  restart) echo restart >> "$fixture/restarts";;
  *) exit 2;;
esac
STUB
  cat > "$fixture/bin/openssl" <<'STUB'
#!/bin/bash
if [[ "$1" == s_client ]]; then
  printf '%s\n' "$*" > "$fixture/tls-command"
  [[ ! -f "$fixture/reject-tls" ]]
else exec /usr/bin/openssl "$@"; fi
STUB
  cat > "$fixture/bin/curl" <<'STUB'
#!/bin/bash
[[ " $* " == *' --cacert '* && "${!#}" == https://ops.example.com*/api/v1/node-enrollment/server-key ]] || exit 2
if [[ -e "$fixture/wrong-key" ]]; then
  echo '{"success":true,"data":{"keys":[{"keyId":"server","publicKey":"changed","status":"active"}]}}'
else echo '{"success":true,"data":{"keys":[{"keyId":"server","publicKey":"public","status":"active"}]}}'; fi
if [[ -e "$fixture/redirect" ]]; then echo 302; else echo 200; fi
STUB
  cat > "$fixture/bin/node" <<'STUB'
#!/bin/bash
case "$1 $2" in
  '--version '*) echo v24.24.0;;
  *' --help') echo 'enroll --token identity show';;
  *' check') [[ -f "$4" ]];;
  *' identity') jq -nc --arg key "$(printf 'a%.0s' {1..64})" '{state:"bound",nodeId:"fixture-node",keyId:$key,keyFingerprint:"fixture-key"}';;
  *' acceptance')
    [[ "$MAGNUS_AGENT_SELF_URL" == https://agents.example.com:4100 ]] || exit 2
    now=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)
    [[ ! -e "$fixture/stale" ]] || now=2000-01-01T00:00:00.000Z
    jq -nc --arg now "$now" '{ok:true,version:"5.0.0",heartbeatAcceptedAt:$now}';;
  *) exit 2;;
esac
STUB
  chmod 700 "$fixture"/bin/*
  export PATH="$fixture/bin:$PATH"
  transition() {
    jq -nc --arg action "$1" --arg origin "$2" --arg old "$3" --arg root "$root" --rawfile ca "$fixture/ca.pem" '
      {action:"magnus-agent-install",installation:"fixture-agent",kind:"agents",opsOrigin:$origin,
       magnusAgent:({$root,opsOrigin:$origin,hostFqdn:"agents.example.com",package:{version:"5.0.0"},
         linkedControlCa:$ca,nodeKeysOnly:true,controlApiUrl:(if $action=="rollback" then $old else $origin end)}
         + if $action=="" then {} else {endpointTransition:$action,legacyControlApiUrl:$old} end)}' |
        bash "$HIVE_ROOT/scripts/suite/magnus-agent-host.sh" > "$fixture/response" 2> "$fixture/failure"
  }
  origin=https://ops.example.com
  old=$origin:4400
  refused() {
    if transition "$@"; then echo 'Unexpected endpoint change' >&2; exit 1; fi
    cmp "$fixture/original" "$root/.env"
  }
  refused '' "$origin" "$old"
  refused migrate "$origin" "$origin:4401"
  refused migrate https://other.example.com "$old"
  touch "$fixture/reject-tls"
  refused migrate "$origin" "$old"
  rm "$fixture/reject-tls"
  for fault in wrong-key redirect; do
    touch "$fixture/$fault"
    refused migrate "$origin" "$old"
    grep -Fq 'pinned Magnus signing keys' "$fixture/failure"
    rm "$fixture/$fault"
  done
  printf 'another trust anchor\n' > "$ca"
  refused migrate "$origin" "$old"
  grep -Fq 'trust anchor' "$fixture/failure"
  cp "$fixture/ca.pem" "$ca"
  [[ ! -e "$fixture/restarts" ]]
  touch "$fixture/stale"
  refused migrate "$origin" "$old"
  grep -Fq 'Restored and restarted' "$fixture/failure"
  [[ $(wc -l < "$fixture/restarts") == 2 ]]
  rm "$fixture/stale"
  transition migrate "$origin" "$old" || { cat "$fixture/failure" >&2; exit 1; }
  grep -Fq -- '-connect ops.example.com:443 ' "$fixture/tls-command"
  jq -e '.controlApiUrl=="https://ops.example.com" and .nodeCredential.nodeId=="fixture-node" and .heartbeatAcceptedAt!=null' "$fixture/response" >/dev/null
  grep -Fxq "CONTROL_API_URL=$origin" "$root/.env"
  grep -Fxq OPERATOR_SETTING=preserved "$root/.env"
  jq -nc --arg root "$root" '{action:"magnus-agent-identity",kind:"agents",magnusAgent:{$root}}' |
    bash "$HIVE_ROOT/scripts/suite/magnus-agent-host.sh" |
    jq -e --arg origin "$origin" '.controlApiUrl==$origin and .identity.nodeId=="fixture-node"' >/dev/null
  [[ $(stat -c %a "$root/control-origin.json") == 600 ]]
  if transition rollback "$origin" "$origin:4401"; then echo 'Accepted a different rollback endpoint' >&2; exit 1; fi
  grep -Fxq "CONTROL_API_URL=$origin" "$root/.env"
  transition rollback "$origin" "$old"
  cmp "$fixture/original" "$root/.env"
  transition migrate "$origin:8443" "$old"
  grep -Fxq "CONTROL_API_URL=$origin:8443" "$root/.env"
  grep -Fq -- '-connect ops.example.com:8443 ' "$fixture/tls-command"
  echo 'Passed: a pinned linked node changes only its endpoint, requiring fresh heartbeat evidence and exact rollback provenance.'
)

# Exercise the actual installer functions with private paths. Systemd and chgrp
# are simulated; the owner marker, Unix socket, definition checks, staged file
# replacement and controller receipt validation are real.
(
  script="$HIVE_ROOT/scripts/suite/magnus-agent-host.sh"
  eval "$(sed -n '/^valid_control_origin() {/,/^}/p; /^get() {/,/^}/p; /^directory_inode() { /p; /^directory_birth() {/,/^}/p; /^relay_definition() {/,/^# A routing change/p' "$script")"
  installation=fixture-agent
  relay_base=$fixture/relay
  relay_dir=$relay_base/$installation
  relay_name=hive-magnus-agent-$installation
  relay_units=$fixture/units
  relay_gid=64210
  relay_origin=https://agents.example.com:8443
  root=$fixture/host-agent
  mkdir -m 700 "$relay_units" "$root" "$fixture/site"
  die() { echo "$*" >&2; exit 1; }
  input=$(jq -nc --arg dir "$fixture/site" --arg origin "$relay_origin" '{kind:"agents",$origin,directory:$dir}')
  jq -n --arg source "$relay_dir" '{services:{ingress:{group_add:["64210"],environment:{HIVE_CALLBACK_ENABLED:"true",
      HIVE_CALLBACK_HOST:"agents.example.com"},volumes:[{type:"bind",read_only:true,$source,target:"/run/hive-node"}]}}}' > "$fixture/site/compose.json"
  jq -n --arg root "$root" --arg id "$installation" --arg inode "$(directory_inode "$root")" --arg birth "$(directory_birth "$root")" \
     '{schema:1,phase:"complete",installation:$id,agentRootCreated:true,agentRoot:$root,agentRootInode:$inode,agentRootBirth:$birth}' > "$root.native-owner.json"
  printf '%s\n' NODE_MANAGER_PORT=4100 HOST_FQDN=agents.example.com OPERATOR_SETTING=kept > "$root/.env"
  key=$(printf 'b%.0s' {1..64})
  node=$(jq -nc --arg key "$key" '{nodeId:"fixture-node",keyId:$key}')
  request=$(jq -nc --arg origin "$relay_origin" --argjson who "$node" \
    '{callback:($who+{verified:true,mode:"applied",from:4100,to:8443,$origin,rollback:false})}')
  getent() { return 2; }
  chgrp() { [[ "$1" == 64210 && "$2" == "$relay_dir" ]]; }
  stat() {
    case "$*" in
      "-c %g:%a $relay_dir") printf '64210:%s\n' "$(command stat -c %a "$relay_dir")";;
      "-c %g:%a $relay_dir/agent.sock") echo '64210:660';;
      "-c %u:%g:%a $relay_dir/agent.sock") echo '0:64210:660';;
      *) command stat "$@";;
    esac
  }
  systemctl() {
    case "$1" in
      enable) [[ -S "$relay_dir/agent.sock" ]] || python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$relay_dir/agent.sock";;
      disable) unlink "$relay_dir/agent.sock";;
      show)
        case "$3" in
          --property=FragmentPath) if [[ -e "$relay_units/$2" ]]; then echo "$relay_units/$2"; fi;;
          --property=ActiveState) if [[ "$2" == *.socket ]]; then echo "${socket_state:-failed}"; else echo "${proxy_state:-inactive}"; fi;;
          --property=Result) echo exit-code;;
          --property=DropInPaths) echo "${dropins:-}";;
        esac;;
      stop|daemon-reload|is-active|restart) :;;
      *) return 1;;
    esac
  }
  relay_identity() { printf '%s\n' "$node"; }
  relay_health() { [[ ! -e "$fixture/fail-health" ]] && jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" '{ok:true,heartbeatAcceptedAt:$t}'; }
  entry() { printf '%s\n' ignored; }
  as_service() { [[ "$3" == check && -f "$5" ]]; }
  service_state() { echo active; }
  relay_listener() { local value; value=$(get "$root/.env" NODE_MANAGER_BIND_HOST); printf '%s:4100\n' "${value:-0.0.0.0}"; }
  ln -s "$fixture/site" "$relay_base"
  if (relay_manage prepare) 2>/dev/null; then exit 1; fi
  unlink "$relay_base"
  mkdir -p "$relay_dir"
  chmod 0777 "$relay_dir"
  if (relay_manage prepare) 2>/dev/null; then exit 1; fi
  chmod 0755 "$relay_dir"
  relay_manage prepare
  relay_manage check
  grep -Fqx "ListenStream=$relay_dir/agent.sock" "$relay_units/$relay_name.socket"
  if grep -Eq '^Socket(User|Group)=' "$relay_units/$relay_name.socket"; then exit 1; fi
  [[ $(command stat -c %a "$relay_dir") == 2710 ]]
  grep -Fqx 'SocketMode=0660' "$relay_units/$relay_name.socket"
  grep -Fqx 'ExecStart=/usr/lib/systemd/systemd-socket-proxyd 127.0.0.1:4100' "$relay_units/$relay_name.service"
  [[ ! -e "$root/callback-bind.json" ]]
  # A socket left by the previous installer can fail before bind on
  # systems that require an NSS record for a numeric SocketGroup.
  file="$relay_units/$relay_name.socket"
  cp "$file" "$fixture/new.socket"
  awk '/^SocketMode=/{print "SocketUser=root"; print "SocketGroup=64210"}1' "$fixture/new.socket" > "$fixture/old.socket"
  cat "$fixture/old.socket" > "$file"
  chmod 0710 "$relay_dir"; chmod g-s "$relay_dir"
  if (relay_manage prepare) 2>/dev/null; then exit 1; fi
  unlink "$relay_dir/agent.sock"
  if (relay_manage check) 2>/dev/null; then exit 1; fi
  if (socket_state=active relay_manage prepare) 2>/dev/null; then exit 1; fi
  if (proxy_state=active relay_manage prepare) 2>/dev/null; then exit 1; fi
  if (dropins=foreign.conf relay_manage prepare) 2>/dev/null; then exit 1; fi
  if (relay_origin=https://agents.example.com:7443 relay_manage prepare) 2>/dev/null; then exit 1; fi
  mv "$root/ingress-relay.json" "$fixture/record"
  if (relay_manage prepare) 2>/dev/null; then exit 1; fi
  mv "$fixture/record" "$root/ingress-relay.json"
  mv "$relay_units/$relay_name.service" "$fixture/previous.service"
  if (relay_manage prepare) 2>/dev/null; then exit 1; fi
  [[ ! -e "$relay_units/$relay_name.service" ]]
  mv "$fixture/previous.service" "$relay_units/$relay_name.service"
  cmp "$fixture/old.socket" "$file"
  echo '# unexpected' >> "$file"
  if (relay_manage prepare) 2>/dev/null; then exit 1; fi
  cat "$fixture/old.socket" > "$file"
  relay_manage prepare
  cmp "$fixture/new.socket" "$file"
  [[ $(command stat -c %a "$relay_dir") == 2710 ]]
  relay_manage check
  relay_manage prepare
  relay_manage check
  echo 'Passed: exact failed relay repair, GID inheritance, receipt checks and safe retry.'
  # Fresh private nodes can never be made public by the rollback command.
  echo NODE_MANAGER_BIND_HOST=127.0.0.1 >> "$root/.env"
  if relay_bind reopen-relay "$node" 2>/dev/null; then exit 1; fi
  sed -i '/^NODE_MANAGER_BIND_HOST=/d' "$root/.env"
  touch "$fixture/fail-health"
  if relay_bind cutover-relay "$node" 2>/dev/null; then exit 1; fi
  [[ $(relay_listener) == 0.0.0.0:4100 ]]
  rm "$fixture/fail-health"
  relay_bind cutover-relay "$node"
  [[ $(relay_listener) == 127.0.0.1:4100 ]]
  grep -qx OPERATOR_SETTING=kept "$root/.env"
  if relay_bind reopen-relay "$(jq '.nodeId="other"' <<< "$node")" 2>/dev/null; then exit 1; fi
  [[ $(relay_listener) == 127.0.0.1:4100 ]]
  relay_bind reopen-relay "$node"
  [[ $(relay_listener) == 0.0.0.0:4100 ]]
  echo 'foreign definition' >> "$relay_units/$relay_name.socket"
  if (relay_manage remove) 2>/dev/null; then exit 1; fi
  [[ -S "$relay_dir/agent.sock" ]]
  relay_definition socket > "$relay_units/$relay_name.socket"
  relay_manage remove
  [[ ! -e "$relay_dir/agent.sock" && ! -e "$relay_units/$relay_name.socket" && ! -e "$relay_units/$relay_name.service" ]]
  echo 'Passed: private callback directory, socket ownership, binding transition, failure recovery and guarded removal.'
)

# Use the signed Ops manifest selected by a single Agent configuration. The
# preview never changes a listener; only a matching application may cut it over.
(
  source "$HIVE_ROOT/scripts/suite/registry.sh"
  source "$HIVE_ROOT/scripts/suite/linked-native-backup.sh"
  HIVE_VERSION=4.0.13 HIVE_OPERATION=magnus-agent HIVE_ID=agents-example
  HIVE_CONFIG=$fixture/agents.json HIVE_LINKED_NATIVE_OPS_CONFIG=$fixture/ops.json
  HIVE_MANIFEST=$HIVE_ROOT/releases/agents/$HIVE_VERSION.json
  HIVE_TRUST_KEY=$HIVE_ROOT/trust/publisher.pub
  HIVE_LINKED_NODE_TOKEN_FILE='' HIVE_LINKED_NODE_TOKEN_OUTPUT='' HIVE_CALLBACK_APPLY_PLAN=''
  jq --arg version "$HIVE_VERSION" '.release=$version | .origin+=":8443" | .console.httpsPort=8443' \
    "$HIVE_ROOT/examples/agents.json" > "$HIVE_CONFIG"
  jq --arg version "$HIVE_VERSION" '.release=$version' "$HIVE_ROOT/examples/ops.json" > "$HIVE_LINKED_NATIVE_OPS_CONFIG"
  digest=$(sha256sum "$HIVE_ROOT/releases/$HIVE_VERSION.json" | cut -d' ' -f1)
  plan=$(printf 'c%.0s' {1..64})
  key=$(printf 'd%.0s' {1..64})
  echo public > "$fixture/binding"
  hive_agent_link() {
    jq -c '{agentOrigin:.origin,opsOrigin:.ops.url,link:{serverId:.ops.agentServerId}}' "$HIVE_CONFIG"
  }
  hive_magnus_agent_action() {
    local payload=$3
    [[ "$1" == control && "$4" == true ]] || return 1
    case "$2" in
      magnus-agent-relay)
        [[ "$HIVE_ID" == agents-example ]] || return 1
        if jq -e '.mode=="cutover-relay"' <<< "$payload" >/dev/null; then
          jq -e --arg plan "$plan" '.callback.plan==$plan and .callback.verified==true' <<< "$payload" >/dev/null || return 1
          echo private > "$fixture/binding"
        fi
        if jq -e '.mode=="reopen-relay"' <<< "$payload" >/dev/null; then echo reopened > "$fixture/binding"; fi
        jq -nc --arg key "$key" --arg bind "$(cat "$fixture/binding")" '{nodeId:"fixture-node",keyId:$key,binding:$bind}';;
      magnus-agent-callback)
        [[ "$HIVE_ID" == ops-example && "$HIVE_MANIFEST_DIGEST" == "$digest" ]] || return 1
        jq -e --arg key "$key" '.nodeId=="fixture-node" and .keyId==$key and .origin=="https://agents.example.com:8443" and .server=="agents-example"' <<< "$payload" >/dev/null || return 1
        jq -ce --arg plan "$plan" '
          select(.apply=="" or .apply==$plan) |
          . + {ok:true,verified:true,plan:$plan,mode:(if .from==.to then "verified" elif .apply=="" then "preview" else "applied" end)}' <<< "$payload";;
      *) return 1;;
    esac
  }
  hive_magnus_agent prepare-relay >/dev/null
  hive_magnus_agent cutover-relay | jq -e '.mode=="preview" and .from==4100 and .to==8443' >/dev/null
  [[ $(cat "$fixture/binding") == public ]]
  if HIVE_CALLBACK_APPLY_PLAN=$key hive_magnus_agent cutover-relay >/dev/null 2>&1; then exit 1; fi
  [[ $(cat "$fixture/binding") == public ]]
  HIVE_CALLBACK_APPLY_PLAN=$plan hive_magnus_agent cutover-relay | jq -e '.mode=="applied"' >/dev/null
  [[ $(cat "$fixture/binding") == private ]]
  hive_magnus_agent cutover-relay | jq -e '.mode=="verified" and .to==.from' >/dev/null
  if hive_magnus_agent rollback-relay >/dev/null 2>&1; then exit 1; fi
  hive_magnus_agent reopen-relay >/dev/null
  hive_magnus_agent rollback-relay | jq -e '.mode=="preview" and .rollback and .from==8443 and .to==4100' >/dev/null
  HIVE_CALLBACK_APPLY_PLAN=$plan hive_magnus_agent rollback-relay | jq -e '.mode=="applied"' >/dev/null
  if HIVE_LINKED_NATIVE_OPS_CONFIG='' hive_magnus_agent cutover-relay >/dev/null 2>&1; then exit 1; fi
  jq '.firewall.ops=[]' "$HIVE_CONFIG" > "$fixture/closed.json"
  if HIVE_CONFIG=$fixture/closed.json hive_magnus_agent prepare-relay >/dev/null 2>&1; then exit 1; fi
  [[ $(hive_agent_callback_port https://ops.example.com) == 443 && $(hive_agent_callback_port https://ops.example.com:443) == 443 ]]
  echo 'Passed: callback preview, application, verification and guarded rollback on the signed peer.'
)
