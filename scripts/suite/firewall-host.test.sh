#!/usr/bin/env bash
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
export HIVE_TEST_FIREWALL=$temporary
cat > "$temporary/docker" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$*" in
  'network ls --no-trunc --format {{.ID}} --filter label=com.docker.compose.project=example-control --filter label=com.docker.compose.network=default')
    printf '%064d\n' 1;;
  "network inspect $(printf '%064d' 1)")
    printf '[{"Driver":"bridge","EnableIPv6":true,"Labels":{"com.docker.compose.project":"example-control","com.docker.compose.network":"default"}}]\n';;
  *) exit 9;;
esac
EOF
cat > "$temporary/iptables" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$*" in
  '-w -t mangle -S POSTROUTING') cat "$HIVE_TEST_FIREWALL/postrouting";;
  '-w -t mangle -S FORWARD') cat "$HIVE_TEST_FIREWALL/forward";;
  '-w -S DOCKER-USER') cat "$HIVE_TEST_FIREWALL/legacy-user";;
  '-w -S HIVE-'*) [[ -f "$HIVE_TEST_FIREWALL/legacy-user" ]];;
  *) exit 9;;
esac
EOF
cat > "$temporary/iptables-restore" <<'EOF'
#!/usr/bin/env bash
set -eu
stage=apply
[[ "$*" != *--test ]] || stage=test
cat > "$HIVE_TEST_FIREWALL/$(basename "$0").$stage"
EOF
chmod +x "$temporary"/{docker,iptables,iptables-restore}
ln -s iptables "$temporary/ip6tables"
ln -s iptables-restore "$temporary/ip6tables-restore"
export PATH="$temporary:$PATH"
printf '%s\n' '-P POSTROUTING ACCEPT' > "$temporary/postrouting"
printf '%s\n' '-P FORWARD ACCEPT' > "$temporary/forward"
policy='{"action":"firewall-apply","installation":"example","host":"control","console":{"bindAddress":"0.0.0.0"},"firewallNodePort":4400,"firewall":{"console":["192.0.2.0/24","2001:db8::/64"],"nodeAgent":["198.51.100.12/32"]}}'
apply() { bash "$root/scripts/suite/firewall-host.sh" <<< "$1"; }
apply "$policy"
for tool in iptables-restore ip6tables-restore; do
  cmp "$temporary/$tool.test" "$temporary/$tool.apply"
  grep -Fxq '*mangle' "$temporary/$tool.apply"
  grep -Eq '^-I FORWARD 1 ! -i br-000000000000 -o br-000000000000 -j HIVE-[0-9a-f]{16}$' "$temporary/$tool.apply"
  grep -Fq -- '-m conntrack --ctdir REPLY --ctstate ESTABLISHED,RELATED -j RETURN' "$temporary/$tool.apply"
  grep -Eq '^-A HIVE-[0-9a-f]{16} -j DROP$' "$temporary/$tool.apply"
  if grep -q '^-F DOCKER-USER' "$temporary/$tool.apply"; then exit 1; fi
done
grep -Fq -- '--dport 8443 -s 192.0.2.0/24 -j RETURN' "$temporary/iptables-restore.apply"
grep -Fq -- '--dport 4400 -s 198.51.100.12/32 -j RETURN' "$temporary/iptables-restore.apply"
grep -Fq -- '--dport 8443 -s 2001:db8::/64 -j RETURN' "$temporary/ip6tables-restore.apply"
if grep -Fq -- '192.0.2.0/24' "$temporary/ip6tables-restore.apply"; then exit 1; fi
if grep -Fq -- '2001:db8::/64' "$temporary/iptables-restore.apply"; then exit 1; fi
chain=$(printf 'example-control' | sha256sum | cut -c1-16)
# Preserve the original tailnet browser address through Docker DNAT even when
# Tailscale marks forwarded packets for masquerading after the mangle FORWARD hook.
peer_policy=$(jq -c '.console.bindAddress="100.90.1.2" | .firewall.console=["100.64.0.0/10"]' <<< "$policy")
apply "$peer_policy"
rule=$(grep '^-A POSTROUTING ' "$temporary/iptables-restore.apply")
[[ $rule == "-A POSTROUTING -s 100.64.0.0/10 -o br-000000000000 -p tcp -m tcp --dport 8443 -m conntrack --ctstate DNAT --ctorigdst 100.64.0.0/10 --ctdir ORIGINAL -m mark --mark 0x40000/0xff0000 -m comment --comment HIVE-$chain-tailnet -j MARK --set-xmark 0x0/0x40000" ]]
! grep -q 'POSTROUTING' "$temporary/ip6tables-restore.apply"
printf '%s\n' "$rule" "${rule/$chain/ffffffffffffffff}" >> "$temporary/postrouting"
apply "$peer_policy"
grep -Fxq -- "-D ${rule#-A }" "$temporary/iptables-restore.apply"
! grep -q 'ffffffffffffffff' "$temporary/iptables-restore.apply"
apply "$(jq -c '.console.bindAddress="127.0.0.1"' <<< "$policy")"
grep -Fxq -- "-D ${rule#-A }" "$temporary/iptables-restore.apply"
! grep -q '^-A POSTROUTING' "$temporary/iptables-restore.apply"
printf '%s\n' "-A DOCKER-USER ! -i br-000000000000 -o br-000000000000 -j HIVE-$chain" \
  '-A DOCKER-USER -j RETURN' > "$temporary/legacy-user"
printf '%s\n' '-A FORWARD -j ACCEPT' > "$temporary/forward"
apply "$policy"
awk '/^\*mangle$/ { table="mangle" } /^\*filter$/ { table="filter" }
  /^COMMIT$/ && table=="mangle" { committed=1 }
  /^-D DOCKER-USER / && table=="filter" && committed { removed=1 }
  END { exit !removed }' "$temporary/iptables-restore.apply"
if grep -Fxq -- '-D DOCKER-USER -j RETURN' "$temporary/iptables-restore.apply"; then exit 1; fi
if apply "$(jq -c '.firewall.console=["192.0.2.0/24 -j ACCEPT"]' <<< "$policy")" > "$temporary/error" 2>&1; then exit 1; fi
grep -Fq 'Invalid installation firewall inputs' "$temporary/error"
printf '%s\n' 'Passed: firewall rules are scoped to one bridge and precede accepting filter-table rules.'
