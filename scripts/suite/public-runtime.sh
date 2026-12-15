#!/usr/bin/env bash
# Public browser configuration has a strict allowlist; secret references live in
# protected backend files and never belong in this artifact.
hive_check_public_runtime() {
  local path=$1 kind=${2:-suite} server=${3:-}
  [[ -f "$path" && ! -L "$path" && -r "$path" ]] || return 1
  jq -e --arg kind "$kind" --arg server "$server" '
    def endpoint: type=="string" and test("^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[-A-Za-z0-9._~]+)*$");
    def origin: type=="string" and test("^https://[a-z0-9]+([.-][a-z0-9]+)*(:[1-9][0-9]{0,4})?$");
    def installation: type=="string" and test("^[a-z][a-z0-9-]{0,47}$");
    def products($allowed):
      .products|type=="object" and (keys-$allowed|length==0) and all(to_entries[];.value==("/api/"+.key));
    .schema==1 and (.mode // "suite")=="suite" and
    (keys-["schema","mode","edition","products","identity","links","enrollmentInstallationId","trial"]|length==0) and
    (if has("trial") then .trial==true and $kind!="suite" else true end) and
    (.identity|type=="object" and .apiPrefix=="/api/oathweave" and (.issuer|endpoint) and (.clients|type=="object")) and
    (.identity | if has("authorizationOrigin") then .authorizationOrigin|origin else true end) and
    ((.links // {})|type=="object" and (keys-["magnus"]|length==0) and all(.[];endpoint)) and
    ((.products|keys)-(.identity.clients|keys)|length==0) and
    (if $kind=="agents" then
      .edition=="agents" and (has("links") or has("enrollmentInstallationId")|not) and
      products(["emberpath","hivemem","hiveskills","chattermost"]) and
      ((.identity|keys)-["issuer","apiPrefix","clients","linkedInstallationId","authorizationOrigin"]|length==0) and
      (.identity.linkedInstallationId|installation) and .identity.linkedInstallationId==$server and
      ((.products|keys)==(.identity.clients|keys)) and
      (.identity as $identity | all($identity.clients[];.==("hivexui-agents--"+$identity.linkedInstallationId)))
    elif $kind=="ops" or $kind=="suite" then
      ((.identity|keys)-["issuer","apiPrefix","clients","authorizationOrigin"]|length==0) and
      (.identity.clients|all(.[];type=="string" and test("^hivexui-[a-z0-9-]+$"))) and
      (.products|has("oathweave")) and
      (if $kind=="ops" then
        .edition=="ops" and (has("enrollmentInstallationId")|not) and
        products(["oathweave","cindertrace","magnus","ardentstudio","embermend"])
      else
        (has("edition")|not) and
        (if has("enrollmentInstallationId") then .enrollmentInstallationId|installation else true end) and
        products(["emberpath","oathweave","hivemem","hiveskills","cindertrace","chattermost","magnus","ardentstudio","embermend"])
      end)
    else false end)
  ' "$path" >/dev/null
}
