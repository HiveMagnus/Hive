#!/usr/bin/env bash
# hive.sh trial up|status|remove: an Ops server and one Agent server on this machine, to look
# around. Never for real work: both run on one Docker host, so nothing isolates them.
#
# Hive refuses to run agents on a node that has the Ops server's hostname, and a machine has one
# Tailscale name. The Agent console therefore gets its own: a second Tailscale node in a container
# without privileges, which forwards TCP to this machine and never opens the TLS traffic.
#
# Every step is an ordinary command of this signed controller, run on one of two ordinary
# installation files marked "trial": true. The receipt beside them records what `remove` may
# delete. `up` continues where an interrupted run stopped.

HIVE_TRIAL_OPS=trial-ops
HIVE_TRIAL_AGENTS=trial-agents
HIVE_TRIAL_EDGE=hive-trial-edge
HIVE_TRIAL_NODE=hive-trial-agents-node
HIVE_TRIAL_PROFILE=first-agent
# Tailscale v1.106.5, the multi-platform index.
HIVE_TRIAL_NODE_IMAGE=tailscale/tailscale@sha256:9119cc18a8d35d208f30dab95072c4311516c05f2419bc58b6f380008d10b387
# HiveXUI 0.28.0 and older refuse a runtime.json that marks a trial.
HIVE_TRIAL_UI_AFTER=0.28.0

hive_trial_usage() {
  cat <<'USAGE'
Usage: hive.sh trial up [--directory DIR] [--model-url URL --model NAME] [--auth-key-file FILE] [--yes]
       hive.sh trial status
       hive.sh trial remove [--yes]

Runs an Ops server and an Agent server on this one machine, reached through Tailscale, and creates
a first agent. For looking around only: both servers share the machine and are not isolated.

  --directory DIR       where everything goes (default /opt/hive-trial)
  --model-url URL       an OpenAI-compatible model server this machine can reach, ending in /v1
  --model NAME          the exact model name it serves
  --auth-key-file FILE  an owner-only file with a Tailscale auth key for the Agent console's name.
                        Without it, up prints a sign-in link and waits
  --yes                 do not ask. Without a model server, no agent is created
USAGE
}

hive_trial_base() { printf '%s/hive' "${XDG_CONFIG_HOME:-${HOME:?HOME is required}/.config}"; }
hive_trial_receipt() { printf '%s/trial/receipt.json' "$(hive_trial_base)"; }
hive_trial_config() { printf '%s/%s/installation.json' "$(hive_trial_base)" "$1"; }
hive_trial_get() { jq -r --arg key "$1" '.[$key] // empty' "$(hive_trial_receipt)"; }

hive_trial_record() { # JQ-FILTER [JQ-ARGUMENT...]
  local receipt pending filter=$1; shift
  receipt=$(hive_trial_receipt)
  pending=$(mktemp "$receipt.XXXXXX")
  jq "$@" "$filter" "$receipt" > "$pending" && mv -Tf -- "$pending" "$receipt" ||
    { rm -f -- "$pending"; hive_die 'The trial receipt could not be written'; }
}

hive_trial_say() { printf '\n%s\n' "$*"; }

# Runs one ordinary controller command for a trial installation.
hive_trial_run() { # INSTALLATION COMMAND...
  local id=$1; shift
  HIVE_SETUP_LOCAL=no "$HIVE_ROOT/hive.sh" "$@" --config "$(hive_trial_config "$id")" --non-interactive
}

# The same, quietly: the output goes to an owner-only log, and its end shows when the step fails.
hive_trial_step() { # LABEL INSTALLATION COMMAND...
  local label=$1 log started=$SECONDS; shift
  log="$(dirname -- "$(hive_trial_receipt)")/up.log"
  printf '  %s ... ' "$label"
  if hive_trial_run "$@" >> "$log" 2>&1; then printf 'done (%ss)\n' "$((SECONDS-started))"; return; fi
  printf 'failed\n'
  tail -n 12 "$log" >&2
  hive_die "That step failed; the full log is $log. Run the same command again to continue, or ./hive.sh trial remove to start over"
}

hive_trial_docker_node() { docker exec "$HIVE_TRIAL_NODE" tailscale "$@"; }

hive_trial_tailnet_name() {
  jq -er 'select(.BackendState=="Running" and ((.CertDomains // [])|length>0))|.Self.DNSName|sub("\\.$";"")|
    select(test("^[a-z0-9-]+(\\.[a-z0-9-]+)+$"))'
}

hive_trial_has_host_agent() { [[ -e /opt/magnus-agent || -L /opt/magnus-agent ]] || id hive-agent >/dev/null 2>&1; }

