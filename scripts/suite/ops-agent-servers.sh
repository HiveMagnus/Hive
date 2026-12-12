#!/usr/bin/env bash

hive_ops_agent_servers() (
  set +x +v
  local operation=${1:-} id=${2:-} fingerprint='' access_mode='' host token='' temporary permissions
  local token_file=${HIVE_OPS_OPERATOR_TOKEN_FILE:-}
  jq -e '.kind=="ops" and (.hosts|length==1) and .components.oathweave!=null and .components["hive-registry"]!=null' "$HIVE_CONFIG" >/dev/null ||
    hive_die 'Agent server administration requires an Ops configuration with linked identity and Registry services'
  case "$operation" in
    list|token|reconcile) [[ $# == 1 ]] || hive_die "Unexpected arguments for agent-servers $operation";;
    access-mode)
      [[ $# == 3 && "$3" =~ ^(explicit|tenant-wide)$ ]] || hive_die 'Use agent-servers access-mode SERVER-ID explicit|tenant-wide'
      access_mode=$3;;
    approve) [[ $# == 3 ]] || hive_die 'Use agent-servers approve SERVER-ID FINGERPRINT'; fingerprint=$3;;
    suspend|resume|revoke) [[ $# == 2 ]] || hive_die "Use agent-servers $operation SERVER-ID";;
    *) hive_die 'Use agent-servers list|token|access-mode|approve|suspend|resume|revoke|reconcile';;
  esac
  if [[ "$token_file" == '-' ]]; then
    IFS= read -r -n 16385 token || [[ -n "$token" ]]
  elif [[ -n "$token_file" ]]; then
    [[ -f "$token_file" && ! -L "$token_file" && $(stat -c %u "$token_file") == "$(id -u)" ]] ||
      hive_die 'The operator token file must belong to the current operator'
    permissions=$(stat -c %a "$token_file")
    (( (8#$permissions & 077)==0 )) || hive_die 'The operator token file must be private'
    IFS= read -r -n 16385 token < "$token_file" || [[ -n "$token" ]]
  else
    [[ "$HIVE_OPS_OPERATOR_INTERACTIVE" == true && -t 0 ]] || hive_die 'Supply --operator-token-file PATH or --operator-token-file -'
    IFS= read -rs -n 16385 -p 'Recent Ops operator access token: ' token || [[ -n "$token" ]]
    printf '\n' >&2
  fi
  [[ "$token" =~ ^[A-Za-z0-9_.-]+$ && ${#token} -le 16384 ]] || hive_die 'The operator token is missing or malformed'
  host=$(jq -er '.components.oathweave.host' "$HIVE_CONFIG")
  temporary=$(mktemp)
  trap 'unlink "$temporary"' EXIT
  jq -Rs --arg operation "$operation" --arg accessMode "$access_mode" --arg id "$id" --arg fingerprint "$fingerprint" \
    --arg client "$(base64 -w0 "$HIVE_ROOT/scripts/suite/ops-agent-servers.mjs")" \
    '{operation:$operation,id:$id,accessMode:$accessMode,fingerprint:$fingerprint,client:$client,operatorToken:rtrimstr("\n")}' <<< "$token" > "$temporary"
  unset token
  HIVE_HOST_SECRET_FILE=$temporary HIVE_HOST_ACTION=ops-agent-servers \
    hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/ops-agent-servers-host.sh")"
)
