#!/usr/bin/env bash
set -euo pipefail
version=${1:?version}
arch=${2:?architecture}
dir=${3:?engines directory}
read -r _ revision _ lock < <(awk -v version="$version" '$1==version' "$(dirname "$0")/sources.lock")
cd "$dir"
jq -e --arg v "$version" --arg r "$revision" --arg lock "$lock" --arg arch "$arch" '
  .version==$v and .revision==$r and .lock==$lock and .platform==("linux/"+$arch)
  and (.sha256 | keys == (if $v=="6.19.3" then ["libquery_engine.so.node","schema-engine"] else ["schema-engine"] end))
' manifest.json >/dev/null
jq -r '.sha256 | to_entries[] | "\(.value)  \(.key)"' manifest.json | sha256sum --check --strict
[[ "$(./schema-engine --version)" == "schema-engine-cli $revision" ]]
if [[ "$version" = 6.19.3 ]]; then
  node -e 'const lib = require("./libquery_engine.so.node"); require("node:assert/strict").equal(lib.version().commit, process.argv[1]);' "$revision"
fi

# Verify PostgreSQL SCRAM with an isolated, disposable local database.
export POSTGRES_PASSWORD
POSTGRES_PASSWORD=$(openssl rand -hex 24)
db=$(docker run -d --rm -e POSTGRES_PASSWORD -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
  --tmpfs /var/lib/postgresql/data:rw,size=512m -p 127.0.0.1::5432 \
  mirror.gcr.io/library/postgres@sha256:a58e0deb74f7f4e9241cabc21dc18b9ba9d1e6d311fe099edbfd52fc8692c811)
trap 'docker rm -f "$db" >/dev/null' EXIT
port=$(docker port "$db" 5432/tcp | cut -d: -f2)
for _ in {1..60}; do
  if docker exec "$db" pg_isready -h 127.0.0.1 -U postgres -q; then break; fi
  sleep 1
done
url="postgresql://postgres:$POSTGRES_PASSWORD@127.0.0.1:$port/prisma_smoke?sslmode=disable"
if [[ "$version" = 6.19.3 ]]; then
  args=(cli --datasource "$url")
else
  args=(--datasource "$(jq -cn --arg url "$url" '{url:$url}')" cli)
fi
for command in create-database can-connect-to-database drop-database; do
  timeout 20 ./schema-engine "${args[@]}" "$command" >/dev/null 2>&1 || {
    echo "PostgreSQL smoke failed at $command" >&2
    exit 1
  }
done
