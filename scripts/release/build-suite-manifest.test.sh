#!/usr/bin/env bash
# Builds a suite manifest from synthetic pinned digests, signs it with a throwaway key and
# runs the release checks over it, including the controller's own hive_manifest checks.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
repository=$root
trap 'rm -rf -- "$temporary"' EXIT
# Release builds require committed runtime bytes. Test the current source in a throwaway
# repository so contributors can run this gate before committing their runtime changes.
fixture=$temporary/source
mkdir -p "$fixture"
source "$root/scripts/suite/controller.sh"
while IFS= read -r file; do
  mkdir -p "$fixture/$(dirname -- "$file")"
  cp "$root/$file" "$fixture/$file"
done < <({ hive_runtime_files; printf '%s\n' scripts/release/codex-memory.mjs scripts/release/build-suite-manifest.mjs scripts/release/check-suite-release.sh \
  scripts/suite/release-contracts.mjs scripts/suite/suite-catalog.mjs scripts/suite/suite-catalog.json examples/installation.json; })
# The fixture controller's ingress does not allow the captured-skill review routes: the builder
# ships those only with Magnus 4.5.0 or newer, and most builds below pin an older Magnus on
# purpose. The pairing rule is tested further down by adding the route to this copy.
grep -q '"/api/v1/hermes-registry/held-captures"' "$fixture/deployment/Caddyfile" || { echo 'The ingress no longer names the captured-skill review route; update this fixture' >&2; exit 1; }
sed -i '\#"/api/v1/hermes-registry/held-captures"#d' "$fixture/deployment/Caddyfile"
git -C "$fixture" init -q
git -C "$fixture" add .
git -C "$fixture" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qm 'Synthetic release fixture'
root=$fixture
digest() { printf 'sha256:%064d' "$1"; }
jq -n '{schema:1,version:"9.9.9",user:"1000:1000",products:({
  "hive-registry":"hive-registry","ingress":"hive-ingress","oathweave":"oathweave","emberpath":"emberpath","hivemem":"hivemem",
  "hiveskills":"hiveskills","hivexui":"hivexui","magnus":"magnus-server","magnus-gateway":"magnus-fleet-gateway","cindertrace":"cindertrace",
  "chattermost":"chattermost","chat-migrator":"chattermost-migrator","emberfold":"emberfold"}|with_entries(.value={image:("ghcr.io/example/"+.value+":1.0.0"),version:"1.0.0",platforms:["linux/amd64","linux/arm64"]}))}' > "$temporary/inputs.json"
jq --arg digest "$(digest 7)" '.products|map_values(.image|sub(":[0-9.]+$";"@"+$digest))' "$temporary/inputs.json" > "$temporary/pinned.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/release.json" >/dev/null
# A Node rebuild changes the immutable image reference while preserving the product version.
for suffix in -node26.15.0 -node26.15.0-r2; do
  jq --arg suffix "$suffix" '.products.emberpath.image += $suffix' "$temporary/inputs.json" > "$temporary/node-rebuild-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/node-rebuild-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/node-rebuild.json" >/dev/null
  cmp "$temporary/release.json" "$temporary/node-rebuild.json"
done
for change in '.products.emberpath.image += "-node26.15"' '.products.emberpath.image += "-rc.1"' \
  '.products.emberpath.image += "-node26.15.0-r0"' '.products.emberpath.image += "-node26.15.0-r2" | .products.emberpath.version="1.0.1"'; do
  jq "$change" "$temporary/inputs.json" > "$temporary/bad-inputs.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then
    echo "An invalid product image tag passed: $change" >&2
    exit 1
  fi
done
# The production builder must still refuse uncommitted controller changes.
printf '\n' >> "$root/hive.sh"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/dirty.json" >/dev/null 2>&1; then echo 'An uncommitted controller was pinned' >&2; exit 1; fi
git -C "$root" checkout -- hive.sh
jq -e '
  .version=="9.9.9" and (.controllerSHA256|test("^[a-f0-9]{64}$")) and
  (.profiles.core|index("hive-registry"))!=null and (.profiles.full|index("hive-registry"))!=null and
  (.profiles.full|index("magnus-gateway"))==null and .components["magnus-gateway"]!=null and
  .components.ardentstudio==null and
  (.profiles.full|length)==18 and (.profiles.core|length)==9 and
  .components.chattermost.initialization.image==("ghcr.io/example/chattermost-migrator@"+("sha256:"+("0"*63)+"7")) and
  .components["magnus-postgres"].version=="17.11" and .components["cindertrace-postgres"].version=="18.6" and
  .components["oathweave-redis"].version=="8.2.10" and .components["hivemem-qdrant"].version=="1.18.3" and
  all(.components[]; .catalog!=null and (.image|test("@sha256:[a-f0-9]{64}$")))
' "$temporary/release.json" >/dev/null || { echo 'Generated manifest misses a reviewed contract' >&2; exit 1; }
openssl genpkey -algorithm ED25519 -out "$temporary/publisher.key" 2>/dev/null
openssl pkey -in "$temporary/publisher.key" -pubout -out "$temporary/publisher.pub"
openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$temporary/release.json" -out "$temporary/release.json.sig"
export HIVE_RELEASE_MANIFEST="$temporary/release.json" HIVE_RELEASE_INPUTS="$temporary/inputs.json" HIVE_RELEASE_TRUST="$temporary/publisher.pub"
"$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null
# A hand edit, a wrong key and a changed controller are all refused.
cp "$temporary/release.json" "$temporary/original.json"
jq '.components.emberpath.service.user="0:0"' "$temporary/original.json" > "$temporary/release.json"
openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$temporary/release.json" -out "$temporary/release.json.sig"
if "$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null 2>&1; then echo 'A hand-edited manifest passed' >&2; exit 1; fi
cp "$temporary/original.json" "$temporary/release.json"
openssl genpkey -algorithm ED25519 -out "$temporary/other.key" 2>/dev/null
openssl pkeyutl -sign -inkey "$temporary/other.key" -rawin -in "$temporary/release.json" -out "$temporary/release.json.sig"
if "$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null 2>&1; then echo 'A foreign signature passed' >&2; exit 1; fi
jq '.controllerSHA256=("0"*64)' "$temporary/original.json" > "$temporary/release.json"
openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$temporary/release.json" -out "$temporary/release.json.sig"
if "$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null 2>&1; then echo 'A different controller digest passed' >&2; exit 1; fi
# The Magnus agent package is pinned when the inputs name it, and only as Magnus's own version.
integrity="sha512-$(printf 'A%.0s' {1..86})=="
jq --arg integrity "$integrity" '.magnusAgent={name:"@hivemagnus/magnus-agent",version:"1.0.0",integrity:$integrity}' "$temporary/inputs.json" > "$temporary/agent-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/agent-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/agent.json" >/dev/null
jq -e --arg integrity "$integrity" '.components.magnus.agentPackage=={name:"@hivemagnus/magnus-agent",version:"1.0.0",integrity:$integrity}' "$temporary/agent.json" >/dev/null || { echo 'The agent package was not pinned' >&2; exit 1; }
for change in '.magnusAgent.version="1.0.1"' '.magnusAgent.name="magnus-agent"' '.magnusAgent.integrity="sha1-abc"' '.magnusAgent.extra=true'; do
  jq "$change" "$temporary/agent-inputs.json" > "$temporary/bad-inputs.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo "An invalid agent pin passed: $change" >&2; exit 1; fi
done
# The signed reviewed-extension list: written beside the manifest, pinned by SHA-256 and version,
# signed separately with the same (throwaway) publisher key, and checked as the agent would.
lucent_integrity="sha512-$(printf 'L%.0s' {1..86})=="
entry() { jq -nc --arg integrity "$lucent_integrity" --arg version "${1:-0.2.3}" '{name:"@hivemagnus/lucent",version:$version,core:"3.8.3",integrity:$integrity,packageTreeSha256:("ab"*32)}'; }
jq --argjson entry "$(entry)" '.reviewedExtensions={version:3,issued:"2026-12-01T00:00:00Z",entries:[$entry]}' "$temporary/agent-inputs.json" > "$temporary/list-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/list-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/list.json" >/dev/null
list=$temporary/list.reviewed-extensions.json
jq -e --argjson entry "$(entry)" '.=={schema:1,version:3,issued:"2026-12-01T00:00:00Z",entries:[$entry]}' "$list" >/dev/null || { echo 'The reviewed-extension list was not written as the contract says' >&2; exit 1; }
jq -e --arg sha "$(sha256sum "$list" | cut -d' ' -f1)" '.components.magnus.reviewedExtensions=={version:3,sha256:$sha}' "$temporary/list.json" >/dev/null || { echo 'The manifest does not pin the list' >&2; exit 1; }
diff <(jq -S 'del(.components.magnus.reviewedExtensions)' "$temporary/list.json") <(jq -S . "$temporary/agent.json") >&2 || { echo 'The list changed more of the manifest than its pin' >&2; exit 1; }
# Inputs naming a path take the list's exact bytes.
cp "$list" "$temporary/given-list.json"
jq '.reviewedExtensions="given-list.json"' "$temporary/agent-inputs.json" > "$temporary/path-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/path-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/path.json" >/dev/null
cmp "$temporary/path.json" "$temporary/list.json" && cmp "$temporary/path.reviewed-extensions.json" "$list" || { echo 'A list given by path was not pinned byte for byte' >&2; exit 1; }
sign() { openssl pkeyutl -sign -inkey "${2:-$temporary/publisher.key}" -rawin -in "$1" -out "$1.sig"; }
sign "$temporary/list.json"; sign "$list"
list_check() { HIVE_RELEASE_MANIFEST="$temporary/list.json" HIVE_RELEASE_INPUTS="$temporary/list-inputs.json" "$root/scripts/release/check-suite-release.sh" 9.9.9 "$@"; }
list_check > "$temporary/list-check.log" || { cat "$temporary/list-check.log" >&2; echo 'A signed and pinned list was refused' >&2; exit 1; }
grep -q 'reviewed extensions: list 3 (1 entries) signed and pinned' "$temporary/list-check.log" || { echo 'The list check was not reported' >&2; exit 1; }
# Tampering, a foreign or missing signature and a list the manifest does not pin are refused.
cp "$list" "$temporary/list.original"; cp "$list.sig" "$temporary/list.sig.original"
jq '.entries[0].version="0.2.4"' "$temporary/list.original" > "$list"
if list_check >/dev/null 2>&1; then echo 'A tampered list passed' >&2; exit 1; fi
sign "$list"
if list_check > "$temporary/list-check.log" 2>&1; then echo 'A re-signed list that the manifest does not pin passed' >&2; exit 1; fi
grep -q 'differ' "$temporary/list-check.log" || { cat "$temporary/list-check.log" >&2; echo 'The pin mismatch was not named' >&2; exit 1; }
cp "$temporary/list.original" "$list"; sign "$list" "$temporary/other.key"
if list_check > "$temporary/list-check.log" 2>&1; then echo 'A list signed by another key passed' >&2; exit 1; fi
grep -q 'Reviewed-extension list signature verification failed' "$temporary/list-check.log" || { echo 'The list signature failure was not named' >&2; exit 1; }
rm "$list.sig"
if list_check >/dev/null 2>&1; then echo 'A list without a signature passed' >&2; exit 1; fi
cp "$temporary/list.sig.original" "$list.sig"
# A manifest whose pinned SHA-256 differs from the list (signed after a hand edit) is refused by the rebuild.
jq '.components.magnus.reviewedExtensions.sha256=("0"*64)' "$temporary/list.json" > "$temporary/list-edited.json"
cp "$temporary/list.json" "$temporary/list.json.original"; mv "$temporary/list-edited.json" "$temporary/list.json"; sign "$temporary/list.json"
if list_check >/dev/null 2>&1; then echo 'A manifest pinning other list bytes passed' >&2; exit 1; fi
mv "$temporary/list.json.original" "$temporary/list.json"; sign "$temporary/list.json"
list_check >/dev/null || { echo 'The restored list release was refused' >&2; exit 1; }
# A list without the manifest pin is refused, and so is a release without the list it pins.
mv "$list" "$temporary/list.hidden"
if list_check >/dev/null 2>&1; then echo 'A release without its pinned list passed' >&2; exit 1; fi
mv "$temporary/list.hidden" "$list"
cp "$list" "$temporary/release.reviewed-extensions.json"
if "$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null 2>&1; then echo 'An unpinned list beside a manifest passed' >&2; exit 1; fi
rm "$temporary/release.reviewed-extensions.json"
# --registry compares every entry's integrity with the npm registry (registry and npm stubbed).
mkdir -p "$temporary/npm-bin"
printf '#!/usr/bin/env bash\n[[ "$*" == *"view --registry=https://registry.npmjs.org/ @hivemagnus/lucent@0.2.3 dist.integrity"* ]] || exit 1\nprintf "%%s\\n" "${NPM_INTEGRITY:?}"\n' > "$temporary/npm-bin/npm"
cat > "$temporary/npm-bin/docker" <<'STUB'
#!/usr/bin/env bash
digest=sha256:$(printf '%064d' 7)
case "$*" in
  'buildx version') exit 0;;
  *'{{json .Manifest.Digest}}'*) printf '"%s"\n' "$digest";;
  *'{{json .Manifest}}'*) printf '{"digest":"%s","manifests":[{"platform":{"os":"linux","architecture":"amd64"}},{"platform":{"os":"linux","architecture":"arm64"}}]}\n' "$digest";;
  *) exit 1;;