hive_trial_check_machine() {
  local tool port free memory id ui
  for tool in docker openssl curl sha256sum tailscale ss sudo; do hive_need "$tool"; done
  [[ $(id -u) != 0 ]] || hive_die 'Run the trial as an ordinary account that may use sudo, not as root'
  docker info >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 ||
    hive_die 'Docker is not ready for this account. Run sudo ./scripts/install-prerequisites.sh, log in again, then repeat this command'
  [[ -d /run/systemd/system ]] || hive_die 'The trial needs a Linux machine that runs systemd'
  case $(uname -m) in x86_64|aarch64) ;; *) hive_die 'Hive 4 requires AMD64 or ARM64';; esac
  memory=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
  ((memory >= 7000)) || hive_die "The trial runs two servers and needs 8 GB of memory; this machine has $memory MiB"
  free=$(df -Pm / | awk 'NR==2 {print $4}')
  ((free >= 20480)) || hive_die "The trial needs 20 GB of free disk space; this machine has $free MiB"
  ! hive_trial_has_host_agent ||
    hive_die 'This machine already has a Magnus host agent. The trial needs a machine without Hive'
  for id in "$(hive_trial_base)"/*/installation.json; do
    [[ ! -e "$id" ]] || hive_die "This machine already has a Hive installation ($id). The trial needs a machine without Hive"
  done
  ui=$(jq -er .components.hivexui.version "$HIVE_MANIFEST")
  [[ $(printf '%s\n' "$HIVE_TRIAL_UI_AFTER" "$ui" | sort -V | tail -1) != "$HIVE_TRIAL_UI_AFTER" ]] ||
    hive_die "This release pins HiveXUI $ui, which cannot mark a trial. Use a later release"
  for port in "$1:443" "$1:4000" "0.0.0.0:4100"; do
    [[ -z $(ss -Hltn "sport = :${port##*:}" | awk -v want="${port%:*}" '{sub(/:[0-9]+$/,"",$4); sub(/%.*/,"",$4)} want=="0.0.0.0" || $4==want || $4=="0.0.0.0" || $4=="*" || $4=="[::]"') ]] ||
      hive_die "Port ${port##*:} is in use on this machine. Stop what uses it (a tailscale serve listener counts), then repeat"
  done
}

