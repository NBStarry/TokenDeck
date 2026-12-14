import copy
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('publisher', Path(__file__).with_name('publish-preview.py'))
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class PreviewExportTests(unittest.TestCase):
    def setUp(self):
        self.raw = json.loads((publisher.ROOT / 'tauri/src-tauri/tests/fixtures/mac-relay.json').read_text())
        self.selection = {'codexServiceID': 'codex-synthetic-a'}
        for item in self.raw['services']:
            item['config']['title'] = 'PRIVATE_EMAIL@example.test'
            item['config']['credentialFile'] = 'PRIVATE_PATH'
            item['status']['usage']['privateToken'] = 'PRIVATE_TOKEN'
        self.raw['services'][0]['status']['usage']['apiInfo'] = {'models': ['PRIVATE_NESTED_MODEL']}
        self.raw['services'][2]['status']['usage']['resetCredits'] = {'private': 'PRIVATE_NESTED_CREDIT'}

    def test_only_approved_sources_and_fields(self):
        result = publisher.sanitize(self.raw, self.selection)
        self.assertEqual([s['config']['id'] for s in result['services']], ['codex-1', 'deepseek'])
        self.assertEqual(result['services'][0]['status']['usage']['windows'][0]['pct'], 42)
        self.assertEqual(result['services'][1]['status']['usage']['apiInfo']['balances'][1]['total'], 12.34)
        encoded = json.dumps(result)
        for secret in ['PRIVATE_', 'synthetic', 'yicloud', 'Kimi', 'openRouter']:
            self.assertNotIn(secret, encoded)
        self.raw['services'].reverse()
        self.assertEqual(publisher.sanitize(self.raw, self.selection)['services'], result['services'])

    def test_routing_and_antigravity_never_leak_into_export(self):
        # 确认夹具本身包含 routing 与 antigravity-* 服务，验证导出产物严格零泄露
        self.assertIn('routing', self.raw)
        raw_ids = {s['config']['id'] for s in self.raw['services']}
        self.assertIn('antigravity-gemini', raw_ids)
        self.assertIn('antigravity-claude', raw_ids)

        result = publisher.sanitize(self.raw, self.selection)
        self.assertNotIn('routing', result)
        exported_ids = [s['config']['id'] for s in result['services']]
        self.assertEqual(exported_ids, ['codex-1', 'deepseek'])
        for sid in exported_ids:
            self.assertFalse(sid.startswith('antigravity'))

        encoded = json.dumps(result, ensure_ascii=False)
        for forbidden in [
            '"routing"',
            'antigravity',
            'antigravity-gemini',
            'antigravity-claude',
            'Opus 5.5',
            'Neon/Carbon',
            'paceRatio',
            'SURPLUS',
            'synA',
            'synB',
            'openRouter',
        ]:
            self.assertNotIn(forbidden, encoded)

        # Fail-closed: 即使误选 antigravity-* 或伪造包含 routing 的公开载荷也必须拒绝
        for bad_id in ['antigravity-gemini', 'antigravity-claude']:
            with self.assertRaises(ValueError):
                publisher.sanitize(self.raw, {'codexServiceID': bad_id})

        tampered = copy.deepcopy(result)
        tampered['routing'] = {'headline': 'leak'}
        with self.assertRaises(ValueError):
            publisher.assert_safe_public_payload(tampered)

        tampered_svc = copy.deepcopy(result)
        tampered_svc['services'][0]['config']['id'] = 'antigravity-gemini'
        with self.assertRaises(ValueError):
            publisher.assert_safe_public_payload(tampered_svc)

    def test_missing_duplicate_and_wrong_source_fail_closed(self):
        for mutation in ['missing', 'duplicate', 'wrong_kind']:
            raw = copy.deepcopy(self.raw)
            if mutation == 'missing':
                raw['services'].pop(0)
            elif mutation == 'duplicate':
                raw['services'].append(raw['services'][0])
            else:
                raw['services'][0]['config']['fetcher'] = 'unsupported'
            with self.assertRaises(ValueError):
                publisher.sanitize(raw, self.selection)

    def test_error_and_bad_values_do_not_publish_fake_zero(self):
        for bad in [True, float('nan'), float('inf'), 'secret']:
            raw = copy.deepcopy(self.raw)
            raw['services'][0]['status']['usage']['windows'][0]['pct'] = bad
            with self.assertRaises(ValueError):
                publisher.sanitize(raw, self.selection)
        self.raw['services'][0]['status'] = {'kind': 'error', 'message': 'PRIVATE_ERROR'}
        with self.assertRaises(ValueError):
            publisher.sanitize(self.raw, self.selection)

    def test_stale_time_and_errors_are_sanitized(self):
        self.raw['ts'] = '2099-01-01T00:00:00Z'
        self.raw['services'][0]['status'].update(kind='stale', cachedAt='2029-12-01T00:00:00Z', error='PRIVATE_ERROR')
        result = publisher.sanitize(self.raw, self.selection)
        self.assertEqual(result['capturedAt'], '2029-12-01T00:00:00Z')
        self.assertNotIn('PRIVATE_ERROR', json.dumps(result))

    def test_timestamp_comparison_handles_fractional_seconds_and_offsets(self):
        # 2030-01-01T00:00:00.500Z 晚于 2030-01-01T00:00:00Z；旧字符串 min() 会因 '.' < 'Z' 选错。
        self.raw['services'][0]['status']['fetchedAt'] = '2030-01-01T00:00:00.500Z'
        self.raw['services'][2]['status']['fetchedAt'] = '2030-01-01T00:00:00Z'
        result = publisher.sanitize(self.raw, self.selection)
        self.assertEqual(result['capturedAt'], '2030-01-01T00:00:00Z')

        # 带时区偏移应按真实 UTC 时刻比较: 08:00:00+08:00 == 00:00:00Z < 00:00:01Z
        self.raw['services'][0]['status']['fetchedAt'] = '2030-01-01T00:00:01Z'
        self.raw['services'][2]['status']['fetchedAt'] = '2030-01-01T08:00:00+08:00'
        result2 = publisher.sanitize(self.raw, self.selection)
        self.assertEqual(result2['capturedAt'], '2030-01-01T00:00:00Z')

    def test_static_whitelist_copy_excludes_secrets_json_maps_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            build = base / 'build-preview'
            target = base / 'out'
            secret_outside = base / 'secret.js'
            secret_outside.write_text('console.log("SECRET")')

            (build / 'assets').mkdir(parents=True)
            (build / 'private').mkdir(parents=True)
            (build / 'index.html').write_text('<!doctype html>')
            (build / 'favicon.png').write_bytes(b'png')
            (build / 'usage.json').write_text('{"routing":{"leak":true}}')
            (build / 'routing-status.json').write_text('{"leak":true}')
            (build / '.env').write_text('SECRET=1')
            (build / '.DS_Store').write_bytes(b'ds')
            (build / 'assets' / 'app.js').write_text('console.log("ok")')
            (build / 'assets' / 'app.css').write_text('body{}')
            (build / 'assets' / 'app.js.map').write_text('{}')
            (build / 'assets' / 'leak.json').write_text('{"routing":1}')
            (build / 'private' / 'debug.js').write_text('leak')
            os.symlink(secret_outside, build / 'assets' / 'linked.js')

            publisher.copy_preview_assets(build, target)

            self.assertTrue((target / 'index.html').is_file())
            self.assertTrue((target / 'favicon.png').is_file())
            self.assertTrue((target / 'assets' / 'app.js').is_file())
            self.assertTrue((target / 'assets' / 'app.css').is_file())

            for blocked in [
                target / 'usage.json',
                target / 'routing-status.json',
                target / '.env',
                target / '.DS_Store',
                target / 'assets' / 'app.js.map',
                target / 'assets' / 'leak.json',
                target / 'assets' / 'linked.js',
                target / 'private' / 'debug.js',
            ]:
                self.assertFalse(blocked.exists(), f'Should not copy {blocked}')


if __name__ == '__main__':
    unittest.main()
