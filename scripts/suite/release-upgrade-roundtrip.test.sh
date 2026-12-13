#!/usr/bin/env bash
# Get as far as the FROM controller's first init without a Docker daemon. The real-image
# workflow exercises later lifecycle steps with the actual signed controllers.
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fixture="$temporary/fixture"
mkdir -p "$fixture"/{scripts/suite,examples,releases} "$temporary/bin"
cp "$ROOT/scripts/suite/release-upgrade-roundtrip.sh" "$fixture/scripts/suite/"
cp "$ROOT/examples/installation.json" "$fixture/examples/"
cp "$ROOT/releases/3.25.9.json" "$ROOT/releases/4.0.1.json" "$fixture/releases/"
jq '.version="3.25.10"' "$fixture/releases/3.25.9.json" > "$fixture/releases/3.25.10.json"
jq '.version="4.0.2"' "$fixture/releases/4.0.1.json" > "$fixture/releases/4.0.2.json"
cat > "$temporary/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
exit 0
DOCKER
cat > "$fixture/hive.sh" <<'CONTROLLER'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == init ]]
printf 'Fixture controller received init\n'
exit 41
CONTROLLER
chmod +x "$temporary/bin/docker" "$fixture/hive.sh"
git -C "$fixture" init -q
git -C "$fixture" add .
git -C "$fixture" -c user.email=ci@example.com -c user.name=ci commit -qm fixture
for version in 3.25.9 3.25.10 4.0.1 4.0.2; do git -C "$fixture" tag "v$version"; done

fixture_config() { # NAME FROM TO PROFILE
  local directory="$temporary/$1" status=0
  PATH="$temporary/bin:$PATH" bash "$fixture/scripts/suite/release-upgrade-roundtrip.sh" \
    --from "$2" --to "$3" --profile "$4" --output "$directory" > "$directory.log" 2>&1 || status=$?
  if [[ "$status" != 41 ]] || ! grep -Fxq 'Fixture controller received init' "$directory.log"; then
    cat "$directory.log" >&2
    return 1
  fi
  cat "$directory"/config/*/installation.json
}

ops=$(fixture_config ops 4.0.1 4.0.2 core)
jq -e --slurpfile manifest "$fixture/releases/4.0.1.json" '
  .kind=="ops" and .tenant==.installation and .release=="4.0.1" and .profile=="core" and
  .console.bindAddress=="127.0.0.1" and (.firewall.operators|index("127.0.0.1/32")!=null) and
  .bootstrap.opsLinkCaFile==.bootstrap.certificateFile and
  (.components|keys)==($manifest[0].profiles.core|sort) and .components.hivexui=={host:"control"} and
  .components.magnus.envFile==(.hosts.control.directory+"/config/magnus.env") and
  .components["magnus-postgres"].envFile==null
' <<< "$ops" >/dev/null

suite=$(fixture_config suite 3.25.9 3.25.10 embermend)
jq -e '(.kind==null and .tenant==null and .profile=="custom" and .bootstrap.opsLinkCaFile==null) and
  (["embermend","embermend-worker","embermend-postgres","hivemem"]-(.components|keys)|length==0)' <<< "$suite" >/dev/null

if fixture_config retired 3.25.9 4.0.1 core 2>/dev/null; then
  echo 'Cross-kind upgrade started initialization' >&2
  exit 1
fi
grep -Fq 'does not support suite to ops' "$temporary/retired.log"
[[ ! -e "$temporary/retired/installation" ]]
printf 'Passed: upgrades preserve their installation kind and refuse Suite to Ops conversion before initialization.\n'
