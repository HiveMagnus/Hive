#!/usr/bin/env bash
# No token, credential, or raw response may cross the host boundary.
set -Eeuo pipefail
read -r input
directory=$(jq -er .directory <<< "$input")
kind=$(jq -er .kind <<< "$input")
config=$directory/config
compose=$directory/compose.json
report() {
  jq -nc --arg check "$1" --arg status "$2" --arg detail "$3" '{$check,$status,$detail}'
}
if [[ "$kind" == agents ]]; then
  state=$config/agent-link
  image=$(jq -er '.agentLink.toolImage | select(test("^[a-zA-Z0-9./:_-]+@sha256:[a-f0-9]{64}$"))' <<< "$input")
  if [[ "$state" == "$(realpath -e "$state")" ]] && result=$(docker run --rm --network host --cap-drop ALL \
      --security-opt no-new-privileges:true --read-only --user "$(stat -c %u:%g "$state")" \
      --mount "type=bind,source=$state,target=/state,readonly" --entrypoint node "$image" /app/dist/cli.js agent-link doctor /state 2>/dev/null) &&
      jq -e --argjson request "$input" '.status=="active" and .serverId==$request.agentServerId and .linkProtocol==$request.agentLink.protocol' <<< "$result" >/dev/null; then
    report link passed 'Active link, pinned Ops TLS and link protocol verified'
    remote=$(jq -r '.opsRelease // empty' <<< "$result")
    local_release=$(jq -er .version "$directory/receipt.json")
    if [[ -z "$remote" ]]; then report release warning 'Ops release unavailable. Run hive.sh status on Ops.'
    elif [[ "$remote" == "$local_release" ]]; then report release passed "Agent and Ops run $remote"
    else report release warning "Agent runs $local_release and Ops runs $remote. Review hive.sh plan before upgrading."; fi
  else
    report link failed 'Could not confirm approval, pinned TLS or protocol. Run hive.sh link status and check the Ops directory.'
  fi
  depth=0 oldest=0
  if [[ "$state" == "$(realpath -e "$state")" && -d "$state/outbox" && ! -L "$state/outbox" && -r "$state/outbox" && -x "$state/outbox" ]]; then
    for entry in "$state/outbox"/{desired.json,[0-9]*.json}; do
      [[ -f "$entry" && ! -L "$entry" ]] || continue
      time=$(stat -c %Y "$entry")
      if ((depth==0 || time<oldest)); then oldest=$time; fi
      depth=$((depth+1))
    done
    if ((depth)); then
      report outbox warning "$depth queued files, oldest $(( $(date +%s)-oldest )) seconds. Run hive.sh link sync."
    else report outbox passed '0 queued files'; fi
  else report outbox warning 'Outbox unavailable. Run hive.sh link sync.'; fi
  certificate=$config/ingress/console.crt
  if openssl x509 -in "$certificate" -noout -checkend 604800 >/dev/null 2>&1; then
    report certificate passed "$(openssl x509 -in "$certificate" -noout -enddate)"
  elif openssl x509 -in "$certificate" -noout -checkend 0 >/dev/null 2>&1; then
    report certificate warning 'Certificate expires within seven days. Run hive.sh tls-refresh.'
  else report certificate failed 'Certificate missing or expired. Run hive.sh tls-refresh.'; fi
  for check in 'emberpath EMBERPATH_IAM_BRIDGE off' 'hiveskills HIVE_SKILLS_EXECUTOR_MODE pull'; do
    read -r product name value <<< "$check"
    env_file=$(jq -r --arg p "$product" '.placements[$p].envFile // empty' <<< "$input")
    [[ -n "$env_file" ]] || continue
    if [[ -f "$env_file" && ! -L "$env_file" && "$(hive_env_get "$env_file" "$name")" == "$value" ]]; then
      report "$name" passed "$value"
    else report "$name" failed "Expected $name=$value. Review hive.sh plan and restore the signed Agent configuration."; fi
  done
  marker=/opt/magnus-agent.native-owner.json
  if [[ -f "$marker" && ! -L "$marker" && $(stat -c %u:%a "$marker") == 0:600 ]]; then
    owner=$(jq -er '.username|select(test("^[a-z_][a-z0-9_-]*$"))' "$marker")
    if [[ $(id -u "$owner") == 0 ]] || id -nG "$owner" | tr ' ' '\n' | grep -Exq 'root|sudo|wheel|docker|lxd|disk|incus-admin' ||
        runuser -u "$owner" -- test -w /var/run/docker.sock ||
        ! LC_ALL=C sudo -n -l -U "$owner" 2>&1 | grep -Fq "User $owner is not allowed to run sudo"; then
      report owner failed "Check id $owner and sudo -l -U $owner. Remove privileged access before running profiles."
    else report owner passed 'Profile owner lacks privileged groups, Docker socket access and sudo'; fi
  else report owner warning 'No installer-owned account found. Run hive.sh magnus-agent status.'; fi
  exit 0