# The second Tailscale node. All capabilities are dropped: it runs in user space and only relays
# the two ports to this machine over a bridge of its own.
hive_trial_node_up() { # AUTH_KEY_FILE
  local gateway subnet conf key=$1 status='' shown=false deadline name
  conf="$(dirname -- "$(hive_trial_receipt)")/node"
  if ! docker network inspect "$HIVE_TRIAL_EDGE" >/dev/null 2>&1; then
    docker network create --label com.hivemagnus.trial=true "$HIVE_TRIAL_EDGE" >/dev/null || hive_die 'Docker could not create the trial network'
  fi
  [[ $(docker network inspect -f '{{index .Labels "com.hivemagnus.trial"}}' "$HIVE_TRIAL_EDGE") == true ]] ||
    hive_die "The Docker network $HIVE_TRIAL_EDGE belongs to something else"
  gateway=$(docker network inspect "$HIVE_TRIAL_EDGE" | jq -er '.[0].IPAM.Config[0].Gateway')
  subnet=$(docker network inspect "$HIVE_TRIAL_EDGE" | jq -er '.[0].IPAM.Config[0].Subnet')
  [[ "$gateway" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] ||
    hive_die "Docker has no free 172.16.0.0/12 network left for the trial (it offered $subnet). Remove unused networks with docker network prune"
  if ! docker container inspect "$HIVE_TRIAL_NODE" >/dev/null 2>&1; then
    install -d -m 755 "$conf"
    jq -n --arg to "$gateway" '{TCP:{"443":{TCPForward:($to+":443")},"4100":{TCPForward:($to+":4100")}}}' > "$conf/serve.json"
    chmod 644 "$conf/serve.json"
    docker run -d --name "$HIVE_TRIAL_NODE" --label com.hivemagnus.trial=true --restart unless-stopped \
      --network "$HIVE_TRIAL_EDGE" --cap-drop ALL --security-opt no-new-privileges --memory 256m --pids-limit 256 \
      -e TS_USERSPACE=true -e TS_AUTH_ONCE=true -e TS_STATE_DIR=/var/lib/tailscale \
      -e TS_HOSTNAME=hive-trial-agents -e TS_SERVE_CONFIG=/conf/serve.json \
      -v "$HIVE_TRIAL_NODE:/var/lib/tailscale" -v "$conf:/conf:ro" "$HIVE_TRIAL_NODE_IMAGE" >/dev/null ||
      hive_die 'The second Tailscale node did not start'
  fi
  hive_trial_record '.gateway=$gateway' --arg gateway "$gateway"
  if [[ -n "$key" ]]; then
    # On standard input: the key appears in no argument, environment or container record.
    docker exec -i "$HIVE_TRIAL_NODE" sh -c 'umask 077; cat > /tmp/key; tailscale up --hostname=hive-trial-agents --auth-key=file:/tmp/key; code=$?; rm -f /tmp/key; exit $code' < "$key" >/dev/null 2>&1 ||
      hive_die 'Tailscale refused the auth key for the Agent console'
  fi
  deadline=$((SECONDS+900))
  while ((SECONDS < deadline)); do
    status=$(hive_trial_docker_node status --json 2>/dev/null || true)
    if name=$(hive_trial_tailnet_name <<< "$status" 2>/dev/null); then break; fi
    name=''
    if [[ "$shown" == false && -z "$key" ]] && jq -e '.BackendState=="NeedsLogin" and (.AuthURL|startswith("https://login.tailscale.com/"))' <<< "$status" >/dev/null 2>&1; then
      hive_trial_say 'The Agent console needs its own Tailscale name. Open this link and sign in to the same tailnet:'
      printf '\n  %s\n\nWaiting (up to 15 minutes) ...\n' "$(jq -r .AuthURL <<< "$status")"
      shown=true
    fi
    sleep 2
  done
  [[ -n "$name" ]] || hive_die 'The second Tailscale name is not signed in yet. If it waits for approval in the Tailscale admin console, approve it. Then repeat this command'
  [[ "${name#*.}" == "$(hive_trial_get opsName | cut -d. -f2-)" ]] || hive_die "The Agent console joined another tailnet ($name). Run ./hive.sh trial remove, then sign in to the tailnet of this machine"
  hive_trial_record '.agentName=$name' --arg name "$name"
}

# Both names must resolve here and in containers, where the two servers look each other up.
hive_trial_check_names() {
  local name attempt
  for name in "$(hive_trial_get opsName)" "$(hive_trial_get agentName)"; do
    for attempt in {1..15}; do
      if getent ahostsv4 "$name" >/dev/null && docker run --rm --cap-drop ALL --entrypoint nslookup "$HIVE_TRIAL_NODE_IMAGE" "$name" >/dev/null 2>&1; then continue 2; fi
      sleep 2
    done
    hive_die "$name does not resolve on this machine and in its containers. Turn on MagicDNS in Tailscale and accept its DNS here (tailscale set --accept-dns=true)"
  done
}

hive_trial_certificates() {
  local directory name tls work
  directory=$(hive_trial_get directory)
  name=$(hive_trial_get opsName) tls="$directory/tls/ops"
  if ! "$HIVE_ROOT/scripts/console-certificate.sh" check --cert "$tls/console.crt" --key "$tls/console.key" --name "$name" >/dev/null 2>&1; then
    sudo bash "$HIVE_ROOT/scripts/console-certificate.sh" tailscale --guided --dir "$tls" --owner "$(id -un)" --name "$name" >/dev/null ||
      hive_die "Tailscale did not issue a certificate for $name"
  fi
  name=$(hive_trial_get agentName) tls="$directory/tls/agents"
  if ! "$HIVE_ROOT/scripts/console-certificate.sh" check --cert "$tls/console.crt" --key "$tls/console.key" --name "$name" >/dev/null 2>&1; then
    hive_trial_docker_node cert --cert-file /tmp/console.crt --key-file /tmp/console.key "$name" >/dev/null 2>&1 ||
      hive_die "Tailscale did not issue a certificate for $name"
    work=$(mktemp -d "$directory/tls/.agents.XXXXXX")
    docker exec "$HIVE_TRIAL_NODE" cat /tmp/console.key > "$work/console.key"
    docker exec "$HIVE_TRIAL_NODE" cat /tmp/console.crt > "$work/console.crt"
    docker exec "$HIVE_TRIAL_NODE" rm -f /tmp/console.key /tmp/console.crt
    chmod 750 "$work"; chmod 600 "$work/console.key"; chmod 644 "$work/console.crt"
    rm -rf -- "$tls"; mv -T -- "$work" "$tls"
    "$HIVE_ROOT/scripts/console-certificate.sh" check --cert "$tls/console.crt" --key "$tls/console.key" --name "$name" >/dev/null ||
      hive_die "The certificate for $name is not usable"
  fi
  for name in ops agents; do
    "$HIVE_ROOT/scripts/console-certificate.sh" trust-anchor --cert "$directory/tls/$name/console.crt" \
      --name "$(hive_trial_get "$([[ $name == ops ]] && printf opsName || printf agentName)")" > "$directory/tls/$name-ca.pem" ||
      hive_die 'The root certificate of a console certificate was not found'
    chmod 644 "$directory/tls/$name-ca.pem"
  done
}

# The firewall admits the tailnet to Ops, and to the Agent server only what the second node and
# this machine's containers relay. Who on the tailnet may connect is Tailscale's access policy.
hive_trial_write_config() { # ops|agents
  local kind=$1 id manifest file architecture
  if [[ "$kind" == ops ]]; then id=$HIVE_TRIAL_OPS manifest="$HIVE_ROOT/releases/$HIVE_VERSION.json"
  else id=$HIVE_TRIAL_AGENTS manifest="$HIVE_ROOT/releases/agents/$HIVE_VERSION.json"; fi
  file=$(hive_trial_config "$id")
  [[ ! -e "$file" ]] || return 0
  [[ $(uname -m) == aarch64 ]] && architecture=arm64 || architecture=amd64
  install -d -m 700 "$(dirname -- "$file")"
  jq -n --arg kind "$kind" --arg id "$id" --arg opsId "$HIVE_TRIAL_OPS" --arg version "$HIVE_VERSION" --arg arch "$architecture" \
    --slurpfile receipt "$(hive_trial_receipt)" --slurpfile release "$manifest" '
    $receipt[0] as $trial | ($trial.directory+"/"+$kind) as $directory | ($trial.directory+"/tls/") as $tls |
    ["100.64.0.0/10","172.16.0.0/12"] as $sources |
    {schema:1,$kind,trial:true,installation:$id,tenant:$opsId,release:$version,profile:"core",
     origin:("https://"+(if $kind=="ops" then $trial.opsName else $trial.agentName end)),
     hosts:{control:{target:"local",$directory,architecture:$arch}},
     components:($release[0].profiles.core|map(. as $name|$release[0].components[$name].kind as $type|
       {key:$name,value:({host:"control"}+(if $type=="static-ui" then {} else
         {configDirectory:($directory+"/config/"+$name)}+
         (if $type=="datastore" then {} else {envFile:($directory+"/config/"+$name+".env")} end) end))})|from_entries),
     console:({host:"control",bindAddress:(if $kind=="ops" then $trial.opsAddress else $trial.gateway end),httpsPort:443,
       runtimeFile:($directory+"/config/runtime.json")}+(if $kind=="ops" then {nativeListeners:[{component:"magnus",port:4000}]} else {} end)),
     bootstrap:{adminUsername:"admin",adminEmail:"admin@example.com",certificateFile:($tls+$kind+"/console.crt"),privateKeyFile:($tls+$kind+"/console.key")},
     agents:[],inference:[]} |
    if $kind=="ops" then .bootstrap.opsLinkCaFile=($tls+"ops-ca.pem") | .firewall={operators:$sources,links:$sources,nodes:$sources}
    else .firewall={operators:["172.16.0.0/12"],clients:["172.16.0.0/12"],ops:["172.16.0.0/12"]} |
      .ops={url:("https://"+$trial.opsName),installation:$opsId,agentServerId:$id,caFile:($tls+"ops-ca.pem"),linkProtocol:$release[0].link.protocol} end
  ' > "$file.new" && mv -T -- "$file.new" "$file" || hive_die 'The trial configuration could not be written'
}

# Calls the Ops console as the administrator the installer created. The token and password pass
# on standard input only.
hive_trial_ops_call() { # METHOD PATH [BODY]
  local token=$HIVE_TRIAL_TOKEN
  curl -fsS --max-time 30 --proto '=https' -X "$1" -H 'Content-Type: application/json' ${3:+--data-binary "$3"} \
    -H @- "https://$(hive_trial_get opsName)/api/oathweave$2" <<< "Authorization: Bearer $token"
}
hive_trial_sign_in() {
  HIVE_TRIAL_TOKEN=$(jq -Rn '[inputs|capture("^(?<key>SEED_ADMIN_USERNAME|SEED_ADMIN_PASSWORD)=(?<value>.*)$")]|from_entries|{username:.SEED_ADMIN_USERNAME,password:.SEED_ADMIN_PASSWORD}' \
    < "$(hive_trial_get directory)/ops/config/initial-credentials.env" |
    curl -fsS --max-time 30 --proto '=https' -H 'Content-Type: application/json' --data-binary @- "https://$(hive_trial_get opsName)/api/oathweave/auth/login" |
    jq -er '.accessToken|strings') ||
    hive_die 'Could not sign in to the new Ops server as its administrator. If you changed its password or turned on MFA, finish in the console instead'
}

hive_trial_join() {
  local work pending fingerprint
  work=$(mktemp -d "$(dirname -- "$(hive_trial_receipt)")/.join.XXXXXX")
  if ! hive_trial_run "$HIVE_TRIAL_AGENTS" link status 2>/dev/null | jq -e '.status=="active" or .status=="pending"' >/dev/null 2>&1; then
    hive_trial_run "$HIVE_TRIAL_OPS" agent-servers token --operator-token-file - <<< "$HIVE_TRIAL_TOKEN" | jq -er .token > "$work/token" ||
      { rm -rf -- "$work"; hive_die 'Ops did not issue a join token'; }
    hive_trial_run "$HIVE_TRIAL_AGENTS" join --join-token-file "$work/token" --agent-ca-file "$(hive_trial_get directory)/tls/agents-ca.pem" >/dev/null ||
      { rm -rf -- "$work"; hive_die 'The Agent server could not join Ops'; }
  fi
  rm -rf -- "$work"
  pending=$(hive_trial_run "$HIVE_TRIAL_AGENTS" link status) || hive_die 'The link status could not be read'
  if jq -e '.status=="pending"' <<< "$pending" >/dev/null; then
    # The controller holds both ends: the fingerprint comes from the Agent server itself, and Ops
    # refuses the approval if the key it received has another one.
    fingerprint=$(jq -er .keyFingerprint <<< "$pending") || hive_die 'The Agent server reported no fingerprint'
    hive_trial_run "$HIVE_TRIAL_OPS" agent-servers approve "$HIVE_TRIAL_AGENTS" "$fingerprint" --operator-token-file - <<< "$HIVE_TRIAL_TOKEN" |
      jq -e '.status=="active"' >/dev/null || hive_die 'Ops did not approve the Agent server'
  fi
  hive_trial_run "$HIVE_TRIAL_AGENTS" link status | jq -e '.status=="active"' >/dev/null || hive_die 'The Agent server does not see its approval'
}

# The administrator gets, on the Agent server, the same product permissions it has in the suite.
hive_trial_role() {
  local roles user role
  roles=$(hive_trial_ops_call GET /roles) || hive_die 'The Ops roles could not be read'
  role=$(jq -r '.roles[]|select(.name=="TRIAL_AGENT_ADMIN")|.id' <<< "$roles")
  if [[ -z "$role" ]]; then
    role=$(hive_trial_ops_call POST /roles "$(jq -ce '{name:"TRIAL_AGENT_ADMIN",label:"Trial agent server administrator",
      permissions:[.roles[]|select(.name=="SUITE_ADMIN")|.permissions[]|select(test("^(router|hivemem|hiveskills):"))]|unique}|select(.permissions|length>0)' <<< "$roles")" |
      jq -er .role.id) || hive_die 'The trial role could not be created'
  fi
  user=$(hive_trial_ops_call GET /auth/me | jq -er '.user.id // .id // .sub') || hive_die 'The administrator account could not be read'
  hive_trial_ops_call PUT "/installations/$HIVE_TRIAL_AGENTS/roles" "$(jq -nc --arg user "$user" --arg role "$role" '{userId:$user,roleId:$role}')" >/dev/null ||
    hive_die 'The administrator could not be given access to the Agent server'
}

