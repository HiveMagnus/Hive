#!/usr/bin/env bash
# hive.sh trial against stubs of Tailscale, Docker, sudo, the Ops API and the controller itself:
# the order of the steps, what a second run repeats, what is refused and what removal deletes.
set -Eeuo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
export HIVE_TRIAL_RETRY_SECONDS=0
temporary=$(mktemp -d); trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'trial.test: %s\n' "$*" >&2; [[ ! -f "$temporary/out" ]] || tail -30 "$temporary/out" >&2; exit 1; }
export TRIAL_FIXTURE="$temporary/state" XDG_CONFIG_HOME="$temporary/settings" HOME="$temporary/home"
fixture="$temporary/controller"
mkdir -p "$TRIAL_FIXTURE" "$HOME" "$temporary/bin" "$fixture/scripts/suite" "$fixture/releases/agents"

cat > "$temporary/bin/tailscale" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  status) cat "$TRIAL_FIXTURE/tailscale.json";;
  ip) echo 100.64.0.10;;
esac
STUB
cat > "$temporary/bin/sudo" <<'STUB'
#!/usr/bin/env bash
[[ "$1" != -v ]] || exit 0
exec "$@"
STUB
printf '#!/usr/bin/env bash\nport=${@: -1}; grep -F -- ":${port##*:} " "$TRIAL_FIXTURE/listeners" 2>/dev/null || true\n' > "$temporary/bin/ss"
printf '#!/usr/bin/env bash\n[[ "$*" != -Pm* ]] || { echo h; echo "d 1 1 90000 1 /"; }\n' > "$temporary/bin/df"
cat > "$temporary/bin/docker" <<'STUB'
#!/usr/bin/env bash
state=$TRIAL_FIXTURE
echo "docker $*" >> "$state/calls"
case "$1 ${2:-}" in
  'run --rm') [[ ! -e "$state/no-dns" ]];;
  'compose -f')
    request=$(cat); echo "magnus $(jq -r '.method+" "+.path' <<< "$request")" >> "$state/calls"
    case "$(jq -r '.method+" "+.path' <<< "$request")" in
      'GET /nodes?pageSize=100') if [[ -e "$state/registered" ]]; then echo '[{"id":"node-1","hostname":"lab.tailnet.example","agentServerId":"trial-agents","status":"ONLINE"}]'; else echo '[]'; fi;;
      'POST /nodes/register') jq -e '.body.port==8443' <<< "$request" >/dev/null || exit 1; touch "$state/registered"; echo '{"nodeId":"node-1"}';;
      'GET /ardent/installations/node-1') if [[ -e "$state/ardent" ]]; then echo '{"reachable":true,"stagedPackage":{},"installed":{}}'; else echo '{"reachable":true,"stagedPackage":{},"installed":null}'; fi;;
      'POST /ardent/installations/'*) touch "$state/ardent"; echo '{}';;
      'POST /ardent/agents') jq -c .body <<< "$request" > "$state/agent.json"; echo '{"operationId":"op-1"}';;
      'GET /ardent/agents/operations/op-1') echo '{"status":"succeeded"}';;
      *) exit 1;;
    esac;;
esac
STUB
cat > "$temporary/bin/curl" <<'STUB'
#!/usr/bin/env bash
input=''; [[ "$*" != *'@-'* ]] || input=$(cat)
url=${*: -1}; for argument in "$@"; do [[ "$argument" != https://*/api/* ]] || url=$argument; done
echo "curl ${url#https://*/}" >> "$TRIAL_FIXTURE/calls"
case "$url" in
  */auth/login) jq -e '.username=="admin" and .password=="first-password"' <<< "$input" >/dev/null && echo '{"accessToken":"operator-token"}';;
  */models) echo '{"data":[{"id":"small-model"}]}';;
  */auth/me) echo '{"user":{"id":"user-1"}}';;
  */installations/trial-agents/roles) printf '%s\n' "$*" > "$TRIAL_FIXTURE/assignment";;
  */roles)
    if [[ "$*" == *POST* ]]; then printf '%s\n' "$*" > "$TRIAL_FIXTURE/role"; echo '{"role":{"id":"role-1"}}'
    else echo '{"roles":[{"id":"suite","name":"SUITE_ADMIN","permissions":["iam:users:write","magnus:admin"]}]}'; fi;;
  *) exit 1;;
