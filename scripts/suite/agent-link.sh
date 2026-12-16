#!/usr/bin/env bash

hive_agent_active_link() {
  local status
  status=$(hive_agent_link read) ||
    hive_die 'Could not read Ops link status. Check connectivity and run hive.sh link status.'
  if jq -e '.status=="pending"' <<< "$status" >/dev/null; then
    hive_die 'Approval is pending. Compare the fingerprint in Ops and approve this Agent server.'
  fi
  jq -e --slurpfile config "$HIVE_CONFIG" '
    .status=="active" and .serverId==($config[0].ops.agentServerId // $config[0].installation)
  ' <<< "$status" >/dev/null || hive_die 'The active link does not match this Agent server. Check the tenant and run hive.sh agent-servers list on Ops.'
}

hive_agent_upgrade_preflight() {
  local description
  hive_agent_active_link
  description=$(hive_agent_link describe) ||
    hive_die 'Could not verify the approved Agent connection'
  jq -e --slurpfile config "$HIVE_CONFIG" '
    $config[0] as $target |
    .agentOrigin==$target.origin and .opsOrigin==$target.ops.url and
    .link.serverId==($target.ops.agentServerId // $target.installation) and
    .link.linkProtocol==$target.ops.linkProtocol and
    ((.link.audiences|keys)==
      ($target.components|keys|map(select(IN("emberpath","hivemem","hiveskills","chattermost","emberfold")))))
  ' <<< "$description" >/dev/null || hive_die 'Agent upgrade configuration differs from the approved link'
}

hive_agent_link() (
  local operation=$1 host token='' temporary
  jq -e '.kind=="agents" and (.hosts|length==1)' "$HIVE_CONFIG" >/dev/null ||
    hive_die 'Agent link commands need a single-host Agent server configuration'
  host=$(jq -er '.hosts|keys[0]' "$HIVE_CONFIG")
  if [[ "$operation" == join ]]; then
    if [[ "$HIVE_AGENT_JOIN_TOKEN_FILE" == '-' ]]; then
      IFS= read -r -n 513 token || [[ -n "$token" ]]
    elif [[ -n "$HIVE_AGENT_JOIN_TOKEN_FILE" ]]; then
      [[ -f "$HIVE_AGENT_JOIN_TOKEN_FILE" && ! -L "$HIVE_AGENT_JOIN_TOKEN_FILE" ]] ||
        hive_die 'The join token file must be a regular file'
      IFS= read -r -n 513 token < "$HIVE_AGENT_JOIN_TOKEN_FILE" || [[ -n "$token" ]]
    else
      [[ "$HIVE_AGENT_LINK_INTERACTIVE" == true && -t 0 ]] ||
        hive_die 'Supply --join-token-file PATH or --join-token-file -'
      IFS= read -rs -n 513 -p 'One-time Ops join token: ' token || [[ -n "$token" ]]
      printf '\n' >&2
    fi
    [[ "$token" =~ ^hjt_ && ${#token} -le 512 ]] || hive_die 'The join token is missing or malformed'
    [[ -n "$HIVE_AGENT_JOIN_CA_FILE" ]] || hive_die 'Supply --agent-ca-file with the Agent server public CA on its host'
    temporary=$(mktemp)
    trap 'unlink "$temporary"' EXIT
    # The existing protected host transport carries the token over stdin, never in argv.
    jq -Rs '{joinToken:.}' <<< "$token" > "$temporary"
    unset token
    HIVE_HOST_SECRET_FILE=$temporary HIVE_HOST_ACTION=agent-link-join \
      hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  elif [[ "$operation" == rotate-key || "$operation" == rotate-secret ]]; then
    HIVE_HOST_ACTION=agent-link-$operation hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  elif [[ "$operation" == leave ]]; then
    HIVE_HOST_ACTION=agent-link-leave hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  elif [[ "$operation" == sync ]]; then
    temporary=$(mktemp)
    trap 'unlink "$temporary"' EXIT
    local observed
    observed=$(hive_registry_observed)
    jq -e --arg digest "$HIVE_MANIFEST_DIGEST" --arg plan "$HIVE_PLAN_DIGEST" '
      length==1 and (.[0] | .active==true and .receipt.digest==$digest and .receipt.plan==$plan)
    ' <<< "$observed" >/dev/null || hive_die 'Registry sync needs the active signed Agent installation recorded by this configuration'
    jq -nc --slurpfile inventory <(HIVE_OPERATION=adopt hive_registry_body complete installed) \
      --slurpfile observations <(hive_registry_observations_body <<< "$observed") '
      if ($inventory|length)==1 and ($observations|length)==1 then {inventory:$inventory[0],observations:$observations[0]}
      else error("Cannot build the Agent Registry snapshot") end
    ' > "$temporary"
    HIVE_HOST_SECRET_FILE=$temporary HIVE_HOST_ACTION=agent-link-sync \
      hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  elif [[ "$operation" == describe ]]; then
    HIVE_HOST_ACTION=agent-link-describe hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  else
    HIVE_HOST_ACTION=agent-link-read hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  fi
)
