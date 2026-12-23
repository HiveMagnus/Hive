"""Check for drift since the last manual Qdrant security review. Never auto-upgrade."""
import json
import re
import subprocess
import tomllib


def api(path):
    return subprocess.check_output(["gh", "api", "repos/qdrant/qdrant/" + path])


def main():
    tag = json.loads(api("releases/latest"))["tag_name"]
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise ValueError("unexpected stable release tag")
    lock = subprocess.check_output(["gh", "api", "-H", "Accept: application/vnd.github.raw+json",
                                    "repos/qdrant/qdrant/contents/Cargo.lock?ref=" + tag])
    zstd = [p["version"] for p in tomllib.loads(lock.decode())["package"] if p["name"] == "zstd-sys"]
    print("Latest stable Qdrant", tag, "zstd-sys", zstd)
    findings = []
    # Upstream review only. See deployment/datastores/qdrant/README.md for storage constraints.
    if (tag, zstd) != ("v1.21.0", ["2.2.0+zstd.1.6.0"]):
        findings.append("Review new upstream build for Zstandard and storage compatibility")
    advisories = json.loads(api("security-advisories?per_page=100"))
    if not isinstance(advisories, list) or len(advisories) >= 100:
        raise ValueError("incomplete advisory data")
    reviewed = {
        "GHSA-frc7-44gm-99qq": "2026-10-22T14:29:45Z",
        "GHSA-3gph-6c29-p29v": "2026-10-05T14:56:05Z",
        "GHSA-f632-vm87-2m2f": "2026-02-05T18:10:58Z",
    }
    if {item["ghsa_id"]: item["updated_at"] for item in advisories} != reviewed:
        findings.append("Review changed upstream security advisories")
    if findings:
        raise SystemExit("\n".join(findings))


if __name__ == "__main__":
    main()
