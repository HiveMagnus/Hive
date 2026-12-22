#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
HIVE_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
source "$HIVE_ROOT/scripts/suite/controller.sh"
source "$HIVE_ROOT/scripts/suite/linked-native-backup.sh"

HIVE_CONFIG="$temporary/agent.json"
HIVE_ID=fixture-agents HIVE_VERSION=4.0.0 HIVE_HOST_ACTION=native-backup-begin
HIVE_LINKED_NATIVE_CONTEXT='{"nodeFqdn":"agents.example.com","agentServerId":"fixture-agents","controlURL":"https://ops.example.com:4000"}'
printf '%s\n' '{"kind":"agents","hosts":{"control":{"directory":"/opt/fixture","target":"local"}},"components":{},"agents":[],"inference":[]}' > "$HIVE_CONFIG"
hive_local_docker_group() { :; }
hive_linked_native_ops_call() {
  printf '%s\n' "$1" >> "$temporary/requests"
  jq -c '.+{schema:1,verified:true,closed:(.action!="release")}' <<< "$1"
}
program=$(cat "$HIVE_ROOT/scripts/suite/native-backup-host.sh"; cat <<'SH'
set -Eeuo pipefail
read -r input
exec {native_fence_read}<&0 {native_fence_write}>&1
meta='{"nodeId":"fixture-node","nodeFqdn":"agents.example.com","agentServerId":"fixture-agents","session":"11111111-1111-4111-8111-111111111111"}'
native_backup_coordinator reserve "$meta" | jq -e '.closed' >/dev/null
nonce=$(jq -er .linkedNative.nonce <<< "$input")
foreign=$(jq -c '.agentServerId="other-agents" | .action="verify"' <<< "$meta")
printf 'HIVE_NATIVE_FENCE_%s %s\n' "$nonce" "$foreign" >&"$native_fence_write"
IFS= read -r refused <&"$native_fence_read"
[[ "$refused" == null ]]
native_backup_coordinator verify "$meta" >/dev/null
native_backup_coordinator release "$meta" | jq -e '.closed==false' >/dev/null
printf '%s\n' 'protected Agent output'
SH
)
hive_linked_native_host control "$program" > "$temporary/output"
[[ $(cat "$temporary/output") == 'protected Agent output' ]]
jq -se 'map(.action)==["reserve","verify","release"] and all(.[];.agentServerId=="fixture-agents")' "$temporary/requests" >/dev/null

# A host can close its connection without ever requesting a fence. Propagate
# its status and close both relay pipes without waiting on the input feeder.
status=0
hive_linked_native_host control 'read -r input; exit 37' || status=$?
[[ "$status" == 37 ]]

# The SSH password frame is consumed before the script and the dialogue stays open.
mkdir "$temporary/path"
cat > "$temporary/path/ssh" <<'SH'
#!/usr/bin/env bash
until [[ "$1" == -- ]]; do shift; done
[[ "$2" == 'deploy@agents.example.com' ]]
exec bash -c "$3"
SH
cat > "$temporary/path/sudo" <<'SH'
#!/usr/bin/env bash
[[ "$1 $2 $3" == '-k -S -p' ]]
shift 4
IFS= read -r password
[[ "$password" == 'fixture-sudo-password' ]]
exec "$@"
SH
chmod 700 "$temporary/path/ssh" "$temporary/path/sudo"
printf '%s\n' 'fixture-sudo-password' > "$temporary/sudo-password"
jq --arg file "$temporary/sudo-password" '
  .hosts.control.target="deploy@agents.example.com" | .hosts.control.sudoPasswordFile=$file
' "$HIVE_CONFIG" > "$temporary/remote.json"
: > "$temporary/requests"
PATH="$temporary/path:$PATH" HIVE_CONFIG="$temporary/remote.json" hive_linked_native_host control "$program" > "$temporary/output"
[[ $(cat "$temporary/output") == 'protected Agent output' ]]
jq -se 'map(.action)==["reserve","verify","release"]' "$temporary/requests" >/dev/null

(source "$HIVE_ROOT/scripts/suite/registry.sh"; for command in backup rehearse restore; do hive_registry_configuration "$command"; done)
printf '%s\n' 'Passed: linked native fence requests preserve the Agent binding over local and protected SSH host transports.'

