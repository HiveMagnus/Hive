#!/usr/bin/env bash
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "$1" >&2; exit 1; }
manifests() { bash "$root/scripts/release/release-manifests.sh" "$@"; }
refused() { # MESSAGE COMMAND...
  local message=$1; shift
  if manifests "$@" > "$work/refused.log" 2>&1; then fail "Accepted: $*"; fi
  grep -q -- "$message" "$work/refused.log" || { cat "$work/refused.log" >&2; fail "Expected '$message': $*"; }
}

# A suite 3 release: every answer is what the release workflow read from the one manifest before.
newest=$(find "$root/releases" -maxdepth 1 -type f -name '[0-9]*.[0-9]*.[0-9]*.json' ! -name '*.inputs.json' ! -name '*.reviewed-extensions.json' -printf '%f\n' | sort -V | tail -n 1)
release=$root/releases/$newest
jq -e 'has("kind")|not' "$release" >/dev/null || fail "$newest has a kind: compare a suite 3 release here"
[[ $(manifests list "$release") == "$release" ]] || fail 'A suite 3 release does not list its one manifest'
while read -r product; do
  before=$(jq -r --arg name "$product" 'if $name=="chat-migrator" then .components.chattermost.initialization.image else .components[$name].image end' "$release")
  [[ $(manifests image "$release" "$product") == "$before" && "$before" == *@sha256:* ]] || fail "The pinned image of $product changed"
done < <(jq -r '.products|keys[]' "${release%.json}.inputs.json")
[[ $(manifests image "$release" absent) == null ]] || fail 'A product no manifest has is not null'
{
  printf -- '- Controller source SHA-256: `%s`\n' "$(jq -r .controllerSHA256 "$release")"
  jq -r '.components.magnus.reviewedExtensions // empty|"- Signed reviewed-extension list: version \(.version), SHA-256 `\(.sha256)` (attached with its signature)"' "$release"
  printf '\n'
  printf '| Component | Version | Image |\n|---|---|---|\n'
  jq -r '.components|to_entries[]|"| \(.key) | \(.value.version) | `\(.value.image)` |"' "$release"
  jq -r '.components.chattermost.initialization.image // empty|"| chattermost-migrator | | `\(.)` |"' "$release"
} > "$work/before.md"
manifests notes "$release" > "$work/notes.md"
cmp "$work/before.md" "$work/notes.md" || fail 'The release notes of a suite 3 release changed'
mkdir "$work/assets"
expected=("$release" "$release.sig")
if jq -e '.components.magnus.reviewedExtensions!=null' "$release" >/dev/null; then expected+=("${release%.json}.reviewed-extensions.json" "${release%.json}.reviewed-extensions.json.sig"); fi
[[ $(manifests assets "$release" "$work/assets") == "$(printf '%s\n' "${expected[@]}")" ]] || fail 'The assets of a suite 3 release changed'
[[ -z $(ls -A "$work/assets") ]] || fail 'A suite 3 release copied an asset'

# A release of two kinds: both manifests answer.
image() { printf 'example.com/%s@sha256:%064d' "$1" "$2"; }
mkdir -p "$work/releases/agents"
ops=$work/releases/4.0.0.json agents=$work/releases/agents/4.0.0.json
jq -n --arg ingress "$(image ingress 1)" --arg magnus "$(image magnus 2)" --arg console "$(image hivexui-ops 5)" '{version:"4.0.0",kind:"ops",controllerSHA256:("a"*64),
  components:{hivexui:{version:"1.2.3",image:$console},ingress:{version:"1.0.0",image:$ingress},magnus:{version:"5.0.0",image:$magnus,reviewedExtensions:{version:7,sha256:("b"*64)}}}}' > "$ops"
jq -n --arg ingress "$(image ingress 1)" --arg chat "$(image chattermost 3)" --arg migrator "$(image migrator 4)" --arg console "$(image hivexui-agents 6)" '{version:"4.0.0",kind:"agents",controllerSHA256:("a"*64),
  reviewedExtensions:{version:7,sha256:("b"*64)},
  components:{hivexui:{version:"1.2.3",image:$console},chattermost:{version:"1.2.0",image:$chat,initialization:{image:$migrator}},ingress:{version:"1.0.0",image:$ingress}}}' > "$agents"