esac
STUB
cat > "$fixture/hive.sh" <<'STUB'
#!/usr/bin/env bash
state=$TRIAL_FIXTURE config='' previous=''
for argument in "$@"; do [[ "$previous" != --config ]] || config=$argument; previous=$argument; done
id=$(jq -r .installation "$config") directory=$(jq -r .hosts.control.directory "$config")
echo "hive $id $1 ${2:-}" >> "$state/calls"
if [[ -e "$state/fail" && "$id $1" == "$(cat "$state/fail")" ]]; then echo 'the step broke' >&2; exit 1; fi
case "$id $1 ${2:-}" in
  'trial-ops init '*) mkdir -p "$directory/config"; printf 'SEED_ADMIN_USERNAME=admin\nSEED_ADMIN_PASSWORD=first-password\n' > "$directory/config/initial-credentials.env";;
  *' install '*) echo '{}' > "$directory/compose.json" 2>/dev/null || { mkdir -p "$directory"; echo '{}' > "$directory/compose.json"; };;
  'trial-ops agent-servers token') [[ $(cat) == operator-token ]] && echo '{"token":"hjt_fixture"}';;
  'trial-ops agent-servers approve') [[ "$4" == 0000:1111:2222:3333 ]] && echo active > "$state/link" && echo '{"status":"active"}';;
  'trial-agents join '*) echo pending > "$state/link";;
  'trial-agents link status') [[ -e "$state/link" ]] && jq -n --arg status "$(cat "$state/link")" '{$status,keyFingerprint:"0000:1111:2222:3333"}';;
  'trial-agents magnus-agent status') exit 1;;
  'trial-agents magnus-agent install') [[ " $* " != *' --magnus-port '* ]] || exit 1;;
  'trial-ops magnus-agent issue-node-token')
    # The first answer comes before Magnus has read the new Agent server from Oathweave.
    if [[ ! -e "$state/link-seen" ]]; then touch "$state/link-seen"; echo 'Magnus has no current active Agent link. Verify approval' >&2; exit 1; fi;;
  *' uninstall '*) read -r typed; [[ "$typed" == "$id" ]] || exit 1; rm -rf -- "$directory" "$(dirname -- "$config")";;
