#!/usr/bin/env bash
# Test an exact tuple in clean, unprivileged checkouts. No production credentials.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
lock="$root/scripts/release/continuity-lock.json"
suite=${1:-}
tmp=$(mktemp -d)
trap 'rm -r -- "$tmp"' EXIT
jq -e 'keys==["Emberfold","HiveMem","Lucent"] and all(.[];test("^[0-9a-f]{40}$"))' "$lock" >/dev/null
if [[ -n $suite ]];then
  [[ $suite =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
  inputs="$root/releases/$suite.inputs.json"
  test -s "$inputs"
fi
verify() {
  local name=$1 want=$2 dir=$3
  [[ $(git -C "$dir" rev-parse HEAD) == "$want" ]] || { echo "Revision mismatch for $name" >&2; return 1; }
  [[ -z $(git -C "$dir" status --porcelain) ]] || { echo "Dirty checkout for $name" >&2; return 1; }
}
for name in Lucent Emberfold HiveMem;do
  dir="$tmp/$name"
  want=$(jq -er --arg name "$name" '.[$name]' "$lock")
  repo="https://github.com/HiveMagnus/$name.git"
  git init -q "$dir"
  git -C "$dir" fetch -q --no-tags --depth 1 "$repo" "$want"
  git -C "$dir" checkout -q --detach FETCH_HEAD
  verify "$name" "$want" "$dir"
  if verify "$name" "invalid" "$dir" 2>/dev/null;then echo 'Mismatch accepted' >&2;exit 1;fi
  if [[ -n $suite ]];then
    if [[ $name == Lucent ]];then
      version=$(jq -er '[.reviewedExtensions.entries[]|select(.name=="@hivemagnus/lucent")|.version]|unique|max_by(split(".")|map(tonumber)) // error("missing Lucent")' "$inputs")
    else
      version=$(jq -er --arg name "${name,,}" '.products[$name].version' "$inputs")
    fi
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
    git -C "$dir" fetch --quiet --no-tags --depth 1 "$repo" "refs/tags/v$version"
    [[ $(git -C "$dir" rev-parse 'FETCH_HEAD^{commit}') == "$want" ]] || { echo "$name v$version differs from tested revision" >&2;exit 1; }
  fi
  echo "$name $want"
done
cd "$tmp"
sha256sum Lucent/package-lock.json Emberfold/package-lock.json HiveMem/{ts-core,sdks/typescript,tooling/release}/package-lock.json HiveMem/sdks/python/requirements-test.txt
node --version
npm --version
python3 --version
if [[ -z ${PYTHON:-} || -n ${GITHUB_ACTIONS:-} ]];then
  python3 -m venv "$tmp/python"
  "$tmp/python/bin/python" -m pip install -q -r HiveMem/sdks/python/requirements-test.txt
  export PYTHON="$tmp/python/bin/python"
fi
"$PYTHON" -c 'import httpx; print("httpx",httpx.__version__)'
npm --prefix Emberfold ci --ignore-scripts
npm --prefix Emberfold run build
for part in ts-core sdks/typescript tooling/release;do npm --prefix "HiveMem/$part" ci --ignore-scripts;done
npm --prefix HiveMem run build
npm --prefix Lucent ci
npm --prefix Lucent run build
for name in Lucent Emberfold HiveMem;do
  verify "$name" "$(jq -er --arg name "$name" '.[$name]' "$lock")" "$tmp/$name"
done
bash Lucent/scripts/check-stack.sh "$tmp/Emberfold" "$tmp/HiveMem"
