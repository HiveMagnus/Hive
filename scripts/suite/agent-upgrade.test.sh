#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$root/scripts/suite/controller.sh"
source "$root/scripts/suite/registry.sh"
source "$root/scripts/suite/agent-link.sh"
source "$root/scripts/suite/lifecycle.sh"

fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
HIVE_CONFIG=$fixture/installation.json
cat > "$HIVE_CONFIG" <<'JSON'
{
  "kind": "agents",
  "installation": "agent-install",
  "hosts": {"control": {"target": "local"}},
  "origin": "https://agent.example.com",
  "ops": {"url": "https://ops.example.com", "agentServerId": "reviewed-agent", "linkProtocol": 1},
  "components": {"emberpath": {}, "hivemem": {}, "hivemem-qdrant": {}, "hivexui": {}, "ingress": {"host": "control"}}
}
JSON
active='{"status":"active","serverId":"reviewed-agent"}'
approved='{"agentOrigin":"https://agent.example.com","opsOrigin":"https://ops.example.com","link":{"serverId":"reviewed-agent","linkProtocol":1,"audiences":{"emberpath":"emberpath@reviewed-agent","hivemem":"hivemem@reviewed-agent"}}}'
fixture_status=$active
fixture_description=$approved

hive_die() { printf '%s\n' "$*" >&2; exit 1; }
hive_agent_link() {
  case "$1" in
    read) [[ "$fixture_status" != unavailable ]] || return 1; printf '%s\n' "$fixture_status";;
    describe) printf '%s\n' "$fixture_description";;
    sync) printf '%s\n' sync >> "$fixture/steps"; printf '%s' "${sync_status:-}";;
    *) return 2;;
  esac
}
hive_host() {
  [[ "$1" == control && "$HIVE_HOST_ACTION" == registry-refresh-ingress ]] || return 1
  [[ "$(base64 -d <<< "$HIVE_BOOTSTRAP_INGRESS")" == *'reverse_proxy unix//run/hive-node/agent.sock'* ]] || return 1
  printf '%s\n' "$HIVE_HOST_ACTION" >> "$fixture/steps"
}
hive_action() { return 0; }
hive_all() { printf '%s\n' "$1" >> "$fixture/steps"; }
hive_doctor() { :; }
hive_stage() { printf '%s\n' stage >> "$fixture/steps"; }
hive_memory_credential_provision() { :; }
hive_audit_collection_provision() { :; }
hive_security_inventory_provision() { :; }
hive_checklist_report() { :; }
HIVE_ROOT=$root
HIVE_MANIFEST=$root/releases/agents/4.0.20.json

hive_registry_configuration upgrade
(hive_lifecycle upgrade)
printf '%s\n' registry-refresh-ingress stage adapters-stage native-backup-begin quiesce backup rehearse migrate activate adapters-accept complete sync |
  diff - "$fixture/steps"

expect_refusal() {
  local message=$1
  : > "$fixture/steps"
  if (hive_lifecycle upgrade) > "$fixture/failed.log" 2>&1; then
    printf 'Agent upgrade accepted an unapproved connection\n' >&2
    exit 1
  fi
  grep -Fq "$message" "$fixture/failed.log"
  [[ ! -s "$fixture/steps" ]]
}
fixture_status=unavailable
expect_refusal 'Check connectivity'
fixture_status=$(jq '.status="pending"' <<< "$active")
expect_refusal 'Approval is pending'
fixture_status=$(jq '.serverId="sibling-agent"' <<< "$active")
expect_refusal 'Check the tenant'
fixture_status=$active
for patch in '.agentOrigin="https://sibling.example.com"' '.opsOrigin="https://other-ops.example.com"' \
  '.link.serverId="sibling-agent"' '.link.linkProtocol=2' 'del(.link.audiences.hivemem)'; do
  fixture_description=$(jq "$patch" <<< "$approved")
  expect_refusal 'differs from the approved link'
done
printf 'Agent upgrades verify the approved link before staging, then back up, rehearse and reconcile the signed release.\n'

# The Ops controller forwards the requested mode through protected host input.
(
  source "$root/scripts/suite/ops-agent-servers.sh"
  HIVE_ROOT=$root
  HIVE_CONFIG=$fixture/ops.json
  echo '{"kind":"ops","hosts":{"control":{}},"components":{"oathweave":{"host":"control"},"hive-registry":{"host":"control"}}}' > "$HIVE_CONFIG"
  HIVE_OPS_OPERATOR_TOKEN_FILE=-
  hive_host() {
    jq -e '.operation=="access-mode" and .id=="agents-one" and .accessMode=="explicit" and .fingerprint==""' "$HIVE_HOST_SECRET_FILE" >/dev/null
  }
  hive_ops_agent_servers access-mode agents-one explicit <<< fixture
)

# Restored services alone do not establish recovery. Only an acknowledged
# inventory sync with an empty outbox counts, and a stale link stops preflight.
(
  HIVE_ARCHIVE=backup HIVE_PLAN_DIGEST=fixture-plan HIVE_RECONCILIATION=$fixture/approval
  touch "$HIVE_RECONCILIATION"
  hive_transfer() { :; }
  fixture_status=$(jq '.status="left"' <<< "$active")
  : > "$fixture/steps"
  if (hive_lifecycle restore) > "$fixture/result" 2>&1; then exit 1; fi
  [[ ! -s "$fixture/steps" ]]
  fixture_status=$active
  (
    hive_all() { [[ "$1" != restore-destinations ]]; }
    hive_transfer() { touch "$fixture/transferred"; }
    if (hive_lifecycle restore) > "$fixture/result" 2>&1; then exit 1; fi
    grep -q 'No approval was transferred' "$fixture/result"
    [[ ! -e "$fixture/transferred" ]]
  )
  for sync_status in '{"status":"queued","remaining":1}' '{"status":"synchronized","remaining":1}' ''; do
    if (hive_lifecycle restore) > "$fixture/result" 2>&1; then exit 1; fi
    grep -q 'Registry sync is unconfirmed' "$fixture/result"
  done
  : > "$fixture/steps"
  sync_status='{"status":"synchronized","remaining":0}'
  hive_lifecycle restore
  printf '%s\n' restore-destinations restore-check prepare native-backup-begin quiesce restore resume-current sync | diff - "$fixture/steps"
)
