#!/usr/bin/env bash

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
  else
    HIVE_HOST_ACTION=agent-link-read hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/agent-link-host.sh")"
  fi
)
