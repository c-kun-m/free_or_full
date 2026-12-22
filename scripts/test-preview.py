"""Offline tests for simulator selection and preview packaging. Run with python3 -B scripts/test-preview.py."""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import runpy
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from simulator_inputs import archive_stamp, staged_stamp, stage_swift

HERE = Path(__file__).resolve().parent
LAUNCH = runpy.run_path(str(HERE / 'try-simulator.py'))
PACK = runpy.run_path(str(HERE / 'package-preview.py'))
LOOP = runpy.run_path(str(HERE / 'check-ios-loopback.py'))
INFERENCE = runpy.run_path(str(HERE / 'check-ios-inference.py'))
LOCAL_UI = runpy.run_path(str(HERE / 'check-ios-local-ui.py'))
RELEASE = runpy.run_path(str(HERE / 'check-ios-release.py'))
UPGRADE = runpy.run_path(str(HERE / 'check-ios-upgrade.py'))
PHOTO_LOAD = runpy.run_path(str(HERE / 'check-ios-photo-load.py'))


def phone(name, state='Booted', model='iPhone-17'):
    return {'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.' + model,
            'name': 'Renamed device', 'state': state, 'udid': name, 'isAvailable': True}


def bundle(extra=None, arch=b'\xcf\xfa\xed\xfe\x0c\x00\x00\x01', platform='iPhoneSimulator', intent=True,
           stamp=b'', preview=True, manifest=True, location=True):
    info = {'CFBundleIdentifier': 'com.phoneassistant.mobile',
            'CFBundleShortVersionString': PACK['VERSION'], 'CFBundleSupportedPlatforms': [platform],
            'NSAlarmKitUsageDescription': 'test'}
    if location:
        info.update(NSLocationWhenInUseUsageDescription='test', NSLocationAlwaysAndWhenInUseUsageDescription='test')
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w') as z:
        z.comment = stamp
        z.writestr(PACK['APP'] + 'Info.plist', plistlib.dumps(info))
        z.writestr(PACK['APP'] + 'PhoneAssistant', arch)
        z.writestr(PACK['APP'] + 'Assets.car', b'icon')
        if manifest:
            privacy = (HERE.parent / 'apps/ios/PhoneAssistant/PrivacyInfo.xcprivacy').read_bytes()
            z.writestr(PACK['APP'] + 'PrivacyInfo.xcprivacy', privacy if manifest is True else manifest)
        if intent:
            params = ['source', 'notificationTitle', 'subtitle', 'body', 'notificationDate', 'deliveryID']
            if preview:
                params.append('checkOnly')
            action = {'isDiscoverable': True, 'openAppWhenRun': False, 'parameters': [{'name': p} for p in params]}
            z.writestr(PACK['APP'] + 'Metadata.appintents/extract.actionsdata',
                       json.dumps({'actions': {'ReceivePaymentIntent': action}}))
        if extra:
            z.writestr(extra, b'fixture')
    return buf.getvalue()


