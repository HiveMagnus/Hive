#!/usr/bin/env bash
# Exercise the new runtime against the previous image's fixtures, including rollback.
set -Eeuo pipefail
platform=${1:?Supply the platform}
previous=${2:?Supply the previous Redis image}
candidate=${3:?Supply the candidate Redis image}
temporary=$(mktemp -d)
container=hive-redis-check-${temporary##*.}
credential=obviously-fake-redis-fixture
user="$(id -u):$(id -g)"

cleanup() {
  local status=$?
  if ((status != 0)); then docker logs "$container" >&2 || true; fi
  docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf -- "$temporary"
}
trap cleanup EXIT

redis() {
  docker exec -e REDISCLI_AUTH="$credential" "$container" redis-cli -e --raw "$@"
}

start() {
  docker run -d --platform "$platform" --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges:true --user "$user" --name "$container" \
    --mount "type=bind,source=$directory,target=/data" \
    "$1" redis-server --save '' --appendonly "$appendonly" --appendfsync always \
      --requirepass "$credential" >/dev/null
  for _ in {1..50}; do
    if [[ "$(redis PING 2>/dev/null)" == PONG ]]; then return; fi
    sleep 0.2
  done
  echo 'Redis failed to open the fixture directory' >&2
  return 1
}

stop() {
  docker stop "$container" >/dev/null
  docker rm "$container" >/dev/null
}

for mode in rdb aof; do
  directory=$temporary/$mode
  mkdir "$directory"
  appendonly=no
  if [[ "$mode" == aof ]]; then appendonly=yes; fi

  start "$previous"
  [[ "$(redis SET hive:fixture previous)" == OK ]]
  [[ "$(redis JSON.SET hive:document '$' '{"phase":"previous"}')" == OK ]]
  [[ "$(redis SAVE)" == OK ]]
  stop

  start "$candidate"
  [[ "$(redis GET hive:fixture)" == previous ]]
  [[ "$(redis JSON.GET hive:document)" == '{"phase":"previous"}' ]]
  [[ "$(redis SET hive:fixture candidate)" == OK ]]
  [[ "$(redis JSON.SET hive:document '$' '{"phase":"candidate"}')" == OK ]]
  [[ "$(redis SAVE)" == OK ]]
  stop

  start "$previous"
  [[ "$(redis GET hive:fixture)" == candidate ]]
  [[ "$(redis JSON.GET hive:document)" == '{"phase":"candidate"}' ]]
  stop
  echo "Redis $mode upgrade and rollback passed for $platform"
done
