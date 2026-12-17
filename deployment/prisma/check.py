from pathlib import Path
import tempfile
import unittest

from audit import affected, severe
from verify import active_graph, inspect, verify_graph


class Regression(unittest.TestCase):
    def test_dangerous_features_and_transitives(self):
        baseline = [('openssl', '0.10.82'), ('postgres-protocol', '0.6.12'),
                    ('rustls-webpki', '0.103.17'), ('libz-sys', '1.1.33'),
                    ('libsqlite3-sys', '0.30.1'), ('serde_json', '1.0.157')]
        verify_graph(baseline)
        for bad in [('zstd-sys', '2.0.13+zstd.1.5.6'), ('failure', '0.1.8'),
                    ('hickory-proto', '0.24.4'), ('openssl', '0.10.74'),
                    ('postgres-protocol', '0.6.8'), ('rustls-webpki', '0.103.7')]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                verify_graph(baseline + [bad])

    def test_elf_rejects_wrong_architecture_and_zstd_markers(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'example'
            header = b'\x7fELF\x02\x01' + bytes(12) + bytes([62, 0])
            path.write_bytes(header + b'revision ZSTD_decompress')
            with self.assertRaisesRegex(ValueError, 'ELF header'):
                inspect(path, 'arm64', 'revision')
            with self.assertRaisesRegex(ValueError, 'ZSTD_decompress'):
                inspect(path, 'amd64', 'revision')

    def test_second_cargo_tree_root_is_checked(self):
        lines = ['schema-engine-cli v0.1.0 (path)', '', 'node-api v0.1.0', 'zstd v0.13.6']
        self.assertEqual(list(active_graph(lines))[-1], ('zstd', '0.13.6'))

    def test_advisory_boundaries(self):
        record = {'ranges': [{'type': 'SEMVER', 'events': [
            {'introduced': '0'}, {'fixed': '0.6.12'},
            {'introduced': '1.1.0'}, {'last_affected': '1.1.2'}]}]}
        for version in ['0.6.8', '0.6.12-beta.2', '1.1.2+build']:
            self.assertTrue(affected(version, record))
        for version in ['0.6.12', '1.0.0', '1.1.3']:
            self.assertFalse(affected(version, record))
        self.assertTrue(severe({'database_specific': {'severity': 'HIGH'}}))
        self.assertTrue(severe({'severity': [{'type': 'CVSS_V3',
                              'score': 'CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:N/A:N'}]}))


if __name__ == '__main__':
    unittest.main()
