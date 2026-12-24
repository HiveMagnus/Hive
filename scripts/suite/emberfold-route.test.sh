#!/usr/bin/env bash
# Exercise the controller's host action against an isolated, signed fixture.
set -Eeuo pipefail
umask 077
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/suite/input-artifacts-host.sh"
directory=$(mktemp -d)
trap 'rm -rf -- "$directory"' EXIT
cd "$directory"
mkdir -p config/{ingress,agent-link,emberfold} releases/1.0.0
installation=sample
user="$(id -u):$(id -g)"
plan=$(printf '%064d' 1)
printf '%s\n' '{"schema":1,"installation":"sample","host":"control","uuid":"fixture"}' >installation.json
echo '{"phase":"complete"}' >transaction.json
echo '{"origin":"https://agent.example.com:8443","serverId":"sample"}' >config/agent-link/agent-link.json
echo '{"providers":[{"id":"other","model":"demo"},{"id":"emberpath","api_key_env":"EMBERPATH_API_KEY","base_url":"https://issuer.example.com:4020/v1","type":"http","model":"standard"}],"oathweave":{"issuer":"https://issuer.example.com/api/oathweave"}}' >config/emberfold/service.json
echo 'public test fixture' >config/emberfold/authority.pem
chmod 644 config/emberfold/authority.pem
echo 'fixture' >config/ingress/Caddyfile
jq -n --arg user "$user" --arg d "$directory" '
  def placement($service): {user:$user,image:"fixture",volumes:[{source:($d+"/config/"+$service),type:"bind",read_only:true,target:"/config"}]};
  {services:{ingress:placement("ingress"),emberfold:placement("emberfold")}}' >compose.json
cp compose.json releases/1.0.0/
jq -n --arg u "$user" '{kind:"agents",version:"1.0.0",controllerSHA256:"fixture",components:{ingress:{image:"fixture",service:{user:$u}}}}' >"manifest.$plan.json"
openssl genpkey -algorithm ED25519 -out signing
openssl pkey -in signing -pubout -out "trust.$plan.pub"
cp "trust.$plan.pub" releases/1.0.0/trust
openssl pkeyutl -sign -rawin -inkey signing -in "manifest.$plan.json" -out "signature.$plan"
inputs=$(deployment_inputs_digest compose.json)
jq -n --arg p "$plan" --arg d "$(sha256sum <"manifest.$plan.json"|cut -d' ' -f1)" --arg hash "$inputs" '
  {schema:1,installation:"sample",host:"control",version:"1.0.0",controllerSourceSHA256:"fixture",plan:$p,digest:$d,deploymentInputSHA256:$hash}' >receipt.json
jq -n --arg hash "$inputs" '{schema:1,sha256:$hash}' >"deployment-inputs.$plan.json"
stage() {
  local request
  request=$(jq -nc --arg u "$user" --arg d "$directory" --arg approve "${1:-}" '
    {host:"control",installation:"sample",origin:"https://agent.example.com:8443",directory:$d,action:"registry-stage-emberfold",digest:"fixture",kind:"agents",
     placements:{emberpath:{},emberfold:{configDirectory:($d+"/config/emberfold")},ingress:{configDirectory:($d+"/config/ingress")}},
     console:{host:"control"},registry:{user:$u,ingressUser:$u,server:"sample",approve:$approve}}')
  cat "$root/scripts/suite/input-artifacts-host.sh" "$root/scripts/suite/registry-host.sh" >host.sh
  bash host.sh <<<"$request"
}
refuse(){ if stage "$1" >/dev/null 2>&1;then echo "Expected refusal" >&2;exit 1;fi; }
preview=$(stage)
hash=$(jq -er 'select(.staged==false)|.plan' <<<"$preview")
dest=$(jq -er .configDirectory <<<"$preview")
test ! -e "$dest"
refuse "$plan"
echo 'changed' >>config/ingress/Caddyfile
refuse "$hash"
echo 'fixture' >config/ingress/Caddyfile
echo '{"phase":"quiesced"}' >transaction.json
refuse "$hash"
echo '{"phase":"complete"}' >transaction.json
sed -i 's/agent.example.com/other.example.com/' config/agent-link/agent-link.json
refuse "$hash"
sed -i 's/other.example.com/agent.example.com/' config/agent-link/agent-link.json
stage "$hash"|jq -e .staged >/dev/null
stage "$hash"|jq -e .staged >/dev/null
cmp config/emberfold/authority.pem "$dest/authority.pem"
cmp <(sed 's|https://issuer.example.com:4020/v1|https://agent.example.com:8443/v1|' config/emberfold/service.json) "$dest/service.json"
test "$(deployment_inputs_digest compose.json)" = "$inputs"
jq --arg d "$dest" '.services.emberfold.volumes[0].source=$d' compose.json >candidate.json
deployment_inputs_digest candidate.json >/dev/null
echo 'changed' >>"$dest/authority.pem"
refuse "$hash"
if deployment_inputs_digest candidate.json >/dev/null; then exit 1;fi
rm "$dest/authority.pem"
ln -s "$directory/config/emberfold/authority.pem" "$dest/authority.pem"
refuse "$hash"
echo 'Emberfold routing tests passed'
