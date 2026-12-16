#!/usr/bin/env bash
# Scan Cargo dependencies extracted from the image bytes. Keep package
# and severity decisions alongside the primary image scan evidence.
set -euo pipefail
cd "$(dirname "$0")/../.."
reports=${1:?supply the image scan report directory}
test -s "$reports/static-zstd.json"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
python3 -m venv "$tmp/tools"
"$tmp/tools/bin/python" -m pip install --disable-pip-version-check --require-hashes -q -r deployment/prisma/requirements.txt
curl -fsSL --retry 4 --max-time 120 https://osv-vulnerabilities.storage.googleapis.com/crates.io/all.zip -o "$tmp/osv.zip"
sha256sum "$tmp/osv.zip" | cut -d' ' -f1 > "$reports/osv.sha256"
"$tmp/tools/bin/python" deployment/prisma/audit.py "$tmp/osv.zip" "$reports/static-zstd.json" | tee "$reports/cargo-advisories.txt"
