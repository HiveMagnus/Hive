#!/usr/bin/env bash
# Only for an ephemeral Linux runner. Restarts Docker and writes real netfilter rules.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 && ${1:-} == --disposable-runner && $# == 2 ]] || {
  echo 'Run as root on an empty runner with --disposable-runner X.Y.Z' >&2
  exit 2
}
[[ "$2" =~ ^4\.[0-9]+\.[0-9]+$ && -z $(docker ps -aq) ]] || { echo 'Expected Hive 4 and an empty Docker daemon' >&2; exit 1; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$root/scripts/suite/firewall-host.sh"
manifest=$root/releases/$2.json
openssl pkeyutl -verify -pubin -inkey "$root/trust/publisher.pub" -rawin -in "$manifest" -sigfile "$manifest.sig"
image=$(jq -er '.components.ingress.image' "$manifest")
id="filter-$(openssl rand -hex 5)"
project=$id-control
key=$(printf '%s' "$project" | sha256sum | cut -c1-16)
chain=HIVE-$key
service=hive-ingress-firewall-$key.service
work=$(mktemp -d)
compose=$work/compose.json
jq -n --arg name "$project" --arg image "$image" '{name:$name,networks:{default:{enable_ipv6:true}},
  services:{ingress:{$image,entrypoint:["/bin/sh","-c","exec sleep 1800"],restart:"no"}}}' > "$compose"
policy=$(jq -nc --arg id "$id" '{installation:$id,host:"control",action:"firewall-apply",console:{bindAddress:"0.0.0.0"},
  firewall:{console:["192.0.2.0/24","2001:db8::/64"],nodeAgent:[]}}')
cleanup() {
  set +e
  systemctl disable --now "$service" >/dev/null 2>&1
  rm -f "/etc/systemd/system/$service" "/etc/hive/firewall/$key.sh" "/etc/hive/firewall/$key.json"
  systemctl daemon-reload
  for tool in iptables ip6tables; do
    for table in mangle filter; do
      "$tool" -w -t "$table" -D FORWARD -m comment --comment "$id" -j RETURN 2>/dev/null
    done
    "$tool" -w -t mangle -S | awk -v name="$chain" '$1=="-A" && ($2=="FORWARD" || $2=="POSTROUTING") && index($0,name){sub(/^-A/,"-D");print}' |
      while read -r line; do read -ra args <<< "$line"; "$tool" -w -t mangle "${args[@]}"; done
    "$tool" -w -t mangle -F "$chain" 2>/dev/null
    "$tool" -w -t mangle -X "$chain" 2>/dev/null
  done
  docker compose -f "$compose" down >/dev/null
  rm -rf -- "$work"
}
trap cleanup EXIT
docker compose -f "$compose" up -d
for tool in iptables ip6tables; do
  for table in filter mangle; do
    "$tool" -w -t "$table" -I FORWARD 1 -m comment --comment "$id" -j RETURN
  done
done
verify() {
  hive_host_firewall <<< "$(jq -c '.action="firewall-check"' <<< "$policy")"
  for tool in iptables ip6tables; do
    # mangle/FORWARD precedes Docker's filter/FORWARD hook. Check our jump
    # is also ahead of the pre-existing early return in the mangle table.
    "$tool" -w -t mangle -S FORWARD | awk -v chain="$chain" '/^-A / {if (++n==1 && $NF!=chain) exit 1; if ($NF==chain) count++} END{if (count!=1) exit 1}'
    "$tool" -w -t mangle -C FORWARD -m comment --comment "$id" -j RETURN
    "$tool" -w -t filter -C FORWARD -m comment --comment "$id" -j RETURN
  done
  iptables -w -t filter -S FORWARD | grep -q 'DOCKER'
  [[ -n $(docker compose -f "$compose" ps --status running -q ingress) ]]
}
hive_host_firewall <<< "$policy"
hive_firewall_install_boot "$policy" "$compose"
verify
systemctl restart docker
for attempt in {1..45}; do systemctl is-active --quiet "$service" && break; sleep 2; done
systemctl is-active --quiet "$service"
hive_firewall_check_boot "$policy"
verify
printf 'Passed: IPv4 and IPv6 ingress precede existing returns and Docker filtering after restart.\n'