# One request to Magnus from inside its own container, so its service secret never leaves it.
hive_trial_magnus() { # METHOD PATH [BODY]
  jq -nc --arg method "$1" --arg path "$2" --argjson body "${3:-null}" '{$method,$path,$body}' |
    docker compose -f "$(hive_trial_get directory)/ops/compose.json" exec -T magnus node --input-type=module -e '
      import { readFileSync } from "node:fs";
      const { method, path, body } = JSON.parse(readFileSync(0, "utf8"));
      const response = await fetch("https://localhost:" + (process.env.CONTROL_API_PORT || "4000") + "/api/v1" + path, {
        method, redirect: "error", signal: AbortSignal.timeout(90000), ...(body && { body: JSON.stringify(body) }),
        headers: { "x-api-secret": process.env.API_SECRET, "content-type": "application/json" } });
      const { data, error } = await response.json();
      if (!response.ok) { console.error("Magnus answered " + response.status + " " + (error?.code ?? "")); process.exit(1); }
      process.stdout.write(JSON.stringify(data ?? null));'
}

hive_trial_wait() { # SECONDS DESCRIPTION COMMAND...
  local deadline=$((SECONDS+$1)) what=$2; shift 2
  until "$@"; do
    ((SECONDS < deadline)) || hive_die "Timed out waiting for $what. Run the same command again to continue"
    sleep 3
  done
}
hive_trial_node_ready() {
  hive_trial_magnus GET "/nodes?pageSize=100" 2>/dev/null | jq -e --arg id "$(hive_trial_get nodeId)" --arg server "$HIVE_TRIAL_AGENTS" \
    'any(.[];.id==$id and .agentServerId==$server and .status=="ONLINE")' >/dev/null &&
    hive_trial_magnus GET "/ardent/installations/$(hive_trial_get nodeId)" 2>/dev/null | jq -e '.reachable==true and .stagedPackage!=null' >/dev/null
}
hive_trial_package_ready() { hive_trial_magnus GET "/ardent/installations/$(hive_trial_get nodeId)" 2>/dev/null | jq -e '.installed!=null and .installed!=false' >/dev/null; }
hive_trial_agent_ready() {
  local state
  state=$(hive_trial_magnus GET "/ardent/agents/operations/$(hive_trial_get operationId)" 2>/dev/null | jq -er .status) || return 1
  [[ "$state" != failed ]] || hive_die 'The first agent could not be created. Open Magnus, Agents on the Ops console to see why'
  [[ "$state" == succeeded ]]
}

