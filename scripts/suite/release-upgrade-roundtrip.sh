#!/usr/bin/env bash
# Real-image upgrade round trip between two signed releases, each run by its own tagged
# controller: install FROM with the core profile, check it, upgrade to TO with
# --allow-migrations, run post-upgrade and doctor, then roll back to FROM (unless --no-rollback or
# the releases cross a storage format that refuses code-only rollback, which
# scripts/release/rollback-crossing.sh decides) and check again. It pulls
# the published images of both releases and needs Docker, jq, openssl, git and an unprivileged
# account that can use Docker; it binds the console to 127.0.0.1 on a free port and removes its
# containers at the end. The workflow release-upgrade.yml runs it.
#   bash scripts/suite/release-upgrade-roundtrip.sh --from X.Y.Z --to X.Y.Z --output NEW_DIRECTORY [--profile core|full|embermend] [--no-rollback] [--keep] [--to-checkout DIRECTORY]
# The full profile adds what the release lists for it: Magnus, Cindertrace and ChatterMost with
# their PostgreSQL and Redis stores, and Emberfold, whose signed schema initializations and
# migrations the install and the upgrade then run. The embermend profile is the full one with
# Embermend, its worker and its PostgreSQL store, and the operator's Embermend grant narrowed by hand
# after the install the way an operator does it: three permissions, written double-quoted and
# escaped (as administrator access publication writes JSON), on a line that is not the last. The
# upgrade, post-upgrade and the rollback must read it and leave that line byte for byte.
# Into a release whose Magnus carries an upgrade contract (Magnus 4.0.0), a profile with Magnus also
# checks that an IAM-mode Magnus is refused before any change, and that the settings the contract
# removed, seeded by hand, are gone after the upgrade while the new Magnus starts. Magnus's
# environment must then be exactly its earlier lines, with the one setting the upgrade itself adds
# from a release that pins Magnus 4.5.0 (MAGNUS_CONTROL_HOST_NODES) and nothing else.
# --to-checkout runs TO from that checkout (a release candidate whose releases/TO.json is signed but
# not yet tagged) instead of the tag; the release workflow never uses it.
# A Suite 3 to Ops pair takes a stopped backup of the core or full bridge profile, rehearses
# the target core stores with both signed manifests, and restores the bridge with its own controller.
# An Ops to Ops pair installs the signed Ops profile with its own tenant and console trust anchor.
# For full promotion set HIVE_SPLIT_PROMOTION=finish or rollback and HIVE_SPLIT_ADDRESS to
# the disposable Docker bridge gateway. Both example names must resolve there inside each project.
set -Eeuo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
from='' to='' output='' rollback=true keep=false profile=core to_checkout='' kind=auto
while (($#)); do
  case $1 in
    --kind) kind=$2; shift 2;;
    --from) from=$2; shift 2;;
    --to) to=$2; shift 2;;
    --output) output=$2; shift 2;;
    --no-rollback) rollback=false; shift;;
    --keep) keep=true; shift;;
    --profile) profile=$2; shift 2;;
    --to-checkout) to_checkout=$2; shift 2;;
    *) printf 'Unknown option %s\n' "$1" >&2; exit 2;;
  esac
