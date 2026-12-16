#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
bash "$ROOT/scripts/release/check-residual-risks.sh" >/dev/null || fail 'The repository residual risks do not match their pins'
mkdir -p "$temporary/deployment"
cat > "$temporary/deployment/residual-risks.json" <<'JSON'
{
  "schema": 1,
  "risks": [
    {
      "id": "qdrant-bundled-zstd-1.5",
      "advisory": "CVE-2026-124851",
      "image": "hive-qdrant",
      "buildArg": "QDRANT_IMAGE",
      "reviewedPin": "qdrant/qdrant:v1.18.3@sha256:0bd98fa7977f1e75694779359ca4e212822e5a71334e28421182f72f209d5286",
      "reviewed": "2026-11-26",
      "summary": "Qdrant 1.18.3 links Zstandard 1.5.x statically into /qdrant/qdrant, where Trivy does not report it. zstd 1.5.1 to 1.5.7 are affected; 1.6.0 fixes it. No Qdrant release bundles 1.6.0 yet. Exploitability in Qdrant is unverified.",
      "resolveWhen": "A Qdrant release bundles zstd 1.6.0 or later: pin it in a new hive-qdrant version and a datastore profile, then remove this entry."
    }
  ]
}
JSON
jq '(.images[]|select(.image=="hive-qdrant")|.buildArgs.QDRANT_IMAGE)="qdrant/qdrant:v9.9.9@sha256:'"$(printf 'a%.0s' {1..64})"'"' "$ROOT/deployment/images.json" > "$temporary/deployment/images.json"
if HIVE_RISKS_ROOT=$temporary bash "$ROOT/scripts/release/check-residual-risks.sh" 2> "$temporary/err"; then fail 'A changed Qdrant pin passed without re-review'; fi
grep -q 'qdrant-bundled-zstd-1.5 (CVE-2026-124851): hive-qdrant now pins qdrant/qdrant:v9.9.9' "$temporary/err" || fail 'The re-review message is unclear'
cp "$temporary/deployment/residual-risks.json" "$temporary/deployment/residual-risks.json.bak"
jq '.risks[0].id="BAD id"' "$temporary/deployment/residual-risks.json.bak" > "$temporary/deployment/residual-risks.json"
if HIVE_RISKS_ROOT=$temporary bash "$ROOT/scripts/release/check-residual-risks.sh" 2>/dev/null; then fail 'A malformed register passed'; fi
printf 'Passed: residual risks are bound to their reviewed upstream pins.\n'
