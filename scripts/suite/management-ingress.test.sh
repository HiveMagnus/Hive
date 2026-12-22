#!/usr/bin/env bash
set -Eeuo pipefail
HIVE_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$HIVE_ROOT/scripts/suite/controller.sh"
source "$HIVE_ROOT/scripts/suite/public-runtime.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
HIVE_CONFIG="$work/installation.json"

printf '%s\n' '{"kind":"ops","console":{"managementOrigin":"https://ops.example.com"}}' > "$HIVE_CONFIG"
hive_ingress_template | base64 -d > "$work/split-ops"
grep -Fq '{$HIVE_OPS_MANAGEMENT_HOST}' "$work/split-ops"
grep -Fq '{http.vars.hive_callback} != "allowed" && !client_ip({$HIVE_OPS_MANAGEMENT_OPERATORS})' "$work/split-ops"
grep -Fq 'header_up Host {http.request.hostport}' "$work/split-ops"
grep -Fq 'handle_path /api/oathweave/*' "$work/split-ops"
grep -Fq 'handle_path /api/registry/*' "$work/split-ops"
if grep -Fq 'handle_path /api/hivemem/*' "$work/split-ops"; then
  hive_die 'The split Ops ingress exposed an Agent product'
fi

for kind in ops agents suite; do
  jq -nc --arg kind "$kind" '{$kind}' > "$HIVE_CONFIG"
  hive_ingress_template | base64 -d > "$work/default-$kind"
  if grep -Fq '{$HIVE_OPS_MANAGEMENT_HOST}' "$work/default-$kind"; then
    hive_die "Management host rendered without a separate Ops origin for $kind"
  fi
done
grep -Fq 'handle_path /api/hivemem/*' "$work/default-agents"

runtime="$work/runtime.json"
cat > "$runtime" <<'JSON'
{
  "schema": 1,
  "edition": "agents",
  "products": {"hivemem": "/api/hivemem"},
  "identity": {
    "issuer": "https://hive.example.com/api/oathweave",
    "apiPrefix": "/api/oathweave",
    "authorizationOrigin": "https://ops.example.com",
    "clients": {"hivemem": "hivexui-agents--example-agents"},
    "linkedInstallationId": "example-agents"
  }
}
JSON
hive_check_public_runtime "$runtime" agents example-agents
jq '.identity.authorizationOrigin += "/auth/authorize"' "$runtime" > "$work/bad.json"
if hive_check_public_runtime "$work/bad.json" agents example-agents; then
  hive_die 'Public configuration accepted an authorization URL where an exact origin is required'
fi
printf '%s\n' 'Passed: separate Ops ingress and linked Agent public runtime.'
