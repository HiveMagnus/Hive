#!/usr/bin/env bash
# Configure one throwaway Actions VM per scenario. Never run on a deployment host.
set -Eeuo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && -z $(docker ps -aq) ]] || exit 2
address=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')
[[ "$address" =~ ^172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+$ ]] || exit 2
# Use the same private DNS answers from browsers, services and paired projects.
echo "$address ops.example.com agents.example.com second.example.com third.example.com" | sudo tee -a /etc/hosts
sudo mkdir -p /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNSStubListenerExtra=%s\nReadEtcHosts=yes\n' "$address" |
  sudo tee /etc/systemd/resolved.conf.d/hive.conf >/dev/null
sudo systemctl restart systemd-resolved
sudo mkdir -p /etc/docker
if sudo test -f /etc/docker/daemon.json; then sudo cat /etc/docker/daemon.json; else echo '{}'; fi |
  jq --arg address "$address" '.dns=[$address]' > "$RUNNER_TEMP/hive-daemon.json"
sudo install -m 644 "$RUNNER_TEMP/hive-daemon.json" /etc/docker/daemon.json
sudo systemctl restart docker

operator=$(getent passwd 1000 | cut -d: -f1 || true)
if [[ -z "$operator" ]]; then sudo groupadd -g 1000 hive-operator 2>/dev/null || true; sudo useradd -m -u 1000 -g 1000 -s /bin/bash hive-operator; operator=hive-operator; fi
sudo usermod -aG docker "$operator"
# sudo -v checks every rule for the account; !authenticate covers rules of its groups too.
printf 'Defaults:%s !authenticate\n%s ALL=(ALL) NOPASSWD:ALL\n' "$operator" "$operator" | sudo tee /etc/sudoers.d/hive-round-trip >/dev/null
sudo chmod 0440 /etc/sudoers.d/hive-round-trip
sudo -u "$operator" sudo -n -v
echo "Operator account: $operator ($(id "$operator"))"
sudo install -d -o 1000 -g 1000 -m 0750 /srv/hive-round-trip
sudo cp -a "$GITHUB_WORKSPACE" /srv/hive-round-trip/source
sudo chown -R 1000:1000 /srv/hive-round-trip/source
echo "OPERATOR=$operator" >> "$GITHUB_ENV"
echo "HIVE_SPLIT_ADDRESS=$address" >> "$GITHUB_ENV"
