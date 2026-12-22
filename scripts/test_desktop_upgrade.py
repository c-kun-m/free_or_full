"""Exercise the upgrade oracle with no processes, credentials or real desktop data."""
from copy import deepcopy
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, patch

upgrade = runpy.run_path(str(Path(__file__).with_name('check-desktop-upgrade.py')))


class DesktopUpgradeTests(unittest.TestCase):
    def test_legacy_hash_checked_before_execution_and_keyless_environment(self):
        with tempfile.TemporaryDirectory() as root:
            temp = Path(root)
            fake = temp/'not-a-release'
            fake.write_bytes(b'0.9.0')
            with patch('subprocess.run') as runner:
                with self.assertRaisesRegex(ValueError, 'Unrecognized'):
                    upgrade['identify'](fake, True, temp)
                runner.assert_not_called()
            with patch.dict(os.environ, {'ds-apikey': 'test', 'OPENAI_API_KEY': 'test', 'PA_HOME': 'test'}):
                env = upgrade['environment'](temp)
            self.assertLessEqual(set(env), {'SYSTEMROOT', 'WINDIR', 'TMPDIR', 'HOME', 'TMP', 'TEMP', 'USERPROFILE'})
            self.assertEqual(env['HOME'], str(temp))

    def test_each_pinned_hash_must_match_version_platform_and_source(self):
        with tempfile.TemporaryDirectory() as root, patch('subprocess.run') as runner:
            temp = Path(root)
            fake = temp/'mock'
            fake.write_bytes(b'mock')
            for version, (revision, hashes) in upgrade['PREVIOUS'].items():
                for platform, digest in hashes.items():
                    with patch('hashlib.sha256') as h:
                        h.return_value.hexdigest.return_value = digest
                        label = f'Phone Assistant {version} {platform} {revision}'
                        runner.return_value.stdout = label.encode()
                        self.assertEqual(upgrade['identify'](fake, True, temp)['version'], version)
                        for text in (label.replace(version, '0.11.0'), label.replace(revision, 'a'*12),
                                     label.replace(platform, 'linux/arm64'), label+'-dirty'):
                            runner.return_value.stdout = text.encode()
                            with self.assertRaises(ValueError):
                                upgrade['identify'](fake, True, temp)

    def test_refuse_dirty_or_unversioned_candidates(self):
        with tempfile.TemporaryDirectory() as root:
            temp = Path(root)
            exe = temp/'candidate'
            exe.write_bytes(b'mock')
            good = b'Phone Assistant 0.11.0 windows/amd64 abcd1234ef00'
            with patch('subprocess.run') as runner:
                for text in (good+b'-dirty', b'0.11.0', good.replace(b'0.11.0', b'0.9.0'), good.replace(b'0.11.0', b'0.10.0')):
                    runner.return_value.stdout = text
                    with self.assertRaises(ValueError):
                        upgrade['identify'](exe, False, temp)
                runner.return_value.stdout = good
                self.assertEqual(upgrade['identify'](exe, False, temp)['revision'], 'abcd1234ef00')

    def test_recovery_requires_the_right_owner_turn_and_single_transition(self):
        before = dict(version=3, id='a', request_id='first', output='partial', device_id='one')
        after = dict(before, version=4, status='unknown', approval=None, error='服务重启，待核对')
        check = upgrade['check_recovery']
        check(before, after, 'unknown')
        for field, value in [('version', 3), ('version', 5), ('version', 4.0), ('status', 'succeeded'),
                             ('request_id', 'second'), ('output', 'late'), ('id', 'b'), ('approval', {}),
                             ('error', None), ('error', 'other'), ('device_id', 'two')]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                check(before, {**after, field: value}, 'unknown')

    def test_unapproved_dream_cannot_be_relabelled_recharged_or_rebound(self):
        policy = dict(paused=True, daily_limit=2)
        item = dict(id='note', state='pending', run_id='initial')
        baseline = {'/v2/background/policy': policy, '/v2/memories/note': item,
                    '/v2/runs/initial/sources': [dict(id='source')],
                    '/v2/usage': dict(today=1, held_today=0, unknown_today=0, day_resets='day1')}
        frozen = policy, item, 'source', 'day1'
        check = upgrade['check_dream']
        with patch('subprocess.Popen') as unused:
            client = Mock(spec=['api'])
            client.api.side_effect = baseline.__getitem__
            check(client, frozen)
            for path, change in [
                    ('/v2/background/policy', {'paused': False}),
                    ('/v2/background/policy', {'daily_limit': 3}),
                    ('/v2/memories/note', {'state': 'confirmed'}),
                    ('/v2/usage', {'today': 2}), ('/v2/usage', {'today': True}),
                    ('/v2/usage', {'held_today': 1}), ('/v2/usage', {'unknown_today': 1}),
                    ('/v2/usage', {'day_resets': 'day2'}),
                    ('/v2/runs/initial/sources', [dict(id='other')]),
                    ('/v2/runs/initial/sources', [])]:
                bad = deepcopy(baseline)
                bad[path] = change if isinstance(change, list) else {**bad[path], **change}
                client.api.side_effect = bad.__getitem__
                with self.subTest(field=path), self.assertRaises(ValueError):
                    check(client, frozen)
            baseline['/v2/usage'].update(today=0, day_resets='day2')
            client.api.side_effect = baseline.__getitem__
            check(client, frozen)
            unused.assert_not_called()


if __name__ == '__main__':
    unittest.main()
