"""Match binary dependencies against the current OSV crates.io advisory export."""
import json
import sys
import zipfile
from pathlib import Path

import cvss
from semver import Version


def affected(version, record):
    if version in record.get('versions', []):
        return True
    for versions in record.get('ranges', []):
        if versions['type'] != 'SEMVER':
            continue
        active = False
        for event in versions['events']:
            kind, boundary = next(iter(event.items()))
            if kind == 'introduced':
                active = boundary == '0' or Version.parse(version) >= Version.parse(boundary)
            elif kind in ('fixed', 'limit', 'last_affected'):
                if active and (Version.parse(version) < Version.parse(boundary) or
                               (kind == 'last_affected' and Version.parse(version) == Version.parse(boundary))):
                    return True
                active = False
            else:
                raise ValueError(f'Unknown OSV boundary {kind}')
        if active:
            return True
    return False


def severe(advisory):
    if advisory.get('database_specific', {}).get('severity') in ('HIGH', 'CRITICAL'):
        return True
    calculators = {'CVSS_V2': cvss.CVSS2, 'CVSS_V3': cvss.CVSS3, 'CVSS_V4': cvss.CVSS4}
    return any(calculators[entry['type']](entry['score']).scores()[0] >= 7
               for entry in advisory.get('severity', []))


def audit(database, manifests):
    packages = {}
    for path in manifests:
        manifest = json.loads(Path(path).read_text())
        for graph in manifest['dependencies'].values():
            for package in graph:
                # Workspace members are not crates.io packages. Keep git forks in
                # the advisory comparison, including the locally patched C bindings.
                if package['source'] == 'local' and package['name'] != 'libsqlite3-sys':
                    continue
                packages.setdefault(package['name'], set()).add(package['version'])
    if len(packages) < 100:
        raise ValueError('Incomplete Cargo metadata')
    blocked = False
    with zipfile.ZipFile(database) as archive:
        seen = set()
        for member in archive.namelist():
            row = json.loads(archive.read(member))
            if row.get('withdrawn'):
                continue
            seen.add(row['id'])
            for item in row['affected']:
                name = item.get('package', {}).get('name')
                for version in sorted(packages.get(name, [])):
                    if affected(version, item):
                        high = severe(row)
                        blocked |= high
                        print('BLOCK' if high else 'REVIEW', name, version, row['id'])
        if 'GHSA-5x78-73v4-xg6w' not in seen or 'RUSTSEC-2026-0459' not in seen:
            raise ValueError('Unexpected or incomplete OSV export')
    print(f'Checked {len(packages)} Cargo names against {len(seen)} advisories')
    return blocked


if __name__ == '__main__':
    sys.exit(audit(sys.argv[1], sys.argv[2:]))
