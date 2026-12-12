#!/usr/bin/env bash
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
umask 077
mkdir -p "$work/config/agent-link/outbox" "$work/config/ingress"
printf '{"version":"4.0.9"}\n' > "$work/receipt.json"
printf 'EMBERPATH_IAM_BRIDGE=off\n' > "$work/config/emberpath.env"
printf 'HIVE_SKILLS_EXECUTOR_MODE=pull\n' > "$work/config/hiveskills.env"
openssl req -x509 -newkey ed25519 -nodes -days 30 -subj /CN=agents.example.com \
  -keyout "$work/key" -out "$work/config/ingress/console.crt" 2>/dev/null
cat > "$work/docker" <<'SH'
#!/usr/bin/env bash
[[ "$*" == *'agent-link doctor /state' && "$*" == *'target=/state,readonly'* ]] || exit 1
printf '%s\n' "$RESULT"
SH
# Docker receives only the image and protected state directory.
chmod 700 "$work/docker"
export PATH="$work:$PATH"
export RESULT='{"status":"active","serverId":"agents-one","linkProtocol":1,"opsRelease":"4.0.9"}'
check() {
  jq -nc --arg d "$work" '{directory:$d,kind:"agents",agentServerId:"agents-one",agentLink:{toolImage:("example.com/tool@sha256:"+("a"*64)),protocol:1},
    placements:{emberpath:{envFile:($d+"/config/emberpath.env")},hiveskills:{envFile:($d+"/config/hiveskills.env")}}}' |
    bash -c "$(cat "$root/scripts/suite/env-file-host.sh" "$root/scripts/suite/link-doctor-host.sh")" | jq -s 'map({key:.check,value:.status}) | from_entries'
}
check | jq -e '.link=="passed" and .outbox=="passed" and .certificate=="passed" and .release=="passed" and .EMBERPATH_IAM_BRIDGE=="passed" and .HIVE_SKILLS_EXECUTOR_MODE=="passed"' >/dev/null
touch "$work/config/agent-link/outbox/desired.json"
printf 'HIVE_SKILLS_EXECUTOR_MODE=push\n' > "$work/config/hiveskills.env"
rm "$work/config/ingress/console.crt"
RESULT='{"status":"pending"}'
check | jq -e '.link=="failed" and .outbox=="warning" and .certificate=="failed" and .HIVE_SKILLS_EXECUTOR_MODE=="failed"' >/dev/null
