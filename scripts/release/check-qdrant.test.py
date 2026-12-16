import runpy
from pathlib import Path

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
