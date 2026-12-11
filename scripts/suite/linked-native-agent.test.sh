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
HIVE_LINKED_NODE_PORT=4400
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
  jq -n --arg server "${test_server:-fixture-agent}" '{opsOrigin:"https://ops.example.com",agentOrigin:"https://agents.example.com",opsCa:"fixture CA",link:{serverId:$server}}'
}
hive_magnus_agent_action() {
  [[ "$1" == control ]]
  jq -e '.root=="/opt/magnus-agent"' <<< "$3" >/dev/null
  case "$2" in
    magnus-agent-preflight)
      printf '{"systemd":true,"port":{"state":"free"},"node":{"ok":true},"installedVersion":"","service":"active"}\n';;
    magnus-agent-identity)
      printf '{"installedVersion":"1.0.0","unit":true,"identity":{"state":"bound"}}\n';;
    magnus-agent-install)
      jq -e '
        .controlApiUrl=="https://ops.example.com:4400" and .hostFqdn=="agents.example.com" and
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
      printf '{"service":"active","nodeCredential":{"state":"bound"}}\n';;
    *) return 1;;
  esac
}
hive_magnus_agent status | jq -e '
  .installedVersion=="1.0.0" and .service=="active" and .nodeCredential.state=="bound"
' >/dev/null
hive_magnus_agent install | jq -e '.nodeCredential.state=="bound"' >/dev/null
HIVE_LINKED_NODE_TOKEN_FILE='' hive_magnus_agent install | jq -e '.nodeCredential.state=="bound"' >/dev/null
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
