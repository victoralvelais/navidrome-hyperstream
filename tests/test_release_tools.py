import contextlib
import json
import io
import hashlib
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import tempfile
import unittest
from unittest.mock import Mock, patch
import urllib.error
import urllib.parse
from types import SimpleNamespace
import zipfile

from tools.release import GitHub, artifacts_for, build, main, publish_pair, repository_from_remote
from tools.release_artifacts import PACKAGES, ReleaseError, checked_members, sha256, release_version, source_version, verify_ipa


class ReleaseToolsTests(unittest.TestCase):
    def test_displayed_semantic_version_is_independent_of_build_number(self):
        for version in ['0.50.1', '0.51.0', '0.51.1', '1.0.0']:
            for run in ['52', '90']:
                with self.subTest(version=version, run=run), \
                        patch('tools.release_artifacts.source_version', return_value=version), \
                        patch.dict('os.environ', {'GITHUB_RUN_NUMBER': run}):
                    self.assertEqual(release_version(), version)
        with patch.dict('os.environ', {'GITHUB_RUN_NUMBER': '65536'}):
            with self.assertRaises(ReleaseError):
                release_version()

    def test_source_semantic_version_preserves_patch_and_rejects_leading_zeros(self):
        with patch('pathlib.Path.read_text', return_value='version: 0.50.1\n'):
            self.assertEqual(source_version(), '0.50.1')
        for invalid in ['0.051.0', '0.52.0+1', '0.52.0+53', '0.52', '0.52.0-beta']:
            with self.subTest(version=invalid), patch('pathlib.Path.read_text', return_value=f'version: {invalid}\n'):
                with self.assertRaises(ReleaseError):
                    source_version()

    def test_new_display_version_is_verified_inside_ipa_and_pair_metadata(self):
        ios = self.artifact('ios', version='0.51.0')
        windows = self.artifact('windows', version='0.51.0')
        destination, metadata = publish_pair(ios, windows, self.run, 'owner/repo', self.root / 'releases')
        self.assertEqual(destination.name, 'v0.51.0')
        self.assertEqual(metadata['version'], '0.51.0')
        self.assertEqual(metadata['ipa'], 'hyperstream-0.51.0-ios-unsigned.ipa')
        self.assertEqual(metadata['windows_zip'], 'hyperstream-0.51.0-windows-x64.zip')
        verify_ipa(destination / metadata['ipa'], '0.51.0', 7)
        with self.assertRaises(ReleaseError):
            verify_ipa(destination / metadata['ipa'], '0.50.1', 7)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        # TemporaryDirectory is the exact, dedicated absolute cleanup target.
        self.addCleanup(self.temp.cleanup)
        self.run = {'id': 123, 'run_number': 7, 'run_attempt': 1, 'head_sha': 'a' * 40,
                    'html_url': 'https://github.com/owner/repo/actions/runs/123',
                    'status': 'completed', 'conclusion': 'success',
                    'head_branch': 'main', 'event': 'workflow_dispatch',
                    'path': '.github/workflows/ios-sideload.yml'}

    def artifact(self, platform, *, version='0.1.0', commit=None, checksum=None, bad_windows_path=None, schema=2, file_version=None):
        package = self.root / PACKAGES[platform]
        with zipfile.ZipFile(package, 'w') as archive:
            if platform == 'ios':
                info = {'CFBundleSupportedPlatforms': ['iPhoneOS'], 'CFBundleShortVersionString': version,
                        'CFBundleVersion': '7', 'CFBundleExecutable': 'Runner', 'UIBackgroundModes': ['audio']}
                archive.writestr('Payload/Runner.app/Info.plist', plistlib.dumps(info))
                executable = zipfile.ZipInfo('Payload/Runner.app/Runner')
                executable.external_attr = (stat.S_IFREG | 0o755) << 16
                archive.writestr(executable, b'compiled-app')
            else:
                exe = bytearray(128)
                exe[:2] = b'MZ'
                struct.pack_into('<I', exe, 0x3c, 64)
                exe[64:70] = b'PE\x00\x00\x64\x86'
                archive.writestr('hyperstream_client.exe', exe)
                for name in ['flutter_windows.dll', 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll',
                             'data/icudtl.dat', 'data/flutter_assets/AssetManifest.bin']:
                    archive.writestr(name, b'fixture')
                if bad_windows_path:
                    archive.writestr(bad_windows_path, b'unsafe')
        manifest = {'schema': schema, 'platform': platform, 'version': version, 'configuration': 'release',
                    'build_number': 7, 'run_id': 123, 'run_attempt': 1, 'repository': 'owner/repo',
                    'commit': commit or self.run['head_sha'], 'package': package.name,
                    'sha256': checksum or sha256(package)}
        if platform == 'windows':
            manifest['file_version'] = file_version or (version + '+7' if schema == 1 else version)
        destination = self.root / (platform + '-artifact.zip')
        with zipfile.ZipFile(destination, 'w') as archive:
            archive.write(package, package.name)
            archive.writestr('release-manifest.json', json.dumps(manifest))
        return destination

    def publish(self, **windows_options):
        return publish_pair(self.artifact('ios'), self.artifact('windows', **windows_options),
                            self.run, 'owner/repo', self.root / 'releases')

    def test_complete_pair_is_versioned_and_repeat_download_is_idempotent(self):
        destination, metadata = self.publish()
        self.assertEqual(destination.name, 'v0.1.0')
        self.assertTrue((destination / metadata['ipa']).is_file())
        self.assertTrue((destination / 'windows/hyperstream_client.exe').is_file())
        self.assertTrue((destination / 'windows/flutter_windows.dll').is_file())
        self.assertTrue((destination / 'windows/data/icudtl.dat').is_file())
        latest = json.loads((self.root / 'releases/latest.json').read_text())
        self.assertEqual(latest['directory'], destination.name)
        self.assertEqual(latest['commit'], self.run['head_sha'])
        # Reuse identical downloaded archives, even if a build would differ.
        repeated, _ = publish_pair(self.root / 'ios-artifact.zip', self.root / 'windows-artifact.zip',
                                   self.run, 'owner/repo', self.root / 'releases')
        self.assertEqual(destination, repeated)

    def test_historical_release_pair_can_still_be_fetched(self):
        destination, metadata = publish_pair(self.artifact('ios', schema=1), self.artifact('windows', schema=1),
                                             self.run, 'owner/repo', self.root / 'releases')
        self.assertEqual(destination.name, 'v0.1.0+7-r1')
        self.assertEqual(metadata['schema'], 1)
        self.assertTrue((destination / metadata['ipa']).is_file())

    def test_plain_release_rejects_windows_build_suffix_and_mixed_formats(self):
        with self.assertRaisesRegex(ReleaseError, 'Windows version'):
            self.publish(file_version='0.1.0+7')
        with self.assertRaisesRegex(ReleaseError, 'different release formats'):
            self.publish(schema=1)
        self.assertFalse((self.root / 'releases/latest.json').exists())

    def test_existing_modified_files_are_not_overwritten(self):
        destination, _ = self.publish()
        exe = destination / 'windows/hyperstream_client.exe'
        exe.write_bytes(b'keep this modification')
        with self.assertRaisesRegex(ReleaseError, 'changed'):
            publish_pair(self.root / 'ios-artifact.zip', self.root / 'windows-artifact.zip',
                         self.run, 'owner/repo', self.root / 'releases')
        self.assertEqual(exe.read_bytes(), b'keep this modification')

    def test_mismatched_version_or_commit_never_promotes_latest(self):
        for options in [{'version': '0.2.0'}, {'commit': 'b' * 40}, {'checksum': '0' * 64}]:
            with self.subTest(options=options), self.assertRaises(ReleaseError):
                self.publish(**options)
            self.assertFalse((self.root / 'releases/latest.json').exists())
            self.assertEqual(list((self.root / 'releases').iterdir()), [])

    def test_successful_benchmark_cannot_be_published(self):
        self.run['path'] = '.github/workflows/build-benchmark.yml'
        with self.assertRaisesRegex(ReleaseError, 'different workflow'):
            self.publish()
        self.assertFalse((self.root / 'releases/latest.json').exists())

    def test_failed_run_cannot_replace_a_previous_latest(self):
        self.publish()
        pointer = self.root / 'releases/latest.json'
        previous = pointer.read_bytes()
        self.run['conclusion'] = 'failure'
        with self.assertRaisesRegex(ReleaseError, 'successfully'):
            self.publish()
        self.assertEqual(pointer.read_bytes(), previous)

    def test_older_fetch_does_not_move_latest_backwards(self):
        self.publish()
        pointer = self.root / 'releases/latest.json'
        for branch in ({}, {'branch': 'main'}):
            with self.subTest(branch=branch):
                newer = {'run_number': 8, 'run_attempt': 1, 'directory': 'newer', **branch}
                pointer.write_text(json.dumps(newer))
                publish_pair(self.root / 'ios-artifact.zip', self.root / 'windows-artifact.zip',
                             self.run, 'owner/repo', self.root / 'releases')
                self.assertEqual(json.loads(pointer.read_text()), newer)

    def test_official_fetch_migrates_a_pre_policy_latest_pointer(self):
        self.publish()
        pointer = self.root / 'releases/latest.json'
        for run_number in (6, 7):
            with self.subTest(run_number=run_number):
                pointer.write_text(json.dumps({'run_number': run_number, 'run_attempt': 1, 'directory': 'legacy'}))
                publish_pair(self.root / 'ios-artifact.zip', self.root / 'windows-artifact.zip',
                             self.run, 'owner/repo', self.root / 'releases')
                latest = json.loads(pointer.read_text())
                self.assertEqual(latest['run_id'], self.run['id'])
                self.assertEqual(latest['branch'], 'main')

    def test_unsafe_zip_members_and_windows_path_collisions_are_rejected(self):
        for names in [['../escape'], ['/absolute'], ['C:/escape'], ['folder\\escape'],
                      ['data/../escape'], ['A.dll', 'a.dll'], ['name.'], ['con.txt']]:
            with self.subTest(names=names):
                path = self.root / 'unsafe.zip'
                with zipfile.ZipFile(path, 'w') as archive:
                    for name in names:
                        entry = zipfile.ZipInfo(name)
                        # Bypass Windows ZipInfo's slash normalization to write
                        # the actual hostile bytes a downloaded ZIP can contain.
                        entry.filename = name
                        archive.writestr(entry, b'data')
                with zipfile.ZipFile(path) as archive, self.assertRaises(ReleaseError):
                    checked_members(archive)
        with self.assertRaises(ReleaseError):
            self.publish(bad_windows_path='../outside.exe')
        self.assertFalse((self.root / 'outside.exe').exists())

    def test_zip_symlinks_are_rejected(self):
        path = self.root / 'link.zip'
        entry = zipfile.ZipInfo('link')
        entry.external_attr = (stat.S_IFLNK | 0o777) << 16
        with zipfile.ZipFile(path, 'w') as archive:
            archive.writestr(entry, '../escape')
        with zipfile.ZipFile(path) as archive, self.assertRaises(ReleaseError):
            checked_members(archive)

    def test_artifacts_from_different_attempts_are_not_mixed(self):
        class API:
            def request(_, path):
                return {'artifacts': [
                    {'name': 'hyperstream-ios-unsigned-7-1', 'expired': False},
                    {'name': 'hyperstream-windows-x64-7-2', 'expired': False},
                ]}
        with self.assertRaisesRegex(ReleaseError, 'Missing windows'):
            artifacts_for(API(), self.run)

    def test_only_plain_github_remotes_supply_credentials(self):
        self.assertEqual(repository_from_remote('https://github.com/owner/repo.git'), 'owner/repo')
        self.assertEqual(repository_from_remote('git@github.com:owner/repo.git'), 'owner/repo')
        for url in ['https://token@github.com/owner/repo', 'https://github.com.evil/owner/repo',
                    'https://elsewhere.example/owner/repo']:
            with self.assertRaises(ReleaseError):
                repository_from_remote(url)

    def test_new_run_lookup_retries_eventual_404(self):
        api = GitHub('owner/repo', 'test-token')
        calls = []
        def open_request(request, timeout):
            calls.append(request)
            if len(calls) < 3:
                raise urllib.error.HTTPError(request.full_url, 404, 'Not ready', {}, None)
            return io.BytesIO(b'{"id":123}')
        api.opener = SimpleNamespace(open=open_request)
        with patch('tools.release.time.sleep'):
            self.assertEqual(api.request('/actions/runs/123')['id'], 123)
        self.assertEqual(len(calls), 3)

    def test_dispatch_is_not_retried_after_an_uncertain_response(self):
        api = GitHub('owner/repo', 'test-token')
        calls = []
        def open_request(request, timeout):
            calls.append(request)
            raise urllib.error.HTTPError(request.full_url, 503, 'Unavailable', {}, None)
        api.opener = SimpleNamespace(open=open_request)
        with self.assertRaises(ReleaseError):
            api.request('/actions/workflows/ios-sideload.yml/dispatches', {'ref': 'main'})
        self.assertEqual(len(calls), 1)

    def test_build_rejects_local_feature_branch_even_with_explicit_main(self):
        api = Mock()
        for ref in (None, 'main'):
            with self.subTest(ref=ref), patch('tools.release.git', side_effect=self.local_git):
                self.local_branch = 'feature'
                with self.assertRaisesRegex(ReleaseError, 'main'):
                    build(api, ref, 50)
        api.request.assert_not_called()

    def test_build_rejects_non_main_explicit_ref_before_dispatch(self):
        api = Mock()
        with patch('tools.release.git', side_effect=self.local_git):
            for ref in ('feature', 'v0.1.0'):
                with self.subTest(ref=ref), self.assertRaisesRegex(ReleaseError, 'main'):
                    build(api, ref, 50)
        api.request.assert_not_called()

    def local_git(self, *args):
        return {
            ('status', '--porcelain'): '',
            ('branch', '--show-current'): getattr(self, 'local_branch', 'main'),
            ('rev-parse', 'HEAD'): 'a' * 40,
            ('remote', 'get-url', 'origin'): 'https://github.com/owner/repo.git',
        }[args]

    def test_build_rejects_remote_commit_mismatch_before_dispatch(self):
        api = Mock()
        api.request.return_value = {'object': {'sha': 'b' * 40}}
        with patch('tools.release.git', side_effect=self.local_git):
            with self.assertRaisesRegex(ReleaseError, 'SHA|HEAD|commit'):
                build(api, 'main', 50)
        api.request.assert_called_once_with('/git/ref/heads/main')

    def test_build_dispatch_pins_commit_and_rejects_mismatched_run(self):
        for flags, intel_mac, parallel_checks in (
            (None, True, True),
            ([], True, True),
            (['--intel-mac'], True, True),
            (['--parallel-checks'], True, True),
            (['--intel-mac', '--parallel-checks'], True, True),
            (['--apple-silicon'], False, True),
            (['--serial-checks'], True, False),
            (['--apple-silicon', '--serial-checks'], False, False),
        ):
            with self.subTest(flags=flags):
                api = Mock(base='https://api.github.com/repos/owner/repo')
                launched_run = {**self.run, 'head_sha': 'b' * 40}
                api.request.side_effect = [
                    {'object': {'sha': self.run['head_sha']}},
                    {'workflow_run_id': self.run['id']},
                    launched_run,
                ]
                with patch('tools.release.git', side_effect=self.local_git), \
                        patch('tools.release.github_token', return_value='test-token'), \
                        patch('tools.release.GitHub', return_value=api), \
                        patch('sys.argv', ['release.py', 'build', *(flags or [])]), \
                        contextlib.redirect_stdout(io.StringIO()):
                    with self.assertRaisesRegex(ReleaseError, 'SHA|commit'):
                        if flags is None:
                            build(api, None, 50)
                        else:
                            main()
                dispatch_path, payload = api.request.call_args_list[1].args
                self.assertEqual(dispatch_path, '/actions/workflows/ios-sideload.yml/dispatches')
                self.assertEqual(payload['ref'], 'main')
                self.assertEqual(payload['inputs'], {
                    'check_simulator': False,
                    'request_id': payload['inputs']['request_id'],
                    'expected_sha': self.run['head_sha'],
                    'intel_mac': intel_mac,
                    'parallel_checks': parallel_checks,
                })
                self.assertEqual(api.request.call_count, 3)

    def test_build_rejects_conflicting_release_flags(self):
        for flags in (('--intel-mac', '--apple-silicon'), ('--parallel-checks', '--serial-checks')):
            with self.subTest(flags=flags), patch('sys.argv', ['release.py', 'build', *flags]), \
                    patch('tools.release.git') as local_git, contextlib.redirect_stderr(io.StringIO()) as stderr:
                with self.assertRaises(SystemExit) as error:
                    main()
                self.assertEqual(error.exception.code, 2)
                self.assertIn('not allowed with argument', stderr.getvalue())
                local_git.assert_not_called()

    def fetch(self, argument, *values, schema=2, candidates=None):
        api = Mock()
        archives = {1: self.artifact('ios', schema=schema), 2: self.artifact('windows', schema=schema)}
        def request(path, body=None):
            self.assertIsNone(body)
            endpoint, _, query = path.partition('?')
            if endpoint == '/actions/workflows/ios-sideload.yml/runs':
                self.assertEqual(urllib.parse.parse_qs(query)['branch'], ['main'])
                self.assertEqual(urllib.parse.parse_qs(query)['event'], ['workflow_dispatch'])
                return {'workflow_runs': candidates}
            if endpoint == '/actions/runs/123':
                return self.run
            self.assertEqual(endpoint, '/actions/runs/123/artifacts')
            return {'artifacts': [
                {'id': 1, 'name': 'hyperstream-ios-unsigned-7-1', 'expired': False},
                {'id': 2, 'name': 'hyperstream-windows-x64-7-1', 'expired': False},
            ]}
        api.request.side_effect = request
        api.download.side_effect = lambda artifact, destination: shutil.copyfile(archives[artifact['id']], destination)
        with patch('tools.release.git', side_effect=self.local_git), \
                patch('tools.release.github_token', return_value='test-token'), \
                patch('tools.release.GitHub', return_value=api), patch('tools.release.ROOT', self.root), \
                patch('sys.argv', ['release.py', 'fetch', argument, *values]), contextlib.redirect_stdout(io.StringIO()):
            main()
        self.assertEqual(api.download.call_count, 2)

    def test_latest_skips_feature_and_non_dispatch_runs(self):
        self.fetch('--latest', candidates=[
            {**self.run, 'id': 456, 'head_branch': 'feature'},
            {**self.run, 'id': 789, 'event': 'push'},
            self.run,
        ])
        latest = json.loads((self.root / 'releases/latest.json').read_text())
        self.assertEqual(latest['run_id'], self.run['id'])

    def test_explicit_legacy_feature_run_can_be_fetched_without_promoting_latest(self):
        self.publish()
        latest = self.root / 'releases/latest.json'
        previous = latest.read_bytes()
        self.run['head_branch'] = 'feature'
        self.fetch('--run-id', '123', schema=1)
        destination = self.root / 'releases/v0.1.0+7-r1'
        self.assertTrue((destination / 'hyperstream-0.1.0+7-ios-unsigned.ipa').is_file())
        self.assertEqual(latest.read_bytes(), previous)

    def test_download_redirect_does_not_forward_github_credentials(self):
        api = GitHub('owner/repo', 'test-token')
        requests = []
        data = b'archive bytes'
        def open_request(request, timeout):
            requests.append(request)
            if len(requests) == 1:
                raise urllib.error.HTTPError(request.full_url, 302, 'Found',
                    {'Location': 'https://storage.example.com/artifact?sig=private'}, None)
            return io.BytesIO(data)
        api.opener = SimpleNamespace(open=open_request)
        destination = self.root / 'download.zip'
        api.download({'id': 123, 'digest': 'sha256:' + hashlib.sha256(data).hexdigest()}, destination)
        self.assertTrue(requests[0].has_header('Authorization'))
        self.assertFalse(requests[1].has_header('Authorization'))
        self.assertEqual(destination.read_bytes(), data)


if __name__ == '__main__':
    unittest.main()
