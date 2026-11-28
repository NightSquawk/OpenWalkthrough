import hashlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import unquote

sys.path.insert(0, str(Path(__file__).parent))
import release

SOURCE = 'Example/Walkthrough'
DEST = 'Example/Builder'
MAIN, COMMIT, CONTROLLER, OLD, ANNOTATION = [c * 40 for c in '12345']
TAG = 'v1.2.0'


class FakeHub:
    def __init__(self):
        self.tags = {TAG: COMMIT, 'v1.10.0': MAIN, 'v1.0.2': OLD, 'v1.1.0-rc': OLD}
        self.main = MAIN
        self.receipts = {}
        self.releases = []
        self.assets = {}
        self.writes = []
        self.sends = 0
        self.interrupt_at = None
        self.dest = DEST

    def pages(self, path):
        if path.endswith('/assets'):
            return list(self.assets.values())
        if path == f'/repos/{SOURCE}/tags':
            return [{'name': k} for k in self.tags]
        if path == f'/repos/{self.dest}/releases':
            return list(self.releases)
        raise AssertionError(path)

    def request(self, method, path, body=None, asset=None, download=False):
        if method in ('POST', 'PATCH', 'DELETE'):
            self.writes.append((method, path))
        if method == 'GET' and path.startswith(f'/repos/{SOURCE}/git/ref/'):
            ref = path.split('/git/ref/')[1]
            if ref == 'heads/main':
                return {'object': {'type': 'commit', 'sha': self.main}}
            tag = ref[len('tags/'):]
            if tag not in self.tags:
                raise release.APIError(method, path, 404)
            return {'object': {'type': 'tag', 'sha': ANNOTATION}} if tag == TAG else {'object': {'type': 'commit', 'sha': self.tags[tag]}}
        if path == f'/repos/{SOURCE}/git/tags/{ANNOTATION}':
            return {'object': {'type': 'commit', 'sha': self.tags[TAG]}}
        if '/compare/' in path:
            base = path.split('/compare/')[-1].split('...')[0]
            return {'status': 'diverged' if base == OLD else 'ahead', 'merge_base_commit': {'sha': base}}
        if path.startswith(f'/repos/{DEST}/git/ref/'):
            ref = path.split('/git/ref/')[1]
            if ref == 'heads/main':
                return {'object': {'type': 'commit', 'sha': CONTROLLER}}
            tag = ref[len('tags/'):]
            if tag not in self.receipts:
                raise release.APIError(method, path, 404)
            return {'object': {'type': 'commit', 'sha': self.receipts[tag]}}
        root = f'/repos/{self.dest}/releases'
        if method == 'POST' and path == root:
            r = dict(id=17, **body)
            self.releases.append(r)
            return dict(r)
        if method == 'GET' and path == root + '/17':
            return dict(self.releases[0])
        if method == 'PATCH' and path == root + '/17':
            r = self.releases[0]
            r.update(body)
            self.receipts[r['tag_name']] = r['target_commitish']
            return dict(r)
        if method == 'POST' and asset:
            self.sends += 1
            if self.interrupt_at == self.sends:
                raise release.APIError(method, path, 502)
            name = unquote(path.split('?name=')[1])
            content = asset.path.read_bytes()
            a = {'name': name, 'size': len(content), 'state': 'uploaded', 'id': 100 + self.sends,
                 'digest': 'sha256:' + hashlib.sha256(content).hexdigest()}
            self.assets[name] = a
            return dict(a)
        if method == 'DELETE' and '/assets/' in path:
            identifier = int(path.split('/')[-1]); self.assets = {n: a for n, a in self.assets.items() if a['id'] != identifier}
            return
        raise AssertionError((method, path))


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.products = root / 'build'; self.products.mkdir()
        (self.products / 'nested').mkdir()
        (self.products / 'linux.tar.gz').write_bytes(b'synthetic-linux')
        (self.products / 'nested' / 'android.apk').write_bytes(b'synthetic-android')
        self.files = release.artifacts(self.products, root)
        self.hub = FakeHub()

    def publish(self):
        release.publish(self.hub, SOURCE, self.hub.dest, TAG, COMMIT, self.files, CONTROLLER)

    def test_select_semver_annotated_and_main_reachability(self):
        self.assertEqual(TAG, release.select(self.hub, SOURCE, DEST, '')['tag'])
        self.assertEqual(COMMIT, release.select(self.hub, SOURCE, DEST, TAG)['sha'])
        with self.assertRaises(release.ReleaseError):
            release.select(self.hub, SOURCE, DEST, 'v1.0.2')
        self.assertFalse(self.hub.writes)
        self.publish()
        self.assertEqual('false', release.select(self.hub, SOURCE, DEST, TAG)['ready'])
        self.assertEqual('v1.10.0', release.select(self.hub, SOURCE, DEST, '')['tag'])
        self.hub.tags[TAG] = MAIN
        with self.assertRaisesRegex(release.ReleaseError, 'different or unverified'):
            release.select(self.hub, SOURCE, DEST, TAG)

    def test_resume_and_verify_idempotently(self):
        self.hub.interrupt_at = 2
        with self.assertRaises(release.APIError): self.publish()
        self.assertTrue(self.hub.releases[0]['draft'])
        self.assertEqual('true', release.select(self.hub, SOURCE, DEST, TAG)['ready'])
        self.hub.assets['android.apk'] = {'name': 'android.apk', 'size': 0, 'id': 3, 'state': 'starter'}
        self.hub.interrupt_at = None
        self.publish()
        self.assertFalse(self.hub.releases[0]['draft'])
        self.assertIn(('DELETE', f'/repos/{DEST}/releases/assets/3'), self.hub.writes)
        self.assertEqual(set(self.files), set(self.hub.assets))
        count = len(self.hub.writes)
        self.publish()
        self.assertEqual(count, len(self.hub.writes))
        self.hub.assets['android.apk']['digest'] = 'sha256:' + 'f' * 64
        with self.assertRaisesRegex(release.ReleaseError, 'different SHA-256'): self.publish()
        self.assertEqual(count, len(self.hub.writes))

    def test_refuse_retarget_and_foreign_assets(self):
        self.hub.receipts[TAG] = OLD
        with self.assertRaisesRegex(release.ReleaseError, 'moved'): self.publish()
        self.assertFalse(self.hub.writes)
        self.hub.receipts.clear(); self.publish()
        self.hub.assets['unknown.zip'] = {'name': 'unknown.zip'}
        with self.assertRaisesRegex(release.ReleaseError, 'Unexpected release asset'): self.publish()

    def test_public_promotion_targets_source_sha(self):
        self.hub.dest = SOURCE
        self.publish()
        self.assertEqual(COMMIT, self.hub.releases[0]['target_commitish'])

    def test_duplicate_products_and_checksums(self):
        checksum = self.files[release.SUMS].path.read_text()
        self.assertEqual(sorted(checksum.splitlines(), key=lambda line: line.split('  ')[1]), checksum.splitlines())
        (self.products / 'nested/linux.tar.gz').write_bytes(b'copy')
        with self.assertRaisesRegex(release.ReleaseError, 'Duplicate'): release.artifacts(self.products, Path(self.temp.name))
        (self.products / 'nested/linux.tar.gz').unlink()
        (self.products / release.SUMS).write_text('stale')
        with self.assertRaisesRegex(release.ReleaseError, 'does not match'): release.artifacts(self.products, Path(self.temp.name))

    def test_pagination(self):
        api = release.GitHub()
        def get(method, path):
            if path.endswith('page=1'): return list(range(100))
            if path.endswith('page=2'): return [100]
            self.fail(path)
        with patch.object(api, 'request', side_effect=get): self.assertEqual(list(range(101)), list(api.pages('/tags')))

    def test_invalid_ref_and_checkout_input(self):
        for bad in ['v01.0.0', 'v1.0.0\n', 'v1.2.3/evil', 'v1.2.3-rc.1']:
            with self.assertRaises(release.ReleaseError): release.version(bad)
        for bad in ['https://example', '../repo', 'Owner/Repo\n']:
            with self.assertRaises(release.ReleaseError): release.repository(bad)


if __name__ == '__main__':
    unittest.main()
