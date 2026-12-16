#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
directory="$temporary/owned"
mkdir -p "$directory/agents/synthetic-agent" "$temporary/bin"
jq --arg base "$directory" '.installation="status-proof" | .hosts.control.directory=$base | .agents=[{id:"synthetic-agent",host:"control",runtime:"magnus",version:"2.0.0",profileDirectory:($base+"/profile"),environmentFile:($base+"/profile.env"),service:"none",authorized:true}] | .console.runtimeFile=($base+"/config/runtime.json") | .components["hive-registry"]+={envFile:($base+"/config/hive-registry.env"),configDirectory:($base+"/config/hive-registry")}' "$ROOT/examples/installation.json" > "$temporary/config.json"
printf '{"installation":"status-proof","host":"control","uuid":"synthetic-installation"}' > "$directory/installation.json"
printf '{"installed":true,"accepted":false,"operatorAuthorized":true,"preflightPassed":true,"runtime":"magnus","version":"2.0.0","privateExtra":"must-not-be-returned"}' > "$directory/agents/synthetic-agent/receipt.json"
printf '#!/usr/bin/env bash\ntouch %q\nprintf '\''[{"Service":"example","State":"running","Health":"healthy"}]\\n'\''\n' "$temporary/called" > "$temporary/bin/docker"
chmod 700 "$temporary/bin/docker"
PATH="$temporary/bin:$PATH" "$ROOT/hive.sh" status --config "$temporary/config.json" > "$temporary/status.json"
jq -e '.schema==1 and .host=="control" and .containers[0].Health=="healthy" and .nativeAgents[0].installed==true and .nativeAgents[0].accepted==false and (.nativeAgents[0]|has("privateExtra")|not)' "$temporary/status.json" >/dev/null
# A CLI override must not hide drift from a saved installation. Use systemd's
# serialized ExecStart shape, including a retired Agent and an unknown binding.
(
  export PATH="$temporary/bin:$PATH"
  export CURRENT_KEY OLD_KEY CURRENT_ROOT="$directory"
  CURRENT_KEY=$(printf %s status-proof-control | sha256sum | cut -c1-16)
  OLD_KEY=$(printf %s previous-control | sha256sum | cut -c1-16)
  cat > "$temporary/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
set -eu
case "$1" in
  list-unit-files)
    [[ -z "${NO_SYSTEMD:-}" ]] || exit 1
    if [[ -n "${NO_HIVE_TIMERS:-}" ]]; then
      [[ "$*" != *hive-* ]] || exit 1
      echo 'unrelated.timer enabled enabled'
      exit 0
    fi
    echo "hive-agent-registry-$CURRENT_KEY.timer enabled enabled"
    echo "hive-agent-registry-$OLD_KEY.timer enabled enabled"
    echo "hive-agent-registry-1111111111111111.timer disabled enabled"
    echo "hive-console-certificate.timer enabled enabled"
    echo "private-unrelated.timer enabled enabled";;
  show)
    case "$3" in
      --property=Unit) echo "${2%.timer}.service";;
      --property=ActiveState) [[ $2 != *11111111* ]] && echo active || echo inactive;;
      --property=ExecStart)
        case "$2" in
          hive-console-certificate.service)
            echo "{ path=/bin/bash ; argv[]=/opt/app/scripts/console-certificate.sh renew --config /home/example/.config/hive/retired/installation.json --hive /opt/app --owner example ; }";;
          *"$CURRENT_KEY"*) echo "{ argv[]=/bin/bash /etc/hive/agent-registry/$CURRENT_KEY.sh $CURRENT_ROOT/config/agent-link image ; }";;
          *"$OLD_KEY"*) echo "{ argv[]=/bin/bash /etc/hive/agent-registry/$OLD_KEY.sh /opt/previous/config/agent-link image ; }";;
          *) echo "{ argv[]=must-not-be-reported ; }";;
        esac;;
      *) exit 2;;
    esac;;
  *) exit 3;;