esac
STUB
chmod +x "$temporary/npm-bin/npm" "$temporary/npm-bin/docker"
PATH="$temporary/npm-bin:$PATH" NPM_INTEGRITY=$lucent_integrity list_check --registry > "$temporary/npm.log" 2>&1 || { cat "$temporary/npm.log" >&2; echo 'A published integrity was refused' >&2; exit 1; }
grep -q 'npm: @hivemagnus/lucent@0.2.3' "$temporary/npm.log" || { cat "$temporary/npm.log" >&2; echo 'The npm integrity check did not run' >&2; exit 1; }
if PATH="$temporary/npm-bin:$PATH" NPM_INTEGRITY="sha512-$(printf 'X%.0s' {1..86})==" list_check --registry > "$temporary/npm.log" 2>&1; then echo 'A different npm integrity passed' >&2; exit 1; fi
grep -q 'the npm registry integrity differs' "$temporary/npm.log" || { cat "$temporary/npm.log" >&2; echo 'The npm integrity mismatch was not named' >&2; exit 1; }
# Invalid lists and inputs are refused before anything is written.
for change in '.reviewedExtensions.version=0' '.reviewedExtensions.version=1.5' '.reviewedExtensions.entries=[]' '.reviewedExtensions.issued="2026-12-01 00:00"' \
  '.reviewedExtensions.entries[0].integrity="sha1-abc"' '.reviewedExtensions.entries[0].packageTreeSha256="AB"' '.reviewedExtensions.entries[0].name="lucent"' \
  '.reviewedExtensions.entries[0].core="3.8"' '.reviewedExtensions.entries[0].extra=1' '.reviewedExtensions.entries+=[.reviewedExtensions.entries[0]]' '.reviewedExtensions.extra=1' 'del(.magnusAgent)'; do
  jq "$change" "$temporary/list-inputs.json" > "$temporary/bad-inputs.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo "An invalid reviewed-extension list passed: $change" >&2; exit 1; fi
done
# --check never rewrites the list: a different list than the inputs describe is refused.
jq --argjson entry "$(entry 0.2.4)" '.reviewedExtensions.entries=[$entry]' "$temporary/list-inputs.json" > "$temporary/bad-inputs.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --check --inputs "$temporary/bad-inputs.json" --output "$temporary/list.json" >/dev/null 2>&1; then echo 'A list that differs from the inputs passed --check' >&2; exit 1; fi
cmp "$list" "$temporary/list.original" || { echo '--check rewrote the list' >&2; exit 1; }
# Manifests without the field (3.20.x and earlier) are checked as before.
[[ ! -e "$temporary/release.reviewed-extensions.json" ]] && jq -e '.components.magnus.reviewedExtensions==null' "$temporary/original.json" >/dev/null || { echo 'A release without a list gained one' >&2; exit 1; }
# Withdrawn releases are carried, sorted, by the signed manifest; invalid lists are refused.
mkdir -p "$root/releases"
for version in 3.2.1 3.12.8 3.12.9; do printf '{"version":"%s"}\n' "$version" > "$root/releases/$version.json"; done
git -C "$root" add releases && git -C "$root" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qm 'Synthetic releases'
jq '.withdrawn=[{version:"3.12.8",action:"refuse",reason:"Signed but never published",replacement:"3.12.9"},{version:"3.2.1",action:"warn",reason:"Failed its release scan"}]' "$temporary/inputs.json" > "$temporary/withdrawn-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/withdrawn-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/withdrawn.json" >/dev/null
jq -e '.withdrawn==[{version:"3.2.1",action:"warn",reason:"Failed its release scan"},{version:"3.12.8",action:"refuse",reason:"Signed but never published",replacement:"3.12.9"}]' "$temporary/withdrawn.json" >/dev/null || { echo 'The withdrawn releases were not carried' >&2; exit 1; }
diff <(jq -S 'del(.withdrawn)' "$temporary/withdrawn.json") <(jq -S . "$temporary/original.json") >&2 || { echo 'withdrawn changed more than the list' >&2; exit 1; }
for change in '.withdrawn=[]' '.withdrawn=[{version:"9.9.9",action:"refuse",reason:"x"}]' '.withdrawn=[{version:"1.9.9",action:"refuse",reason:"x"}]' '.withdrawn=[{version:"3.12.8",action:"delete",reason:"x"}]' '.withdrawn=[{version:"3.12.8",action:"refuse",reason:""}]' '.withdrawn=[{version:"3.12.8",action:"refuse",reason:"x",extra:1}]' '.withdrawn=[{version:"3.12.8",action:"refuse",reason:"x",replacement:"3.12.7"}]' '.withdrawn=[{version:"3.12.8",action:"refuse",reason:"x"},{version:"3.12.8",action:"warn",reason:"y"}]'; do
  jq "$change" "$temporary/inputs.json" > "$temporary/bad-inputs.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo "An invalid withdrawn list passed: $change" >&2; exit 1; fi
done
# The list is cumulative: a later release must keep every entry of the newest earlier manifest.
printf '{"version":"9.9.8","withdrawn":[{"version":"3.12.8","action":"refuse","reason":"x"}]}\n' > "$root/releases/9.9.8.json"
git -C "$root" add releases && git -C "$root" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qm 'Synthetic withdrawal'
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'A withdrawal was dropped' >&2; exit 1; fi
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/withdrawn-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/withdrawn.json" >/dev/null
git -C "$root" rm -q releases/9.9.8.json && git -C "$root" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qm 'Drop synthetic withdrawal'
# List versions only grow from one release to the next; the same version keeps the same bytes.
jq -n --arg sha "$(sha256sum "$list" | cut -d' ' -f1)" '{version:"9.9.8",components:{magnus:{reviewedExtensions:{version:3,sha256:$sha}}}}' > "$root/releases/9.9.8.json"
git -C "$root" add releases && git -C "$root" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qm 'Synthetic list release'
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/list-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/same.json" >/dev/null || { echo 'The same list in the next release was refused' >&2; exit 1; }
jq '.reviewedExtensions.version=2' "$temporary/list-inputs.json" > "$temporary/bad-inputs.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" > /dev/null 2> "$temporary/bad.log"; then echo 'A lower list version passed' >&2; exit 1; fi
grep -q 'is lower than 3 in 9.9.8' "$temporary/bad.log" || { cat "$temporary/bad.log" >&2; echo 'The lower list version was not named' >&2; exit 1; }
jq --argjson entry "$(entry 0.2.4)" '.reviewedExtensions.entries=[$entry]' "$temporary/list-inputs.json" > "$temporary/bad-inputs.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'Other bytes under the same list version passed' >&2; exit 1; fi
jq --argjson entry "$(entry 0.2.4)" '.reviewedExtensions.version=4 | .reviewedExtensions.entries+=[$entry]' "$temporary/list-inputs.json" > "$temporary/next-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/next-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/next.json" >/dev/null || { echo 'A higher list version was refused' >&2; exit 1; }
git -C "$root" rm -q releases/9.9.8.json && git -C "$root" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qm 'Drop synthetic list release'
# Ardent Project Studio is offered when the inputs name its image, and no profile selects it.
jq '.products.ardentstudio={image:"ghcr.io/example/ardent-studio:0.1.0",version:"0.1.0",platforms:["linux/amd64","linux/arm64"]}' "$temporary/inputs.json" > "$temporary/studio-inputs.json"
jq --arg digest "$(digest 7)" '.ardentstudio=("ghcr.io/example/ardent-studio@"+$digest)' "$temporary/pinned.json" > "$temporary/studio-pinned.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/studio-inputs.json" --pinned "$temporary/studio-pinned.json" --output "$temporary/studio.json" >/dev/null
jq -e '
  .components.ardentstudio as $studio |
  $studio.kind=="application" and $studio.storageFormat=="ardentstudio-v1" and $studio.version=="0.1.0" and
  $studio.image==("ghcr.io/example/ardent-studio@sha256:"+("0"*63)+"7") and $studio.service.user=="1000:1000" and
  $studio.service.healthcheck.test==["CMD","node","/app/healthcheck.mjs"] and ($studio|has("requiresLocal")|not) and
  $studio.catalog.consoleSection=="studio" and $studio.catalog.connection.consolePath=="/studio" and
  $studio.catalog.connection.browserPrefix=="/api/ardentstudio" and $studio.catalog.dependencies==["magnus","oathweave","hivemem"] and
  all(.profiles[]; index("ardentstudio")==null) and (.profiles.full|length)==18
' "$temporary/studio.json" >/dev/null || { echo 'The Ardent Project Studio contract is not the reviewed one' >&2; exit 1; }
diff <(jq 'del(.components.ardentstudio)' "$temporary/studio.json") <(jq . "$temporary/original.json") >/dev/null || { echo 'Offering Ardent Project Studio changed another component' >&2; exit 1; }
jq '.products["unreviewed-product"]=.products.ardentstudio' "$temporary/studio-inputs.json" > "$temporary/bad-inputs.json"
jq '.["unreviewed-product"]=.ardentstudio' "$temporary/studio-pinned.json" > "$temporary/bad-pinned.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/bad-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'An unknown product image passed' >&2; exit 1; fi
# Crossing Studio schema 17 must rehearse a migration and roll back via the backup.
jq '.products.ardentstudio |= (.version="0.12.0" | .image="ghcr.io/example/ardent-studio:0.12.0")' "$temporary/studio-inputs.json" > "$temporary/studio-upgrade-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/studio-upgrade-inputs.json" --pinned "$temporary/studio-pinned.json" --output "$temporary/studio-upgrade.json" >/dev/null
jq -e '.components.ardentstudio | .storageFormat=="ardentstudio-schema-17" and
  .readableFormats==[.storageFormat] and .migration=={from:"ardentstudio-v1",command:["migrate","--backup-dir","/data/migration-backups"]}' "$temporary/studio-upgrade.json" >/dev/null
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/studio.json" "$temporary/studio-upgrade.json") == ardentstudio ]] || { echo 'Studio rollback must restore the pre-migration data' >&2; exit 1; }
for studio_version in 0.13.2 0.14.0; do
  jq --arg version "$studio_version" '
    .products.ardentstudio |= (.version=$version | .image=("ghcr.io/example/ardent-studio:"+$version)) |
    .products.oathweave.version="2.10.0" | .products.magnus.version="4.5.0"
  ' "$temporary/studio-inputs.json" > "$temporary/studio-split-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/studio-split-inputs.json" \
    --pinned "$temporary/studio-pinned.json" --output "$temporary/studio-$studio_version.json" >/dev/null
done
jq -e '.components.ardentstudio | .storageFormat=="ardentstudio-schema-18" and
  .readableFormats==[.storageFormat] and .migration=={from:"ardentstudio-schema-17",command:["migrate","--backup-dir","/data/migration-backups"]}' "$temporary/studio-0.14.0.json" >/dev/null
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/studio-0.13.2.json" "$temporary/studio-0.14.0.json") == ardentstudio ]] || { echo 'Studio schema 18 rollback must restore the pre-migration data' >&2; exit 1; }
# Explicit hardened datastore selection preserves historical defaults and declares each
# collation transition. Test input failures before any network or host mutation.
jq '.datastoreProfile="runtime-2026-11" | .version="3.2.1"' "$temporary/inputs.json" > "$temporary/runtime-inputs.json"
jq --arg redis "ghcr.io/cheftaco/hive-redis@$(digest 8)" --arg qdrant "ghcr.io/cheftaco/hive-qdrant@$(digest 9)" \
  --arg pg17 "ghcr.io/cheftaco/hive-postgres@$(digest 10)" --arg pg18 "ghcr.io/cheftaco/hive-postgres@$(digest 11)" \
  '.+{"datastore:redis":$redis,"datastore:qdrant":$qdrant,"datastore:postgres17":$pg17,"datastore:postgres18":$pg18}' \
  "$temporary/pinned.json" > "$temporary/runtime-pinned.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.2.1 --inputs "$temporary/runtime-inputs.json" --pinned "$temporary/runtime-pinned.json" --output "$temporary/runtime.json" >/dev/null