done
die() { printf 'release-upgrade-roundtrip: %s\n' "$*" >&2; exit 1; }
[[ "$from" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$to" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Use --from X.Y.Z --to X.Y.Z --output NEW_DIRECTORY'
[[ "$profile" == core || "$profile" == full || "$profile" == embermend ]] || die '--profile is core, full or embermend'
[[ -n "$output" && ! -e "$output" ]] || die 'Choose a new --output directory; existing evidence is never overwritten'
[[ $(id -u) != 0 ]] || die 'Run as an unprivileged account with Docker access'
for tool in docker jq openssl git curl; do command -v "$tool" >/dev/null || die "$tool is required"; done
if [[ "$kind" == agents ]]; then
  [[ "$profile" == core && -z "$to_checkout" ]] || die 'Agent round trips use the signed core pair from release tags'
  exec node "$ROOT/scripts/suite/agent-upgrade-roundtrip.mjs" "$output" "$from" "$to" "${HIVE_SPLIT_ADDRESS:?Set the private runner address}" "$rollback" "$keep"
fi
[[ "$kind" == auto ]] || die 'Use --kind agents for a linked Agent upgrade'
mkdir -p -- "$output"; output=$(realpath -e -- "$output")
id="rt-$(openssl rand -hex 3)"
log="$output/steps.log"
step() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$log"; }

# Each release's own tagged controller, as a clean checkout.
checkout() { # VERSION
  local directory="$output/v$1"
  git -C "$ROOT" rev-parse --verify --quiet "refs/tags/v$1^{commit}" >/dev/null || die "Tag v$1 is not in this clone; fetch tags first"
  git clone --quiet --shared --no-checkout -- "$ROOT" "$directory"
  git -C "$directory" checkout --quiet --detach "v$1"
  [[ -f "$directory/releases/$1.json" ]] || die "v$1 has no signed manifest releases/$1.json"
  printf '%s\n' "$directory"
}
old=$(checkout "$from")
if [[ -n "$to_checkout" ]]; then
  new=$(realpath -e -- "$to_checkout") && [[ -f "$new/releases/$to.json" && -f "$new/releases/$to.json.sig" ]] || die "--to-checkout has no signed releases/$to.json"
else new=$(checkout "$to"); fi
split=false
from_kind=$(jq -er '.kind // "suite"' "$old/releases/$from.json")
to_kind=$(jq -er '.kind // "suite"' "$new/releases/$to.json")
case "$from_kind:$to_kind" in
  suite:suite) ;;
  suite:ops)
    split=true
    [[ "$profile" == core || "$profile" == full ]] || die 'The split round trip uses the core or full bridge profile'
    [[ "$rollback" == true ]] || die 'The split round trip requires the bridge recovery check'
    jq -e --arg from "$from" '.upgrade.minSuiteFrom==$from' "$new/releases/$to.json" >/dev/null ||
      die "The Ops manifest does not name $from as its Suite 3 bridge";;
  ops:ops)
    [[ "$profile" == core || "$profile" == full ]] || die 'The Ops round trip uses the core or full Ops profile';;
  *) die "The round trip does not support $from_kind to $to_kind";;
esac

# A core (or full) installation on this machine, as unattended setup takes it.
installation="$output/installation"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()' 2>/dev/null || shuf -i 20000-60000 -n 1)
name="$id.localhost"
bind=127.0.0.1
if [[ "$split" == true && -n "${HIVE_SPLIT_PROMOTION:-}" ]]; then
  [[ "$HIVE_SPLIT_PROMOTION" =~ ^(finish|rollback)$ ]] || die 'Choose finish or rollback'
  bind=${HIVE_SPLIT_ADDRESS:?Set the private runner address}
  [[ "$bind" =~ ^172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+$ ]] || die 'Use a private Docker runner address'
  name=ops.example.com
fi
mkdir -m 700 "$output/tls"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 7 -subj "/CN=$name" -addext "subjectAltName=DNS:$name" \
  -keyout "$output/tls/console.key" -out "$output/tls/console.crt" >/dev/null 2>&1
chmod 600 "$output/tls/console.key" "$output/tls/console.crt"
config="$output/config/$id/installation.json"
mkdir -p -m 700 "$(dirname -- "$config")"
jq --arg bind "$bind" --arg id "$id" --arg release "$from" --arg kind "$from_kind" --arg profile "$profile" --slurpfile release_manifest "$old/releases/$from.json" --arg base "$installation" --arg origin "https://$name:$port" --argjson port "$port" \
  --arg certificate "$output/tls/console.crt" --arg key "$output/tls/console.key" '
  def placements:
    map({key:., value:({host:"control"}
      + (if .=="hivexui" then {} else {configDirectory:("/opt/hive/config/"+.)} end)
      + (if .=="hivexui" or test("-(postgres|redis|qdrant)$") then {} else {envFile:("/opt/hive/config/"+.+".env")} end))}) | from_entries;
  .installation=$id | .release=$release | .profile=$profile | .origin=$origin | .hosts.control.directory=$base |
  (if $kind=="ops" then
    .kind="ops" | .tenant=$id | .firewall={operators:["127.0.0.1/32","172.16.0.0/12"]} |
    .components=($release_manifest[0].profiles[$profile] | placements)
  elif $profile!="core" then
    .components += ($release_manifest[0].profiles.full + (if $profile=="embermend" then ["embermend","embermend-worker","embermend-postgres"] else [] end) - (.components|keys) | placements)
  else . end) |
  (if $profile=="embermend" then .profile="custom" else . end) |
  .components|=with_entries(.value|=(if .envFile then .envFile=($base+"/config/"+(.envFile|split("/")[-1])) else . end |
    if .configDirectory then .configDirectory=($base+"/config/"+(.configDirectory|split("/")[-1])) else . end)) |
  .console.bindAddress=$bind | .console.httpsPort=$port | .console.runtimeFile=($base+"/config/runtime.json") |
  .bootstrap={adminUsername:"admin",adminEmail:"admin@example.com",certificateFile:$certificate,privateKeyFile:$key} |
  if $kind=="ops" then .bootstrap.opsLinkCaFile=$certificate else . end' \
  "$old/examples/installation.json" > "$config"