# Ops verifies the installed release and running container before executing the coordinator.
ops="$temporary/ops"
mkdir "$ops"
printf '%s\n' '{"installation":"fixture-ops","host":"control"}' > "$ops/installation.json"
printf '%s\n' '{"version":"4.0.0","digest":"fixture-ops-release"}' > "$ops/receipt.json"
printf '%s\n' '{}' > "$ops/compose.json"
cat > "$temporary/path/docker" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$1 $2" == '--host unix:///var/run/docker.sock' ]]
shift 2
case "$1" in
  inspect) [[ "$2 $4" == '-f 001122334455' ]]; printf '%s\n' "$FIXTURE_RUNNING_IMAGE";;
  compose) [[ "$2" == -f && "$3" == "$FIXTURE_OPS/compose.json" && "$4 $5 $6" == 'ps -q magnus' ]]; printf '%s\n' 001122334455;;
  exec)
    [[ "$2 $3 $4 $5 $6 $7 $8 $9" == '-i 001122334455 node --input-type=module -e fixture-coordinator -- --hive-native-backup' ]]
    jq -c '.+{verified:true}' | tee "$FIXTURE_OPS/coordinator-request";;
  *) exit 2;;
esac
SH
chmod 700 "$temporary/path/docker"
image=ghcr.io/example/magnus@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
request=$(jq -cn --arg directory "$ops" --arg image "$image" --arg tool "$(printf 'fixture-coordinator' | base64 -w0)" '{
  $directory,kind:"ops",host:"control",installation:"fixture-ops",version:"4.0.0",digest:"fixture-ops-release",
  hasMagnus:true,hasConsole:true,nativeFenceImage:$image,nativeBackupTool:$tool,
  nativeFence:{action:"reserve",nodeId:"fixture-node",nodeFqdn:"agents.example.com",agentServerId:"fixture-agents",session:"11111111-1111-4111-8111-111111111111"}
}')
run_ops() {
  PATH="$temporary/path:$PATH" FIXTURE_OPS="$ops" FIXTURE_RUNNING_IMAGE="$1" \
    bash "$HIVE_ROOT/scripts/suite/linked-native-fence-host.sh" <<< "$2"
}
run_ops "$image" "$(jq -c '.nativeFence=null' <<< "$request")"
[[ ! -e "$ops/coordinator-request" ]]
for invalid in wrong-image wrong-release; do
  running=$image input=$request
  if [[ "$invalid" == wrong-image ]]; then running=ghcr.io/example/magnus:latest
  else input=$(jq -c '.digest="different-release"' <<< "$request"); fi
  if run_ops "$running" "$input" > "$temporary/invalid-output" 2>&1; then
    printf 'Ops accepted %s\n' "$invalid" >&2
    exit 1
  fi
  [[ ! -e "$ops/coordinator-request" ]]
done
run_ops "$image" "$request" | jq -e '.verified and .action=="reserve" and .agentServerId=="fixture-agents"' >/dev/null
[[ -s "$ops/coordinator-request" ]]
ops_config="$temporary/ops.json"
jq -n --arg directory "$ops" '{kind:"ops",hosts:{control:{$directory,target:"local"}},
  components:{magnus:{host:"control"}},console:{host:"control"},agents:[],inference:[]}' > "$ops_config"
PATH="$temporary/path:$PATH" FIXTURE_OPS="$ops" FIXTURE_RUNNING_IMAGE="$image" \
  HIVE_CONFIG="$ops_config" HIVE_ID=fixture-ops HIVE_MANIFEST_DIGEST=fixture-ops-release HIVE_HOST_ACTION=linked-native-fence \
  HIVE_LINKED_NATIVE_FENCE_IMAGE="$image" HIVE_LINKED_NATIVE_FENCE="$(jq -c .nativeFence <<< "$request")" \
  HIVE_NATIVE_BACKUP_TOOL="$(jq -r .nativeBackupTool <<< "$request")" HIVE_ARCHIVE=private-agent-archive \
  hive_host control "$(cat "$HIVE_ROOT/scripts/suite/linked-native-fence-host.sh")" | jq -e '.verified' >/dev/null
HIVE_CONFIG="$ops_config" HIVE_HOST_ACTION=linked-native-fence HIVE_ARCHIVE=private-agent-archive \
  hive_host control 'read -r input; jq -e "has(\"archive\")|not" <<< "$input"' >/dev/null
printf '%s\n' 'Passed: the linked Ops receiver requires the verified installed release and exact running image.'

