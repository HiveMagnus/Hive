#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
source "$ROOT/scripts/suite/controller.sh"
source "$ROOT/scripts/suite/test-catalog.sh"
controller="$temporary/controller"
mkdir -p "$controller"/{trust,releases/agents}
(cd "$ROOT"; hive_runtime_files | xargs -d '\n' cp --parents -t "$controller" --)
openssl genpkey -algorithm ED25519 -out "$temporary/publisher.key" >/dev/null 2>&1
openssl pkey -in "$temporary/publisher.key" -pubout -out "$controller/trust/publisher.pub" >/dev/null 2>&1
digest=$(HIVE_ROOT=$controller hive_controller_digest)

jq '
  .installation="fixture-ops" | .origin="https://ops.example.com" | .release="3.90.0" | .profile="custom" |
  .hosts.control.target="local" | .hosts.control.directory="/opt/fixture-ops" | del(.bootstrap) |
  walk(if type=="string" and startswith("/opt/hive/") then "/opt/fixture-ops/"+ltrimstr("/opt/hive/") else . end)
' "$ROOT/examples/installation.json" > "$temporary/bridge.json"
jq '
  .kind="ops" | .tenant="fixture" | .release="4.0.0" |
  del(.components.emberpath,.components.hivemem,.components["hivemem-qdrant"],.components.hiveskills)
' "$temporary/bridge.json" > "$temporary/ops.json"
jq '
  .kind="agents" | .installation="fixture-agents" | .origin="https://agents.example.com" | .tenant="fixture" |
  .release="4.0.0" | .ops={url:"https://ops.example.com",installation:"fixture-ops",linkProtocol:1} |
  .hosts.control.directory="/opt/fixture-agents" |
  walk(if type=="string" and startswith("/opt/fixture-ops/") then "/opt/fixture-agents/"+ltrimstr("/opt/fixture-ops/") else . end) |
  del(.components.oathweave,.components["oathweave-redis"],.components["hive-registry"])
' "$temporary/bridge.json" > "$temporary/agents.json"

make_release() {
  local config=$1 output=$2
  jq -nc --slurpfile c "$config" --arg controller "$digest" '
    $c[0] as $c | ($c.components|keys) as $names |
    {schema:1,version:$c.release,controllerSHA256:$controller,profiles:{core:$names,full:$names},
     components:($names|map({key:.,value:{
       kind:(if .=="hivexui" then "static-ui" elif .=="ingress" then "ingress" elif test("-(qdrant|redis)$") then "datastore" else "application" end),
       version:"1.9.0",image:("registry.example.com/"+.+"@sha256:"+("a"*64)),service:{user:"1000:1000",healthcheck:{test:["CMD","true"]}}
     }})|from_entries)} +
    (if $c.kind then {kind:$c.kind,link:{protocol:1,accepts:[1],toolImage:("registry.example.com/hive-registry@sha256:"+("a"*64))},
      upgrade:{minSuiteFrom:"3.90.0"}} else {} end)
  ' > "$output"
  hive_test_catalog "$output"
  if jq -e '.kind=="agents"' "$output" >/dev/null; then
    jq 'del(.components["hive-registry"])' "$output" > "$output.tmp"; mv "$output.tmp" "$output"
  fi
  openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$output" -out "$output.sig"
}
make_release "$temporary/bridge.json" "$controller/releases/3.90.0.json"
make_release "$temporary/ops.json" "$controller/releases/4.0.0.json"
make_release "$temporary/agents.json" "$controller/releases/agents/4.0.0.json"

plan() {
  "$controller/hive.sh" migrate-split plan --config "$temporary/bridge.json" --ops-config "$1" --agents-config "$2" --non-interactive
}
plan "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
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
printf '\n' >> "$controller/releases/agents/4.0.0.json"
reject_plan "$temporary/ops.json" "$temporary/agents.json" 'signature'
printf 'Passed: signed split plans preserve Ops identity, map data ownership and reject incomplete or unverified targets.\n'
