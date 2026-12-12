#!/usr/bin/env bash
# Apply or verify the installation's ingress filter on its Docker default bridge.
# The controller supplies its port/source policy. Docker supplies the bridge name.
hive_host_firewall() (
set -Eeuo pipefail
umask 077

firewall_die() { printf 'Hive firewall: %s\n' "$*" >&2; exit 1; }
read -r input
jq -e '
  def id: type=="string" and test("^[a-z][a-z0-9-]{0,47}$");
  (.installation|id) and (.host|id) and
  (.console.bindAddress|type=="string" and test("^[0-9a-fA-F:.]+$")) and
  (.firewallNodePort|.==null or (type=="number" and floor==. and .>=1 and .<=65535 and .!=8443)) and
  (.firewall|type=="object" and keys==["console","nodeAgent"] and all(.[];type=="array" and length<=272 and
    all(.[];type=="string" and length<=49 and test("^[0-9a-fA-F:.]+/[0-9]{1,3}$"))))
' <<< "$input" >/dev/null || firewall_die 'Invalid installation firewall inputs'

action=$(jq -er .action <<< "$input")
[[ "$action" == firewall-apply || "$action" == firewall-check ]] || firewall_die 'Unknown firewall action'
project=$(jq -r '.installation+"-"+.host' <<< "$input")
network_id=$(docker network ls --no-trunc --format '{{.ID}}' \
  --filter "label=com.docker.compose.project=$project" --filter 'label=com.docker.compose.network=default')
[[ "$network_id" =~ ^[0-9a-f]{64}$ ]] || firewall_die 'Expected one Compose default network for this installation'
network=$(docker network inspect "$network_id")
jq -e --arg project "$project" '.[0] | .Driver=="bridge" and
    .Labels["com.docker.compose.project"]==$project and .Labels["com.docker.compose.network"]=="default"' \
  <<< "$network" >/dev/null || firewall_die 'The installation default network is not a Compose Docker bridge'
bridge=$(jq -r --arg fallback "br-${network_id:0:12}" '.[0].Options["com.docker.network.bridge.name"] // $fallback' <<< "$network")
[[ "$bridge" =~ ^br-[0-9a-f]{12}$ ]] || firewall_die 'The installation Docker bridge name is unsupported'
chain="HIVE-$(printf '%s' "$project" | sha256sum | cut -c1-16)"
node_port=$(jq -r '.firewallNodePort // empty' <<< "$input")
rule_dir=$(mktemp -d)
trap 'rm -rf -- "$rule_dir"' EXIT

write_rules() {
  local family=$1 cidr class port
  printf '%s\n' '-m conntrack --ctdir REPLY --ctstate ESTABLISHED,RELATED -j RETURN'
  for class in console nodeAgent; do
    if [[ "$class" == console ]]; then port=8443; else port=$node_port; fi
    [[ -n "$port" ]] || continue
    while IFS= read -r cidr; do
      printf '%s\n' "-p tcp --dport $port -s $cidr -j RETURN"
    done < <(jq -r --arg class "$class" --arg family "$family" '
      .firewall[$class]|unique[]|select(contains(":")==($family=="ipv6"))
    ' <<< "$input")
  done
  printf '%s\n' '-j DROP'
}

# Tailscale marks forwarded IPv4 packets in filter/FORWARD for later source NAT.
# Keep the browser address that passed our source policy. Only clear that mark
# for tailnet-to-tailnet Docker DNAT to this installation's HTTPS listener.
# mangle/POSTROUTING runs after forwarding and before source NAT, independently
# of the order in which Docker and tailscaled create their NAT chains.
tailnet_rule=''
bind=$(jq -r '.console.bindAddress' <<< "$input")
if [[ "$bind" == 0.0.0.0 || "$bind" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
  tailnet_rule="-A POSTROUTING -s 100.64.0.0/10 -o $bridge -p tcp -m tcp --dport 8443"
  tailnet_rule+=" -m conntrack --ctstate DNAT --ctorigdst 100.64.0.0/10 --ctdir ORIGINAL"
  tailnet_rule+=" -m mark --mark 0x40000/0xff0000 -m comment --comment $chain-tailnet -j MARK --set-xmark 0x0/0x40000"
fi
iptables -w -t mangle -S POSTROUTING > "$rule_dir/postrouting" || firewall_die 'Cannot read IPv4 postrouting policy'
while IFS= read -r rule; do
  if [[ "$rule" == "-A POSTROUTING "*" --comment $chain-tailnet -j MARK "* ]]; then
    printf '%s\n' "$rule"
  fi
done < "$rule_dir/postrouting" > "$rule_dir/owned"
if [[ "$action" == firewall-check && $(cat "$rule_dir/owned") != "$tailnet_rule" ]]; then
  firewall_die 'Tailnet console source preservation differs from its policy'
fi

prepare_rules() {
  local firewall=$1 family=$2 previous rule
  # The mangle table sees the routed Docker bridge after DNAT and before filter-table rules.
  # Overlay network services may insert an accepting jump before DOCKER-USER in the filter table.
  "$firewall" -w -t mangle -S FORWARD > "$rule_dir/forward.$family" ||
    firewall_die "$family pre-filter forwarding rules are unavailable"
  write_rules "$family" > "$rule_dir/rules.$family"
  {
    printf '*mangle\n:%s - [0:0]\n-F %s\n' "$chain" "$chain"
    while IFS= read -r previous; do
      [[ "$previous" == '-A FORWARD '*" -j $chain" ]] || continue
      printf '%s\n' "-D ${previous#-A }"
    done < "$rule_dir/forward.$family"
    printf '%s\n' "-I FORWARD 1 ! -i $bridge -o $bridge -j $chain"
    while IFS= read -r rule; do printf '%s\n' "-A $chain $rule"; done < "$rule_dir/rules.$family"
    if [[ "$family" == ipv4 ]]; then
      while IFS= read -r previous; do printf '%s\n' "-D ${previous#-A }"; done < "$rule_dir/owned"
      if [[ -n "$tailnet_rule" ]]; then printf '%s\n' "$tailnet_rule"; fi
    fi
    printf 'COMMIT\n'
    # The earlier gate is active before dropping the retired filter-table rules.
    if "$firewall" -w -S "$chain" >/dev/null 2>&1; then
      printf '*filter\n'
      while IFS= read -r previous; do
        [[ "$previous" == '-A DOCKER-USER '*" -j $chain" ]] || continue
        printf '%s\n' "-D ${previous#-A }"
      done < <("$firewall" -w -S DOCKER-USER)
      printf '%s\n' "-F $chain" "-X $chain" 'COMMIT'
    fi
  } > "$rule_dir/restore.$family"
}

check_rules() {
  local firewall=$1 family=$2 current line
  local -a option_words
  current=$("$firewall" -w -t mangle -S "$chain") || firewall_die "$family installation chain is missing"
  [[ $(grep -c "^-A $chain " <<< "$current") == "$(wc -l < "$rule_dir/rules.$family")" &&
     $(tail -n1 <<< "$current") == "-A $chain -j DROP" ]] || firewall_die "$family installation chain differs from its policy"
  while IFS= read -r line; do
    read -r -a option_words <<< "$line"
    "$firewall" -w -t mangle -C "$chain" "${option_words[@]}" ||
      firewall_die "$family installation chain differs from its policy"
  done < "$rule_dir/rules.$family"
  # Earlier Hive filters for other output bridges do not affect this bridge. Require the jump to
  # precede unmanaged rules, in particular an unconditional ACCEPT or RETURN.
  while IFS= read -r line; do
    [[ "$line" == '-A FORWARD '* ]] || continue
    [[ "$line" == "-A FORWARD ! -i $bridge -o $bridge -j $chain" ]] && return 0
    [[ "$line" =~ ^-A\ FORWARD\ !\ -i\ (br-[0-9a-f]{12})\ -o\ (br-[0-9a-f]{12})\ -j\ HIVE-[0-9a-f]{16}$ &&
       "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" && "${BASH_REMATCH[2]}" != "$bridge" ]] || break
  done < "$rule_dir/forward.$family"
  firewall_die "$family installation filter is missing or follows an unmanaged pre-filter forwarding rule"
}

families=(ipv4)
if jq -e '.[0].EnableIPv6==true' <<< "$network" >/dev/null; then
  families+=(ipv6)
elif jq -e '.console.bindAddress|contains(":")' <<< "$input" >/dev/null; then
  firewall_die 'An IPv6 console binding requires an IPv6 Docker bridge'
fi
for family in "${families[@]}"; do
  firewall=iptables; [[ "$family" != ipv6 ]] || firewall=ip6tables
  prepare_rules "$firewall" "$family"
  if [[ "$action" == firewall-apply ]]; then
    "$firewall-restore" -w --noflush --test < "$rule_dir/restore.$family" ||
      firewall_die "$family policy could not be validated"
  else
    check_rules "$firewall" "$family"
  fi
done
if [[ "$action" == firewall-apply ]]; then
  for family in "${families[@]}"; do
    firewall=iptables; [[ "$family" != ipv6 ]] || firewall=ip6tables
    "$firewall-restore" -w --noflush < "$rule_dir/restore.$family" ||
      firewall_die "$family policy could not be applied"
  done
fi
)

hive_firewall_install_boot() (
  set -Eeuo pipefail
  umask 077
  local configuration=$1 candidate=$2 key base unit container existing
  key=$(jq -jr '.installation+"-"+.host' <<< "$configuration" | sha256sum | cut -c1-16)
  base=/etc/hive/firewall
  unit="hive-ingress-firewall-$key.service"
  [[ ! -L /etc/hive && ! -L "$base" ]] || return 1
  install -d -m 700 "$base"
  [[ $(stat -c '%u:%a' "$base") == '0:700' ]] || return 1
  local path
  for path in "$base/$key.json" "$base/$key.sh" "/etc/systemd/system/$unit"; do [[ ! -L "$path" ]] || return 1; done
  if [[ -f "$base/$key.json" ]]; then
    existing=$(jq -r '.installation+"-"+.host' "$base/$key.json")
    [[ "$existing" == "$(jq -r '.installation+"-"+.host' <<< "$configuration")" ]] || return 1
  elif [[ -e "/etc/systemd/system/$unit" ]]; then
    return 1
  fi
  container=$(docker compose -f "$candidate" ps -q ingress)
  [[ "$container" =~ ^[a-f0-9]{64}$ ]] || return 1
  local temp
  temp=$(mktemp -d "$base/.$key.XXXXXX")
  trap 'rm -rf -- "$temp"' EXIT
  jq -c --arg container "$container" '
    {action:"firewall-apply",installation,host,console:{bindAddress:.console.bindAddress},firewall,firewallNodePort,container:$container}
  ' <<< "$configuration" > "$temp/policy.json"
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
    declare -f hive_host_firewall
    cat <<'BOOT'
policy=$1
container=$(jq -er '.container | select(test("^[a-f0-9]{64}$"))' "$policy")
project=$(jq -er '.installation+"-"+.host' "$policy")
docker inspect "$container" | jq -e --arg project "$project" '
  .[0] | .Config.Labels["com.docker.compose.project"]==$project and
    .Config.Labels["com.docker.compose.service"]=="ingress" and .HostConfig.RestartPolicy.Name=="no"
' >/dev/null
hive_host_firewall < "$policy"
docker start "$container"
BOOT
  } > "$temp/boot.sh"
  cat > "$temp/boot.service" <<UNIT
[Unit]
Description=Hive ingress with firewall protection
Requires=docker.service
After=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $base/$key.sh $base/$key.json

[Install]
WantedBy=docker.service
UNIT
  install -m 600 "$temp/policy.json" "$base/$key.json"
  install -m 700 "$temp/boot.sh" "$base/$key.sh"
  install -m 644 "$temp/boot.service" "/etc/systemd/system/$unit"
  systemctl daemon-reload
  systemctl enable "$unit"
)

hive_firewall_check_boot() (
  set -Eeuo pipefail
  local configuration=$1 key saved
  key=$(jq -jr '.installation+"-"+.host' <<< "$configuration" | sha256sum | cut -c1-16)
  saved="/etc/hive/firewall/$key.json"
  [[ -f "$saved" && ! -L "$saved" && $(stat -c '%u:%a' "$saved") == '0:600' ]] || return 1
  jq -e --slurpfile saved "$saved" '
    def policy: {installation,host,console:{bindAddress:.console.bindAddress},firewall,firewallNodePort};
    policy==($saved[0]|policy)
  ' <<< "$configuration" >/dev/null
  systemctl is-enabled --quiet "hive-ingress-firewall-$key.service"
)

# An Agent host can flush a retained snapshot with only its pinned link tool. The timer runs as
# the same account that owns the link key and takes the manual synchronization lock.
hive_agent_registry_timer() (
  set -Eeuo pipefail
  umask 077
  local configuration=$1 manifest=$2 base=/etc/hive/agent-registry key state prefix image uid gid temp file
  key=$(jq -jr '.installation+"-"+.host' <<< "$configuration" | sha256sum | cut -c1-16)
  state=$(jq -er '.directory|select(test("^/[A-Za-z0-9_./-]+$") and (split("/")|index("..")==null))' <<< "$configuration")/config/agent-link
  image=$(jq -er '.link.toolImage|select(test("^[a-zA-Z0-9./:_-]+@sha256:[a-f0-9]{64}$"))' "$manifest")
  [[ -d "$state" && ! -L "$state" && "$state" == "$(realpath -m -- "$state")" ]] || return 1
  [[ $(stat -c %a "$state") == 700 && ! -L /etc/hive && ! -L "$base" ]] || return 1
  uid=$(stat -c %u "$state"); gid=$(stat -c %g "$state")
  prefix="hive-agent-registry-$key"
  install -d -m 755 "$base"
  [[ $(stat -c '%u:%a' "$base") == '0:755' ]] || return 1
  for file in "$base/$key.sh" "/etc/systemd/system/$prefix.service" "/etc/systemd/system/$prefix.timer"; do
    [[ ! -L "$file" ]] || return 1
  done
  if [[ ! -f "$base/$key.sh" ]]; then
    [[ ! -e "/etc/systemd/system/$prefix.service" && ! -e "/etc/systemd/system/$prefix.timer" ]] || return 1
  fi
  temp=$(mktemp -d "$base/.$key.XXXXXX")
  trap 'rm -rf -- "$temp"' EXIT
  cat > "$temp/run.sh" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
state=$1 image=$2
[[ -d "$state" && ! -L "$state" && ! -L "$state/.registry.lock" ]] || exit 1
[[ ! -f "$state/left.json" ]] || exit 0
exec flock -xn -E 0 "$state/.registry.lock" docker run --rm --pull=never --network host --cap-drop ALL \
  --security-opt no-new-privileges:true --read-only --user "$(id -u):$(id -g)" \
  --mount "type=bind,source=$state,target=/state" --entrypoint node "$image" /app/dist/cli.js agent-link flush /state
SH
  cat > "$temp/flush.service" <<UNIT
[Unit]
Description=Hive Agent Registry outbox delivery
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
User=$uid
Group=$gid
NoNewPrivileges=true
TimeoutStartSec=90
ExecStart=/bin/bash $base/$key.sh $state $image
UNIT
  cat > "$temp/flush.timer" <<UNIT
[Unit]
Description=Retry pending Hive Agent Registry updates

[Timer]
OnActiveSec=1min
OnUnitInactiveSec=1min

[Install]
WantedBy=timers.target
UNIT
  install -m 755 "$temp/run.sh" "$base/$key.sh"
  install -m 644 "$temp/flush.service" "/etc/systemd/system/$prefix.service"
  install -m 644 "$temp/flush.timer" "/etc/systemd/system/$prefix.timer"
  systemctl daemon-reload
  systemctl enable --now "$prefix.timer"
)

hive_firewall_remove() (
  set -Eeuo pipefail
  local configuration=$1 project key base unit firewall table parent rule current
  project=$(jq -r '.installation+"-"+.host' <<< "$configuration")
  key=$(printf '%s' "$project" | sha256sum | cut -c1-16)
  base=/etc/hive/firewall
  unit="hive-ingress-firewall-$key.service"
  [[ -e "$base/$key.json" || -e "/etc/systemd/system/$unit" ]] || return 0
  [[ -f "$base/$key.json" && ! -L "$base/$key.json" ]] || return 1
  [[ $(jq -r '.installation+"-"+.host' "$base/$key.json") == "$project" ]] || return 1
  if [[ -f "/etc/systemd/system/$unit" ]]; then systemctl disable --now "$unit"; fi
  if [[ -f "/etc/hive/agent-registry/$key.sh" && ! -L "/etc/hive/agent-registry/$key.sh" ]]; then
    local prefix="hive-agent-registry-$key"
    if [[ -f "/etc/systemd/system/$prefix.timer" ]]; then systemctl disable --now "$prefix.timer"; fi
    if [[ -f "/etc/systemd/system/$prefix.service" ]]; then systemctl stop "$prefix.service"; fi
    rm -f -- "/etc/systemd/system/$prefix.timer" "/etc/systemd/system/$prefix.service" "/etc/hive/agent-registry/$key.sh"
  fi
  for firewall in iptables ip6tables; do
    for table in filter mangle; do
      if ! "$firewall" -w -t "$table" -S "HIVE-$key" >/dev/null 2>&1; then continue; fi
      parent=DOCKER-USER
      [[ "$table" != mangle ]] || parent=FORWARD
      current=$("$firewall" -w -t "$table" -S "$parent")
      {
        printf '*%s\n' "$table"
        while IFS= read -r rule; do
          if [[ "$rule" == "-A $parent "*" -j HIVE-$key" ]]; then printf '%s\n' "-D ${rule#-A }"; fi
        done <<< "$current"
        if [[ "$firewall" == iptables && "$table" == mangle ]]; then
          local postrouting
          postrouting=$(iptables -w -t mangle -S POSTROUTING) || exit 1
          while IFS= read -r rule; do
            if [[ "$rule" == "-A POSTROUTING "*" --comment HIVE-$key-tailnet -j MARK "* ]]; then
              printf '%s\n' "-D ${rule#-A }"
            fi
          done <<< "$postrouting"
        fi
        printf '%s\n' "-F HIVE-$key" "-X HIVE-$key" 'COMMIT'
      } | "$firewall-restore" -w --noflush
    done
  done
  rm -f -- "/etc/systemd/system/$unit" "$base/$key.sh" "$base/$key.json"
  systemctl daemon-reload
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then hive_host_firewall; fi