chmod 600 "$config"

cleanup() {
  local status=$?
  if [[ "$keep" != true ]]; then
    local compose
    for compose in "$output/agent-installation/compose.json" "$installation/compose.json" "$installation"/candidate.*.json "$installation"/rehearsals/*/isolated.json; do
      [[ -f "$compose" ]] && docker compose -f "$compose" down --volumes --remove-orphans >/dev/null 2>&1 || true
    done
    # Containers of this run that a definition above no longer names.
    docker ps -aq --filter "name=$id" | xargs -r docker rm -f >/dev/null 2>&1 || true
  fi
  if ((status == 0)); then step "PASSED $from -> $to"; else step "FAILED $from -> $to (exit $status); evidence in $output"; fi
}
trap cleanup EXIT

run() { # CONTROLLER COMMAND [ARGUMENTS...]
  local controller=$1; shift
  step "$(basename -- "$controller") $*"
  HIVE_SETUP_LOCAL=no "$controller/hive.sh" "$@" --config "$config" --non-interactive < /dev/null 2>&1 | tee -a "$output/$1.log"
}
run "$old" init --release "$from" --yes
run "$old" install --release "$from" --yes
run "$old" doctor --release "$from"
run "$old" status --release "$from" > /dev/null

if [[ "$split" == true ]]; then
  ops="$output/ops.json" agents="$output/agents.json"
  workspace="$output/split-rehearsal"
  identity_keys='/api/oathweave/oauth/jwks'
  origin="https://$name:$port"
  console_curl=(curl --fail --silent --show-error --max-time 15 --noproxy '*' --cacert "$output/tls/console.crt")
  "${console_curl[@]}" --resolve "$name:$port:$bind" "$origin$identity_keys" |
    jq -ceS '.keys|select(type=="array" and length>0)|sort_by(.kid)' > "$output/bridge-identity-keys.json"
  agent_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  agent_name="$id-agents.localhost"
  [[ "$bind" == 127.0.0.1 ]] || agent_name=agents.example.com
  agent_certificate="$output/tls/agents.crt" agent_key="$output/tls/agents.key"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 7 -subj "/CN=$agent_name" \
    -addext "subjectAltName=DNS:$agent_name" -keyout "$agent_key" -out "$agent_certificate" >/dev/null 2>&1
  chmod 600 "$agent_key"
  # The public bridge certificate is also the external CA file bind for the Agent fixture.
  chmod 644 "$output/tls/console.crt"
  jq --arg release "$to" --slurpfile signed "$new/releases/$to.json" '
    .kind="ops" | .tenant=.installation | .firewall={operators:["172.16.0.0/12"],links:["172.16.0.0/12"]} | .release=$release | .profile="custom" | del(.bootstrap) |
    .components |= with_entries(select(.key as $name | $signed[0].components[$name]!=null))
  ' "$config" > "$ops"
  jq --arg id "$id-agents" --arg release "$to" --arg base "$output/agent-installation" \
    --arg origin "https://$agent_name:$agent_port" --argjson port "$agent_port" --arg certificate "$agent_certificate" \
    --arg key "$agent_key" --slurpfile signed "$new/releases/agents/$to.json" '
    {url:.origin,installation:.installation,linkProtocol:$signed[0].link.protocol,caFile:.bootstrap.certificateFile} as $link |
    .kind="agents" | .tenant=.installation | .firewall={operators:["172.16.0.0/12"],ops:["172.16.0.0/12"]} | .installation=$id | .release=$release |
    .profile="custom" | .origin=$origin | .ops=$link |
    .bootstrap.certificateFile=$certificate | .bootstrap.privateKeyFile=$key |
    .hosts.control.directory as $source | .hosts.control.directory=$base |
    .console.runtimeFile=$base+"/config/runtime.json" | .console.httpsPort=$port |
    .components |= with_entries(select(.key as $name | $signed[0].components[$name]!=null) |
      .value |= with_entries(if (.key=="envFile" or .key=="configDirectory")
        then .value |= ($base+ ltrimstr($source)) else . end))
  ' "$config" > "$agents"
  # Use the original publisher for the bridge, including during a separately signed lab run.
  split_args=(--config "$config" --ops-config "$ops" --agents-config "$agents" --non-interactive --allow-migrations
    --manifest "$old/releases/$from.json" --signature "$old/releases/$from.json.sig" --trust-key "$old/trust/publisher.pub")
  step 'Verify the live signed bridge and the co-located Agent listener before backup'
  "$new/hive.sh" migrate-split preflight "${split_args[@]}" > "$output/split-preflight.json"
  run "$old" backup --release "$from" --archive before-split --stopped --yes
  step 'Verify the two signed targets and prepare isolated copies of the stopped backup'
  "$new/hive.sh" migrate-split plan "${split_args[@]}" > "$output/split-plan.json"
  "$new/hive.sh" migrate-split prepare-rehearsal "${split_args[@]}" \
    --backup-directory "$installation/backups/before-split" --workspace "$workspace" > "$output/split-prepared.json"
  jq -e --slurpfile preflight "$output/split-preflight.json" \
    '.sourceBridge==$preflight[0].sourceBridge and .planDigests==($preflight[0].planDigests|del(.bridge))' "$output/split-prepared.json" >/dev/null ||
    die 'The restored copy differs from the preflight bridge or target plans'
  "$new/hive.sh" migrate-split configure-ops "${split_args[@]}" --workspace "$workspace" > "$output/split-ops-configured.json"
  for site in ops agents; do
    # Prefetch the rendered image pins without resolving the deferred Agent ingress environment.
    images=$(jq -er '
      [.services[].image] | select(length>0 and all(.[]; test("^[^[:space:]]+@sha256:[a-f0-9]{64}$"))) | unique[]
    ' "$workspace/$site/compose.rehearsal.json") || die "The $site rehearsal did not render pinned images"
    while IFS= read -r image; do docker pull "$image"; done <<< "$images"
  done
  step 'Run signed migrations and verify the restored stores and identity records'
  "$new/hive.sh" migrate-split rehearse "${split_args[@]}" --workspace "$workspace" \
    > "$output/split-storage-rehearsal.json"
  jq -e --slurpfile prepared "$output/split-prepared.json" '
    .stage=="stores-verified" and .sourceBridge==$prepared[0].sourceBridge and .archiveSHA256==$prepared[0].archiveSHA256
  ' "$output/split-storage-rehearsal.json" >/dev/null || die 'The storage rehearsal differs from the prepared bridge archive'
  run "$old" rehearse --release "$from" --archive before-split --yes
  step 'Restore the stopped archive with the original bridge controller'
  restore_args=(--archive before-split --release "$from" --config "$config" --non-interactive --yes)
  HIVE_SETUP_LOCAL=no "$old/hive.sh" restore "${restore_args[@]}" --prepare-reconciliation \
    > "$output/bridge-restore-preview.out" 2> "$output/bridge-restore-preview.log"
  archive_sha=$(jq -er .sha256 "$installation/backups/before-split/receipt.json")
  bridge_uuid=$(jq -er .uuid "$installation/installation.json")
  # Only this disposable fixture is eligible for automatic reconciliation. No client writes
  # reach it, and the acknowledgement names its exact stopped data and reviewed archive.
  python3 - "$output/bridge-restore-preview.out" "$output/bridge-reconciliation.json" "$archive_sha" "$bridge_uuid" <<'PY'
import json
from pathlib import Path
import re
import sys

preview, reconciliation, archive, uuid = sys.argv[1:]
text = Path(preview).read_text()
matched = []
for line in re.finditer(r"(?m)^\{", text):
    try:
        value, _ = json.JSONDecoder().raw_decode(text[line.start():])
    except ValueError:
        continue
    host = value.get("hosts", {}).get("control", {})
    data_digest = host.get("currentDataSHA256")
    if (host.get("installationUUID") == uuid and host.get("archiveSHA256") == archive
            and host.get("subsequentWritesReconciled") is False
            and isinstance(data_digest, str) and re.fullmatch(r"[a-f0-9]{64}", data_digest)):
        matched.append(value)
if len(matched) != 1:
    sys.exit("Restore preview did not provide one exact bridge reconciliation")
matched[0]["hosts"]["control"]["subsequentWritesReconciled"] = True
Path(reconciliation).write_text(json.dumps(matched[0]) + "\n")
PY
  run "$old" restore --release "$from" --archive before-split --reconciliation "$output/bridge-reconciliation.json" --yes
  jq -e '.phase=="complete" and .operation=="restore"' "$installation/transaction.json" >/dev/null ||
    die 'The original bridge restore did not close its transaction'
  docker compose -f "$installation/compose.json" ps --format json |
    jq -es --slurpfile compose "$installation/compose.json" --arg archive "$archive_sha" '
      flatten | select((map(.Service)|sort)==($compose[0].services|keys) and all(.[];.State=="running" and .Health=="healthy")) |
      {stage:"bridge-restored",archiveSHA256:$archive,healthyServices:length}
    ' > "$output/bridge-restore.json" || die 'The original bridge services did not all recover'
  step 'Capture the current bridge without reopening writes, then roll back the hold'
  "$new/hive.sh" migrate-split prepare-cutover "${split_args[@]}" --workspace "$workspace" --yes > "$output/bridge-hold.out"
  jq -eRsc 'split("\n") | map(fromjson?) | map(select(.stage=="bridge-held")) | select(length==1) | .[0]' \
    "$output/bridge-hold.out" > "$output/bridge-hold.json"
  jq -e '.archive!=null and .archive!="before-split" and (.archiveSHA256|test("^[a-f0-9]{64}$"))' "$output/bridge-hold.json" >/dev/null ||
    die 'Cutover preparation did not capture a fresh stopped archive'
  [[ -z $(docker compose -f "$installation/compose.json" ps --status running -q) ]] || die 'The bridge reopened writes after capture'
  if run "$old" backup --release "$from" --stopped --yes; then die 'An ordinary backup took over the held bridge'; fi
  "$new/hive.sh" migrate-split prepare-cutover "${split_args[@]}" --workspace "$workspace" --yes > "$output/bridge-hold-retry.json"
  cmp -s "$output/bridge-hold-retry.json" "$output/bridge-hold.json" || die 'Retry changed the held cutover archive'
  # Simulate interruption after the archive receipt reached disk and before the transaction recorded it.
  jq '.phase="quiesced" | del(.archive)' "$installation/transaction.json" > "$installation/transaction.next"
  mv -T -- "$installation/transaction.next" "$installation/transaction.json"
  "$new/hive.sh" migrate-split prepare-cutover "${split_args[@]}" --workspace "$workspace" --yes > "$output/bridge-hold-recovered.json"
  cmp -s "$output/bridge-hold-recovered.json" "$output/bridge-hold.json" || die 'Recovery changed the previously captured archive'
  held_archive=$(jq -er '.archive|select(test("^before-split-[0-9]{14}-[a-f0-9]{8}$"))' "$output/bridge-hold.json")
  held_workspace="$output/split-cutover-rehearsal"
  "$new/hive.sh" migrate-split prepare-rehearsal "${split_args[@]}" \
    --backup-directory "$installation/backups/$held_archive" --workspace "$held_workspace" > "$output/bridge-hold-prepared.json"
  "$new/hive.sh" migrate-split configure-ops "${split_args[@]}" --workspace "$held_workspace" > "$output/bridge-hold-ops-configured.json"
  "$new/hive.sh" migrate-split rehearse "${split_args[@]}" --workspace "$held_workspace" > "$output/bridge-hold-rehearsal.json"
  jq -e --slurpfile hold "$output/bridge-hold.json" '
    .stage=="stores-verified" and .sourceBridge==$hold[0].sourceBridge and .archiveSHA256==$hold[0].archiveSHA256
  ' "$output/bridge-hold-rehearsal.json" >/dev/null || die 'The final rehearsal differs from the held bridge archive'
  step 'Verify the signed Ops ingress and restored identity'
  (
    ops_spec="$held_workspace/ops/compose.rehearsal.json"
    link_compose=(docker compose -f "$ops_spec")
    trap '"${link_compose[@]}" down --timeout 25 >> "$output/ops-link-probe.log" 2>&1 || true' EXIT
    "${link_compose[@]}" up -d --pull never --wait --wait-timeout 150 oathweave hivexui ingress > "$output/ops-link-probe.log" 2>&1
    ingress_id=$("${link_compose[@]}" ps -q ingress)
    ingress_network="$(jq -er .name "$ops_spec")_default"
    ingress_ip=$(docker inspect "$ingress_id" | jq -er --arg network "$ingress_network" '.[0].NetworkSettings.Networks[$network].IPAddress|select(length>0)')
    "${console_curl[@]}" --connect-to "$name:$port:$ingress_ip:8443" "$origin/runtime.json" |
      jq -ce 'select(.edition=="ops" and .products.oathweave!=null) | {edition}' > "$output/ops-runtime-probe.json"
    "${console_curl[@]}" --connect-to "$name:$port:$ingress_ip:8443" "$origin$identity_keys" |
      jq -ceS '.keys|select(type=="array" and length>0)|sort_by(.kid)' > "$output/ops-identity-keys.json"
    cmp -s "$output/bridge-identity-keys.json" "$output/ops-identity-keys.json" || die 'The restored ingress served different identity signing keys'
    if jq -e '.components.magnus!=null' "$ops" >/dev/null; then
      "${link_compose[@]}" exec -T oathweave node --input-type=module - \
        < "$ROOT/scripts/suite/ops-split-link-proof.mjs" > "$output/ops-link-probe.json"
      jq -e '.directoryAccessible and .scopeVerified' "$output/ops-link-probe.json" >/dev/null || die 'The restored Ops directory probe failed'
    fi
  )
  [[ -z $(docker compose -f "$installation/compose.json" ps --status running -q) ]] || die 'Rehearsal reopened bridge writes'
  "$new/hive.sh" migrate-split prepare-cutover "${split_args[@]}" --workspace "$held_workspace" --yes > "$output/bridge-qualified.json"
  jq -e --slurpfile hold "$output/bridge-hold.json" '
    .qualified==true and del(.qualified)==$hold[0]
  ' "$output/bridge-qualified.json" >/dev/null || die 'The held bridge did not record the exact archive qualification'
  if [[ -n "${HIVE_SPLIT_PROMOTION:-}" ]]; then
    step 'Promote the exact held archive and join the Agent server'
    "$new/hive.sh" migrate-split apply "${split_args[@]}" --workspace "$held_workspace" --yes > "$output/ops-live.json"
    node "$ROOT/scripts/suite/split-promote-join.mjs" "$output" "$new" "$to"
    "$new/hive.sh" migrate-split apply "${split_args[@]}" --workspace "$held_workspace" --yes > "$output/agents-live.json"
    for site in "$ops" "$agents"; do "$new/hive.sh" doctor --config "$site" --release "$to" --non-interactive; done
    "${console_curl[@]}" "$origin$identity_keys" | jq -ceS '.keys|sort_by(.kid)' > "$output/live-identity-keys.json"
    cmp -s "$output/bridge-identity-keys.json" "$output/live-identity-keys.json" || die 'Signing keys changed on promotion'
    route_status() {
      curl --silent --show-error --max-time 15 --noproxy '*' --cacert "$output/tls/console.crt" -o /dev/null -w '%{http_code}' "$origin/v1/models"
    }
    [[ $(route_status) == 401 ]] || die 'The legacy model route did not reach the protected Agent API'
    if [[ "$HIVE_SPLIT_PROMOTION" == finish ]]; then
      for receipt in first retry; do
        "$new/hive.sh" migrate-split finish "${split_args[@]}" --yes > "$output/finish-$receipt.json"
      done
      cmp "$output/finish-first.json" "$output/finish-retry.json"
      jq -e '.stage=="split-complete"' "$output/finish-first.json" >/dev/null
      # The console handles unknown paths on releases with SPA fallback.
      case $(route_status) in
        404) ;;
        200)
          "${console_curl[@]}" "$origin/" > "$output/console.html"
          grep -qi '<html' "$output/console.html" || die 'Missing Ops console'
          "${console_curl[@]}" "$origin/v1/models" | cmp -s - "$output/console.html" || die 'The retired route did not return the console'
          ;;
        *) die 'The old model route remained after finish' ;;
      esac
      step 'Verified retained keys, product reach and idempotent finish'
      exit 0
    fi
  fi
  "$new/hive.sh" migrate-split rollback "${split_args[@]}" --yes > "$output/bridge-resume.out"
  jq -e '.phase=="complete" and .operation=="migrate-split"' "$installation/transaction.json" >/dev/null ||
    die 'The bridge hold did not close after rollback'
  "$new/hive.sh" migrate-split rollback "${split_args[@]}" --yes > "$output/bridge-resume-retry.json"
  cmp -s "$output/bridge-resume.out" "$output/bridge-resume-retry.json" || die 'Rollback retry did not recognize the previously resumed bridge'
  run "$old" doctor --release "$from"
  exit 0
fi

# The embermend profile: the operator grant narrowed by hand, double-quoted and escaped, first in the
# file. Every other grant and line stays as setup wrote it.
grant_lines() { local name; for name in embermend embermend-worker; do grep -n '^EMBERMEND_IDENTITY_GRANTS=' "$installation/config/$name.env"; done | sha256sum | cut -d ' ' -f1; }
if [[ "$profile" == embermend && ! -f "$new/scripts/suite/env-file-host.sh" ]]; then
  # A controller before 3.17.1 cannot read that form: the round trip keeps the grant as setup wrote it.
  step "embermend: $to predates the Compose environment reader; the grant stays as setup wrote it"
  profile=embermend-plain
fi
if [[ "$profile" == embermend ]]; then
  for name in embermend embermend-worker; do
    file="$installation/config/$name.env"
    grants=$(source "$ROOT/scripts/suite/env-file-host.sh" && hive_env_get "$file" EMBERMEND_IDENTITY_GRANTS) || die "The $name grant could not be read"
    narrowed=$(jq -cS 'map(if .kind=="operator" then .permissions=["read","evidence","assess"] else . end)' <<< "$grants") || die 'The grant is not JSON'
    { printf 'EMBERMEND_IDENTITY_GRANTS=%s\n' "$(jq -Rr '@json' <<< "$narrowed")"; grep -v '^EMBERMEND_IDENTITY_GRANTS=' "$file"; } > "$file.next"
    chmod --reference="$file" -- "$file.next"; mv -T -- "$file.next" "$file"
  done
  grep -q '^EMBERMEND_IDENTITY_GRANTS="\[{\\"' "$installation/config/embermend.env" && (( $(wc -l < "$installation/config/embermend.env") > 1 )) || die 'The grant fixture is not double-quoted and escaped on a line that is not the last'
  grants_before=$(grant_lines)
  step "embermend: the operator grant is narrowed by hand to read, evidence and assess, double-quoted and escaped"
fi
check_grants() { # STEP
  [[ "$profile" != embermend ]] && return 0
  [[ $(grant_lines) == "$grants_before" ]] || die "$1 changed the hand-narrowed Embermend grant line"
  step "embermend: the hand-narrowed grant line is byte for byte as written after $1"
}
# A release whose Magnus carries an upgrade contract (Magnus 4.0.0: minUpgradeFrom and the settings
# it removed), on a profile with Magnus: a non-empty IAM_CORE_URL (the external IAM mode) is refused
# before anything changes; then the removed settings, seeded by hand in forms Docker Compose reads,
# are gone after the upgrade, every other line is as it was, and the new Magnus starts. The
# rollback starts the earlier Magnus on that file. Only digests of the file are kept.
# From a release that pins Magnus 4.5.0 the upgrade also writes one setting by itself, where the
# suite runs Magnus on the console host and the file has none: MAGNUS_CONTROL_HOST_NODES, the
# console's host name (scripts/release/upgrade-control-host.sh has the controller's conditions).
# The file after the upgrade must then be its earlier lines and exactly that line, and without
# those conditions exactly its earlier lines (scripts/release/environment-added.sh).
magnus_env=$(jq -r '.components.magnus.envFile // empty' "$config")
magnus_contract=false
if [[ -n "$magnus_env" ]] && jq -e '(.components.magnus.upgrade.removedEnvironment // [])|length>0' "$new/releases/$to.json" >/dev/null 2>&1; then magnus_contract=true; fi
magnus_added=''
magnus_digest() { sha256sum -- "$magnus_env" | cut -d ' ' -f1; }
magnus_healthy() { # VERSION-PREFIX
  local attempt state version
  for attempt in $(seq 1 90); do
    state=$(docker compose -f "$installation/compose.json" ps --format '{{.Health}}' magnus 2>/dev/null || true)
    if [[ "$state" == healthy ]]; then
      version=$(docker compose -f "$installation/compose.json" exec -T magnus node -p "require('/opt/magnus-server/node_modules/@hivemagnus/magnus-server/package.json').version" 2>/dev/null || true)
      [[ "$version" == "$1"* ]] && { step "magnus: $version is healthy"; return 0; }
    fi
    sleep 5
  done
  return 1
}
if [[ "$magnus_contract" == true ]]; then
  magnus_before=$(magnus_digest)
  if ! (source "$new/scripts/suite/env-file-host.sh" && hive_env_has "$magnus_env" MAGNUS_CONTROL_HOST_NODES); then
    magnus_added=$(bash "$ROOT/scripts/release/upgrade-control-host.sh" "$new/releases/$to.json" "$config")
  fi
  printf 'IAM_CORE_URL=https://identity.example.com\n' >> "$magnus_env"
  if run "$new" upgrade --release "$to" --yes --allow-migrations; then die 'The upgrade moved a Magnus in external IAM mode to Magnus 4'; fi
  grep -q 'IAM_CORE_URL is set in' "$output/upgrade.log" || die 'The refusal of IAM_CORE_URL does not name it'
  [[ $(jq -r .version "$installation/receipt.json") == "$from" ]] || die 'The refused upgrade changed the installed release'
  sed -i '$d' "$magnus_env"
  [[ $(magnus_digest) == "$magnus_before" ]] || die 'The refused upgrade changed the Magnus environment'
  step "magnus: an upgrade with IAM_CORE_URL set was refused before any change"
  printf 'IAM_CORE_URL=\nexport IAM_TOKEN_ISSUER="https://identity.example.com/"\n  IAM_TOKEN_AUDIENCE = magnus # old\nHIVE_ROUTER_ADMIN_URL: https://router.example.com/admin\r\nHIVE_ROUTER_CA_PATH=\n' >> "$magnus_env"
  step "magnus: the five settings Magnus 4 removed are seeded by hand"
fi
run "$new" upgrade --release "$to" --yes --allow-migrations
check_grants upgrade
if [[ "$magnus_contract" == true ]]; then
  if [[ -n "$magnus_added" ]]; then
    bash "$ROOT/scripts/release/environment-added.sh" "$new/scripts/suite/env-file-host.sh" "$magnus_env" "$magnus_before" MAGNUS_CONTROL_HOST_NODES "$magnus_added" ||
      die 'After the upgrade the Magnus environment is not exactly its other lines and the control host setting'
    step "magnus: the upgrade added MAGNUS_CONTROL_HOST_NODES=$magnus_added and changed no other line"
  else
    [[ $(magnus_digest) == "$magnus_before" ]] || die 'After the upgrade the Magnus environment is not exactly its other lines'
  fi
  ( source "$new/scripts/suite/env-file-host.sh"
    for name in $(jq -r '.components.magnus.upgrade.removedEnvironment[]' "$new/releases/$to.json"); do ! hive_env_has "$magnus_env" "$name" || exit 1; done ) || die 'A removed Magnus setting stayed'
  magnus_healthy "$(jq -r .components.magnus.version "$new/releases/$to.json")" || die 'The new Magnus did not start after the removal'
fi
run "$new" post-upgrade --release "$to" --yes
check_grants post-upgrade
run "$new" doctor --release "$to"
# A code-only rollback is refused across a storage format the older release cannot read; the way
# back from such an upgrade is its pre-upgrade backup, so the round trip ends after the upgrade.
crossing=$(bash "$ROOT/scripts/release/rollback-crossing.sh" "$old/releases/$from.json" "$new/releases/$to.json" "$config" | tr '\n' ' ')
if [[ "$rollback" == true && -n "$crossing" ]]; then
  step "rollback skipped: $from cannot read the storage format of ${crossing% } after $to"
  rollback=false
fi
# A controller before 3.17.1 runs the rollback to its release and cannot read the double-quoted
# grant the embermend profile wrote (3.17.0 stops with "is not a JSON array" after the services
# stopped), so that rollback is not offered; UPGRADING 3.17.1 sends such installations to a restore.
if [[ "$rollback" == true && "$profile" == embermend && ! -f "$old/scripts/suite/env-file-host.sh" ]]; then
  step "rollback skipped: the $from controller cannot read the double-quoted Embermend grant"
  rollback=false
fi
# post-upgrade can add settings (from 3.15.1, the browser sign-in settings), which changes the
# deployment inputs FROM's plan pinned. A rollback to that plan then stops with "Deployment input
# artifacts changed for this plan" until the configuration has a new revision, as UPGRADING.md
# tells operators; the round trip does the same.
# The embermend profile's hand edit of the grant changes them the same way, and so does a setting
# the upgrade itself added to Magnus's environment.
if [[ "$rollback" == true ]] && { grep -q '^Added in ' "$output/post-upgrade.log" || [[ "$profile" == embermend || -n "$magnus_added" ]]; }; then
  revision=$(jq -r '.configurationRevision // "1"' "$config")
  jq --arg revision "$revision-rollback" '.configurationRevision=$revision' "$config" > "$config.next" && mv -- "$config.next" "$config"
  step "the configuration changed after the install: configurationRevision $revision -> $revision-rollback before the rollback"
fi
if [[ "$rollback" == true ]]; then
  run "$old" rollback --release "$from" --yes
  check_grants rollback
  if [[ "$magnus_contract" == true ]]; then
    magnus_healthy "$(jq -r .components.magnus.version "$old/releases/$from.json")" || die 'The earlier Magnus did not start after the rollback'
  fi
  run "$old" doctor --release "$from"
fi
