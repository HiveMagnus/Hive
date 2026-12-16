#!/usr/bin/env bash
# Host side of hive.sh logs and support-bundle. Reads only, as the SSH account, after the host
# proves it holds this installation, as status does.
set -euo pipefail
read -r input
refuse() { printf '%s\n' "$*" >&2; exit 1; }
directory=$(jq -r .directory <<< "$input")
[[ -f "$directory/installation.json" && ! -L "$directory/installation.json" ]] || refuse "No installation in $directory on this host"
[[ "$(jq -r .installation "$directory/installation.json")" == "$(jq -r .installation <<< "$input")" && "$(jq -r .host "$directory/installation.json")" == "$(jq -r .host <<< "$input")" ]] ||
  refuse "$directory on this host belongs to another installation or host"
request=$(jq -c '.diagnostics // {}' <<< "$input")
compose="$directory/compose.json"
case "$(jq -r '.action // empty' <<< "$request")" in
  installation-state)
    # Only compare a receipt bound to this installation and host. A config release
    # is an operator hint, and may differ from the release selected on the CLI.
    id=$(jq -r .installation <<< "$input")
    host=$(jq -r .host <<< "$input")
    receipt="$directory/receipt.json"
    installed=''
    if [[ -f "$receipt" && ! -L "$receipt" && -r "$receipt" ]]; then
      installed=$(jq -ser --arg id "$id" --arg host "$host" '
        select(length==1) | .[0] | select(.installation==$id and .host==$host) |
        .version | strings | select(length<=64 and test("^[0-9]+[.][0-9]+[.][0-9]+(-[A-Za-z0-9.-]+)?\\z"))
      ' "$receipt" 2>/dev/null) || installed=''
    fi
    # Only inspect unit names and the effective systemd bindings. Never run
    # ExecStart, open a path from a unit, or send command lines back.
    inspect_timers() {
      local inventory unit enabled ignored service active binding owner command key expected path target
      # A pattern with no matches exits 1 even on a working systemd host.
      # Filter the inventory here so an empty list differs from a failed query.
      inventory=$(systemctl list-unit-files --no-pager --no-legend --type=timer 2>/dev/null) || return 1
      expected=$(jq -r '.config // empty' <<< "$request")
      while read -r unit enabled ignored; do
        [[ "$unit" == hive-console-certificate.timer || "$unit" =~ ^hive-agent-registry-([a-f0-9]{16})\.timer$ ]] || continue
        case "$enabled" in enabled|enabled-runtime|disabled|masked|static) ;; *) enabled=unknown;; esac
        active=$(systemctl show "$unit" --property=ActiveState --value 2>/dev/null) || active=unknown
        case "$active" in active|inactive|failed|activating|deactivating) ;; *) active=unknown;; esac
        binding=unknown owner=''
        service=${unit%.timer}.service
        target=$(systemctl show "$unit" --property=Unit --value 2>/dev/null) || target=''
        command=''
        if [[ "$target" == "$service" ]]; then
          command=$(systemctl show "$service" --property=ExecStart --value 2>/dev/null) || command=''
        fi
        if [[ "$unit" == hive-console-certificate.timer ]]; then
          if [[ "$command" =~ argv\[\]=/[A-Za-z0-9_./+-]+/scripts/console-certificate[.]sh\ renew\ --config\ (/[A-Za-z0-9_./+-]+)\ --hive\  ]]; then
            path=${BASH_REMATCH[1]}
            if [[ "$path" == "$expected" ]]; then
              binding=current owner=$id
            elif [[ "$path" =~ /[.]config/hive/([a-z][a-z0-9-]{0,47})/installation[.]json$ ]]; then
              owner=${BASH_REMATCH[1]}
              [[ "$owner" == "$id" ]] || binding=other
            fi
          fi
        else
          key=${unit#hive-agent-registry-}; key=${key%.timer}
          if [[ "$command" =~ argv\[\]=/bin/bash\ /etc/hive/agent-registry/$key[.]sh\ (/[A-Za-z0-9_./-]+)/config/agent-link\  ]]; then
            path=${BASH_REMATCH[1]}
            if [[ "$path" == "$directory" && "$key" == "$(printf %s "$id-$host" | sha256sum | cut -c1-16)" ]]; then
              binding=current owner=$id
            elif [[ "$path" != "$directory" ]]; then
              binding=other
              # Custom directory names may differ from the installation ID.
              if [[ "${path##*/}" =~ ^[a-z][a-z0-9-]{0,47}$ && "$key" == "$(printf %s "${path##*/}-$host" | sha256sum | cut -c1-16)" ]]; then
                owner=${path##*/}
              fi
            fi
          fi
        fi
        jq -nc --arg unit "$unit" --arg enabled "$enabled" --arg active "$active" --arg binding "$binding" --arg owner "$owner" \
          '{$unit,$enabled,$active,$binding,owner:($owner|select(length>0) // null)}'
      done <<< "$inventory"
    }
    if timers=$(inspect_timers | jq -cs .); then :; else timers=null; fi
    jq -nc --arg installed "$installed" --argjson timers "$timers" \
      '{installed:($installed|select(length>0) // null),timers:$timers}'
    ;;
  profile-coverage)
    archive=$(jq -r '.archive // ""' <<< "$request")
    [[ -z "$archive" || "$archive" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || refuse 'Invalid backup name'
    [[ ! -L "$directory/backups" ]] || refuse 'Unsafe backup root'
    uuid=$(jq -er '.uuid | strings | select(length>0)' "$directory/installation.json")
    result=unknown
    newest=''
    for backup in "$directory"/backups/*; do
      [[ -z "$archive" || "${backup##*/}" == "$archive" ]] || continue
      receipt="$backup/receipt.json"
      [[ -d "$backup" && ! -L "$backup" && -f "$receipt" && ! -L "$receipt" ]] || continue
      [[ -z "$newest" || "$receipt" -nt "$newest" ]] || continue
      coverage=$(jq -er --arg uuid "$uuid" --arg id "$(jq -r .installation <<< "$input")" --arg host "$(jq -r .host <<< "$input")" '
        select(.uuid==$uuid and .installation==$id and .host==$host and .verified==true and (.sha256|test("^[a-f0-9]{64}$"))) |
        if .nativeProfiles.included==true then "included" elif .nativeProfiles.included==false then "omitted" else "unknown" end
      ' "$receipt" 2>/dev/null) || continue
      newest=$receipt
      result=$coverage
    done
    printf '%s\n' "$result"
    ;;
  logs)
    service=$(jq -r .service <<< "$request")
    [[ "$service" =~ ^[a-z][a-z0-9-]{0,47}$ ]] || refuse 'Invalid component name'
    [[ -f "$compose" && ! -L "$compose" ]] || refuse 'Nothing is deployed on this host yet'
    jq -e --arg service "$service" '.services[$service]!=null' "$compose" >/dev/null || refuse "$service is not deployed on this host"
    arguments=(logs --no-color --timestamps)
    since=$(jq -r '.since // ""' <<< "$request"); tail=$(jq -r '.tail // "200"' <<< "$request")
    [[ -z "$since" || "$since" =~ ^[0-9]+[smh]$ || "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}([0-9T:Z+-]*)$ ]] || refuse 'Invalid --since'
    [[ "$tail" == all || "$tail" =~ ^[1-9][0-9]{0,5}$ ]] || refuse 'Invalid --tail'
    [[ -z "$since" ]] || arguments+=(--since "$since")
    arguments+=(--tail "$tail")
    docker compose -f "$compose" "${arguments[@]}" "$service"
    ;;
  summary)
    # Names, phases and digests only: never environment, configuration or data.
    deployed=false containers='[]' services='[]' transaction=null receipt=null formats=null
    if [[ -f "$compose" && ! -L "$compose" ]]; then
      deployed=true
      services=$(jq -c '.services|keys' "$compose")
      containers=$(docker compose -f "$compose" ps --all --format json 2>/dev/null | jq -s 'flatten|map({Service,Name,Image,State,Status,Health,ExitCode,CreatedAt,RunningFor})' 2>/dev/null) || containers='[]'
    fi
    if [[ -f "$directory/transaction.json" && ! -L "$directory/transaction.json" ]]; then
      transaction=$(jq -c '{phase,operation,version,plan,abortedStep,abortedAt}|with_entries(select(.value!=null))' "$directory/transaction.json" 2>/dev/null) || transaction='{"unreadable":true}'
    fi
    if [[ -f "$directory/receipt.json" && ! -L "$directory/receipt.json" ]]; then
      receipt=$(jq -c '{version,digest,plan,controllerSourceSHA256,controllerArchiveSHA256,deploymentInputSHA256}|with_entries(select(.value!=null))' "$directory/receipt.json" 2>/dev/null) || receipt='{"unreadable":true}'
    fi
    if [[ -f "$directory/data-formats.json" && ! -L "$directory/data-formats.json" ]]; then
      formats=$(jq -c . "$directory/data-formats.json" 2>/dev/null) || formats='{"unreadable":true}'
    fi
    backups=0
    [[ ! -d "$directory/backups" ]] || backups=$(find "$directory/backups" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
    jq -n --arg host "$(jq -r .host <<< "$input")" --argjson deployed "$deployed" --argjson services "$services" --slurpfile containers <(printf '%s' "$containers") \
      --argjson transaction "$transaction" --argjson receipt "$receipt" --slurpfile formats <(printf '%s' "$formats") --argjson backups "$backups" \
      --arg docker "$(docker version --format '{{.Server.Version}}' 2>/dev/null || true)" --arg compose "$(docker compose version --short 2>/dev/null || true)" \
      --arg kernel "$(uname -sr)" --arg architecture "$(uname -m)" \
      --arg free "$(df -Pk -- "$directory" 2>/dev/null | awk 'NR==2 {print $4}')" \
      '{schema:1,host:$host,deployed:$deployed,services:$services,containers:$containers[0],transaction:$transaction,receipt:$receipt,
        dataFormats:$formats[0],backupDirectories:$backups,docker:$docker,compose:$compose,kernel:$kernel,architecture:$architecture,
        freeKiB:($free|tonumber? // null)}'
    ;;
  *) refuse 'Unknown diagnostics action';;
esac
