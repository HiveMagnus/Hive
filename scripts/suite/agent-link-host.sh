#!/usr/bin/env bash
# The signed Registry image carries the join CLI. Running its CLI does not install a Registry.
set -Eeuo pipefail
umask 077
read -r input
directory=$(jq -er .directory <<< "$input")
image=$(jq -er '.agentLink.toolImage|select(test("^[a-zA-Z0-9./:_-]+@sha256:[a-f0-9]{64}$"))' <<< "$input")
action=$(jq -er '.action' <<< "$input")
state="$directory/config/agent-link"
link_die() { printf 'Hive Agent link: %s\n' "$*" >&2; exit 1; }
[[ "$directory" =~ ^/[A-Za-z0-9_./-]+$ && "$directory" != *'/../'* && "$directory" != */.. ]] || link_die 'Invalid installation directory'
for path in "$directory" "$directory/config" "$state"; do [[ ! -L "$path" ]] || link_die 'The link state path cannot be a symlink'; done
run=(docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges:true --read-only
  --user "$(id -u):$(id -g)" --mount "type=bind,source=$state,target=/state" --entrypoint node)
case "$action" in
  agent-link-join)
    for field in opsCaFile agentCaFile; do
      file=$(jq -er --arg field "$field" '.agentLink[$field] | select(type=="string")' <<< "$input")
      [[ "$file" =~ ^/[A-Za-z0-9_./-]+$ && "$file" != *'/../'* && "$file" != */.. && -f "$file" && ! -L "$file" && -r "$file" ]] ||
        link_die 'Supply readable public CA files for Ops and this Agent server'
      (( $(stat -c %s "$file") <= 49152 )) || link_die 'A link CA file exceeds its size limit'
    done
    ops_ca=$(jq -er '.agentLink.opsCaFile' <<< "$input")
    agent_ca=$(jq -er '.agentLink.agentCaFile' <<< "$input")
    mkdir -p -m 700 "$state"
    jq -c --rawfile opsCa "$ops_ca" --rawfile ca "$agent_ca" '
      .agentLink as $link | {serverId:$link.serverId,opsOrigin:$link.opsOrigin,origin,$opsCa,$ca,
        products:$link.products,joinToken:(.secret.joinToken|rtrimstr("\n"))}
    ' <<< "$input" | "${run[@]}" -i "$image" /app/dist/cli.js agent-link join /state
    ;;
  agent-link-read)
    [[ -d "$state" ]] || link_die 'No Agent link state has been prepared'
    "${run[@]}" "$image" /app/dist/cli.js agent-link read /state
    ;;
  agent-link-leave|agent-link-rotate-key|agent-link-rotate-secret)
    [[ -d "$state" && ! -L "$state/.registry.lock" ]] || link_die 'No safe Agent link state has been prepared'
    flock -x "$state/.registry.lock" "${run[@]}" "$image" /app/dist/cli.js agent-link "${action#agent-link-}" /state
    ;;
  agent-link-describe)
    [[ -d "$state" ]] || link_die 'No Agent link state has been prepared'
    "${run[@]}" "$image" /app/dist/cli.js agent-link describe /state
    ;;
  agent-link-sync)
    [[ -d "$state" ]] || link_die 'No Agent link state has been prepared'
    [[ ! -L "$state/.registry.lock" ]] || link_die 'The Agent Registry lock must be a regular file'
    jq -c '.secret' <<< "$input" | flock -x "$state/.registry.lock" \
      "${run[@]}" -i "$image" /app/dist/cli.js agent-link sync /state
    ;;
  *) link_die 'Unsupported Agent link action';;
esac