jq -e --slurpfile old "$temporary/original.json" --slurpfile pinned "$temporary/runtime-pinned.json" '
  (.components as $components | all(["magnus-postgres","chattermost-postgres","cindertrace-postgres"][]; . as $name |
    $components[$name].storageFormat==($old[0].components[$name].storageFormat+"-runtime2") and
    $components[$name].readableFormats==[$components[$name].storageFormat] and
    $components[$name].migration=={from:$old[0].components[$name].storageFormat,command:["hive-pg-reconcile"]} and
    (($old[0].components[$name].readableFormats // [])|index($components[$name].storageFormat))==null)) and
  .components["magnus-postgres"].image==$pinned[0]["datastore:postgres17"] and
  .components["chattermost-postgres"].image==$pinned[0]["datastore:postgres17"] and
  .components["cindertrace-postgres"].image==$pinned[0]["datastore:postgres18"] and
  all(.components|to_entries[]|select(.key|endswith("-redis")); .value.image==$pinned[0]["datastore:redis"] and .value.storageFormat=="redis-aof-v1") and
  .components["hivemem-qdrant"].image==$pinned[0]["datastore:qdrant"] and
  .components["hivemem-qdrant"].storageFormat=="qdrant-v1.18.1" and
  .components["magnus-postgres"].version=="17.11" and .components["cindertrace-postgres"].version=="18.6"
' "$temporary/runtime.json" >/dev/null || { echo 'The hardened datastore migration contract is incomplete' >&2; exit 1; }
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.2.1 --check --inputs "$temporary/runtime-inputs.json" --output "$temporary/runtime.json" >/dev/null
# A patched library selects new immutable images without rewriting historical tags or
# changing the already reviewed collation/storage transition.
node --input-type=module - "$root/scripts/suite/release-contracts.mjs" <<'NODE'
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
const { datastoreProfileReferences: references } = await import(pathToFileURL(process.argv[2]));
const old = references('runtime-2026-11'), patched = references('runtime-2026-11-xslt');
assert.equal(old['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.11-3');
assert.equal(old['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.6-3');
assert.equal(patched['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.11-4');
assert.equal(patched['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.6-4');
assert.deepEqual(patched['datastore:redis'], old['datastore:redis']);
assert.deepEqual(patched['datastore:qdrant'], old['datastore:qdrant']);
NODE
jq '.datastoreProfile="runtime-2026-11-xslt"' "$temporary/runtime-inputs.json" > "$temporary/patched-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.2.1 --inputs "$temporary/patched-inputs.json" --pinned "$temporary/runtime-pinned.json" --output "$temporary/patched.json" >/dev/null
cmp "$temporary/runtime.json" "$temporary/patched.json" || { echo 'The library patch changed the storage or product contract' >&2; exit 1; }
# A PostgreSQL security minor release selects new immutable images for the same majors.
# Only the datastore image and recorded minor version change: the storage format, readable
# formats and explicit reconciliation stay exactly the xslt profile's, so an upgrade from it
# needs no storage transition. Superseded profiles are refused for later suite releases.
node --input-type=module - "$root/scripts/suite/release-contracts.mjs" <<'NODE'
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
const { datastoreProfileReferences: references, assertDatastoreProfileCurrent: current } = await import(pathToFileURL(process.argv[2]));
const xslt = references('runtime-2026-11-xslt'), minor = references('runtime-2026-11-pg1712');
assert.equal(xslt['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.11-4');
assert.equal(xslt['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.6-4');
assert.equal(minor['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.12-1');
assert.equal(minor['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.7-1');
assert.equal(minor['datastore:postgres17'].version, '17.12');
assert.equal(minor['datastore:postgres18'].version, '18.7');
assert.deepEqual(minor['datastore:redis'], xslt['datastore:redis']);
assert.deepEqual(minor['datastore:qdrant'], xslt['datastore:qdrant']);
for (const version of ['3.2.1', '3.6.1']) current(version, 'runtime-2026-11-xslt');
current('3.2.1', 'runtime-2026-11');
for (const version of ['3.6.2', '3.7.0', '4.0.0']) assert.throws(() => current(version, 'runtime-2026-11-xslt'), /superseded/);
assert.throws(() => current('3.3.0', 'runtime-2026-11'), /superseded/);
current('3.7.0', 'runtime-2026-11-pg1712');
assert.throws(() => current('3.8.0', 'runtime-2026-11-pg1712'), /superseded/);
// The libxslt patch of the same minor releases: new immutable PostgreSQL tags only.
const patch = references('runtime-2026-11-pg1712-xslt');
assert.equal(patch['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.12-2');
assert.equal(patch['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.7-2');
assert.equal(patch['datastore:postgres17'].version, minor['datastore:postgres17'].version);
assert.equal(patch['datastore:postgres18'].version, minor['datastore:postgres18'].version);
assert.deepEqual(patch['datastore:redis'], minor['datastore:redis']);
assert.deepEqual(patch['datastore:qdrant'], minor['datastore:qdrant']);
current('3.14.0', 'runtime-2026-11-pg1712-xslt');
assert.throws(() => current('3.14.1', 'runtime-2026-11-pg1712-xslt'), /superseded/);
// The Zstandard patch of the same minor releases: new immutable PostgreSQL tags only.
const zstd = references('runtime-2026-11-pg1712-zstd');
assert.equal(zstd['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.12-3');
assert.equal(zstd['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.7-3');
assert.equal(zstd['datastore:postgres17'].version, patch['datastore:postgres17'].version);
assert.equal(zstd['datastore:postgres18'].version, patch['datastore:postgres18'].version);
assert.deepEqual(zstd['datastore:redis'], patch['datastore:redis']);
assert.deepEqual(zstd['datastore:qdrant'], patch['datastore:qdrant']);
current('3.14.3', 'runtime-2026-11-pg1712-zstd');
assert.throws(() => current('3.15.0', 'runtime-2026-11-pg1712-zstd'), /superseded/);
// The OpenSSL patch of the Redis image: a new immutable Redis tag only.
const openssl = references('runtime-2026-11-pg1712-zstd-openssl');
assert.equal(openssl['datastore:redis'].image, 'ghcr.io/cheftaco/hive-redis:8.2.10-3');
assert.equal(openssl['datastore:redis'].version, zstd['datastore:redis'].version);
assert.deepEqual(openssl['datastore:qdrant'], zstd['datastore:qdrant']);
assert.deepEqual(openssl['datastore:postgres17'], zstd['datastore:postgres17']);
assert.deepEqual(openssl['datastore:postgres18'], zstd['datastore:postgres18']);
current('3.21.2', 'runtime-2026-11-pg1712-zstd-openssl');
assert.throws(() => current('3.21.3', 'runtime-2026-11-pg1712-zstd-openssl'), /superseded/);
// OpenSSL 3.5.10 in the Redis image: a new immutable Redis tag only.
const openssl3510 = references('runtime-2026-11-pg1712-zstd-openssl3510');
assert.equal(openssl3510['datastore:redis'].image, 'ghcr.io/cheftaco/hive-redis:8.2.10-4');
assert.equal(openssl3510['datastore:redis'].version, openssl['datastore:redis'].version);
assert.deepEqual(openssl3510['datastore:qdrant'], openssl['datastore:qdrant']);
assert.deepEqual(openssl3510['datastore:postgres17'], openssl['datastore:postgres17']);
assert.deepEqual(openssl3510['datastore:postgres18'], openssl['datastore:postgres18']);
current('3.21.2', 'runtime-2026-11-pg1712-zstd-openssl3510');
assert.throws(() => current('3.21.3', 'runtime-2026-11-pg1712-zstd-openssl3510'), /superseded/);
// OpenSSL 4.0.4 in the PostgreSQL and Qdrant images: new immutable tags of the same versions.
const openssl404 = references('runtime-2026-12-openssl404');
assert.deepEqual(openssl404['datastore:redis'], openssl3510['datastore:redis']);
assert.equal(openssl404['datastore:qdrant'].image, 'ghcr.io/cheftaco/hive-qdrant:1.18.3-4');
assert.equal(openssl404['datastore:qdrant'].version, openssl3510['datastore:qdrant'].version);
assert.equal(openssl404['datastore:postgres17'].image, 'ghcr.io/cheftaco/hive-postgres:17.12-4');
assert.equal(openssl404['datastore:postgres17'].version, openssl3510['datastore:postgres17'].version);
assert.equal(openssl404['datastore:postgres18'].image, 'ghcr.io/cheftaco/hive-postgres:18.7-4');
assert.equal(openssl404['datastore:postgres18'].version, openssl3510['datastore:postgres18'].version);
current('3.25.4', 'runtime-2026-12-openssl404');
assert.throws(() => current('3.25.5', 'runtime-2026-12-openssl404'), /superseded/);
const organization = references('runtime-2026-12-openssl404-hivemagnus');
for (const [name, spec] of Object.entries(openssl404)) {
  assert.deepEqual(organization[name], { ...spec, image: spec.image.replace('ghcr.io/cheftaco/', 'ghcr.io/hivemagnus/') });
}
current('3.25.4', 'runtime-2026-12-openssl404-hivemagnus');
assert.throws(() => current('3.25.5', 'runtime-2026-12-openssl404-hivemagnus'), /superseded/);
const wolfi = references('runtime-2026-12-wolfi');
const { 'datastore:redis': redis, ...otherDatastores } = organization;
assert.equal(redis.version, '8.2.10');
assert.deepEqual(wolfi, {
  ...otherDatastores,
  'datastore:redis': { ...redis, image: 'ghcr.io/hivemagnus/hive-redis:8.2.12-1', version: '8.2.12' },
});
current('3.25.5', 'runtime-2026-12-wolfi');
current('4.0.14', 'runtime-2026-12-wolfi');
assert.throws(() => current('4.0.15', 'runtime-2026-12-wolfi'), /superseded/);
current('4.0.15', 'runtime-2026-12-zstd160');
assert.deepEqual(references('runtime-2026-12-zstd160'), {
  ...wolfi,
  'datastore:postgres17': { ...wolfi['datastore:postgres17'], image: 'ghcr.io/hivemagnus/hive-postgres:17.12-5' },
  'datastore:postgres18': { ...wolfi['datastore:postgres18'], image: 'ghcr.io/hivemagnus/hive-postgres:18.7-5' },
  'datastore:qdrant': { ...wolfi['datastore:qdrant'], image: 'ghcr.io/hivemagnus/hive-qdrant:1.18.3-5' },
});
NODE
jq '.datastoreProfile="runtime-2026-11-xslt"' "$temporary/inputs.json" > "$temporary/xslt-inputs.json"
jq '.datastoreProfile="runtime-2026-11-pg1712"' "$temporary/inputs.json" > "$temporary/minor-inputs.json"
jq --arg pg17 "ghcr.io/cheftaco/hive-postgres@$(digest 12)" --arg pg18 "ghcr.io/cheftaco/hive-postgres@$(digest 13)" \
  '.+{"datastore:postgres17":$pg17,"datastore:postgres18":$pg18}' "$temporary/runtime-pinned.json" > "$temporary/minor-pinned.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/xslt-inputs.json" --pinned "$temporary/runtime-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'A superseded datastore profile passed for a later release' >&2; exit 1; fi
jq '.version="3.6.1"' "$temporary/xslt-inputs.json" > "$temporary/xslt-historical.json"
jq '.version="3.6.1"' "$temporary/minor-inputs.json" > "$temporary/minor-historical.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.6.1 --inputs "$temporary/xslt-historical.json" --pinned "$temporary/runtime-pinned.json" --output "$temporary/xslt.json" >/dev/null
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.6.1 --inputs "$temporary/minor-historical.json" --pinned "$temporary/minor-pinned.json" --output "$temporary/minor-same.json" >/dev/null
jq '.version="3.7.0"' "$temporary/minor-inputs.json" > "$temporary/minor-370.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.7.0 --inputs "$temporary/minor-370.json" --pinned "$temporary/minor-pinned.json" --output "$temporary/minor.json" >/dev/null
jq -e --slurpfile pinned "$temporary/minor-pinned.json" '
  .components["magnus-postgres"].image==$pinned[0]["datastore:postgres17"] and .components["chattermost-postgres"].image==$pinned[0]["datastore:postgres17"] and
  .components["cindertrace-postgres"].image==$pinned[0]["datastore:postgres18"] and
  .components["magnus-postgres"].version=="17.12" and .components["chattermost-postgres"].version=="17.12" and .components["cindertrace-postgres"].version=="18.7"
' "$temporary/minor.json" >/dev/null || { echo 'The PostgreSQL minor profile did not select its images' >&2; exit 1; }
strip='del(.components[]|select(.kind=="datastore" and (.image|startswith("ghcr.io/cheftaco/hive-postgres@")))|.image,.version)'
cmp <(jq -S "$strip" "$temporary/xslt.json") <(jq -S "$strip" "$temporary/minor-same.json") || { echo 'The PostgreSQL minor release changed a storage or product contract' >&2; exit 1; }
jq '.datastoreProfile="runtime-2026-11-pg1712-xslt" | .version="3.6.1"' "$temporary/inputs.json" > "$temporary/patch-inputs.json"
jq --arg pg17 "ghcr.io/cheftaco/hive-postgres@$(digest 14)" --arg pg18 "ghcr.io/cheftaco/hive-postgres@$(digest 15)" \
  '.+{"datastore:postgres17":$pg17,"datastore:postgres18":$pg18}' "$temporary/runtime-pinned.json" > "$temporary/patch-pinned.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 3.6.1 --inputs "$temporary/patch-inputs.json" --pinned "$temporary/patch-pinned.json" --output "$temporary/patch-same.json" >/dev/null
cmp <(jq -S "$strip" "$temporary/minor-same.json") <(jq -S "$strip" "$temporary/patch-same.json") || { echo 'The PostgreSQL library patch changed a storage or product contract' >&2; exit 1; }
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/minor-inputs.json" --pinned "$temporary/minor-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'The superseded PostgreSQL minor profile passed for a later release' >&2; exit 1; fi
for profile in unknown legacy null; do
  jq --arg profile "$profile" '.datastoreProfile=(if $profile=="null" then null else $profile end)' "$temporary/runtime-inputs.json" > "$temporary/bad-inputs.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 3.2.1 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/runtime-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'An unknown datastore profile passed' >&2; exit 1; fi
done
for mutation in 'del(.["datastore:postgres17"])' '.["datastore:redis"]="ghcr.io/example/other@sha256:"+("a"*64)'; do
  jq "$mutation" "$temporary/runtime-pinned.json" > "$temporary/bad-pinned.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 3.2.1 --inputs "$temporary/runtime-inputs.json" --pinned "$temporary/bad-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'An incomplete or foreign datastore pin passed' >&2; exit 1; fi
done
# Emberpath 2.2.0 and HiveSkills 1.5.0 change their product data formats. Their upgrade is an
# explicit storage transition running each product's own migrate; older pins stay unchanged.
jq -e '.components.emberpath.storageFormat=="emberpath-v1" and .components.hiveskills.storageFormat=="hiveskills-v1" and
  (.components.emberpath|has("migration") or has("readableFormats")|not) and (.components.hiveskills|has("migration") or has("readableFormats")|not)' \
  "$temporary/original.json" >/dev/null || { echo 'Older product pins gained a data format transition' >&2; exit 1; }
# Emberpath 2.6.0's managed-format-3 migrates from managed-format-2.
for versions in '2.1.0 1.4.0 emberpath-v1 hiveskills-v1' '2.2.0 1.4.0 emberpath-managed-format-2 hiveskills-v1' '2.1.0 1.5.0 emberpath-v1 hiveskills-managed-format-3' '2.3.1 1.5.0 emberpath-managed-format-2 hiveskills-managed-format-3' '2.5.4 1.9.0 emberpath-managed-format-2 hiveskills-managed-format-3' '2.6.0 1.9.0 emberpath-managed-format-3 hiveskills-managed-format-3' '2.7.1 1.9.0 emberpath-managed-format-3 hiveskills-managed-format-3'; do
  read -r router skills router_format skills_format <<< "$versions"
  router_from=emberpath-v1; [[ "$router_format" != emberpath-managed-format-3 ]] || router_from=emberpath-managed-format-2
  jq --arg router "$router" --arg skills "$skills" '.products.emberpath.version=$router | .products.hiveskills.version=$skills' "$temporary/inputs.json" > "$temporary/format-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/format-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/format.json" >/dev/null
  jq -e --arg router "$router_format" --arg skills "$skills_format" --arg router_from "$router_from" '
    def transition($name; $format; $from):
      .components[$name] as $c | $c.storageFormat==$format and
      (if $format==$from then ($c|has("migration") or has("readableFormats")|not)
       else $c.readableFormats==[$format] and $c.migration=={from:$from,command:["migrate","--backup-dir","/data/migration-backups"]} end);
    transition("emberpath"; $router; $router_from) and transition("hiveskills"; $skills; "hiveskills-v1")
  ' "$temporary/format.json" >/dev/null || { echo "The product data format contract is wrong for $versions" >&2; exit 1; }
  diff <(jq 'del(.components.emberpath, .components.hiveskills)' "$temporary/format.json") <(jq 'del(.components.emberpath, .components.hiveskills)' "$temporary/original.json") >/dev/null || { echo 'A product data format changed another component' >&2; exit 1; }
done
# HiveSkills 1.10.0 moves from managed-format-3 to -5, and Oathweave 2.5.0 from oathweave-v1 to
# managed-format-2, each with its own migrate; earlier pins keep their formats. Oathweave 2.10.0
# (the key store migration) moves from managed-format-2 to -3; 2.9.3 stays on -2.
compact_verifier_pins='
  .products["hive-registry"].version="1.8.2" |
  .products.emberpath.version="2.14.1" |
  .products.hivemem.version="1.15.2" |
  .products.hiveskills.version="1.13.1" |
  .products.magnus.version="4.5.2" |
  .products["magnus-gateway"].version="4.5.2" |
  .products.cindertrace.version="0.13.1" |
  .products.chattermost.version="0.13.2" |
  .products.emberfold.version="0.8.1"'
for versions in '1.9.1 2.4.0 hiveskills-managed-format-3 oathweave-v1' '1.10.0 2.4.0 hiveskills-managed-format-5 oathweave-v1' '1.11.1 2.5.0 hiveskills-managed-format-5 oathweave-managed-format-2' '1.11.1 2.6.0 hiveskills-managed-format-5 oathweave-managed-format-2' '1.12.0 2.6.0 hiveskills-managed-format-6 oathweave-managed-format-2' '1.13.0 2.6.0 hiveskills-managed-format-6 oathweave-managed-format-2' '2.0.0 2.6.0 hiveskills-managed-format-7 oathweave-managed-format-2' \
  '1.12.1 2.9.3 hiveskills-managed-format-6 oathweave-managed-format-2' '1.12.2 2.10.0 hiveskills-managed-format-6 oathweave-managed-format-3' '1.13.1 2.11.4 hiveskills-managed-format-6 oathweave-managed-format-4' '1.13.2 2.12.0 hiveskills-managed-format-6 oathweave-managed-format-4' '1.14.0 2.11.0 hiveskills-managed-format-7 oathweave-managed-format-4' '1.15.0 2.13.0 hiveskills-managed-format-7 oathweave-managed-format-5'; do
  read -r skills identity skills_format identity_format <<< "$versions"
  case "$skills_format" in hiveskills-managed-format-5) skills_from=hiveskills-managed-format-3;; hiveskills-managed-format-6) skills_from=hiveskills-managed-format-5;; hiveskills-managed-format-7) skills_from=hiveskills-managed-format-6;; *) skills_from=hiveskills-v1;; esac
  case "$identity_format" in
    oathweave-managed-format-3) identity_from=oathweave-managed-format-2;;
    oathweave-managed-format-5) identity_from=oathweave-managed-format-4;;
    oathweave-managed-format-4) identity_from=oathweave-managed-format-3;;
    *) identity_from=oathweave-v1;;
  esac
  format_inputs='.products.emberpath.version="2.6.0"'
  if [[ "$identity" == 2.11.0 || "$identity" == 2.11.4 || "$identity" == 2.12.0 || "$identity" == 2.13.0 || "$identity" == 3.0.0 ]]; then format_inputs=$compact_verifier_pins; fi
  jq --arg skills "$skills" --arg identity "$identity" "$format_inputs"' | .products.hiveskills.version=$skills | .products.oathweave.version=$identity' "$temporary/inputs.json" > "$temporary/format-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/format-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/format.json" >/dev/null
  jq -e --arg skills "$skills_format" --arg skills_from "$skills_from" --arg identity "$identity_format" --arg identity_from "$identity_from" '
    .components.hiveskills as $h | .components.oathweave as $o |
    $h.storageFormat==$skills and $h.readableFormats==[$skills] and $h.migration=={from:$skills_from,command:["migrate","--backup-dir","/data/migration-backups"]} and
    $o.storageFormat==$identity and
    (if $identity=="oathweave-v1" then ($o|has("migration") or has("readableFormats")|not)
     else $o.readableFormats==[$identity] and $o.migration=={from:$identity_from,command:["migrate","--backup-dir","/data/migration-backups"]} end)
  ' "$temporary/format.json" >/dev/null || { echo "The HiveSkills or Oathweave data format contract is wrong for $versions" >&2; exit 1; }
  cp "$temporary/format.json" "$temporary/format-$skills.json"
done
# Oathweave 2.9.3 and older refuse a database that has the key store migration: a code-only rollback
# from a release pinning 2.10.0 to one pinning 2.9.3 crosses it. Linked installations add a second
# boundary in 2.11.0 and later.
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.12.1.json" "$temporary/format-1.12.2.json") == oathweave ]] || { echo 'A rollback across Oathweave managed-format-3 is not refused' >&2; exit 1; }
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.12.2.json" "$temporary/format-1.13.1.json") == oathweave ]] || { echo 'A rollback across Oathweave managed-format-4 is not refused' >&2; exit 1; }
[[ -z $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.13.1.json" "$temporary/format-1.13.2.json") ]] || { echo 'A rollback within Oathweave managed-format-4 is refused' >&2; exit 1; }
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.14.0.json" "$temporary/format-1.15.0.json") == oathweave ]] || { echo "Rollback must restore the backup before proxy retirement" >&2; exit 1; }
jq '.products["hive-registry"].version="1.9.0"' "$temporary/inputs.json" > "$temporary/registry-link-format-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/registry-link-format-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/registry-link-format.json" >/dev/null
jq -e '.components["hive-registry"] | .storageFormat=="hive-registry-v2" and .readableFormats==["hive-registry-v2"] and
  .migration=={from:"hive-registry-v1",command:["node","/app/dist/cli.js","migrate"]}' "$temporary/registry-link-format.json" >/dev/null
jq -e '.components.oathweave.migration.from=="oathweave-managed-format-2"' "$temporary/format-1.12.2.json" >/dev/null || { echo 'Oathweave managed-format-3 does not migrate from managed-format-2' >&2; exit 1; }
# HiveSkills 1.12.0 refuses a downgrade across managed-format-6: a code-only rollback to a release
# pinning 1.11.1 crosses it, and one between two releases on format-6 does not.
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.11.1.json" "$temporary/format-1.12.0.json") == hiveskills ]] || { echo 'A rollback across HiveSkills managed-format-6 is not refused' >&2; exit 1; }
[[ -z $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.12.0.json" "$temporary/format-1.13.0.json") ]] || { echo 'A rollback within HiveSkills managed-format-6 is refused' >&2; exit 1; }
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/format-1.13.2.json" "$temporary/format-1.14.0.json") == hiveskills ]] || { echo 'A rollback across HiveSkills managed-format-7 is not refused' >&2; exit 1; }
jq 'del(.products.oathweave.version)' "$temporary/inputs.json" > "$temporary/bad-inputs.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'An Oathweave pin without an exact version skipped its data format review' >&2; exit 1; fi
jq 'del(.products.emberpath.version)' "$temporary/inputs.json" > "$temporary/bad-inputs.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'A product without an exact version skipped its data format review' >&2; exit 1; fi
# HiveMem 1.9.0 moves Emberpath's former memory principal, hive-router, to emberpath as its signed
# initialization; older HiveMem pins have none and stay byte for byte.
jq -e '.components.hivemem|has("initialization")|not' "$temporary/original.json" >/dev/null || { echo 'An older HiveMem gained an initialization' >&2; exit 1; }
for version in 1.9.0 1.10.2 2.0.0; do
  jq --arg version "$version" '.products.hivemem.version=$version' "$temporary/inputs.json" > "$temporary/memory-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/memory-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/memory.json" >/dev/null
  jq -e '.components.hivemem as $memory | $memory.initialization=={image:$memory.image,
      command:["rename-agent","--from","hive-router","--to","emberpath"],
      verificationCommand:["rename-agent","--from","hive-router","--to","emberpath","--verify"]}' "$temporary/memory.json" >/dev/null || { echo "HiveMem $version lacks the reviewed memory identity rename" >&2; exit 1; }
  diff <(jq 'del(.components.hivemem)' "$temporary/memory.json") <(jq 'del(.components.hivemem)' "$temporary/original.json") >/dev/null || { echo 'The memory identity rename changed another component' >&2; exit 1; }
done
jq '.products.hivemem.version="1.8.9"' "$temporary/inputs.json" > "$temporary/memory-inputs.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/memory-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/memory.json" >/dev/null
jq -e '.components.hivemem|has("initialization")|not' "$temporary/memory.json" >/dev/null || { echo 'HiveMem 1.8.9 gained an initialization' >&2; exit 1; }
# Embermend requires an explicit reviewed bridge declaration, not a version guess.
jq '.products.embermend={image:"ghcr.io/example/embermend:0.1.0",version:"0.1.0",platforms:["linux/amd64","linux/arm64"]} | .products.magnus.version="2.5.0" | .products.magnus.embermendProtocol=1' "$temporary/inputs.json" > "$temporary/embermend-inputs.json"
jq --arg digest "$(digest 95)" '.+{embermend:("ghcr.io/example/embermend@"+$digest)}' "$temporary/pinned.json" > "$temporary/embermend-pinned.json"
node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/embermend-inputs.json" --pinned "$temporary/embermend-pinned.json" --output "$temporary/embermend.json" >/dev/null
jq -e '.components.magnus.embermendProtocol==1 and .components.embermend.image==.components["embermend-worker"].image and .components["embermend-worker"].version=="0.1.0"' "$temporary/embermend.json" >/dev/null
for change in 'del(.products.magnus.embermendProtocol)' '.products.magnus.embermendProtocol=2' '.products.magnus.version="2.3.7"' '.products.magnus.version="2.4.3"'; do
  jq "$change" "$temporary/embermend-inputs.json" > "$temporary/embermend-bad.json"
  if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/embermend-bad.json" --pinned "$temporary/embermend-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'An undeclared/incompatible Magnus bridge passed' >&2; exit 1; fi
done
# Product versions that work only together are refused apart: Emberpath's operator token exchange
# and Studio's exchanged tokens need Oathweave 2.10.0, Studio's also Magnus 4.5.0, and that Magnus
# needs a Studio that exchanges. Each pair passes together, and earlier pins are unaffected.
compatible() { # NAME INPUTS-FILTER [PINNED]: builds, or fails naming the pair
  jq "$2" "$temporary/studio-inputs.json" > "$temporary/pair-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/pair-inputs.json" --pinned "$temporary/${3:-studio-pinned.json}" --output "$temporary/pair.json" > /dev/null 2> "$temporary/pair.err"
}
studio_at() { printf '.products.ardentstudio |= (.version="%s" | .image="ghcr.io/example/ardent-studio:%s")' "$1" "$1"; }
compatible together "$(studio_at 0.13.0) | .products.oathweave.version=\"2.10.0\" | .products.magnus.version=\"4.5.0\" | .products.emberpath.version=\"2.14.0\"" || { cat "$temporary/pair.err" >&2; echo 'A compatible set of products was refused' >&2; exit 1; }
compatible earlier "$(studio_at 0.12.0) | .products.oathweave.version=\"2.9.3\" | .products.magnus.version=\"4.4.1\" | .products.emberpath.version=\"2.13.2\"" || { cat "$temporary/pair.err" >&2; echo 'The earlier set of products was refused' >&2; exit 1; }
compatible no-studio 'del(.products.ardentstudio) | .products.oathweave.version="2.10.0" | .products.magnus.version="4.5.0"' pinned.json || { cat "$temporary/pair.err" >&2; echo 'Magnus 4.5.0 without Studio was refused' >&2; exit 1; }
for pair in \
  ".products.emberpath.version=\"2.13.3\" | .products.oathweave.version=\"2.9.3\"#Emberpath after 2.13.2 requires Oathweave 2.10.0" \
  "$(studio_at 0.12.1) | .products.oathweave.version=\"2.9.3\" | .products.magnus.version=\"4.5.0\"#Studio after 0.12.0 requires Oathweave 2.10.0" \
  "$(studio_at 0.13.0) | .products.oathweave.version=\"2.10.0\" | .products.magnus.version=\"4.4.1\"#Studio after 0.12.0 requires Magnus 4.5.0" \
  "$(studio_at 0.12.0) | .products.oathweave.version=\"2.10.0\" | .products.magnus.version=\"4.5.0\"#Magnus 4.5.0 or newer requires an Ardent Project Studio after 0.12.0"; do
  if compatible refused "${pair%%#*}"; then echo "A broken product combination was built: ${pair##*#}" >&2; exit 1; fi
  grep -q "${pair##*#}" "$temporary/pair.err" || { cat "$temporary/pair.err" >&2; echo "The refusal does not name the pair: ${pair##*#}" >&2; exit 1; }
done
# The compact-grants issuer ships only with matched bundled verifiers.
compact_pins="$compact_verifier_pins"' | .products.oathweave.version="2.10.1"'
compatible compact "$(studio_at 0.13.1) | $compact_pins" || { cat "$temporary/pair.err" >&2; exit 1; }
if compatible compact "$(studio_at 0.13.1) | $compact_pins | .products[\"hive-registry\"].version=\"1.8.1\""; then
  echo 'Compact grants shipped with an incompatible Registry' >&2
  exit 1
fi
grep -q 'compact grants require hive-registry 1.8.2' "$temporary/pair.err" || { cat "$temporary/pair.err" >&2; exit 1; }
# An ingress that lets the captured-skill review routes through ships only with a Magnus that
# classes them as browser routes.
printf '# synthetic: {path} == "/api/v1/hermes-registry/held-captures"\n' >> "$root/deployment/Caddyfile"
git -C "$root" -c user.name='Synthetic Test' -c user.email=test@example.com commit -qam 'Synthetic review routes'
if compatible review-routes 'del(.products.ardentstudio) | .products.magnus.version="4.4.1"' pinned.json; then echo 'The review routes were shipped with a Magnus that does not class them as browser routes' >&2; exit 1; fi
grep -q 'captured-skill review routes, which requires Magnus 4.5.0' "$temporary/pair.err" || { cat "$temporary/pair.err" >&2; echo 'The review route refusal does not say why' >&2; exit 1; }
compatible review-routes 'del(.products.ardentstudio) | .products.magnus.version="4.5.0"' pinned.json || { cat "$temporary/pair.err" >&2; echo 'The review routes were refused with Magnus 4.5.0' >&2; exit 1; }
git -C "$root" reset -q --hard HEAD~1
# Magnus 4.0.0 carries its upgrade contract: the oldest Magnus it upgrades from and the settings
# it removed. Older Magnus pins stay byte for byte, and only the magnus component changes.
jq -e '.components.magnus|has("upgrade")|not' "$temporary/original.json" >/dev/null || { echo 'An older Magnus gained an upgrade contract' >&2; exit 1; }
for version in 3.7.0 3.9.9; do
  jq --arg version "$version" '.products.magnus.version=$version' "$temporary/inputs.json" > "$temporary/magnus-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/magnus-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/magnus.json" >/dev/null
  jq -e '.components.magnus|has("upgrade")|not' "$temporary/magnus.json" >/dev/null || { echo "Magnus $version gained an upgrade contract" >&2; exit 1; }
done
for version in 4.0.0 4.0.1 4.1.0 4.2.1; do
  case "$version" in 4.0.*) floor=3.7.0;; *) floor=4.0.0;; esac
  jq --arg version "$version" --arg integrity "$integrity" '.products.magnus.version=$version | .products["magnus-gateway"].version=$version | .magnusAgent={name:"@hivemagnus/magnus-agent",version:$version,integrity:$integrity}' "$temporary/inputs.json" > "$temporary/magnus-inputs.json"
  node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/magnus-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/magnus.json" >/dev/null
  jq -e --arg floor "$floor" '.components.magnus.upgrade=={minUpgradeFrom:$floor,removedEnvironment:["IAM_CORE_URL","IAM_TOKEN_ISSUER","IAM_TOKEN_AUDIENCE","HIVE_ROUTER_ADMIN_URL","HIVE_ROUTER_CA_PATH"]}' "$temporary/magnus.json" >/dev/null || { echo "Magnus $version lacks the reviewed upgrade contract" >&2; exit 1; }
  diff <(jq 'del(.components.magnus, .components["magnus-gateway"])' "$temporary/magnus.json") <(jq 'del(.components.magnus, .components["magnus-gateway"])' "$temporary/original.json") >/dev/null || { echo 'The Magnus upgrade contract changed another component' >&2; exit 1; }
  diff <(jq '.components.magnus|del(.upgrade, .version, .agentPackage, .catalog)' "$temporary/magnus.json") <(jq '.components.magnus|del(.version, .catalog)' "$temporary/original.json") >/dev/null || { echo 'The Magnus upgrade contract changed the Magnus service' >&2; exit 1; }
done
# The controller's own manifest checks accept the contract and refuse a malformed one.
cp "$temporary/magnus.json" "$temporary/release.json"
openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$temporary/release.json" -out "$temporary/release.json.sig"
HIVE_RELEASE_INPUTS="$temporary/magnus-inputs.json" "$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null 2> "$temporary/magnus-check.log" || { cat "$temporary/magnus-check.log" >&2; echo 'A release with the Magnus upgrade contract failed its checks' >&2; exit 1; }
manifest_check() { (cd "$root" && HIVE_ROOT=$root HIVE_VERSION=9.9.9 HIVE_MANIFEST="$temporary/release.json" HIVE_TRUST_KEY="$temporary/publisher.pub" HIVE_CONFIG="$root/examples/installation.json" bash -c 'source scripts/suite/controller.sh; hive_manifest' >/dev/null 2>&1); }
manifest_check || { echo 'The controller refused the Magnus upgrade contract' >&2; exit 1; }
for change in '.components.magnus.upgrade.minUpgradeFrom="3.7"' '.components.magnus.upgrade.removedEnvironment=["iam_core_url"]' '.components.magnus.upgrade.extra=true' '.components.magnus.upgrade.removedEnvironment="IAM_CORE_URL"'; do
  jq "$change" "$temporary/magnus.json" > "$temporary/release.json"
  openssl pkeyutl -sign -inkey "$temporary/publisher.key" -rawin -in "$temporary/release.json" -out "$temporary/release.json.sig"
  if manifest_check; then echo "A malformed Magnus upgrade contract passed: $change" >&2; exit 1; fi
done
cp "$temporary/original.json" "$temporary/release.json"
jq 'del(.products.magnus.version)' "$temporary/inputs.json" > "$temporary/bad-inputs.json"
if node "$root/scripts/release/build-suite-manifest.mjs" --version 9.9.9 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'A Magnus pin without an exact version skipped its upgrade contract' >&2; exit 1; fi
# Suite 4: one release is two manifests, for the Ops server and for Agent servers, from the same
# inputs and pinned digests. The Agents manifest is in agents/ beside the Ops manifest.
build() { node "$root/scripts/release/build-suite-manifest.mjs" "$@"; }
mkdir "$temporary/kinds"
jq --arg integrity "$integrity" '.version="4.0.0" | .link={protocol:1,accepts:[1]} | .upgrade={minSuiteFrom:"3.26.0"} |
  .magnusAgent={name:"@hivemagnus/magnus-agent",version:.products.magnus.version,integrity:$integrity} |
  .products.hivexui={image:"ghcr.io/hivemagnus/hivexui-ops:1.2.3",version:"1.2.3",platforms:["linux/amd64","linux/arm64"]} |
  .products["hivexui-agents"]=(.products.hivexui|.image="ghcr.io/hivemagnus/hivexui-agents:1.2.3")' \
  "$temporary/inputs.json" > "$temporary/kinds-inputs.json"
jq --arg ops "$(digest 4)" --arg agents "$(digest 5)" '
  .hivexui="ghcr.io/hivemagnus/hivexui-ops@"+$ops | .["hivexui-agents"]="ghcr.io/hivemagnus/hivexui-agents@"+$agents
' "$temporary/pinned.json" > "$temporary/kinds-pinned.json"
build --version 4.0.0 --inputs "$temporary/kinds-inputs.json" --pinned "$temporary/kinds-pinned.json" --output "$temporary/kinds/4.0.0.json" > "$temporary/kinds.log"
ops=$temporary/kinds/4.0.0.json agents=$temporary/kinds/agents/4.0.0.json
[[ -f "$ops" && -f "$agents" ]] || { echo 'A release of two kinds did not write both manifests' >&2; exit 1; }
grep -q 'sign both' "$temporary/kinds.log" || { echo 'The second manifest to sign was not named' >&2; exit 1; }
[[ $(find "$temporary/kinds" -maxdepth 1 -type f | wc -l) == 1 ]] || { echo 'A second file beside the Ops manifest would be taken for a release' >&2; exit 1; }
jq -e --slurpfile agents "$agents" '
  $agents[0] as $a |
  .schema==1 and $a.schema==1 and .version=="4.0.0" and $a.version=="4.0.0" and .kind=="ops" and $a.kind=="agents" and
  (.controllerSHA256|test("^[a-f0-9]{64}$")) and .controllerSHA256==$a.controllerSHA256 and
  .link=={protocol:1,accepts:[1],toolImage:.components["hive-registry"].image} and $a.link==.link and .upgrade=={minSuiteFrom:"3.26.0"} and $a.upgrade==.upgrade and
  ($a.agentPackage!=null and $a.agentPackage==.components.magnus.agentPackage) and
  (.components|keys)==["cindertrace","cindertrace-collector","cindertrace-postgres","cindertrace-redis","hive-registry","hivexui","ingress","magnus","magnus-gateway","magnus-postgres","magnus-redis","oathweave","oathweave-redis"] and
  .profiles.core==["hive-registry","hivexui","ingress","magnus","magnus-postgres","magnus-redis","oathweave","oathweave-redis"] and .profiles.full==.profiles.core and
  (.networks|keys)==["cindertrace-data","identity-data","magnus-data"] and
  ($a.components|keys)==["chattermost","chattermost-postgres","emberfold","emberpath","hivemem","hivemem-qdrant","hiveskills","hivexui","ingress"] and
  $a.profiles.core==["emberpath","hivemem","hivemem-qdrant","hiveskills","hivexui","ingress"] and $a.profiles.full==($a.components|keys) and
  ($a.networks|keys)==["chattermost-data","memory-data"] and
  .components.ingress==$a.components.ingress and
  (.components.hivexui|del(.image))==($a.components.hivexui|del(.image)) and
  (.components.hivexui.image|startswith("ghcr.io/hivemagnus/hivexui-ops@")) and
  ($a.components.hivexui.image|startswith("ghcr.io/hivemagnus/hivexui-agents@")) and
  all((.components,$a.components)[]; .catalog!=null and (.image|test("@sha256:[a-f0-9]{64}$")))
' "$ops" >/dev/null || { echo 'The two manifests of a release miss a reviewed contract' >&2; exit 1; }
# New signed manifests advertise a manual workstation preview. No profile, component,
# agent package or reviewed extension changes. Keep earlier manifests byte-compatible.
for suite in 4.0.12 4.0.13 4.0.20 4.1.0; do
  preview="$temporary/preview-$suite"
  mkdir "$preview"
  jq --arg suite "$suite" '.version=$suite | .upgrade={sameKindOnly:true}' "$temporary/kinds-inputs.json" > "$preview/inputs.json"
  build --version "$suite" --inputs "$preview/inputs.json" --pinned "$temporary/kinds-pinned.json" --output "$preview/$suite.json" >/dev/null
  for sub in '' agents/; do
    file="$preview/$sub$suite.json"
    sign "$file"
    if [[ $suite == 4.0.12 ]]; then
      jq -e 'has("optionalIntegrations")|not' "$file" >/dev/null
    elif [[ $suite == 4.1.0 ]]; then
      jq -e --slurpfile old "$temporary/preview-4.0.12/${sub}4.0.12.json" '
        del(.version,.optionalIntegrations)==($old[0]|del(.version)) and
        (.optionalIntegrations["lucent-codex-memory"] |
          .installation=="manual-opt-in" and .platform=="linux/amd64" and .version=="0.1.0-rc.2" and
          .archive=="https://github.com/HiveMagnus/Lucent/releases/download/codex-memory-v0.1.0-rc.2/lucent-codex-memory-0.1.0-rc.2.tar.gz" and
          .sha256=="bb90c5433bdea572e70751379210d4a099fe133974f6a85e8cf1c89bfe4837dc")
      ' "$file" >/dev/null
    else
      jq -e --slurpfile old "$temporary/preview-4.0.12/${sub}4.0.12.json" '
        del(.version,.optionalIntegrations)==($old[0]|del(.version)) and
        (.optionalIntegrations["lucent-codex-memory"] |
          .installation=="manual-opt-in" and .platform=="linux/amd64" and .version=="0.1.0-rc.1" and
          .archive=="https://github.com/HiveMagnus/Lucent/releases/download/codex-memory-v0.1.0-rc.1/lucent-codex-memory-0.1.0-rc.1.tar.gz" and
          .sha256=="7c69f206ab4ec4edb79de7cd773bedff9d9b5763970ee67ea71e8768d3bf30d5")
      ' "$file" >/dev/null
    fi
  done
  HIVE_RELEASE_MANIFEST="$preview/$suite.json" HIVE_RELEASE_INPUTS="$preview/inputs.json" "$root/scripts/release/check-suite-release.sh" "$suite" >/dev/null
done
preview="$temporary/preview-4.0.13"
for sub in '' agents/; do
  file="$preview/${sub}4.0.13.json"
  cp "$file" "$preview/original"
  jq '.optionalIntegrations["lucent-codex-memory"].sha256=("0"*64)' "$preview/original" > "$file"
  if build --version 4.0.13 --check --inputs "$preview/inputs.json" --output "$preview/4.0.13.json" >/dev/null 2>&1; then
    echo 'Accepted modified Codex Memory digest' >&2; exit 1
  fi
  mv "$preview/original" "$file"
done
node --input-type=module - "$root/scripts/release/codex-memory.mjs" <<'JS'
import assert from 'node:assert/strict';
const { verifyCodexMemory } = await import(process.argv[2]);
for (const [suite, preview] of [['4.0.20', 'rc.1'], ['4.1.0', 'rc.2']]) {
  let requested;
  assert.throws(() => verifyCodexMemory(suite, url => {
    requested = url;
    return Buffer.from('modified');
  }), /archive differs/);
  assert(requested.endsWith('/lucent-codex-memory-0.1.0-' + preview + '.tar.gz'));
}
assert.throws(() => verifyCodexMemory('4.0.12', () => assert.fail('unexpected download')), /No reviewed/);
JS
echo 'Optional Codex Memory metadata passed both signed profiles, historical and tamper checks'
# The product version boundary changes only the Ops storage contract in correcting releases.
for pin in 4.0.3:4.6.0 4.0.4:4.5.5 4.0.4:4.6.0 4.0.4:5.0.0 4.0.4:5.2.2 4.0.4:5.3.0; do
  suite=${pin%:*}; magnus_version=${pin#*:}
  mkdir -p "$temporary/magnus-$magnus_version"
  jq --arg suite "$suite" --arg magnus "$magnus_version" '
    .version=$suite | .products.magnus |= (.version=$magnus | .image=("ghcr.io/example/magnus-server:"+$magnus)) |
    .products["magnus-gateway"] |= (.version=$magnus | .image=("ghcr.io/example/magnus-fleet-gateway:"+$magnus)) |
    .magnusAgent.version=$magnus
  ' "$temporary/kinds-inputs.json" > "$temporary/magnus-$suite-$magnus_version.inputs.json"
  build --version "$suite" --inputs "$temporary/magnus-$suite-$magnus_version.inputs.json" --pinned "$temporary/kinds-pinned.json" \
    --output "$temporary/magnus-$magnus_version/$suite.json" >/dev/null
done
for legacy in "$temporary/magnus-4.6.0/4.0.3.json" "$temporary/magnus-4.5.5/4.0.4.json"; do
  jq -e '.components.magnus | .storageFormat=="magnus-v1" and .migration==null' "$legacy" >/dev/null
done
magnus_fixed="$temporary/magnus-4.6.0/4.0.4.json"
jq -e --slurpfile agents "$temporary/magnus-4.6.0/agents/4.0.4.json" '
  .kind=="ops" and $agents[0].components.magnus==null and
  (.components.magnus | .storageFormat=="magnus-v2" and .readableFormats==[.storageFormat] and
    .requiresLocal==["magnus-postgres","magnus-redis"] and .migration=={from:"magnus-v1",command:["migrate"]} and
    .initialization=={image:.image,command:["migrate"],verificationCommand:["verify-initialization"]})
' "$magnus_fixed" >/dev/null
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$temporary/magnus-4.6.0/4.0.3.json" "$magnus_fixed") == magnus ]] ||
  { echo 'Magnus schema rollback must restore the pre-migration data' >&2; exit 1; }
# Magnus release/5.0.0.json has a 4.0.0 floor, no new environment removals or
# migrations. Keep the cumulative removals and the 4.6.0 storage transition.
magnus_five="$temporary/magnus-5.0.0/4.0.4.json"
magnus_five_agents="$temporary/magnus-5.0.0/agents/4.0.4.json"
jq -e --slurpfile previous "$magnus_fixed" --slurpfile agents "$magnus_five_agents" '
  .components.magnus as $m |
  $m.upgrade.minUpgradeFrom=="4.0.0" and $m.upgrade==$previous[0].components.magnus.upgrade and
  $m.storageFormat=="magnus-v2" and $m.migration==$previous[0].components.magnus.migration and
  $m.version=="5.0.0" and .components["magnus-gateway"].version==$m.version and
  $m.agentPackage.version==$m.version and $agents[0].agentPackage==$m.agentPackage
' "$magnus_five" >/dev/null
# Only Ops owns the Prisma 8 adoption. The linked Agent still receives its package pin.
before_prisma="$temporary/magnus-5.2.2/4.0.4.json"
with_prisma="$temporary/magnus-5.3.0/4.0.4.json"
jq -e --slurpfile old "$before_prisma" --slurpfile agents "$temporary/magnus-5.3.0/agents/4.0.4.json" '
  $old[0].components.magnus.storageFormat=="magnus-v2" and
  (.components.magnus | .storageFormat=="magnus-v3" and .readableFormats==[.storageFormat] and
    .migration=={from:"magnus-v2",command:["migrate"]} and .agentPackage==$agents[0].agentPackage) and
  $agents[0].components.magnus==null and $agents[0].agentPackage.version=="5.3.0"
' "$with_prisma" >/dev/null
[[ $(bash "$repository/scripts/release/rollback-crossing.sh" "$before_prisma" "$with_prisma") == magnus ]] ||
  { echo 'Prisma 8 rollback must restore the pre-upgrade Ops archive' >&2; exit 1; }
sign "$magnus_five"
sign "$magnus_five_agents"
HIVE_RELEASE_MANIFEST="$magnus_five" HIVE_RELEASE_INPUTS="$temporary/magnus-4.0.4-5.0.0.inputs.json" \
  "$root/scripts/release/check-suite-release.sh" 4.0.4 >/dev/null 2> "$temporary/magnus-check.log" || { cat "$temporary/magnus-check.log" >&2; exit 1; }
grep -qF 'signed Hive upgrade to Magnus 5.0.0 requires Magnus 4.0.0 or later' "$temporary/magnus-check.log" || { cat "$temporary/magnus-check.log" >&2; echo 'Offline plan did not report the Magnus 5 floor' >&2; exit 1; }
if grep -qE 'magnus-ui credentials|retire-ui|from Magnus 2\.x' "$temporary/magnus-check.log"; then echo 'Suite plan recommended legacy or standalone steps for Magnus 5' >&2; exit 1; fi
# Every component keeps the contract it has in a release of one manifest, and none is left out.
jq --arg integrity "$integrity" '.version="4.0.0" | .products.hivexui.version="1.2.3" |
  .magnusAgent={name:"@hivemagnus/magnus-agent",version:.products.magnus.version,integrity:$integrity}' "$temporary/inputs.json" > "$temporary/whole-inputs.json"
build --version 4.0.0 --inputs "$temporary/whole-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/whole.json" >/dev/null
[[ ! -e "$temporary/agents" ]] || { echo 'Inputs without a link wrote an Agents manifest' >&2; exit 1; }
jq -e --slurpfile ops "$ops" --slurpfile agents "$agents" '
  . as $whole | (has("kind") or has("link") or has("upgrade")|not) and .controllerSHA256==$ops[0].controllerSHA256 and
  (($ops[0].components + $agents[0].components)|keys)==(.components|keys) and
  all(($ops[0].components,$agents[0].components)|to_entries[];
    if .key=="hivexui" then (.value|del(.image))==($whole.components[.key]|del(.image)) else .value==$whole.components[.key] end)
' "$temporary/whole.json" >/dev/null || { echo 'A kind changed a component contract or left a component out' >&2; exit 1; }
# --check rebuilds both and refuses a change to either, or a missing Agents manifest.
build --version 4.0.0 --check --inputs "$temporary/kinds-inputs.json" --output "$ops" > "$temporary/kinds.log"
grep -q 'releases/4.0.0.json (ops) and releases/agents/4.0.0.json (agents) match' "$temporary/kinds.log" || { echo 'The check of both manifests was not reported' >&2; exit 1; }
cp "$ops" "$temporary/ops.original"; cp "$agents" "$temporary/agents.original"
for change in '.components.hivemem.service.user="0:0"' '.link.accepts=[1,2]' '.upgrade.minSuiteFrom="3.0.0"' '.controllerSHA256=("0"*64)' '.kind="ops"' 'del(.components.emberfold)' \
  '.components.ingress.image=("ghcr.io/example/hive-ingress@sha256:"+("0"*63)+"8")' '.components["chattermost-postgres"].image=("ghcr.io/hivemagnus/hive-postgres@sha256:"+("0"*63)+"8")'; do
  jq "$change" "$temporary/agents.original" > "$agents"
  if build --version 4.0.0 --check --inputs "$temporary/kinds-inputs.json" --output "$ops" >/dev/null 2>&1; then echo "A hand-edited Agents manifest passed --check: $change" >&2; exit 1; fi
done
cp "$temporary/agents.original" "$agents"
for change in '.profiles.full += ["magnus-gateway"]' '.link.protocol=2' 'del(.kind)'; do
  jq "$change" "$temporary/ops.original" > "$ops"
  if build --version 4.0.0 --check --inputs "$temporary/kinds-inputs.json" --output "$ops" >/dev/null 2>&1; then echo "A hand-edited Ops manifest passed --check: $change" >&2; exit 1; fi
done
cp "$temporary/ops.original" "$ops"
mv "$agents" "$temporary/agents.hidden"
if build --version 4.0.0 --check --inputs "$temporary/kinds-inputs.json" --output "$ops" >/dev/null 2>&1; then echo 'A release without its Agents manifest passed --check' >&2; exit 1; fi
mv "$temporary/agents.hidden" "$agents"
build --version 4.0.0 --check --inputs "$temporary/kinds-inputs.json" --output "$ops" >/dev/null

# A private registry supplies exact indexes while retaining each image contract.
lab_dir="$temporary/lab"
mkdir -p "$lab_dir/agents" "$lab_dir/stable"
lab_id=rc.7.111111111111
base=4.0.0
jq '.datastoreProfile="runtime-2026-12-zstd160"' "$temporary/kinds-inputs.json" > "$lab_dir/inputs.json"
jq --arg redis "$(digest 81)" --arg qdrant "$(digest 82)" --arg pg17 "$(digest 83)" --arg pg18 "$(digest 84)" '
  . + {"datastore:redis":("ghcr.io/hivemagnus/hive-redis@"+$redis),
       "datastore:qdrant":("ghcr.io/hivemagnus/hive-qdrant@"+$qdrant),
       "datastore:postgres17":("ghcr.io/hivemagnus/hive-postgres@"+$pg17),
       "datastore:postgres18":("ghcr.io/hivemagnus/hive-postgres@"+$pg18)}
' "$temporary/kinds-pinned.json" > "$lab_dir/pinned.json"
build --version "$base" --inputs "$lab_dir/inputs.json" --pinned "$lab_dir/pinned.json" --output "$lab_dir/stable/$base.json" >/dev/null
jq -n --arg ui "$(digest 85)" --arg redis "$(digest 86)" '{
  "hivexui":("registry.example.com:5443/lab/hivexui-ops@"+$ui),
  "datastore:redis":("registry.example.com:5443/lab/hive-redis@"+$redis)
}' > "$lab_dir/images.json"
for sub in '' agents/; do
  jq --arg version "$base-$lab_id" --slurpfile images "$lab_dir/images.json" '
    .version=$version |
    if .kind=="ops" then
      .components.hivexui.image=$images[0].hivexui |
      .components |= with_entries(if (.key | endswith("-redis")) then .value.image=$images[0]["datastore:redis"] else . end)
    else . end
  ' "$lab_dir/stable/$sub$base.json" > "$lab_dir/$sub$base.json"
done
lab_check=(node "$root/scripts/release/build-suite-manifest.mjs" --version "$base" --check --output "$lab_dir/$base.json" --inputs "$lab_dir/inputs.json")
lab_args=(--lab-images "$lab_dir/images.json" --lab-id "$lab_id")
if "${lab_check[@]}" >/dev/null 2>&1; then echo 'Stable verification accepted a private registry' >&2; exit 1; fi
"${lab_check[@]}" "${lab_args[@]}" >/dev/null
cp "$lab_dir/images.json" "$lab_dir/valid-images.json"
jq '.["datastore:redis"] |= sub("hive-redis"; "hive-qdrant")' "$lab_dir/valid-images.json" > "$lab_dir/images.json"
if "${lab_check[@]}" "${lab_args[@]}" >/dev/null 2>&1; then echo 'Lab Redis accepted the wrong image repository' >&2; exit 1; fi
jq --arg digest "$(digest 87)" '.["datastore:redis"] |= sub("sha256:.*"; $digest)' "$lab_dir/valid-images.json" > "$lab_dir/images.json"
if "${lab_check[@]}" "${lab_args[@]}" >/dev/null 2>&1; then echo 'Lab pin mismatch accepted' >&2; exit 1; fi
cp "$lab_dir/valid-images.json" "$lab_dir/images.json"

# A lab can test a new Magnus patch while retaining the preceding native-agent pin.
mkdir -p "$root/releases"
jq '{version:"3.99.0",components:{magnus:{agentPackage:.components.magnus.agentPackage}}}' \
  "$lab_dir/stable/$base.json" > "$root/releases/3.99.0.json"
jq '.products.magnus.version="1.0.1" | .products.magnus.image |= sub(":1\\.0\\.0$"; ":1.0.1")' \
  "$lab_dir/inputs.json" > "$lab_dir/new-magnus.json"
jq '.components.magnus.version="1.0.1"' "$lab_dir/$base.json" > "$lab_dir/new-ops.json"
mv "$lab_dir/new-ops.json" "$lab_dir/$base.json"
"${lab_check[@]}" "${lab_args[@]}" --inputs "$lab_dir/new-magnus.json" >/dev/null
jq '.magnusAgent.integrity="sha512-"+("B"*86)+"=="' "$lab_dir/new-magnus.json" > "$lab_dir/other-agent.json"
if "${lab_check[@]}" "${lab_args[@]}" --inputs "$lab_dir/other-agent.json" >/dev/null 2>&1; then echo 'Lab accepted a different native-agent pin' >&2; exit 1; fi
if build --version "$base" --inputs "$lab_dir/new-magnus.json" --pinned "$lab_dir/pinned.json" --output "$lab_dir/stable-refusal.json" >/dev/null 2>&1; then echo 'Stable build accepted a mismatched native-agent pin' >&2; exit 1; fi
rm "$root/releases/3.99.0.json"

# The link and the upgrade floor come together, well formed, and only from suite 4.0.0.
for change in 'del(.upgrade)' 'del(.link)' '.link.protocol=0' '.link.accepts=[]' '.link.accepts=[2]' '.link.accepts=[1,1]' '.link.accepts=[2,1]' '.link.extra=true' '.link="1"' \
  'del(.products["hivexui-agents"])' '.products["hivexui-agents"].version="1.2.4"' '.products["hivexui-agents"].platforms=["linux/amd64"]' \
  '.upgrade.minSuiteFrom="3.26"' '.upgrade.minSuiteFrom="4.0.0"' '.upgrade.minSuiteFrom="4.0.1"' '.upgrade.extra=true'; do
  jq "$change" "$temporary/kinds-inputs.json" > "$temporary/bad-inputs.json"
  if build --version 4.0.0 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/kinds-pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo "Invalid inputs for a release of two kinds passed: $change" >&2; exit 1; fi
done
jq '.version="3.99.0"' "$temporary/kinds-inputs.json" > "$temporary/bad-inputs.json"
if build --version 3.99.0 --inputs "$temporary/bad-inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/bad.json" >/dev/null 2>&1; then echo 'A suite 3 release was built as two kinds' >&2; exit 1; fi
[[ ! -e "$temporary/agents" ]] || { echo 'A refused build wrote an Agents manifest' >&2; exit 1; }
# The optional Ops products are offered when the inputs name them, in the Ops manifest only.
jq '.products.ardentstudio={image:"ghcr.io/example/ardent-studio:0.12.0",version:"0.12.0",platforms:["linux/amd64","linux/arm64"]} |
  .products.embermend={image:"ghcr.io/example/embermend:1.0.0",version:"1.0.0",platforms:["linux/amd64","linux/arm64"]} |
  .products.magnus.version="2.5.0" | .magnusAgent.version="2.5.0" | .products.magnus.embermendProtocol=1' "$temporary/kinds-inputs.json" > "$temporary/kinds-optional-inputs.json"
jq --arg digest "$(digest 7)" --arg agents "$(digest 5)" '
  .products|map_values(.image|sub(":[0-9.]+$";"@"+$digest)) |
  .["hivexui-agents"]="ghcr.io/hivemagnus/hivexui-agents@"+$agents
' "$temporary/kinds-optional-inputs.json" > "$temporary/kinds-optional-pinned.json"
mkdir "$temporary/kinds-optional"
build --version 4.0.0 --inputs "$temporary/kinds-optional-inputs.json" --pinned "$temporary/kinds-optional-pinned.json" --output "$temporary/kinds-optional/4.0.0.json" >/dev/null
jq -e --slurpfile agents "$temporary/kinds-optional/agents/4.0.0.json" --slurpfile plain "$ops" '
  (.components|keys)-($plain[0].components|keys)==["ardentstudio","embermend","embermend-postgres","embermend-worker"] and .profiles==$plain[0].profiles and
  (.networks|has("embermend-data")) and ($agents[0].components|keys)==($agents[0].profiles.full)
' "$temporary/kinds-optional/4.0.0.json" >/dev/null || { echo 'The optional Ops products are not offered by the Ops manifest alone' >&2; exit 1; }
build --version 4.0.0 --check --inputs "$temporary/kinds-optional-inputs.json" --output "$temporary/kinds-optional/4.0.0.json" >/dev/null
# The release checks take both signed manifests: the controller plans the Ops core profile and
# accepts the Agents core and full profiles for a generated Agent server installation file.
sign "$ops"; sign "$agents"
kinds_check() { HIVE_RELEASE_MANIFEST="$ops" HIVE_RELEASE_INPUTS="$temporary/kinds-inputs.json" "$root/scripts/release/check-suite-release.sh" 4.0.0 "$@"; }
kinds_check > "$temporary/kinds-check.log" 2>&1 || { cat "$temporary/kinds-check.log" >&2; echo 'A signed release of two kinds failed its checks' >&2; exit 1; }
grep -q 'agents manifest: signature verified' "$temporary/kinds-check.log" && grep -q 'hive_manifest: ops core profile accepted (8 components)' "$temporary/kinds-check.log" &&
  grep -q 'hive_manifest: agents core profile accepted (6 components)' "$temporary/kinds-check.log" && grep -q 'hive_manifest: agents full profile accepted (9 components)' "$temporary/kinds-check.log" || { cat "$temporary/kinds-check.log" >&2; echo 'The checks of a release of two kinds were not reported' >&2; exit 1; }
sign "$agents" "$temporary/other.key"
if kinds_check >/dev/null 2>&1; then echo 'An Agents manifest signed by another key passed' >&2; exit 1; fi
rm "$agents.sig"
if kinds_check >/dev/null 2>&1; then echo 'An unsigned Agents manifest passed' >&2; exit 1; fi
jq '.link.accepts=[1,2]' "$temporary/agents.original" > "$agents"; sign "$agents"
if kinds_check > "$temporary/kinds-check.log" 2>&1; then echo 'An Agents manifest with another link passed' >&2; exit 1; fi
grep -q 'differs from the Ops manifest' "$temporary/kinds-check.log" || { cat "$temporary/kinds-check.log" >&2; echo 'The link mismatch was not named' >&2; exit 1; }
cp "$temporary/agents.original" "$agents"; sign "$agents"
if HIVE_RELEASE_MANIFEST="$agents" HIVE_RELEASE_INPUTS="$temporary/kinds-inputs.json" "$root/scripts/release/check-suite-release.sh" 4.0.0 >/dev/null 2>&1; then echo 'The Agents manifest was checked as a release of its own' >&2; exit 1; fi
kinds_check >/dev/null || { echo 'The restored release of two kinds was refused' >&2; exit 1; }

# Simulate a builder emitting invalid Agents-only metadata so the signature and reproducibility
# checks pass. Both signed fixtures must reach the controller's integration validators.
cp "$root/scripts/release/build-suite-manifest.mjs" "$temporary/builder.original"
sed -i "/^const agentsDocument =/s/\.\.\.extras/...extras, ...JSON.parse(process.env.FIXTURE_AGENT_METADATA ?? '{}')/" "$root/scripts/release/build-suite-manifest.mjs"
grep -q FIXTURE_AGENT_METADATA "$root/scripts/release/build-suite-manifest.mjs" || { echo 'Agents fixture injection failed' >&2; exit 1; }
refuse_agent_metadata() {
  local metadata=$1 diagnostic=$2
  FIXTURE_AGENT_METADATA=$metadata build --version 4.0.0 --inputs "$temporary/kinds-inputs.json" --pinned "$temporary/kinds-pinned.json" --output "$ops" >/dev/null
  sign "$ops"; sign "$agents"
  if FIXTURE_AGENT_METADATA=$metadata kinds_check > "$temporary/kinds-check.log" 2>&1; then
    echo "The signed Agents manifest skipped a controller check: $diagnostic" >&2; exit 1
  fi
  grep -Fq "$diagnostic" "$temporary/kinds-check.log" || { cat "$temporary/kinds-check.log" >&2; exit 1; }
}
refuse_agent_metadata '{"managedInference":{}}' 'Obsolete managed-inference release manifest'
refuse_agent_metadata '{"nativeClients":{"hiveskills":{"version":"1.0.0"}}}' 'Invalid signed native Skills client'
mv "$temporary/builder.original" "$root/scripts/release/build-suite-manifest.mjs"
cp "$temporary/ops.original" "$ops"; sign "$ops"
cp "$temporary/agents.original" "$agents"; sign "$agents"

# A manifest without a kind beside an agents/ manifest of its name is refused.
mkdir "$temporary/agents"; cp "$agents" "$temporary/agents/release.json"
if "$root/scripts/release/check-suite-release.sh" 9.9.9 >/dev/null 2>&1; then echo 'A suite 3 release with an Agents manifest passed' >&2; exit 1; fi
rm -r "$temporary/agents"
# The controller installs an installation only from the manifest of its kind: an installation
# without a kind (suite 3) refuses both, and each kind refuses the other and a suite 3 manifest.
kind_check() { # MANIFEST KIND
  jq --arg kind "$2" 'if $kind=="" then . else .kind=$kind end' "$root/examples/installation.json" > "$temporary/kind-config.json"
  (cd "$root" && HIVE_ROOT=$root HIVE_VERSION=$(jq -r .version "$1") HIVE_MANIFEST="$1" HIVE_TRUST_KEY="$temporary/publisher.pub" HIVE_CONFIG="$temporary/kind-config.json" bash -c 'source scripts/suite/controller.sh; hive_manifest' > "$temporary/kind.log" 2>&1)
}
sign "$temporary/release.json"
kind_check "$temporary/release.json" '' || { cat "$temporary/kind.log" >&2; echo 'A suite 3 installation was refused its own manifest' >&2; exit 1; }
# A Suite 3 installation must be refused without directing the operator to a conversion.
for pair in "$ops:" "$agents:"; do
  if kind_check "${pair%%:*}" ''; then echo "A suite 3 installation took a Hive 4 manifest: $pair" >&2; exit 1; fi
  grep -q 'this is a suite 3 installation' "$temporary/kind.log" && grep -q 'Suite 3 migration is retired' "$temporary/kind.log" &&
    ! grep -q "manifest of the installation's kind" "$temporary/kind.log" || { cat "$temporary/kind.log" >&2; echo "A suite 3 installation did not receive the retirement notice: $pair" >&2; exit 1; }
done
for pair in "$ops:agents" "$agents:ops"; do
  if kind_check "${pair%%:*}" "${pair##*:}"; then echo "An installation took the manifest of another kind: $pair" >&2; exit 1; fi
  grep -q 'use the manifest of the installation.s kind' "$temporary/kind.log" || { cat "$temporary/kind.log" >&2; echo "The kind mismatch was not named: $pair" >&2; exit 1; }
done
for kind in ops agents; do
  if kind_check "$temporary/release.json" "$kind"; then echo "An installation of kind $kind took a suite 3 manifest" >&2; exit 1; fi
  grep -q "is a suite 3 release (its manifest has no kind) and the installation file says kind $kind" "$temporary/kind.log" || { cat "$temporary/kind.log" >&2; echo "The suite 3 manifest was not named for kind $kind" >&2; exit 1; }
done
# The Agents manifest reaches the controller digest check with an Agent server installation
# file: it passes for this controller and is refused for another, as for a suite 3 release.
agents_check() { # MANIFEST
  jq --slurpfile release "$1" '.kind="agents" | .tenant="example" | .ops={url:"https://ops.example.com",installation:"example-ops",linkProtocol:1} | .profile="full" |
    .components=($release[0].profiles.full|map({key:.,value:{host:"control",envFile:("/opt/hive/config/"+.+".env"),configDirectory:("/opt/hive/config/"+.)}})|from_entries) |
    .components.hivexui={host:"control"} | del(.components["hivemem-qdrant"].envFile, .components["chattermost-postgres"].envFile)' "$root/examples/installation.json" > "$temporary/kind-config.json"
  (cd "$root" && HIVE_ROOT=$root HIVE_VERSION=4.0.0 HIVE_MANIFEST="$1" HIVE_TRUST_KEY="$temporary/publisher.pub" HIVE_CONFIG="$temporary/kind-config.json" bash -c 'source scripts/suite/controller.sh; hive_validate; hive_manifest; [[ "$HIVE_CONTROLLER_DIGEST" == "$(jq -r .controllerSHA256 "$HIVE_MANIFEST")" ]]' > "$temporary/kind.log" 2>&1)
}
agents_check "$agents" || { cat "$temporary/kind.log" >&2; echo 'An Agent server installation was refused its own manifest' >&2; exit 1; }
# The normal entry point picks the Agents manifest without an explicit manifest path.
mkdir -p "$root/releases/agents"
cp "$ops" "$ops.sig" "$root/releases/"
cp "$agents" "$agents.sig" "$root/releases/agents/"
agent_plan() { "$root/hive.sh" plan --config "$1" --trust-key "$temporary/publisher.pub" --non-interactive; }
agent_plan "$temporary/kind-config.json" > "$temporary/agent-plan.json"
jq -e --arg digest "$(sha256sum "$agents" | cut -d ' ' -f1)" '
  .kind=="agents" and .tenant=="example" and .ops.url=="https://ops.example.com" and
  .ops.linkProtocol==1 and .manifestDigest==$digest and
  (.components|has("hive-registry") or has("oathweave")|not)
' "$temporary/agent-plan.json" >/dev/null || { echo 'The Agent server plan did not select the signed Agents manifest'; exit 1; }
refuse_agent_plan() {
  jq "$1" "$temporary/kind-config.json" > "$temporary/bad-kind-config.json"
  if agent_plan "$temporary/bad-kind-config.json" > "$temporary/kind.log" 2>&1; then echo "Invalid Agent server plan passed: $1" >&2; exit 1; fi
  grep -Fq "$2" "$temporary/kind.log" || { cat "$temporary/kind.log" >&2; exit 1; }
}
refuse_agent_plan '.ops.linkProtocol=2' 'Agent link protocol 1 does not accept Ops protocol 2'
refuse_agent_plan '.ops.url=(.origin|ascii_upcase|sub("^HTTPS";"https"))+":443"' 'separate HTTPS origin'
refuse_agent_plan '.hosts.extra=.hosts.control' 'one host'
refuse_agent_plan '.components["hive-registry"]={host:"control"}' 'cannot run a local one'
# The controller uses the signed tool image in a disposable container and sends the token only
# on stdin. The HTTPS ceremony itself is tested with the Registry CLI.
mkdir "$temporary/join-tools"
printf 'fixture Agent public CA\n' > "$temporary/agent-ca.pem"
printf 'fixture Ops public CA\n' > "$temporary/ops-ca.pem"
printf 'hjt_fixture-token\n' > "$temporary/join-token"
jq --arg directory "$temporary/new-agent" --arg ca "$temporary/ops-ca.pem" '
  .release="4.0.0" | .hosts.control.target="local" | .hosts.control.directory=$directory | .ops.caFile=$ca |
  .console.runtimeFile=($directory+"/config/runtime.json") | .ops.agentServerId="example"
' "$temporary/kind-config.json" > "$temporary/join-config.json"
cat > "$temporary/join-tools/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == info || "$1" == ps ]]; then exit 0; fi
[[ "$*" != *hjt_fixture-token* && "$*" == *"$FIXTURE_LINK_IMAGE"* ]]
case "$*" in
  *'agent-link join /state')
    jq -e '.joinToken=="hjt_fixture-token" and .serverId=="example" and .opsOrigin=="https://ops.example.com" and
      .opsCa!=.ca and (.products|index("hivemem")!=null)' >/dev/null
    printf '{"serverId":"example","status":"pending"}\n';;
  *'agent-link read /state') printf '{"serverId":"example","status":"active"}\n';;
  *'agent-link leave /state') printf '{"serverId":"example","status":"left"}\n';;
  *'agent-link describe /state') cat "$HIVE_TEST_APPROVED_LINK";;
  *'agent-link sync /state')
    jq -e '.inventory.installation.id=="example" and .inventory.installation.kind=="agents" and
      (.inventory.installed|any(.id=="hivemem")) and .observations.hosts[0].active==true' >/dev/null
    printf '{"status":"synchronized","remaining":0}\n';;
  *) exit 1;;
esac
EOF
chmod +x "$temporary/join-tools/docker"
FIXTURE_LINK_IMAGE=$(jq -er '.link.toolImage' "$agents")
export FIXTURE_LINK_IMAGE
PATH="$temporary/join-tools:$PATH" "$root/hive.sh" join --config "$temporary/join-config.json" --trust-key "$temporary/publisher.pub" \
  --non-interactive --agent-ca-file "$temporary/agent-ca.pem" --join-token-file "$temporary/join-token" |
  jq -e '.status=="pending"' >/dev/null
PATH="$temporary/join-tools:$PATH" "$root/hive.sh" link status --config "$temporary/join-config.json" --trust-key "$temporary/publisher.pub" \
  --non-interactive | jq -e '.status=="active"' >/dev/null
if PATH="$temporary/join-tools:$PATH" "$root/hive.sh" leave --config "$temporary/join-config.json" --trust-key "$temporary/publisher.pub" \
  --non-interactive > "$temporary/kind.log" 2>&1; then echo 'Unconfirmed leave was accepted' >&2; exit 1; fi
grep -q -- 'requires --yes' "$temporary/kind.log"
PATH="$temporary/join-tools:$PATH" "$root/hive.sh" leave --config "$temporary/join-config.json" --trust-key "$temporary/publisher.pub" \
  --non-interactive --yes | jq -e '.status=="left"' >/dev/null
agent_plan "$temporary/join-config.json" | jq '{version:.release, digest:.manifestDigest, plan:.planDigest}' > "$temporary/new-agent/receipt.json"
printf '{"services":{}}\n' > "$temporary/new-agent/compose.json"
PATH="$temporary/join-tools:$PATH" "$root/hive.sh" link sync --config "$temporary/join-config.json" --trust-key "$temporary/publisher.pub" \
  --non-interactive | jq -e '.status=="synchronized"' >/dev/null
rm "$temporary/new-agent/receipt.json"
if PATH="$temporary/join-tools:$PATH" "$root/hive.sh" link sync --config "$temporary/join-config.json" --trust-key "$temporary/publisher.pub" --non-interactive > "$temporary/kind.log" 2>&1; then
  echo 'Registry sync accepted a host without its active release receipt' >&2; exit 1
fi
grep -q 'needs the active signed Agent installation' "$temporary/kind.log"
# Pass the public link reply into the real host initializer. The fake tool never supplies
# a private key, bearer token or product secret to the controller.
for site in agent ops; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$site.example.com" \
    -addext "subjectAltName=DNS:$site.example.com" -keyout "$temporary/$site-console.key" \
    -out "$temporary/$site-console.pem" >/dev/null 2>&1
done
export HIVE_TEST_APPROVED_LINK="$temporary/approved-agent.json"
jq -n --rawfile agentCa "$temporary/agent-console.pem" --rawfile opsCa "$temporary/ops-console.pem" \
  --slurpfile cfg "$temporary/join-config.json" '
  "https://ops.example.com/api/oathweave" as $issuer |
  {agentOrigin:"https://agent.example.com:65446",opsOrigin:"https://ops.example.com",$agentCa,$opsCa,
   link:{issuer:$issuer,serverId:"example",endpoints:{jwks:($issuer+"/oauth/jwks"),userinfo:($issuer+"/oauth/userinfo")},
     clientIds:{browser:"hivexui-agents--example"},
     audiences:($cfg[0].components|keys|map(select(IN("emberpath","hivemem","hiveskills","chattermost","emberfold"))|
       {key:.,value:(.+"@example")})|from_entries)}}
' > "$HIVE_TEST_APPROVED_LINK"
rm "$temporary/new-agent/compose.json"
jq --arg user "$(id -u):$(id -g)" '.components |= map_values(.service.user=$user)' "$agents" > "$temporary/bootstrap-agents.json"
sign "$temporary/bootstrap-agents.json"
bootstrap_agents() {
  PATH="$temporary/join-tools:$PATH" "$root/hive.sh" init --config "$temporary/init-agent-config.json" \
    --manifest "$temporary/bootstrap-agents.json" --signature "$temporary/bootstrap-agents.json.sig" \
    --trust-key "$temporary/publisher.pub" --non-interactive --yes
}
jq --arg dir "$temporary" '
  .origin="https://agent.example.com:65446" | .ops.caFile=($dir+"/ops-console.pem") |
  .firewall={operators:["192.0.2.10/32"],ops:["192.0.2.11/32"]} |
  .console.httpsPort=65446 | .bootstrap.certificateFile=($dir+"/agent-console.pem") |
  .bootstrap.privateKeyFile=($dir+"/agent-console.key") |
  .hosts.control.directory as $base | .components |= with_entries(.key as $name |
    if $name=="hivexui" then . else
      .value.configDirectory=($base+"/config/"+$name) |
      if .value.envFile then .value.envFile=($base+"/config/"+$name+".env") else . end
    end)
' "$temporary/join-config.json" > "$temporary/init-agent-config.json"
bootstrap_agents > "$temporary/agent-init.log" 2>&1 || { cat "$temporary/agent-init.log" >&2; exit 1; }
agent_config="$temporary/new-agent/config"
jq -e '.edition=="agents" and .identity.linkedInstallationId=="example" and
  .identity.clients.hivemem=="hivexui-agents--example" and (.products|has("oathweave")|not)' "$agent_config/runtime.json" >/dev/null
grep -Fxq 'OATHWEAVE_AUDIENCE=hivemem@example' "$agent_config/hivemem.env"
grep -Fxq 'HIVE_SKILLS_EXECUTOR_MODE=pull' "$agent_config/hiveskills.env"
grep -Fxq 'EMBERPATH_IAM_BRIDGE=off' "$agent_config/emberpath.env"
test ! -e "$agent_config/oathweave.env" && test ! -e "$agent_config/hive-registry.env"
test "$(grep -c -- '-----BEGIN CERTIFICATE-----' "$agent_config/hivemem/authority.pem")" == 2
test "$(grep -c -- '-----BEGIN CERTIFICATE-----' "$agent_config/ingress/backend-ca.pem")" == 1
bootstrap_agents >/dev/null
cp "$HIVE_TEST_APPROVED_LINK" "$temporary/valid-agent-link.json"
jq '.link.serverId="another"' "$temporary/valid-agent-link.json" > "$HIVE_TEST_APPROVED_LINK"
if bootstrap_agents > "$temporary/agent-init.log" 2>&1; then echo 'Initialization took authority from a different link' >&2; exit 1; fi
grep -q 'Approved Agent link does not match' "$temporary/agent-init.log"
jq --rawfile wrong "$temporary/ops-console.pem" '.agentCa=$wrong' "$temporary/valid-agent-link.json" > "$HIVE_TEST_APPROVED_LINK"
if bootstrap_agents > "$temporary/agent-init.log" 2>&1; then echo 'Initialization accepted a certificate outside the approved Agent CA' >&2; exit 1; fi
grep -q 'not trusted by the approved Agent CA' "$temporary/agent-init.log"
jq '.controllerSHA256=("0"*64)' "$agents" > "$temporary/kinds/agents/other.json"; sign "$temporary/kinds/agents/other.json"
if agents_check "$temporary/kinds/agents/other.json"; then echo 'An Agents manifest of another controller passed' >&2; exit 1; fi
grep -q 'Signed release requires different controller source' "$temporary/kind.log" || { cat "$temporary/kind.log" >&2; echo 'The Agents manifest did not reach the controller digest check' >&2; exit 1; }
rm "$temporary/kinds/agents/other.json" "$temporary/kinds/agents/other.json.sig"
# Inputs without a link still build the one manifest of a suite 3 release, byte for byte.
build --version 9.9.9 --inputs "$temporary/inputs.json" --pinned "$temporary/pinned.json" --output "$temporary/again.json" >/dev/null
cmp "$temporary/again.json" "$temporary/original.json" || { echo 'A suite 3 manifest changed' >&2; exit 1; }
jq -e 'has("kind") or has("link") or has("upgrade")|not' "$temporary/again.json" >/dev/null || { echo 'A suite 3 manifest gained a suite 4 key' >&2; exit 1; }
echo 'build-suite-manifest: ok'