for file in "$ops" "$agents" "$work/releases/4.0.0.reviewed-extensions.json"; do printf 'fixture\n' > "$file.sig"; done
printf '{"version":7}\n' > "$work/releases/4.0.0.reviewed-extensions.json"
[[ $(manifests list "$ops") == "$ops"$'\n'"$agents" ]] || fail 'A release of two kinds does not list both manifests, Ops first'
[[ $(manifests image "$ops" magnus) == "$(image magnus 2)" && $(manifests image "$ops" chattermost) == "$(image chattermost 3)" &&
   $(manifests image "$ops" hivexui) == "$(image hivexui-ops 5)" && $(manifests image "$ops" hivexui-agents) == "$(image hivexui-agents 6)" &&
   $(manifests image "$ops" chat-migrator) == "$(image migrator 4)" && $(manifests image "$ops" ingress) == "$(image ingress 1)" && $(manifests image "$ops" absent) == null ]] ||
  fail 'A product of either kind is not read from its manifest'
manifests notes "$ops" > "$work/notes.md"
grep -qxF -- "- Controller source SHA-256: \`$(printf 'a%.0s' {1..64})\`" "$work/notes.md" && grep -q '^- Signed reviewed-extension list: version 7,' "$work/notes.md" &&
  grep -qF 'attached as `agents-4.0.0.json` (`releases/agents/4.0.0.json` in the tagged tree)' "$work/notes.md" || { cat "$work/notes.md" >&2; fail 'The notes of a release of two kinds are incomplete'; }
for row in "| ingress | ops, agents | 1.0.0 | \`$(image ingress 1)\` |" "| magnus | ops | 5.0.0 | \`$(image magnus 2)\` |" "| chattermost | agents | 1.2.0 | \`$(image chattermost 3)\` |" "| chattermost-migrator | agents | | \`$(image migrator 4)\` |"; do
  [[ $(grep -cxF -- "$row" "$work/notes.md") == 1 ]] || { cat "$work/notes.md" >&2; fail "Missing or repeated row: $row"; }
done
grep -Fxq "| hivexui | ops | 1.2.3 | \`$(image hivexui-ops 5)\` |" "$work/notes.md"
grep -Fxq "| hivexui | agents | 1.2.3 | \`$(image hivexui-agents 6)\` |" "$work/notes.md"
[[ $(grep -c '^| ' "$work/notes.md") == 7 ]] || fail 'The component table of a release of two kinds has other rows'
manifests assets "$ops" "$work/assets" > "$work/assets.txt"
[[ $(cat "$work/assets.txt") == "$(printf '%s\n' "$ops" "$ops.sig" "$work/assets/agents-4.0.0.json" "$work/assets/agents-4.0.0.json.sig" "$work/releases/4.0.0.reviewed-extensions.json" "$work/releases/4.0.0.reviewed-extensions.json.sig")" ]] || { cat "$work/assets.txt" >&2; fail 'The assets of a release of two kinds are not both manifests, their signatures and the list'; }
cmp "$agents" "$work/assets/agents-4.0.0.json" && cmp "$agents.sig" "$work/assets/agents-4.0.0.json.sig" || fail 'The attached Agents manifest differs from the signed one'
[[ $(xargs -n 1 basename < "$work/assets.txt" | sort | uniq -d | wc -l) == 0 ]] || fail 'Two release assets share a name'

# Refusals: nothing is answered for half a release.
refused 'a release is read from its Ops manifest' list "$agents"
cp "$agents" "$work/agents.original"
jq --arg other "$(image ingress 9)" '.components.ingress.image=$other' "$work/agents.original" > "$agents"
for command in list notes; do refused 'Shared components differ between the Ops and Agents manifests' "$command" "$ops"; done
refused 'Shared components differ between the Ops and Agents manifests' image "$ops" ingress
cp "$work/agents.original" "$agents"
rm "$agents.sig"; refused 'Missing .*agents/4.0.0.json.sig' assets "$ops" "$work/assets"; printf 'fixture\n' > "$agents.sig"
rm "$work/releases/4.0.0.reviewed-extensions.json.sig"; refused 'Missing .*reviewed-extensions.json.sig' assets "$ops" "$work/assets"
jq '.version="4.0.1"' "$agents" > "$work/next" && mv "$work/next" "$agents"
for command in list notes; do refused 'is not the Agents manifest of' "$command" "$ops"; done
refused 'is not the Agents manifest of' image "$ops" magnus
jq 'del(.kind)' "$ops" > "$work/plain.json"; mkdir "$work/agents"; cp "$agents" "$work/agents/plain.json"
refused 'has no kind' list "$work/plain.json"
rm "$agents"; refused 'Missing .*agents/4.0.0.json' list "$ops"
refused 'Missing' list "$work/absent.json"
rm -r "$work/agents"; refused 'usage' unknown "$work/plain.json"
echo 'release-manifests: ok'