esac
SYSTEMCTL
  chmod 700 "$temporary/bin/systemctl"
  receipt="$directory/receipt.json"
  printf '{"installation":"status-proof","host":"control","version":"4.0.9-rc.1.abc","extra":"must-not-be-reported"}\n' > "$receipt"
  "$ROOT/hive.sh" status --json --config "$temporary/config.json" --release 4.0.9 > "$temporary/inventory.json"
  jq -e '.hosts[0].installationState |
    .configured=="0.1.0" and .installed=="4.0.9-rc.1.abc" and .drift==true and
    (.timers|length)==4 and .timers[0].owner=="status-proof" and .timers[0].binding=="current" and
    .timers[1].owner=="previous" and .timers[1].binding=="other" and
    .timers[2].binding=="unknown" and .timers[2].enabled=="disabled" and
    .timers[3].owner=="retired" and .timers[3].active=="active"' "$temporary/inventory.json" >/dev/null
  ! grep -Eq 'private-unrelated|must-not-be-reported|/home/example|/opt/previous|argv' "$temporary/inventory.json" || exit 1
  "$ROOT/hive.sh" status --config "$temporary/config.json" >/dev/null 2>"$temporary/warnings"
  grep -Fq 'Configured release 0.1.0 differs from installed receipt 4.0.9-rc.1.abc' "$temporary/warnings"
  grep -Fq 'bound to retired' "$temporary/warnings"
  grep -Fq 'bound to previous' "$temporary/warnings"
  ! grep -Eq "1111111111111111|$CURRENT_KEY" "$temporary/warnings" || exit 1
  printf '{"installation":"other","host":"control","version":"4.0.1"}\n' > "$receipt"
  NO_SYSTEMD=1 "$ROOT/hive.sh" status --config "$temporary/config.json" |
    jq -e '.installationState|.installed==null and .drift==null and .timers==null' >/dev/null
  printf '{"installation":"status-proof","host":"control","version":"0.1.0"}\n' > "$receipt"
  NO_HIVE_TIMERS=1 "$ROOT/hive.sh" status --config "$temporary/config.json" |
    jq -e '.installationState|.drift==false and .timers==[]' >/dev/null
  jq '.release="must-not-be-reported"' "$temporary/config.json" > "$temporary/invalid-release.json"
  NO_HIVE_TIMERS=1 "$ROOT/hive.sh" status --config "$temporary/invalid-release.json" --release 0.1.0 |
    jq -e '.installationState|.configured==null and .installed=="0.1.0" and .drift==null' >/dev/null
  rm "$receipt"
)
jq --arg base "$directory" '.agents=["active","inactive","failed","unavailable","missing","transition"]|.agents |= map({id:("service-"+.),host:"control",runtime:"magnus",version:"2.0.0",profileDirectory:($base+"/profile"),environmentFile:($base+"/profile.env"),service:"user",authorized:true})' "$temporary/config.json" > "$temporary/user-services.json"
for state in active inactive failed unavailable missing transition; do
  mkdir -p "$directory/agents/service-$state"
  printf '{"installed":true,"accepted":true,"acceptedAt":"2026-01-01T00:00:00Z","operatorAuthorized":true,"privateExtra":"must-not-be-returned"}' > "$directory/agents/service-$state/receipt.json"
done
cat > "$temporary/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 5 && $1 == --user && $2 == show && $4 == --property=LoadState && $5 == --property=ActiveState ]] || exit 90
case "$3" in
  *-service-active.service) printf 'LoadState=loaded\nActiveState=active\n';;
  *-service-inactive.service) printf 'LoadState=loaded\nActiveState=inactive\n';;
  *-service-failed.service) printf 'LoadState=loaded\nActiveState=failed\n';;
  *-service-unavailable.service) exit 1;;
  *-service-missing.service) printf 'LoadState=not-found\nActiveState=inactive\n';;
  *-service-transition.service) printf 'LoadState=loaded\nActiveState=activating\n';;
  *) exit 91;;
esac
SYSTEMCTL
chmod 700 "$temporary/bin/systemctl"
PATH="$temporary/bin:$PATH" "$ROOT/hive.sh" status --config "$temporary/user-services.json" > "$temporary/user-status.json"
jq -e '[.nativeAgents[].serviceState]==["active","inactive","failed","unavailable","unavailable","unavailable"] and all(.nativeAgents[]; .accepted==true and .acceptedAt=="2026-01-01T00:00:00Z" and (has("privateExtra")|not))' "$temporary/user-status.json" >/dev/null
jq -e '.nativeAgents[0].serviceState=="manual"' "$temporary/status.json" >/dev/null
# Relaxed limits are reported from the active Compose definition, never from a candidate.
jq -e '.authLimits=={relaxed:false,products:[]}' "$temporary/status.json" >/dev/null
printf '{"services":{"oathweave":{"environment":{"RELAX_AUTH_LIMITS":"true"}},"chattermost":{"environment":{"RELAX_AUTH_LIMITS":"true"}},"emberpath":{"environment":{}},"oathweave-redis":{}}}' > "$directory/compose.json"
printf '{"services":{"cindertrace":{"environment":{"RELAX_AUTH_LIMITS":"true"}}}}' > "$directory/candidate.synthetic.json"
PATH="$temporary/bin:$PATH" "$ROOT/hive.sh" status --config "$temporary/config.json" > "$temporary/relaxed-status.json"
jq -e '.authLimits=={relaxed:true,products:["chattermost","oathweave"]}' "$temporary/relaxed-status.json" >/dev/null
printf '{"services":{"oathweave":{"environment":{"RELAX_AUTH_LIMITS":"false"}}}}' > "$directory/compose.json"
PATH="$temporary/bin:$PATH" "$ROOT/hive.sh" status --config "$temporary/config.json" > "$temporary/restored-status.json"
jq -e '.authLimits=={relaxed:false,products:[]}' "$temporary/restored-status.json" >/dev/null
rm -- "$temporary/called"
printf '{"installation":"status-proof","host":"different","uuid":"synthetic-installation"}' > "$directory/installation.json"
if PATH="$temporary/bin:$PATH" "$ROOT/hive.sh" status --config "$temporary/config.json" > "$temporary/result" 2>&1; then printf 'FAIL: status read another host inventory\n' >&2; exit 1; fi
[[ ! -f "$temporary/called" ]]
printf 'Passed: native acceptance stays explicit beside healthy containers, private fields are excluded, active relaxed limits are reported and host ownership precedes Docker reads.\n'