fi

if docker ps -a --filter label=com.docker.compose.service=emberpath --format '{{.ID}}' | grep -q . ||
    docker ps -a --filter label=com.docker.compose.service=hivemem --format '{{.ID}}' | grep -q .; then
  report isolation warning 'Agent products share this Docker host with Ops. Run docker compose ls and plan separate hosts.'
fi
if inventory=$(docker compose -f "$compose" exec -T hive-registry node /app/dist/cli.js request GET /v1/agent-servers read </dev/null); then
  jq -c '.agentServers[] | {check:"lastSeen",status:(if .lastSeenAt then "passed" else "warning" end),
    detail:(.id+" — "+(.lastSeenAt // "never synced. Run hive.sh link sync on the Agent server."))}' <<< "$inventory"
else report inventory failed 'Registry unavailable. Run hive.sh registry status.'; fi
if ! docker compose -f "$compose" exec -T oathweave node --input-type=module 2>/dev/null <<'JS'
const signal = AbortSignal.timeout(15000);
const client = 'magnus-agent-directory';
const base = 'https://localhost:4200/api/v1';
const token = await fetch(base + '/oauth/token', { method: 'POST', redirect: 'error', signal,
  body: new URLSearchParams({ client_id: client, client_secret: JSON.parse(process.env.IAM_MACHINE_CLIENT_SECRETS)[client],
    grant_type: 'client_credentials', scope: 'iam:installations:read' }) });
if (!token.ok) process.exit(1);
const { access_token } = await token.json();
let cursor = '';
do {
  const response = await fetch(base + '/installations?status=pending' + (cursor ? '&cursor=' + encodeURIComponent(cursor) : ''),
    { signal, redirect: 'error', headers: { authorization: 'Bearer ' + access_token } });
  if (!response.ok) process.exit(1);
  const page = await response.json();
  for (const item of page.data) {
    if (Date.now() - Date.parse(item.createdAt) > 86400000)
      console.log(JSON.stringify({check:'approval',status:'warning',detail:item.id+' pending over a day. Run hive.sh agent-servers list.'}));
  }
  if (page.nextCursor && page.nextCursor <= cursor) process.exit(1);
  cursor = page.nextCursor;
} while (cursor);
JS
then report approval failed 'Cannot read pending approvals. Run hive.sh agent-servers list.'; fi
if ! docker compose -f "$compose" exec -T magnus node --input-type=module 2>/dev/null <<'JS'
const response = await fetch('https://localhost:' + (process.env.CONTROL_API_PORT || '4000') + '/api/v1/ardent/installations',
  { headers: { 'x-api-secret': process.env.API_SECRET }, signal: AbortSignal.timeout(30000), redirect: 'error' });
if (!response.ok) process.exit(1);
const { data } = await response.json();
const normalize = value => value?.trim().toLowerCase();
const local = new Set((process.env.MAGNUS_CONTROL_HOST_NODES ?? '').split(',').map(normalize).filter(Boolean));
let matches = 0;
for (const item of data) {
  if (![item.nodeId, item.nodeName, item.hostname].some(name => local.has(normalize(name)))) continue;
  matches++;
  if (!item.reachable || item.profiles.length) process.exit(1);
}
if (matches) console.log(JSON.stringify({check:'opsProfiles',status:'passed',detail:'No Ardent profiles reported on configured Ops nodes'}));
else console.log(JSON.stringify({check:'opsProfiles',status:'warning',detail:'No matching Ops node in Magnus. Run hive.sh magnus-agent status to check whether this host has a node.'}));
JS
then report opsProfiles failed 'Ops profile inventory failed or profiles are present. Run hive.sh magnus-agent status.'; fi