hive_trial_host_agent() {
  local name node work
  name=$(hive_trial_get agentName) node=$(hive_trial_get nodeId)
  if [[ -z "$node" ]]; then
    node=$(hive_trial_magnus GET '/nodes?pageSize=100' | jq -r --arg name "$name" 'first(.[]|select(.hostname==$name)|.id) // empty')
    [[ -n "$node" ]] || node=$(hive_trial_magnus POST /nodes/register "$(jq -nc --arg name "$name" '{name:$name,hostname:$name,ipAddress:$name,port:4100}')" | jq -er .nodeId) ||
      hive_die 'Magnus did not register this machine'
    hive_trial_record '.nodeId=$node' --arg node "$node"
  fi
  if ! hive_trial_run "$HIVE_TRIAL_AGENTS" magnus-agent status 2>/dev/null | jq -e '.service=="active" and .nodeCredential.state=="bound"' >/dev/null 2>&1; then
    work=$(mktemp -d "$(dirname -- "$(hive_trial_receipt)")/.node.XXXXXX")
    hive_trial_record '.hostAgent=true'
    hive_trial_step 'Issue the host agent its one-time token' "$HIVE_TRIAL_OPS" magnus-agent issue-node-token "$node" "$HIVE_TRIAL_AGENTS" --token-output "$work/token" --yes
    hive_trial_step 'Install the Magnus host agent' "$HIVE_TRIAL_AGENTS" magnus-agent install --install-node --magnus-port 4000 --enrollment-token-file "$work/token" --yes
    rm -rf -- "$work"
  fi
  hive_trial_wait 300 "Ops to reach the host agent on port 4100 of $name. A firewall on this machine must let Docker networks reach that port" hive_trial_node_ready
  hive_trial_step 'Allow managed agents on this machine' "$HIVE_TRIAL_OPS" magnus-agent prepare-ardent "$node" "$HIVE_TRIAL_AGENTS" "$(hive_trial_get directory)/agents" --host control --yes
}

