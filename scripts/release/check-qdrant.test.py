import json
import runpy
from pathlib import Path
from unittest.mock import patch

validate = runpy.run_path(str(Path(__file__).with_name("check-qdrant.py")))["validate"]
root = {"name": "qdrant", "version": "1.18.3", "root": True}
lib = {"name": "zstd-sys", "version": "2.2.0+zstd.1.6.0"}
old = {"name": "zstd-sys", "version": "2.1.3+zstd.1.5.7"}
for machine, code in [(62, bytes.fromhex("b868290000c3")), (183, bytes.fromhex("002d8552c0035fd6"))]:
    validate([root, lib], machine, code)
    for deps, body in [
        ([], code), ([old], code), ([lib, old], code), ([lib], code[:-1]),
        ([lib, {"name": "quinn-proto", "version": "0.11.14"}], code),
        ([lib, {"name": "pyo3"}], code),
    ]:
        try:
            validate([root, *deps], machine, body)
        except ValueError:
            continue
        raise AssertionError((deps, body))

# The upstream review is independent of the version in the shipped binary.
monitor = runpy.run_path(str(Path(__file__).with_name("monitor-qdrant.py")))["main"]
reviewed = [
    {"ghsa_id": "GHSA-frc7-44gm-99qq", "updated_at": "2026-10-22T14:29:45Z"},
    {"ghsa_id": "GHSA-3gph-6c29-p29v", "updated_at": "2026-10-05T14:56:05Z"},
    {"ghsa_id": "GHSA-f632-vm87-2m2f", "updated_at": "2026-02-05T18:10:58Z"},
]


def check_upstream(tag="v1.21.0", zstd=lib, advisories=reviewed):
    lock = f'[[package]]\nname = "zstd-sys"\nversion = "{zstd["version"]}"\n'
    replies = [json.dumps({"tag_name": tag}).encode(), lock.encode(), json.dumps(advisories).encode()]
    with patch("subprocess.check_output", side_effect=replies):
        monitor()


check_upstream()
for change in [{"tag": "v1.21.1"}, {"zstd": old}, {"advisories": reviewed[:-1]}]:
    try:
        check_upstream(**change)
    except SystemExit as error:
        assert "Review" in str(error)
    else:
        raise AssertionError(change)
