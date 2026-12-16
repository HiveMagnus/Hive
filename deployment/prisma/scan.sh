#!/usr/bin/env bash
set -euo pipefail
out=$(realpath "${1:?build directory}")
reports=$(realpath "${2:?report directory}")
mkdir -p "$reports"
curl -fsSL --retry 3 https://osv-vulnerabilities.storage.googleapis.com/crates.io/all.zip -o "$reports/osv.zip"
sha256sum "$reports/osv.zip"
python3 "$(dirname "$0")/audit.py" "$reports/osv.zip" "$out"/linux_*/engines/manifest.json | tee "$reports/audit.txt"
docker run --rm -v "$out:/scan:ro" \
  mirror.gcr.io/aquasec/trivy@sha256:be1190afcb28352bfddc4ddeb71470835d16462af68d310f9f4bca710961a41e \
  rootfs --scanners vuln --severity HIGH,CRITICAL --format json --exit-code 1 /scan > "$reports/trivy.json"
count=$(find "$out" -type f ! -name manifest.json | wc -l)
jq -e --argjson count "$count" '[.Results[] | select(.Type=="rustbinary")] | length==$count and $count>=2' "$reports/trivy.json"
