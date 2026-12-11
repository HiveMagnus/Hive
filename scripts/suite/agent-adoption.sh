#!/usr/bin/env bash

hive_agent_adoption_link() {
  local status server fingerprint
  server=$(jq -er '.ops.agentServerId // .installation' "$HIVE_CONFIG")
  fingerprint=$(jq -er '.approval.linkKeyFingerprint' <<< "$HIVE_AGENT_ADOPTION_INPUT")
  # read contacts Ops and has no offline fallback. describe refreshes the link document the
  # host verifier checks byte for byte before starting anything.
  status=$(hive_agent_link read) || return 1
  jq -e --arg server "$server" --arg key "$fingerprint" '
    .serverId==$server and .status=="active" and .keyFingerprint==$key
  ' <<< "$status" >/dev/null || return 1
  hive_agent_link describe >/dev/null
}

hive_agent_adoption_prepare() {
  local approval mode source source_digest formats
  [[ -f "$HIVE_AGENT_ADOPTION_FILE" && ! -L "$HIVE_AGENT_ADOPTION_FILE" &&
     -O "$HIVE_AGENT_ADOPTION_FILE" && $(stat -c %h "$HIVE_AGENT_ADOPTION_FILE") -eq 1 &&
     $(stat -c %s "$HIVE_AGENT_ADOPTION_FILE") -le 65536 ]] ||
    hive_die 'Agent adoption approval must be an operator-owned regular file'
  mode=$(stat -c %a "$HIVE_AGENT_ADOPTION_FILE")
  (( (8#$mode & 077)==0 )) || hive_die 'Agent adoption approval must be private'
  approval=$(jq -sec --arg plan "$HIVE_PLAN_DIGEST" --arg manifest "$HIVE_MANIFEST_DIGEST" '
    select(length==1) | .[0] |
    select(type=="object" and
      keys==(["schema","planDigest","manifestSHA256","reviewSHA256","heldReceiptSHA256",
        "rehearsalReceiptSHA256","stagedReceiptSHA256","targetPlanSHA256","linkKeyFingerprint"]|sort) and
      .schema==1 and .planDigest==$plan and .manifestSHA256==$manifest and
      all(.reviewSHA256,.heldReceiptSHA256,.rehearsalReceiptSHA256,.stagedReceiptSHA256,.targetPlanSHA256;
        type=="string" and test("^[a-f0-9]{64}$")) and
      (.linkKeyFingerprint|type=="string" and test("^[a-f0-9:]{19,95}$")))
  ' "$HIVE_AGENT_ADOPTION_FILE") || hive_die 'Agent adoption approval does not match the signed installation plan'
  jq -e '
    .hosts as $hosts | .console.host as $host | $hosts[$host].directory as $directory |
    .kind=="agents" and .bootstrap==null and .nativeMigration==null and .external==null and
    (.agents|length==0) and (.inference|length==0) and .console.runtimeFile==($directory+"/config/runtime.json") and
    .ops.installation==.tenant and .installation!=.tenant and (.ops.agentServerId // .installation)!=.tenant and
    (.components|keys)==["emberpath","hivemem","hivemem-qdrant","hivexui","ingress"] and
    all(.components|to_entries[]; .key as $name | .value.host==$host and
      (if $name=="hivexui" then .value.configDirectory==null else .value.configDirectory==($directory+"/config/"+$name) end) and
      (if $name=="hivexui" or $name=="hivemem-qdrant" then .value.envFile==null else .value.envFile==($directory+"/config/"+$name+".env") end))
  ' "$HIVE_CONFIG" >/dev/null || hive_die 'Agent adoption requires the three reviewed product stores and standard Agent paths'
  source=$(jq -er '.upgrade.minSuiteFrom|select(test("^3\\.[0-9]+\\.[0-9]+$"))' "$HIVE_MANIFEST") ||
    hive_die 'Agent adoption requires a signed Suite 3 bridge'
  source="$HIVE_ROOT/releases/$source.json"
  [[ -f "$source" && ! -L "$source" && -f "$source.sig" && ! -L "$source.sig" ]] &&
    openssl pkeyutl -verify -pubin -inkey "$HIVE_TRUST_KEY" -rawin -in "$source" -sigfile "$source.sig" >/dev/null 2>&1 ||
    hive_die 'The signed Agent adoption bridge failed verification'
  source_digest=$(sha256sum "$source" | cut -d ' ' -f1)
  formats=$(jq -ce --slurpfile bridge "$source" '
    .components as $target | $bridge[0].components as $old |
    ["emberpath","hivemem","hivemem-qdrant"] | map(. as $name |
      {key:$name,value:{format:$target[$name].storageFormat,user:$target[$name].service.user}} |
      if .value.format==$old[$name].storageFormat and .value.user==$old[$name].service.user and
         (.value.format|type=="string" and length>0) and (.value.user|test("^[1-9][0-9]*:[1-9][0-9]*$"))
      then . else error("format or owner differs") end) | from_entries
  ' "$HIVE_MANIFEST") || hive_die 'Agent adoption cannot skip a storage format or ownership transition'
  HIVE_AGENT_ADOPTION_INPUT=$(jq -nc --argjson approval "$approval" --arg sourceManifest "$source_digest" --argjson formats "$formats"     '{$approval,$sourceManifest,$formats}')
  hive_agent_adoption_link || hive_die 'The Agent link is not live and approved by the reviewed Ops server'
}