esac
STUB
cat > "$fixture/scripts/console-certificate.sh" <<'STUB'
#!/usr/bin/env bash
[[ "$1" != check ]] || { [[ -s "$3" && -s "$5" ]]; exit; }
[[ "$1" != trust-anchor ]] || { echo root; exit; }
while (($#)); do [[ "$1" != --dir ]] || mkdir -p "$2" && [[ "$1" != --dir ]] || { echo c > "$2/console.crt"; echo k > "$2/console.key"; }; shift; done
STUB
chmod +x "$temporary/bin"/* "$fixture/hive.sh" "$fixture/scripts/console-certificate.sh"
export PATH="$temporary/bin:$PATH"
release() { # HIVEXUI-VERSION
  jq --arg ui "$1" '.components.hivexui.version=$ui' "$ROOT/releases/4.0.14.json" > "$fixture/releases/4.0.14.json"
  cp "$ROOT/releases/agents/4.0.14.json" "$fixture/releases/agents/4.0.14.json"
  jq '.controllerSHA256="fixture"' "$fixture/releases/4.0.14.json" > "$fixture/new" && mv "$fixture/new" "$fixture/releases/4.0.14.json"
}
release 0.29.0
echo '{"BackendState":"Running","CertDomains":["lab.tailnet.example"],"Self":{"DNSName":"lab.tailnet.example."}}' > "$TRIAL_FIXTURE/tailscale.json"

trial() (
  HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; source "$ROOT/scripts/suite/trial.sh"
  HIVE_ROOT=$fixture HIVE_VERSION=${TRIAL_VERSION:-4.0.14}
  hive_release_check_withdrawn() { :; }
  hive_setup_release_verified() { [[ ${TRIAL_SIGNED:-true} == true ]]; }
  hive_controller_digest() { echo fixture; }
  hive_magnus_agent_remove_owned() { [[ "$1" == true && "$HIVE_ID" == trial-agents ]] && echo 'host agent removed' >> "$TRIAL_FIXTURE/calls"; }
  hive_trial_has_host_agent() { [[ ${TRIAL_HOST_AGENT:-false} == true ]]; }
  sleep() { :; }
  hive_trial "$@"
)
directory="$temporary/trial"
refused() { # MESSAGE ARGUMENT...
  local message=$1; shift
  if trial "$@" > "$temporary/out" 2>&1; then fail "accepted: $*"; fi
  grep -Fq -- "$message" "$temporary/out" || fail "expected \"$message\" from: $*"
}

# Refusals change nothing.
refused 'There is no trial on this machine' status
refused 'There is no trial on this machine' remove --yes
refused 'Use --yes' up --non-interactive --directory "$directory"
refused 'applies only to trial up' remove --directory "$directory"
refused 'together' up --yes --model-url http://192.0.2.10:8080/v1
refused 'other than localhost' up --yes --model-url http://localhost:8080/v1 --model small-model
refused 'a model named other' up --yes --model-url http://192.0.2.10:8080/v1 --model other
TRIAL_SIGNED=false refused 'signed Hive release' up --yes --directory "$directory"
TRIAL_HOST_AGENT=true refused 'already has a Magnus host agent' up --yes --directory "$directory"
release 0.28.0; refused 'cannot mark a trial' up --yes --directory "$directory"; release 0.29.0
echo 'LISTEN 0 1 100.64.0.10%tailscale0:443 0.0.0.0:*' > "$TRIAL_FIXTURE/listeners"
refused 'Port 443 is in use' up --yes --directory "$directory"
echo 'LISTEN 0 1 192.0.2.1:443 0.0.0.0:*' > "$TRIAL_FIXTURE/listeners" # another address does not collide
echo 'LISTEN 0 1 0.0.0.0:4000 0.0.0.0:*' >> "$TRIAL_FIXTURE/listeners" # internal Magnus port is never published
mkdir -p "$XDG_CONFIG_HOME/hive/real"; echo '{}' > "$XDG_CONFIG_HOME/hive/real/installation.json"
refused 'already has a Hive installation' up --yes --directory "$directory"
rm -r "$XDG_CONFIG_HOME/hive/real"
mkdir "$directory"; refused 'already exists' up --yes --directory "$directory"; rmdir "$directory"
[[ ! -e "$XDG_CONFIG_HOME/hive/trial/receipt.json" ]] || fail 'a refusal left something behind'

touch "$TRIAL_FIXTURE/no-dns"; refused 'does not resolve inside containers' up --yes --directory "$directory"; rm "$TRIAL_FIXTURE/no-dns"
trial remove --yes > "$temporary/out" 2>&1 || fail 'an early trial was not removed'

# An interrupted run says where its log is, and the next run continues without repeating Ops.
echo 'trial-agents init' > "$TRIAL_FIXTURE/fail"
refused 'the step broke' up --yes --directory "$directory" --model-url http://192.0.2.10:8080/v1/ --model small-model
rm "$TRIAL_FIXTURE/fail"; : > "$TRIAL_FIXTURE/calls"
trial up --yes > "$temporary/out" 2>&1 || fail 'the second run did not finish'
grep -Fq 'hive trial-ops install' "$TRIAL_FIXTURE/calls" && fail 'the second run installed Ops again'
[[ $(grep -c 'hive trial-ops magnus-agent issue-node-token' "$TRIAL_FIXTURE/calls") == 2 ]] || fail 'the host agent token was not asked for again'
grep -Fq 'hive trial-agents join' "$TRIAL_FIXTURE/calls" && fail 'the second run joined again'
grep -Fq 'They' "$temporary/out" || grep -Fq 'not isolated' "$temporary/out" || fail 'the summary does not say the servers are not isolated'
grep -Fq 'https://lab.tailnet.example:8443' "$temporary/out" || fail 'the summary misses the Agent address'
grep -Eq 'first-password|operator-token' "$temporary/out" && fail 'a credential was printed'
# Secrets never travel in an argument.
grep -Eq 'first-password|operator-token' "$TRIAL_FIXTURE/calls" "$TRIAL_FIXTURE/role" "$TRIAL_FIXTURE/assignment" && fail 'a credential was passed as an argument'

jq -e '.model=={base_url:"http://192.0.2.10:8080/v1",model:"small-model"} and .hivemem==true and .nodeId=="node-1"' "$TRIAL_FIXTURE/agent.json" >/dev/null || fail 'unexpected first agent'
for permission in router:providers:write router:admin:read hivemem:admin:all hiveskills:admin; do
  grep -Fq "\"$permission\"" "$TRIAL_FIXTURE/role" || fail "the trial role lacks $permission"
done
grep -Eq '"(iam|magnus):' "$TRIAL_FIXTURE/role" && fail 'the trial role is wider than the Agent products'
for kind in ops agents; do
  config="$XDG_CONFIG_HOME/hive/trial-$kind/installation.json"
  jq -e --arg kind "$kind" '.trial==true and .kind==$kind and .console.bindAddress=="100.64.0.10" and
    (if $kind=="ops" then .origin=="https://lab.tailnet.example" and .console.httpsPort==443 and (.console|has("nativeListeners")|not)
     else .origin=="https://lab.tailnet.example:8443" and .console.httpsPort==8443 and .firewall.ops==["100.64.0.10/32","172.16.0.0/12"] and .ops.url=="https://lab.tailnet.example" end) and
    ([.firewall[][]]-["100.64.0.0/10","100.64.0.10/32","172.16.0.0/12"]|length==0)' "$config" >/dev/null || fail "unexpected $kind configuration"
  node --input-type=module -e '
    import { readFileSync } from "node:fs";
    const { validateInstallation } = await import(process.argv[1]);
    const result = validateInstallation(JSON.parse(readFileSync(process.argv[2], "utf8")));
    if (Array.isArray(result) && result.length) throw new Error(result.join("; "));' "$ROOT/scripts/suite/installation-schema.mjs" "$config" || fail "the $kind configuration does not match its schema"
  (HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; HIVE_CONFIG=$config HIVE_VERSION=4.0.14; HIVE_OPERATION=install; hive_validate) || fail "the controller refuses the $kind configuration"
  if (HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; HIVE_CONFIG=$config HIVE_VERSION=4.0.14; HIVE_OPERATION=upgrade; hive_validate) 2> "$temporary/out"; then fail 'a trial could be upgraded'; fi
  grep -Fq 'A trial does not support upgrade' "$temporary/out" || fail 'the upgrade refusal is unclear'
done
# Magnus refuses agents on the node named as its own host: named in every installation but a trial.
for mark in true null; do
  jq --argjson mark "$mark" 'if $mark then . else del(.trial) end' "$XDG_CONFIG_HOME/hive/trial-ops/installation.json" > "$temporary/host.json"
  names=$(HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; HIVE_CONFIG="$temporary/host.json" HIVE_ID=trial-ops HIVE_VERSION=4.0.14 HIVE_MANIFEST="$ROOT/releases/4.0.14.json"
    hive_local_docker_group() { :; }; hive_host control $'IFS= read -r packet\njq -c ".magnusControlHostNodes" <<< "$packet"\n')
  [[ "$names" == "$([[ $mark == true ]] && printf null || printf '["lab.tailnet.example"]')" ]] || fail "unexpected Magnus host names: $names"
done
# The real controller lets a trial's Agent server be uninstalled, and still no other one.
for mark in true null; do
  jq --argjson mark "$mark" 'if $mark then . else del(.trial) end' "$XDG_CONFIG_HOME/hive/trial-agents/installation.json" > "$temporary/agents.json"
  result=accepted
  (HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; source "$ROOT/scripts/suite/registry.sh"; HIVE_CONFIG="$temporary/agents.json"; hive_registry_configuration uninstall) 2>"$temporary/refusal" || result=refused
  [[ "$result" == "$([[ $mark == true ]] && printf accepted || printf refused)" ]] || fail "uninstall of an Agent server was $result"
done
grep -q 'uninstall.*leave' "$temporary/refusal" || fail 'uninstall refusal omitted the link lifecycle'
if (HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; source "$ROOT/scripts/suite/registry.sh"; HIVE_CONFIG="$temporary/agents.json"; hive_registry_configuration rollback) 2>"$temporary/refusal"; then
  fail 'accepted a linked Agent binary rollback'
fi
grep -q 'rollback.*restore' "$temporary/refusal" || fail 'rollback refusal omitted the recovery path'
# Neither half can be turned into, or joined to, something real.
jq '.ops.installation="ops"' "$config" > "$temporary/foreign.json"
jq 'del(.trial) | .installation="agents"' "$config" > "$temporary/real.json"
for file in foreign real; do
  if (HIVE_ROOT=$ROOT; source "$ROOT/scripts/suite/controller.sh"; HIVE_CONFIG="$temporary/$file.json" HIVE_VERSION=4.0.14; hive_validate) 2>/dev/null; then fail "accepted a $file link"; fi
done

: > "$TRIAL_FIXTURE/calls"
trial remove --yes > "$temporary/out" 2>&1 || fail 'the trial was not removed'
[[ ! -e "$directory" && ! -e "$XDG_CONFIG_HOME/hive/trial" && ! -e "$XDG_CONFIG_HOME/hive/trial-ops" ]] || fail 'removal left something behind'
[[ $(grep -nF 'host agent removed' "$TRIAL_FIXTURE/calls" | cut -d: -f1) -lt $(grep -nF 'hive trial-agents uninstall' "$TRIAL_FIXTURE/calls" | cut -d: -f1) ]] || fail 'the host agent outlived its configuration'
printf 'Trial checks passed.\n'