hive_trial_first_agent() {
  local node url model definition operation
  node=$(hive_trial_get nodeId) url=$(hive_trial_get modelUrl) model=$(hive_trial_get model)
  if ! hive_trial_package_ready; then
    printf '  Install Ardent, the agent runtime ... '
    hive_trial_magnus POST "/ardent/installations/$node/profiles/$HIVE_TRIAL_PROFILE/action" '{"action":"package-install"}' >/dev/null || hive_die 'Ardent could not be installed'
    hive_trial_wait 600 'the Ardent installation' hive_trial_package_ready
    printf 'done\n'
  fi
  [[ -n "$url" ]] || return 0
  [[ $(hive_trial_get agent) != ready ]] || return 0
  printf '  Create the agent %s ... ' "$HIVE_TRIAL_PROFILE"
  operation=$(hive_trial_get operationId)
  if [[ -z "$operation" ]]; then
    definition=$(jq -nc --arg node "$node" --arg profile "$HIVE_TRIAL_PROFILE" --arg url "$url" --arg model "$model" '
      {nodeId:$node,$profile,soul_md:"# Assistant\nYou help someone who is trying out Hive. Be brief and plain.",
       identity_md:"# First agent\nCreated by the Hive trial.",model:{base_url:$url,$model},skills:[],hivemem:true}')
    operation=$(hive_trial_magnus POST /ardent/agents "$definition" | jq -er .operationId) || hive_die 'Magnus refused to create the agent'
    hive_trial_record '.operationId=$operation' --arg operation "$operation"
  fi
  hive_trial_wait 900 'the first agent' hive_trial_agent_ready
  hive_trial_record '.agent="ready"'
  printf 'done\n'
}

hive_trial_model_ok() { # URL MODEL
  [[ "$1" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~-]+)*$ && "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,199}$ ]] ||
    hive_die 'Give the model server as an http or https address ending in /v1, and the exact model name'
  [[ ! "$1" =~ ^https?://(localhost|127\.) ]] || hive_die 'Give the model server an address other than localhost'
  curl -fsS --max-time 15 "$1/models" | jq -e --arg model "$2" 'any(.data[];.id==$model)' >/dev/null ||
    hive_die "$1 did not answer with a model named $2. Check the address and the name; a server that needs a key is not supported in the trial"
}

hive_trial_summary() {
  local directory
  directory=$(hive_trial_get directory)
  hive_trial_say 'The trial is ready. Both servers share this machine: they are not isolated from each other.'
  printf '\n  Ops console      https://%s\n  Agent console    https://%s\n' "$(hive_trial_get opsName)" "$(hive_trial_get agentName)"
  printf '  First sign-in    user admin, password in %s/ops/config/initial-credentials.env\n' "$directory"
  printf '\nAnyone your Tailscale policy lets reach this machine can open the sign-in page.\n'
  if [[ $(hive_trial_get agent) == ready ]]; then
    printf 'Next: open the Ops console, then Agents, %s, and send it a message.\n' "$HIVE_TRIAL_PROFILE"
  else
    printf 'Next: give the trial a model server to create the first agent:\n  ./hive.sh trial up --model-url URL --model NAME\n'
  fi
  printf 'When you are done: ./hive.sh trial remove\n'
}

hive_trial_up() { # CONFIRMED INTERACTIVE DIRECTORY MODEL_URL MODEL AUTH_KEY_FILE
  local confirmed=$1 interactive=$2 directory=$3 url=$4 model=$5 key=$6 receipt host address name
  receipt=$(hive_trial_receipt)
  [[ -z "$url$model" ]] || { [[ -n "$url" && -n "$model" ]] || hive_die 'Give --model-url and --model together'; url=${url%/}; hive_trial_model_ok "$url" "$model"; }
  if [[ -n "$key" ]]; then
    [[ -f "$key" && ! -L "$key" && -O "$key" ]] && (( (8#$(stat -c %a "$key") & 077)==0 )) || hive_die 'The auth key file must be a regular file only you can read'
  fi
  if [[ ! -e "$receipt" ]]; then
    hive_need tailscale
    host=$(tailscale status --json 2>/dev/null) && name=$(hive_trial_tailnet_name <<< "$host") ||
      hive_die 'The trial is reached through Tailscale. Sign this machine in with "sudo tailscale up", and turn on MagicDNS and HTTPS Certificates on the DNS page of the Tailscale admin console'
    address=$(tailscale ip -4 | head -1)
    [[ "$address" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+$ ]] || hive_die 'This machine has no Tailscale IPv4 address'
    hive_trial_check_machine "$address"
    cat <<INTRO
This sets up a Hive trial on this machine: an Ops server, an Agent server and a host agent.
  - For looking around only. Both servers share this machine and are not isolated.
  - It can never become a real installation. "trial remove" deletes everything it made.
  - It installs Node.js 24 from NodeSource if the machine has none, and that stays after removal.
  - Two names of your tailnet get certificates, and appear in public certificate logs:
    $name and a new one for the Agent console.
INTRO
    if [[ "$confirmed" != true ]]; then
      [[ "$interactive" == true && -t 0 ]] || hive_die 'Use --yes to run the trial without questions'
      hive_confirm 'Set up the trial?' || hive_die 'Cancelled'
      hive_prompt_valid directory 'Directory' "${directory:-/opt/hive-trial}" 'Enter a new absolute directory such as /opt/hive-trial.' hive_valid_directory
      if [[ -z "$url" ]]; then
        hive_prompt url 'Model server for a first agent, such as http://192.0.2.10:8080/v1 (blank to skip)' ''
        url=${url%/}
        if [[ -n "$url" ]]; then hive_prompt model 'Model name on that server' ''; hive_trial_model_ok "$url" "$model"; fi
      fi
    fi
    directory=${directory:-/opt/hive-trial}
    hive_valid_directory "$directory" && [[ "$directory" == /*/* ]] || hive_die 'Use a new absolute directory such as /opt/hive-trial'
    [[ ! -e "$directory" && ! -L "$directory" ]] || hive_die "$directory already exists"
    sudo install -d -m 0750 -o "$(id -u)" -g "$(id -g)" "$directory" || hive_die "Could not create $directory"
    install -d -m 700 "$(hive_trial_base)" "$(dirname -- "$receipt")"; install -d -m 750 "$directory/tls"
    jq -n --arg directory "$directory" --arg release "$HIVE_VERSION" --arg name "$name" --arg address "$address" \
      '{schema:1,$directory,$release,opsName:$name,opsAddress:$address}' > "$receipt"
  else
    jq -e --arg release "$HIVE_VERSION" '.schema==1 and .release==$release' "$receipt" >/dev/null ||
      hive_die "The trial on this machine uses release $(hive_trial_get release). Trials are not upgraded: run ./hive.sh trial remove first"
    [[ -z "$directory" || "$directory" == "$(hive_trial_get directory)" ]] || hive_die "The trial is already in $(hive_trial_get directory)"
    printf 'Continuing the trial in %s.\n' "$(hive_trial_get directory)"
  fi
  if [[ -n "$url" && -z $(hive_trial_get operationId) ]]; then hive_trial_record '.modelUrl=$url|.model=$model' --arg url "$url" --arg model "$model"; fi
  sudo -v || hive_die 'The trial needs sudo'

  hive_trial_say 'Names and certificates'
  hive_trial_node_up "$key"
  hive_trial_check_names
  hive_trial_certificates
  printf '  Ready: %s and %s\n' "$(hive_trial_get opsName)" "$(hive_trial_get agentName)"

  hive_trial_write_config ops; hive_trial_write_config agents
  if [[ $(hive_trial_get opsInstalled) != true ]]; then
    hive_trial_say 'Ops server'
    hive_trial_step 'Prepare' "$HIVE_TRIAL_OPS" init --yes
    hive_trial_step 'Install (downloads images, the longest step)' "$HIVE_TRIAL_OPS" install --yes
    hive_trial_record '.opsInstalled=true'
  fi
  if [[ $(hive_trial_get agentsInstalled) != true ]]; then
    hive_trial_say 'Agent server'
    hive_trial_sign_in; hive_trial_join; hive_trial_role
    printf '  Joined to Ops, and admin may use it\n'
    hive_trial_step 'Prepare' "$HIVE_TRIAL_AGENTS" init --yes
    hive_trial_step 'Install' "$HIVE_TRIAL_AGENTS" install --yes
    hive_trial_sign_in
    hive_trial_run "$HIVE_TRIAL_OPS" agent-servers reconcile --operator-token-file - <<< "$HIVE_TRIAL_TOKEN" >/dev/null || hive_die 'The Ops directory could not be reconciled'
    hive_trial_record '.agentsInstalled=true'
  fi
  unset HIVE_TRIAL_TOKEN
  if [[ $(hive_trial_get agent) != ready ]]; then
    hive_trial_say 'First agent'
    if [[ $(hive_trial_get hostReady) != true ]]; then hive_trial_host_agent; hive_trial_record '.hostReady=true'; fi
    hive_trial_first_agent
  fi
  hive_trial_summary
}

hive_trial_status() {
  local id
  printf 'Trial in %s, release %s\n' "$(hive_trial_get directory)" "$(hive_trial_get release)"
  for id in "$HIVE_TRIAL_OPS" "$HIVE_TRIAL_AGENTS"; do
    [[ -f $(hive_trial_config "$id") ]] || { printf '%s: not installed yet\n' "$id"; continue; }
    printf '\n%s\n' "$id"
    hive_trial_run "$id" status || printf 'Hive: the status of %s could not be read\n' "$id" >&2
  done
  if [[ $(hive_trial_get agent) == ready || $(hive_trial_get hostReady) == true ]]; then hive_trial_summary
  else printf '\nThe trial is not finished. Continue with ./hive.sh trial up\n'; fi
}

# Deletes what the receipt and the trial's own labels name, and nothing else. Containers stop
# first; the receipt goes last, so an interrupted removal can be repeated.
hive_trial_remove() { # CONFIRMED INTERACTIVE
  local confirmed=$1 interactive=$2 directory id file
  directory=$(hive_trial_get directory)
  hive_valid_directory "$directory" && [[ "$directory" == /*/* ]] || hive_die 'The trial receipt names no usable directory'
  printf 'This deletes the trial: both servers with all their data, the host agent and every agent it made\n(%s), the second Tailscale node, and %s.\n' "$([[ $(hive_trial_get hostAgent) == true ]] && printf 'account hive-agent' || printf 'none installed')" "$directory"
  if [[ "$confirmed" != true ]]; then
    [[ "$interactive" == true && -t 0 ]] || hive_die 'Use --yes to remove the trial without questions'
    hive_confirm 'Delete the trial?' || hive_die 'Cancelled; nothing was changed'
  fi
  sudo -v || hive_die 'Removing the trial needs sudo'
  if [[ $(hive_trial_get hostAgent) == true && -f $(hive_trial_config "$HIVE_TRIAL_AGENTS") ]]; then
    ( HIVE_CONFIG=$(hive_trial_config "$HIVE_TRIAL_AGENTS") HIVE_ID=$HIVE_TRIAL_AGENTS HIVE_AGENT_HOST=control HIVE_MAGNUS_AGENT_ROOT=/opt/magnus-agent
      hive_magnus_agent_remove_owned true ) || hive_die 'The host agent was not removed; see above. Repeat this command to continue'
    hive_trial_record 'del(.hostAgent)'
  fi
  for id in "$HIVE_TRIAL_AGENTS" "$HIVE_TRIAL_OPS"; do
    file=$(hive_trial_config "$id")
    [[ -f "$file" ]] || continue
    jq -e --arg id "$id" '.trial==true and .installation==$id' "$file" >/dev/null || hive_die "$file is not a trial configuration; nothing more was deleted"
    if [[ -e $(jq -r .hosts.control.directory "$file")/compose.json ]]; then
      HIVE_SETUP_LOCAL=no "$HIVE_ROOT/hive.sh" uninstall --purge --yes --config "$file" <<< "$id" || hive_die "$id was not removed; see above. Repeat this command to continue"
    else rm -rf -- "$(dirname -- "$file")"; fi
  done
  if docker container inspect "$HIVE_TRIAL_NODE" >/dev/null 2>&1; then
    hive_trial_docker_node logout >/dev/null 2>&1 || printf 'Hive: the second Tailscale node could not be signed out.\n' >&2
    docker rm -f "$HIVE_TRIAL_NODE" >/dev/null
  fi
  docker volume rm "$HIVE_TRIAL_NODE" >/dev/null 2>&1 || true
  docker network rm "$HIVE_TRIAL_EDGE" >/dev/null 2>&1 || true
  sudo rm -rf --one-file-system -- "$directory"
  rm -rf -- "$(dirname -- "$(hive_trial_receipt)")"
  printf 'The trial is removed. Docker, its downloaded images and Node.js stay.\nIf hive-trial-agents is still listed in the Tailscale admin console, delete it there.\n'
}

hive_trial() {
  local operation=${1:-} confirmed=false interactive=true directory='' url='' model='' key=''
  [[ $# == 0 ]] || shift
  while (($#)); do
    case $1 in
      --yes) confirmed=true; shift; continue;;
      --non-interactive) interactive=false; shift; continue;;
      --help|-h) hive_trial_usage; return;;
      --directory|--model-url|--model|--auth-key-file|--release)
        (($# >= 2)) && [[ -n $2 && $2 != --* ]] || hive_die "Missing value: $1";;
      *) hive_die "Unknown trial option: $1";;
    esac
    [[ "$operation" == up || "$1" == --release ]] || hive_die "$1 applies only to trial up"
    case $1 in --directory) directory=$2;; --model-url) url=$2;; --model) model=$2;; --auth-key-file) key=$2;; --release) HIVE_VERSION=$2;; esac
    shift 2
  done
  case "$operation" in up|status|remove) ;; --help|-h|'') hive_trial_usage; return;; *) hive_die 'Use: hive.sh trial up|status|remove';; esac
  hive_need jq; hive_need openssl; hive_need sha256sum
  umask 077
  if [[ "$operation" != up ]]; then
    [[ -f $(hive_trial_receipt) ]] || hive_die 'There is no trial on this machine'
    if [[ "$operation" == status ]]; then hive_trial_status; else hive_trial_remove "$confirmed" "$interactive"; fi
    return
  fi
  # sudo and secrets follow, so only the controller of a signed release goes on.
  HIVE_CONFIG=''
  [[ -n "${HIVE_VERSION:-}" ]] || HIVE_VERSION=$(hive_checkout_release)
  hive_release_check_withdrawn "$HIVE_VERSION"
  HIVE_MANIFEST="$HIVE_ROOT/releases/$HIVE_VERSION.json"
  hive_setup_release_verified && [[ -f "$HIVE_MANIFEST" ]] &&
    jq -e --arg digest "$(hive_controller_digest)" '.controllerSHA256==$digest and .kind=="ops"' "$HIVE_MANIFEST" >/dev/null ||
    hive_die 'The trial runs only from the checkout of a signed Hive release'
  hive_trial_up "$confirmed" "$interactive" "$directory" "$url" "$model" "$key"
}