class PreviewTests(unittest.TestCase):
    def test_verified_release_does_not_accept_simulated_index_batches(self):
        with self.assertRaisesRegex(ValueError, 'only with'):
            RELEASE['run'](None, None, features=False, rag_dir=HERE)
        model = LOCAL_UI['RecoveryModels'](offline_index=True)
        self.assertEqual(model.expected_index_calls, (0, 0))
        def run(source):
            prompt = 'context\n' + json.dumps(source, ensure_ascii=False) + '\nquestion\n茶园最早去哪个门'
            request = dict(stream=True, model='pa-eye:1', messages=[dict(role='user', content=prompt)])
            return tuple(model.respond('/api/chat', request))
        for bad in ([], ['茶园 备用去西门'], ['茶园 最早去南门', '茶园 备用去西门']):
            with self.assertRaises(ValueError):
                run(bad)
        self.assertEqual(run(['茶园 最早去南门'])[0]['message']['content'], '最早从南门入园')
        model.images, model.interrupt_images, model.rankings, model.answers = 2, 1, 2, 1
        model.invalid_batches, model.lexical_answers, model.selected_answers = 1, 1, 1
        self.assertEqual(model.verified_counts()['indexAnswers'], 1)
        model.index_queries = 1
        with self.assertRaisesRegex(ValueError, 'index request'):
            model.verified_counts()

    def test_lexical_fallback_then_fresh_embedding_has_separate_receipts(self):
        model = LOCAL_UI['RecoveryModels']()
        docs = ['茶园 ' + s for s in ('最早去南门', '备用去西门', '有红茶', '可以散步', '可以停车', '午后休息')]
        embed = dict(model='pa-rank:1', truncate=False, input=['Query: 茶园'] + docs)

        def ask(texts):
            message = dict(role='user', content='context\n' + json.dumps(texts, ensure_ascii=False)
                           + '\nquestion\n茶园\nend')
            reply, = model.respond('/api/chat', dict(model='pa-eye:1', stream=True, messages=[message]))
            return reply['message']['content']

        short, = model.respond('/api/embed', embed)
        self.assertEqual(len(short['embeddings']), 6)
        for bad in (docs[:2], [docs[0]]*4, docs[:3] + ['private note']):
            with self.assertRaises(ValueError):
                ask(bad)
        self.assertEqual(ask(docs[2:]), '已核对四条关键词记录')
        with self.assertRaises(ValueError):
            ask(docs[2:])
        full, = model.respond('/api/embed', embed)
        self.assertEqual(len(full['embeddings']), 7)
        self.assertEqual(ask(docs[:2]), '南门或西门')
        self.assertEqual((model.invalid_batches, model.lexical_answers, model.rankings, model.answers),
                         (1, 1, 2, 1))
        self.assertNotIn('茶园', json.dumps(model.counts(), ensure_ascii=False))
        with self.assertRaises(ValueError):
            model.verified_counts()

    def test_photo_pairing_issued_after_build_for_one_method_at_a_time(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / 'PhoneAssistant').mkdir()
            path = root / 'PhoneAssistant/LocalFeatures.json'
            results = LOCAL_UI['result_bundles'](root / 'local-ui.xcresult')
            self.assertEqual(results['cloud'].name, 'local-ui-consent.xcresult')
            self.assertEqual(results['local'].name, 'local-ui.xcresult')
            history = []

            @contextlib.contextmanager
            def companion(binary, temp, **options):
                self.assertEqual(json.loads(path.read_text()), {})
                history.append('start-' + options['name'])
                try:
                    yield dict(code=options['name'])
                finally:
                    self.assertEqual(json.loads(path.read_text()), {})
                    history.append('stop-' + options['name'])

            def command(args, **kwargs):
                data = json.loads(path.read_text())
                if args[1] != 'test':
                    self.assertEqual(data, {})
                    history.append(args[1])
                    return
                method = next(a for a in args if a.startswith('-only-testing:')).split('/')[-1]
                cloud = method == 'testDeepSeekConsentBeforeChatAndEveryPhoto'
                if not cloud:
                    self.assertEqual(method, 'testPhotoConfirmationAndSingleUseMemory')
                key = 'cloud' if cloud else 'local'
                self.assertEqual(data, {key: {'code': 'consent' if cloud else 'features'}})
                self.assertEqual(args[args.index('-resultBundlePath') + 1], str(results[key].resolve()))
                history.append(key)
                out = f"Test Case '-[PhoneAssistantUITests.LocalFlowUITests {method}]' passed (1s).\n"
                return subprocess.CompletedProcess(args, 0, out + '** TEST SUCCEEDED **')

            with patch.dict(LOCAL_UI['loop'], companion=companion), patch.object(subprocess, 'run', command), \
                    contextlib.redirect_stdout(io.StringIO()):
                LOCAL_UI['run_photo_cases'](root, 'simulator', 'binary', results)
            self.assertEqual(history, ['generate', 'build-for-testing', 'start-consent', 'cloud', 'stop-consent',
                                       'start-features', 'local', 'stop-features'])

    def test_photo_rejects_empty_test_selection_and_cleans_fixture(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / 'PhoneAssistant').mkdir()
            with patch.dict(LOCAL_UI['loop'], companion=lambda *a, **kw: contextlib.nullcontext({'code': 'fake'})), \
                    patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '** TEST SUCCEEDED **')):
                with self.assertRaisesRegex(RuntimeError, 'Incomplete UI test'):
                    LOCAL_UI['run_photo_cases'](root, 'device', 'binary', LOCAL_UI['result_bundles'](None))
            self.assertEqual(json.loads((root / 'PhoneAssistant/LocalFeatures.json').read_text()), {})

    def test_photo_rejects_existing_secondary_bundle_before_start(self):
        with tempfile.TemporaryDirectory() as work:
            (Path(work) / 'photo-consent.xcresult').mkdir()
            with self.assertRaises(ValueError):
                LOCAL_UI['result_bundles'](Path(work) / 'photo.xcresult')

    def test_optional_models_are_explicit_and_validated_before_install(self):
        def opts(**overrides):
            defaults = dict(demo=False, install_only=False, deepseek_vision=False,
                            rag_dir=None, research_dir=None, research_index=False)
            return LAUNCH['companion_options'](argparse.Namespace(**{**defaults, **overrides}))
        self.assertEqual(opts(), [])
        self.assertEqual(opts(demo=True), [])
        self.assertEqual(opts(deepseek_vision=True), ['--deepseek-vision'])
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            models = root/'模型 安装'
            public = root/'public'
            with self.assertRaises(ValueError):
                opts(rag_dir=models)
            (models/'py/bin').mkdir(parents=True)
            (models/'py/bin/python').touch()
            public.mkdir()
            self.assertEqual(opts(rag_dir=models), ['--rag-dir', str(models)])
            self.assertEqual(opts(rag_dir=models, research_dir=public, research_index=True),
                             ['--rag-dir', str(models), '--research-dir', str(public), '--research-index'])
            for change in [dict(research_index=True), dict(research_index=True, rag_dir=models),
                           dict(research_index=True, research_dir=public), dict(demo=True, rag_dir=models),
                           dict(install_only=True, research_dir=public), dict(demo=True, deepseek_vision=True),
                           dict(install_only=True, rag_dir=models), dict(research_dir=root/'missing')]:
                with self.assertRaises(ValueError):
                    opts(**change)

    def test_simulator_selector_also_loads_outside_the_scripts_directory(self):
        # Both CI and check-ios.sh load only first_iphone via runpy. Do not
        # rely on this test process already having scripts/ on its module path.
        program = "import runpy,sys; assert callable(runpy.run_path(sys.argv[1])['first_iphone'])"
        for working in (HERE.parent, HERE.parent / 'apps' / 'ios'):
            with self.subTest(cwd=working.name):
                subprocess.run([sys.executable, '-I', '-B', '-c', program,
                                os.path.relpath(HERE / 'check-ios-loopback.py', working)],
                               cwd=working, check=True, capture_output=True, timeout=15)

    def test_release_and_build_agree_on_real_source_stamp(self):
        ios = HERE.parent / 'apps/ios'
        with tempfile.TemporaryDirectory() as work:
            stage = Path(work)
            stage_swift(ios / 'PhoneAssistant', stage / 'PhoneAssistant')
            self.assertTrue((stage / 'PhoneAssistant/PrivacyInfo.xcprivacy').is_file())
            self.assertTrue((stage / 'PhoneAssistant/Footprints/FootprintMap.swift').is_file())
            (stage / 'project.yml').write_bytes((ios / 'project.yml').read_bytes())
            assets = Path('PhoneAssistant/Assets.xcassets')
            for file in (ios / assets).rglob('*'):
                if file.is_file() and file.name != '.DS_Store':
                    out = stage / file.relative_to(ios)
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.write_bytes(file.read_bytes())
            self.assertEqual(RELEASE['staged_stamp_for_release'](), staged_stamp(stage))

    def test_reject_missing_footprint_permissions_or_privacy_manifest(self):
        for suspect in (bundle(manifest=False), bundle(location=False),
                        bundle(manifest=plistlib.dumps({'NSPrivacyAccessedAPITypes': []}))):
            with self.assertRaises(ValueError):
                PACK['check_sim'](suspect)

    def test_installer_and_demo_do_not_inherit_model_keys(self):
        env = {'PATH': 'ok', 'DEEPSEEK_API_KEY': 'fixture', 'ds-apikey': 'fixture',
               'SIMCTL_CHILD_ds-apikey': 'fixture', 'SIMCTL_CHILD_DEEPSEEK_API_KEY': 'fixture',
               'OPENAI_API_KEY': 'fixture', 'GEMINI_API_KEY': 'fixture'}
        with patch.dict(os.environ, env, clear=True):
            self.assertEqual(LAUNCH['simulator_environment'](), {'PATH': 'ok'})
            self.assertEqual(os.environ['ds-apikey'], 'fixture')

    def test_installed_upgrade_needs_each_stage_and_both_verified_releases(self):
        inspect = UPGRADE['inspect']
        with self.assertRaises(ValueError):
            inspect(bundle(), legacy=True)
        with self.assertRaises(ValueError):
            inspect(bundle(stamp=b'not this build'), legacy=False)
        sample = bundle(stamp=RELEASE['staged_stamp_for_release']())
        self.assertEqual(inspect(sample, legacy=False)['version'], PACK['VERSION'])
        with self.assertRaises(ValueError):
            PACK['check_sim'](sample, expected_version='0.7.0')
        check = UPGRADE['check_run']
        self.assertTrue(UPGRADE['CASES'].keys().isdisjoint(UPGRADE['CHANNEL_CASES']))
        cases = UPGRADE['CASES'] | UPGRADE['CHANNEL_CASES'] | UPGRADE['FOOTPRINT_CASES']
        self.assertEqual(len(cases), 6)
        for case, stages in cases.items():
            proof = [f'Ledger upgrade {s}' for s in stages]
            ok = f"Test Case '-[PhoneAssistantUITests.UpgradeFlowUITests {case}]' passed (1.0 seconds)."
            end = '** TEST SUCCEEDED **'
            output = '\n'.join([*proof, ok, end])
            self.assertEqual(check(output, 0, case), stages)
            with self.assertRaises(ValueError):
                check(output, 1, case)
            for altered in [[*proof[1:], ok, end], [*proof, ok], [*proof, ok, ok, end],
                            [*proof, ok.replace(case, 'unknown'), end], [*reversed(proof), ok, end]]:
                with self.assertRaises(ValueError):
                    check('\n'.join(altered), 0, case)

    def test_disposable_model_selects_the_compact_type_only_when_requested(self):
        select = RELEASE['UI']['select_device_type']
        ios = 'com.apple.CoreSimulator.SimRuntime.iOS-26-2'
        old = {'com.apple.CoreSimulator.SimRuntime.iOS-17-5': [phone('old')],
               'com.apple.CoreSimulator.SimRuntime.watchOS-26-3': [phone('watch')]}
        with self.assertRaises(ValueError):
            select(old, True)
        devices = {**old, ios: [phone('a', model='iPhone-16'), phone('b')]}
        self.assertEqual(select(devices), (ios, phone('b')['deviceTypeIdentifier']))
        self.assertEqual(select(devices, True), (ios, 'com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation'))

    def test_only_new_photo_devices_receive_the_chart_and_launch_photos(self):
        ui = RELEASE['UI']['disposable_iphone']
        namespace = ui.__wrapped__.__globals__
        ios = 'com.apple.CoreSimulator.SimRuntime.iOS-26-2'
        original, fresh = 'A' * 36, 'B' * 36
        for mode in ('photo', 'no-photo', 'existing'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as folder:
                devices = [phone(original)]
                calls = []

                def simulator(*args):
                    calls.append(args)
                    if args[0] == 'list':
                        return json.dumps({'devices': {ios: devices}})
                    if args[0] == 'create':
                        if mode == 'existing':
                            return original
                        devices.append(dict(phone(fresh), name=args[1]))
                        return fresh
                    self.assertEqual(args[1], fresh)

                with patch.dict(namespace, simctl=simulator), patch('subprocess.run') as run:
                    if mode == 'existing':
                        with self.assertRaises(ValueError), ui(photo_folder=Path(folder)):
                            self.fail('An existing simulator must not be used')
                        run.assert_not_called()
                    else:
                        with ui(photo_folder=Path(folder) if mode == 'photo' else None) as device:
                            self.assertEqual(device, fresh)
                        self.assertEqual(calls[-1], ('delete', fresh))
                photos = [c for c in calls if c[0] in ('addmedia', 'launch')]
                if mode == 'photo':
                    self.assertEqual(photos, [
                        ('addmedia', fresh, str(Path(folder) / 'panel-b.png')),
                        ('launch', fresh, 'com.apple.mobileslideshow', '-AppleLanguages', '(en)')])
                else:
                    self.assertFalse(photos)

    def test_large_photos_require_both_orientations_and_complete_footprint_samples(self):
        rows = [dict(mp=mp, iteration=i, fileBytes=mp*1000, jpegBytes=2000,
                     width=1440 if mp==12 else 1080, height=1080 if mp==12 else 1440,
                     preparationUs=i*1000 if i else 98000, readings=10,
                     before=200, withInput=220, sampledMax=245, after=210)
                for i in range(31) for mp in ([12,48] if i % 2 == 0 else [48,12])]
        lines = ['PA_PHOTO_LOAD ' + json.dumps(row) for row in rows]
        verdict = "Test Case '-[PhoneAssistantTests.PhotoLoadTests testFullResolutionInputs]' passed (4 seconds)."
        log = '\n'.join([*lines, 'PA_PHOTO_SETTLED 225', verdict, '** TEST EXECUTE SUCCEEDED **'])
        result = PHOTO_LOAD['parse'](log)
        self.assertEqual(result['rows'], rows)
        for size in ('12','48'):
            item = result['summary'][size]
            self.assertEqual((item['n'], item['firstMs'], item['p50Ms'], item['p95Ms'], item['maxMs']),
                             (30, 98, 15.5, 29, 30))
        for key,value in [('height',1440), ('readings',3), ('sampledMax',205),
                          ('preparationUs',True), ('fileBytes',20_000_001), ('jpegBytes',768*1024+1)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                PHOTO_LOAD['summarize']([{**rows[0], key:value}, *rows[1:]], 225)
        for invalid in [log.replace('passed', 'failed'), log.replace('225', '0'),
                        log.replace(lines[0], lines[1]), log.replace(lines[-1]+'\n', '')]:
            with self.assertRaises(ValueError):
                PHOTO_LOAD['parse'](invalid)

    def test_release_runner_builds_before_issuing_a_code_and_clears_it_on_failure(self):
        run = RELEASE['run']
        ns = run.__globals__
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            bundle_path = root / 'package.zip'
            with zipfile.ZipFile(bundle_path, 'w') as bundle:
                bundle.writestr('PhoneAssistant.app/PhoneAssistant', b'app')
            fixture = root / 'ReleaseFixture.json'
            events = []

            @contextlib.contextmanager
            def companion(*args, **kwargs):
                self.assertEqual(events, ['generate', 'build-for-testing'])
                self.assertEqual(fixture.read_text(), '{}')
                events.append('issue')
                try:
                    yield dict(code='fake')
                finally:
                    self.assertEqual(fixture.read_text(), '{}')

            def execute(cmd, **kwargs):
                if cmd[0] == 'xcodegen' or cmd[0] == 'xcodebuild':
                    events.append(cmd[1])
                    if cmd[1] == 'test':
                        self.assertEqual(json.loads(fixture.read_text()),
                                         {'code': 'fake', 'features': False, 'offlineIndex': False})
                        return subprocess.CompletedProcess(cmd, 1, 'Release check launch')
                    self.assertEqual(fixture.read_text(), '{}')

            with patch.dict(ns, executable=lambda *args: None, prepare_runner=lambda *args: root), \
                    patch.dict(ns['UI'], disposable_iphone=lambda *args, **kw: contextlib.nullcontext('sim'),
                               simctl=lambda *args: None), patch.dict(ns['LOOP'], companion=companion), \
                    patch.object(runpy, 'run_path', return_value={'check_sim': lambda *args: None}), \
                    patch.object(subprocess, 'run', execute):
                with self.assertRaisesRegex(ValueError, 'Release UI check failed'):
                    run(bundle_path, root / 'synthetic')
            self.assertEqual(events, ['generate', 'build-for-testing', 'issue', 'test'])

    def test_packaged_app_requires_both_restarts_and_successful_runner_exit(self):
        stages = RELEASE['STEPS']
        lines = ['Release check ' + s for s in stages]
        verdict = "Test Case '-[PhoneAssistantUITests.ReleaseFlowUITests testPackagedAppPairsRestoresAndInterrupts]' passed (35 seconds)."
        data = '\n'.join([*lines, verdict, '** TEST SUCCEEDED **'])
        check = RELEASE['check_run']
        self.assertEqual(check(data, 0), list(stages))
        for failed in [data.replace('terminal', 'cancelled'), data.replace('restored', 'other'),
                       data.replace('passed', 'failed'), data.replace('SUCCEEDED', 'FAILED'),
                       data + '\n' + verdict, data + '\n' + lines[0]]:
            with self.assertRaises(ValueError) as error:
                check(failed + '\nRelease check private\nsensitive details', 0)
            self.assertNotIn('private', str(error.exception))
            self.assertNotIn('sensitive', str(error.exception))
        with self.assertRaises(ValueError):
            check(data, 1)
        with self.assertRaisesRegex(ValueError, 'synthetic input changed before submission') as failure:
            check('ReleaseFlowUITests.swift:130: Synthetic input changed before submission, private details', 1)
        self.assertNotIn('private details', str(failure.exception))
        feature_run = data.replace('\n'.join(lines), '\n'.join('Release check ' + step
                                                               for step in RELEASE['FEATURE_STEPS']))
        self.assertEqual(check(feature_run, 0, features=True), list(RELEASE['FEATURE_STEPS']))
        for log, features in [(data, True), (feature_run, False),
                              (feature_run.replace('exercised', 'facts'), True)]:
            with self.assertRaises(ValueError):
                check(log, 0, features=features)

    def test_local_inference_needs_measured_answers_and_confirmed_stop(self):
        parse = INFERENCE['result_lines']
        lines = ['iOS inference count firstMs=9353 completeMs=9453 status=succeeded route=none',
                 'iOS inference book firstMs=1222 completeMs=1270 status=succeeded route=reranked',
                 'iOS inference afterText stopMs=34 status=cancelled']
        result = '\n'.join(lines + ["Test Case '-[PhoneAssistantTests.LocalInferenceTests "
                                     "testLocalModelImageRecallAndStop]' passed (12.3 seconds).",
                                     '** TEST SUCCEEDED **'])
        self.assertEqual(parse(result + '\nprivate content'), lines)
        for bad in [result.replace('reranked','fallback'),result.replace('cancelled','failed'),
                    result.replace('9353','9853'),result.replace('34 status','0 status'),
                    result+'\n'+lines[0],result.replace('TEST SUCCEEDED','TEST FAILED')]:
            with self.assertRaises(ValueError):
                parse(bad)
        self.assertEqual(INFERENCE['model_name']('qwen3-vl:2b-instruct'),'qwen3-vl:2b-instruct')
        for bad in ['cloud:latest','../../example','sk-name','ollama/other','two,models','']:
            with self.assertRaises(argparse.ArgumentTypeError):
                INFERENCE['model_name'](bad)

    def test_fixed_charts_and_local_interface_results(self):
        cases = ['testLocalPhotoStopAndHybridMemory', 'testOnlyVisibleChartValuesAreCompared']
        rows = [f"Test Case '-[PhoneAssistantTests.LocalFeatureTests {case}]' passed (0.7 seconds)."
                for case in cases]
        parse = LOOP['checked_features']
        self.assertEqual(parse('\n'.join(reversed(rows))), cases)
        for broken in [rows[0], rows[1], '\n'.join(rows * 2), '\n'.join(rows).replace('passed', 'failed')]:
            with self.assertRaises(ValueError):
                parse(broken)
        with tempfile.TemporaryDirectory() as tmp:
            for chart in LOOP['CHARTS']:
                path = LOOP['copy_chart'](chart, Path(tmp))
                self.assertTrue(path.read_bytes().startswith(b'\x89PNG'))
                with self.assertRaises(FileExistsError):
                    LOOP['copy_chart'](chart, Path(tmp))
                with patch.object(Path, 'read_bytes', return_value=b'other'), self.assertRaises(ValueError):
                    LOOP['copy_chart'](chart, Path(tmp))
            with self.assertRaises(KeyError):
                LOOP['copy_chart']('unrecognized.png', Path(tmp))

    def test_loopback_uses_the_requested_iphone_even_if_renamed(self):
        devices = {'com.apple.CoreSimulator.SimRuntime.iOS-26-2': [
            phone('a'), phone('b', 'Shutdown'), phone('c', model='iPad-Pro')],
            'com.apple.CoreSimulator.SimRuntime.watchOS-26': [phone('wrong')]}
        with patch('subprocess.check_output', return_value=json.dumps({'devices': devices})):
            self.assertEqual(LOOP['first_iphone']('b'), 'b')
            for rejected in ('c', 'wrong', 'unknown'):
                with self.assertRaises(RuntimeError):
                    LOOP['first_iphone'](rejected)

    def test_loopback_report_requires_complete_results_and_excludes_other_log_fields(self):
        cases = ('testOnlyReviewedPaymentSignalsReachThePairedBook',
                 'testLibraryRestrictionSurvivesConfirmationAndQuota',
                 'testPinnedPairingDreamingRecallAndInterruption',
                 'testVisibleTextTimingAndInterruptAfterFirstContent')
        rows = [f"Test Case '-[PhoneAssistantTests.CompanionLoopbackTests {case}]' passed (0.7 seconds)."
                for case in cases]
        for key in ('accept', 'cancel', 'firstText', 'finalText'):
            rows.append(f'iOS loopback {key} n=100 P50=1.000ms P95=2.000ms max=3.000ms'
                        + (' partial=99' if key.endswith('Text') else ''))
        rows += ['iOS loopback payment accepted=5 unreviewedOnHost=0 confirmed=2 totalFen=3750 '
                 'duplicateCandidates=2 refunds=1 replayedWithoutExtraWrites=true',
                 'iOS loopback stoppedAfterFirstText=10 reconnectChecked=10',
                 '** TEST SUCCEEDED **']
        parse = LOOP['summarize_loopback']
        log = '\n'.join(rows)
        report = parse(log + '\nFingerprint secret-marker\n/Users/private-path')
        self.assertEqual(report['timingMs']['firstText']['partial'], 99)
        self.assertEqual(report['syntheticPayment']['totalFen'], 3750)
        self.assertNotIn('secret-marker', json.dumps(report))
        self.assertNotIn('private-path', json.dumps(report))
        for item in rows:
            for broken in (log.replace(item, ''), log + '\n' + item):
                with self.assertRaises(ValueError):
                    parse(broken)
        for a, b in (('P95=2', 'P95=9'), ('partial=99', 'partial=101'), ('partial=99', 'partial=51'),
                     ('n=100', 'n=10'), ('confirmed=2', 'confirmed=3'), ('max=3', 'max=secret')):
            with self.assertRaises(ValueError):
                parse(log.replace(a, b, 1))

    def test_choose_one_running_supported_iphone(self):
        devices = {'com.apple.CoreSimulator.SimRuntime.iOS-26-2': [
            phone('a'), phone('b', 'Shutdown'), phone('c', model='iPad-Pro')],
            'com.apple.CoreSimulator.SimRuntime.iOS-17-0': [phone('old')],
            'com.apple.CoreSimulator.SimRuntime.watchOS-26': [phone('wrong')]}
        pick = LAUNCH['select_device']
        self.assertEqual(pick({'devices': devices}, None), 'a')
        for rejected in ['old', 'wrong', 'b', 'c', 'not-there']:
            with self.assertRaises(ValueError):
                pick({'devices': devices}, rejected)
        devices['com.apple.CoreSimulator.SimRuntime.iOS-18-0'] = [phone('d')]
        with self.assertRaises(ValueError):
            pick({'devices': devices}, None)
        self.assertEqual(pick({'devices': devices}, 'd'), 'd')

    def test_reject_embedded_test_fixtures_and_device_binaries(self):
        check = PACK['check_sim']
        check(bundle())
        for invalid in [bundle(arch=b'Intel'), bundle(platform='iPhoneOS'), bundle('../outside'),
                        bundle('PhoneAssistant.app/Loopback.json'), bundle('PhoneAssistant.app/LocalResearch.json'),
                        bundle('PhoneAssistant.app/PaymentSync.json'), bundle('PhoneAssistant.app/Delivery.json'),
                        bundle('PhoneAssistant.app/LocalFeatures.json'),
                        bundle('PhoneAssistant.app/LocalInference.json'),
                        bundle('PhoneAssistant.app/panel-b.png'),
                        bundle('PhoneAssistant.app/Fake.xctest/test'), bundle('Other.app/Info.plist')]:
            with self.assertRaises(ValueError):
                check(invalid)

    def test_archive_paths_and_secret_detection(self):
        for bad in ['.local/go-demo/data', '../test', '/root', r'..\accounts', 'a//b', 'a/./b', 'C:/private']:
            with self.assertRaises(ValueError):
                PACK['relative'](bad)
        for text in [b'sk-' + b'X' * 32, b'line\n' + b'-----BEGIN ' + b'PRIVATE KEY-----']:
            self.assertIsNotNone(PACK['SECRET'].search(text))

    def test_app_must_include_discoverable_shortcut(self):
        with self.assertRaises(ValueError):
            PACK['check_sim'](bundle(preview=False))
        with self.assertRaises(ValueError):
            PACK['check_sim'](bundle(intent=False))
        with self.assertRaises(ValueError):
            PACK['check_sim'](bundle(extra=PACK['APP'] + 'Metadata.appintents/ignored-config.json'))

    def test_same_version_old_app_or_different_ios_inputs_are_rejected(self):
        files = {'apps/ios/project.yml': b'x\n', 'apps/ios/PhoneAssistant/PhoneAssistantApp.swift': b'swift\n',
                 'apps/ios/PhoneAssistant/Assets.xcassets/Contents.json': b'{}\n',
                 'apps/ios/PhoneAssistant/Assets.xcassets/icon.png': b'binary\r\n'}
        stamp = archive_stamp(files)
        check = PACK['check_sim']
        archive = bundle(stamp=stamp)
        check(archive, stamp)
        with self.assertRaises(ValueError):
            check(bundle(), stamp)
        with tempfile.TemporaryDirectory() as folder:
            stage = Path(folder)
            for name, data in files.items():
                path = stage / name[len('apps/ios/'):]
                path.parent.mkdir(exist_ok=True, parents=True)
                path.write_bytes(data if name.endswith('.png') else data.replace(b'\n', b'\r\n'))
            self.assertEqual(staged_stamp(stage), stamp)
        for name in [*files, 'apps/ios/PhoneAssistant/Added.swift', 'apps/ios/PhoneAssistant/Footprints/Added.swift',
                     'apps/ios/PhoneAssistant/PrivacyInfo.xcprivacy']:
            with self.subTest(name=name), self.assertRaises(ValueError):
                check(archive, archive_stamp({**files, name: b'changed'}))
        check(archive, archive_stamp({**files, 'apps/ios/PhoneAssistantTests/Added.swift': b'test',
                                      'docs/V07_HANDOFF.md': b'notes'}))

    def test_rebuild_same_content_and_preserve_execution_permissions(self):
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / 'Preview.zip'
            payload = {'mac/assistant': b'app', 'scripts/launch.sh': b'launch', 'README.md': b'read'}
            stamp = (2026, 12, 19, 1, 2, 4)
            PACK['write_zip'](file, payload, stamp)
            original = file.read_bytes()
            PACK['write_zip'](file, dict(reversed(list(payload.items()))), stamp)
            self.assertEqual(original, file.read_bytes())
            with zipfile.ZipFile(file) as z:
                for name in payload:
                    mode = z.getinfo('Preview/' + name).external_attr >> 16
                    self.assertTrue(stat.S_ISREG(mode))
                    self.assertEqual(mode & 0o777, 0o644 if name == 'README.md' else 0o755)


if __name__ == '__main__':
    unittest.main()