# Verify a real signed peer before contacting any host. The Agent upgrade
# must be able to take the same coordinated backup as the backup command.
(
  source "$HIVE_ROOT/scripts/suite/registry.sh"
  HIVE_CONFIG="$HIVE_ROOT/examples/agents.json"
  HIVE_VERSION=4.0.13
  HIVE_MANIFEST="$HIVE_ROOT/releases/agents/$HIVE_VERSION.json"
  HIVE_TRUST_KEY="$HIVE_ROOT/trust/publisher.pub"
  peer="$temporary/signed-ops.json"
  jq --arg version "$HIVE_VERSION" '.release=$version | .console.nativeListeners=[{component:"magnus", port:4000}]' "$HIVE_ROOT/examples/ops.json" > "$peer"
  for HIVE_OPERATION in backup restore rehearse upgrade magnus-agent; do
    hive_linked_native_ops_plan "$peer" | jq -e '.installation=="ops-example" and .version=="4.0.13" and .agentServerId=="agents-example"' >/dev/null
  done
  HIVE_OPERATION=upgrade hive_linked_native_ops_plan "$peer" |
    jq -e '.controlURL=="https://ops.example.com" and .legacyControlURL=="https://ops.example.com:4000"' >/dev/null
  jq 'del(.console.nativeListeners)' "$peer" > "$temporary/standard.json"
  HIVE_OPERATION=upgrade hive_linked_native_ops_plan "$temporary/standard.json" |
    jq -e '.controlURL=="https://ops.example.com" and .legacyControlURL==null' >/dev/null
  jq '.origin+=":8443" | .console.httpsPort=8443' "$temporary/standard.json" > "$temporary/custom.json"
  jq '.ops.url+=":8443"' "$HIVE_CONFIG" > "$temporary/agent-custom.json"
  HIVE_CONFIG="$temporary/agent-custom.json" HIVE_OPERATION=upgrade hive_linked_native_ops_plan "$temporary/custom.json" |
    jq -e '.controlURL=="https://ops.example.com:8443" and .legacyControlURL==null' >/dev/null
  if HIVE_OPERATION=upgrade hive_linked_native_ops_plan "$temporary/custom.json" >/dev/null 2>&1; then
    echo 'Different Ops HTTPS port accepted' >&2; exit 1
  fi
  if HIVE_OPERATION=install hive_linked_native_ops_plan "$peer" >/dev/null 2>&1; then
    echo 'Unexpected Ops peer accepted for install' >&2; exit 1
  fi
  jq '.tenant="another-tenant"' "$peer" > "$temporary/wrong-tenant.json"
  if HIVE_OPERATION=upgrade hive_linked_native_ops_plan "$temporary/wrong-tenant.json" >/dev/null 2>&1; then
    echo 'Wrong Ops tenant accepted for upgrade' >&2; exit 1
  fi
)
printf '%s\n' 'Passed: a linked upgrade can validate its signed Ops peer, rejecting mismatched tenants and unsupported commands.'

# The protected SSH transport uses sudo. Registry still needs the original
# operator's identity for both preflight reads and inventory synchronization.
(
  state=$temporary/installation/config/agent-link
  mkdir -p -m 700 "$state"
  id() { case "$1" in -u|-g) echo 0;; *) command id "$@";; esac; }
  stat() {
    case "$2" in
      %u:%g) echo 1234:2345;;
      %u) echo "${FIXTURE_INSTALL_OWNER:-1234}";;
      *) command stat "$@";;
    esac
  }
  export -f id stat
  export temporary
  link_action() {
    jq -nc --arg directory "$temporary/installation" --arg action "agent-link-$1" \
      '{directory:$directory,action:$action,agentLink:{toolImage:("example.com/tool@sha256:"+("a"*64))},secret:{}}' |
      PATH="$temporary/lock-bin:$PATH" bash "$HIVE_ROOT/scripts/suite/agent-link-host.sh"
  }
  mkdir "$temporary/lock-bin"
  cat > "$temporary/lock-bin/docker" <<'DOCKER'
#!/bin/bash
[[ " $* " == *" --user 1234:2345 "* ]] || exit 55
# The real sync CLI consumes stdin. Closing the pipe early can kill jq
# with SIGPIPE under load, before the ownership assertions run.
if [[ " $* " == *" agent-link sync /state " ]]; then
  [[ " $* " == *" -i "* ]] || exit 57
  IFS= read -r payload && [[ "$payload" == '{}' ]] || exit 58
fi
echo "called" >> "$temporary/owner-check"
DOCKER
  cat > "$temporary/lock-bin/setpriv" <<'SETPRIV'
#!/bin/bash
[[ "$*" == "--reuid=1234 --regid=2345 --clear-groups touch -- $temporary/installation/config/agent-link/.registry.lock" ]] || exit 56
shift 3
echo "created" >> "$temporary/lock-check"
exec "$@"
SETPRIV
  chmod 700 "$temporary/lock-bin/"{docker,setpriv}
  link_action read
  link_action describe
  link_action sync
  link_action sync
  [[ $(wc -l < "$temporary/lock-check") == 1 ]]
  if FIXTURE_INSTALL_OWNER=9876 link_action read 2>/dev/null; then exit 1; fi
  unlink "$state/.registry.lock"
  ln -s "$temporary/owner-check" "$state/.registry.lock"
  if link_action sync 2>/dev/null; then exit 1; fi
  chmod 755 "$state"
  if link_action read 2>/dev/null; then exit 1; fi
  [[ $(wc -l < "$temporary/owner-check") == 4 ]]
)
printf '%s\n' 'Passed: Agent links retain their private operator identity through sudo.'
