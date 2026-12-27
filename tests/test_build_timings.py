import contextlib
import io
import json
import unittest
from unittest.mock import Mock, patch

from tools.build_timings import ReleaseError, fetch_report, format_report, main, summarize


REPOSITORY = 'owner/hyperstream'
PREFLIGHT = 'Verify release branch and commit'
DEVICE = 'Unsigned iPhone and iPad release'
CHECKS = 'macOS release checks'
WINDOWS = 'Windows x64 release'


def at(seconds):
    if seconds is None:
        return None
    minutes, seconds = divmod(seconds, 60)
    return f'2026-12-27T00:{minutes:02}:{seconds:02}Z'


def run(*, benchmark=False, **overrides):
    workflow = 'build-benchmark' if benchmark else 'ios-sideload'
    return {
        'id': 52053713664, 'run_attempt': 1, 'path': f'.github/workflows/{workflow}.yml',
        'head_branch': 'main', 'head_repository': {'full_name': REPOSITORY},
        'event': 'workflow_dispatch', 'created_at': at(0),
        'status': 'completed', 'conclusion': 'success', **overrides,
    }


def step(name, start, end, *, conclusion='success', status='completed'):
    return {
        'name': name, 'status': status, 'conclusion': conclusion,
        'started_at': at(start), 'completed_at': at(end),
    }


def job(job_id, name, label, start, end, *, steps=(), **overrides):
    return {
        'id': job_id, **step(name, start, end), 'labels': [label],
        'runner_name': 'hosted-runner', 'steps': list(steps), **overrides,
    }


class BuildTimingsTests(unittest.TestCase):
    def test_serial_baseline_uses_original_step_and_last_job(self):
        jobs = [
            job(1, PREFLIGHT, 'ubuntu-latest', 12, 20),
            job(2, DEVICE, 'macos-26-intel', 30, 310, steps=[
                step('Set up the pinned extension runtime compiler', 45, 80),
                step('Analyze and test', 95, 155),
                step('Build for physical iPhones and iPads', 160, 300),
            ]),
            job(3, WINDOWS, 'windows-2022', 22, 330),
        ]
        report = summarize(run(), jobs)
        self.assertEqual(report['elapsed_seconds'], 330)
        self.assertEqual(report['combined_mac_runner_seconds'], 280)
        _, device, windows = report['jobs']
        self.assertEqual(device['architecture'], 'x64')
        self.assertEqual(device['post_preflight_wait_seconds'], 10)
        self.assertEqual(device['rust_cache'], {'cargo_downloads': None, 'compiled_rust': None})
        self.assertEqual(
            {step['name']: step['duration_seconds'] for step in device['critical_steps']},
            {
                'Set up the pinned extension runtime compiler': 35,
                'Analyze and test': 60,
                'Build for physical iPhones and iPads': 140,
            },
        )
        self.assertEqual(windows['duration_seconds'], 308)
        self.assertIn('Analyze and test | success | 60s', format_report(report))

    def test_retry_time_is_visible_even_when_setup_recovers(self):
        checks = job(1, CHECKS, 'macos-26-intel', 10, 220, steps=[
            step('Set up Flutter', 11, 140, conclusion='failure'),
            step('Retry Flutter setup', 140, 200),
        ])
        steps = summarize(run(benchmark=True), [checks])['jobs'][0]['critical_steps']
        self.assertEqual([(s['name'], s['duration_seconds']) for s in steps],
                         [('Set up Flutter', 129), ('Retry Flutter setup', 60)])

    def test_cold_and_warm_benchmarks_sum_overlapping_mac_lanes(self):
        for signal, other in [('miss', 'hit'), ('hit', 'miss')]:
            with self.subTest(signal=signal):
                cache_steps = [
                    step(f'{prefix} cache {signal}', 44, 45)
                    for prefix in ('Cargo downloads', 'Compiled Rust')
                ] + [
                    step(f'{prefix} cache {other}', None, None, conclusion='skipped')
                    for prefix in ('Cargo downloads', 'Compiled Rust')
                ]
                jobs = [
                    job(1, f'benchmark / {PREFLIGHT}', 'ubuntu-latest', 8, 21),
                    job(2, f'benchmark / {DEVICE} (device)', 'macos-26', 30, 180,
                        steps=cache_steps + [
                            step('Build for physical iPhones and iPads', 65, 170),
                        ]),
                    job(3, f'benchmark / {CHECKS}', 'macos-26', 40, 140,
                        steps=cache_steps + [step('Test the extension runtime', 65, 88)]),
                    job(4, f'benchmark / {WINDOWS}', 'windows-2022', 20, 225),
                ]
                report = summarize(run(benchmark=True), jobs)
                self.assertEqual(report['elapsed_seconds'], 225)
                self.assertEqual(report['combined_mac_runner_seconds'], 250)
                _, device, checks, _ = report['jobs']
                self.assertEqual((device['lane'], checks['lane']), ('device', 'checks'))
                self.assertEqual(device['architecture'], 'arm64')
                self.assertEqual(checks['post_preflight_wait_seconds'], 19)
                self.assertEqual(checks['rust_cache'], {
                    'cargo_downloads': signal, 'compiled_rust': signal,
                })
                self.assertEqual(checks['critical_steps'][0]['duration_seconds'], 23)

    def test_failure_and_skipped_lane_remain_distinct(self):
        jobs = [
            job(1, PREFLIGHT, 'ubuntu-latest', 8, 20),
            job(2, DEVICE, 'macos-26', 30, 45, conclusion='failure',
                steps=[step('Build for physical iPhones and iPads', 35, 45, conclusion='failure')]),
            job(3, CHECKS, 'macos-26', 22, 90, conclusion='skipped'),
        ]
        report = summarize(run(conclusion='failure'), jobs)
        self.assertEqual(report['elapsed_seconds'], 45)
        self.assertEqual(report['combined_mac_runner_seconds'], 15)
        self.assertEqual(report['jobs'][1]['critical_steps'][0]['conclusion'], 'failure')
        self.assertEqual(report['jobs'][2]['conclusion'], 'skipped')
        self.assertIsNone(report['jobs'][2]['duration_seconds'])

    def test_inflight_run_keeps_finished_job_times_without_run_totals(self):
        jobs = [
            job(1, PREFLIGHT, 'ubuntu-latest', 8, 20),
            job(2, DEVICE, 'macos-26', 30, None, status='in_progress', conclusion=None),
            job(3, WINDOWS, 'windows-2022', 25, 60),
        ]
        report = summarize(run(status='in_progress', conclusion=None), jobs)
        self.assertIsNone(report['elapsed_seconds'])
        self.assertIsNone(report['combined_mac_runner_seconds'])
        self.assertIsNone(report['jobs'][1]['duration_seconds'])
        self.assertEqual(report['jobs'][1]['post_preflight_wait_seconds'], 10)
        self.assertEqual(report['jobs'][2]['duration_seconds'], 35)

    def test_unassigned_cancellation_extends_wall_time_without_using_mac_time(self):
        for completed_at, elapsed, wait in [(921, 921, 901), (None, None, None)]:
            with self.subTest(completed_at=completed_at):
                jobs = [
                    job(1, PREFLIGHT, 'ubuntu-latest', 8, 20),
                    job(2, DEVICE, 'macos-26', None, completed_at,
                        conclusion='cancelled', runner_name=None),
                    job(3, CHECKS, 'macos-26', 23, 73),
                    job(4, WINDOWS, 'windows-2022', 25, 330),
                ]
                report = summarize(run(conclusion='cancelled'), jobs)
                self.assertEqual(report['elapsed_seconds'], elapsed)
                self.assertEqual(report['combined_mac_runner_seconds'], 50)
                device = report['jobs'][1]
                self.assertTrue(device['cancelled_before_assignment'])
                self.assertIsNone(device['duration_seconds'])
                self.assertEqual(device['post_preflight_wait_seconds'], wait)
                self.assertIn('cancelled before runner assignment', format_report(report))
                if wait is not None:
                    self.assertIn('Post-preflight wait until cancellation 901s', format_report(report))

    def test_cli_uses_attempt_scoped_paginated_reads(self):
        metadata = run(benchmark=True, run_attempt=2)
        api = Mock()
        api.request.side_effect = [
            metadata,
            {'total_count': 2, 'jobs': [job(1, PREFLIGHT, 'ubuntu-latest', 8, 20)]},
            {'total_count': 2, 'jobs': [job(2, DEVICE, 'macos-26', 30, 75)]},
        ]
        with patch('tools.build_timings.git', return_value=f'https://github.com/{REPOSITORY}'), \
                patch('tools.build_timings.github_token', return_value='test-secret'), \
                patch('tools.build_timings.GitHub', return_value=api), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(main(['--json', str(metadata['id'])]), 0)
        self.assertEqual(json.loads(output.getvalue())[0]['combined_mac_runner_seconds'], 45)
        self.assertNotIn('test-secret', output.getvalue())
        base = f"/actions/runs/{metadata['id']}"
        self.assertEqual([call.args for call in api.request.call_args_list], [
            (base,),
            (f'{base}/attempts/2/jobs?per_page=100&page=1',),
            (f'{base}/attempts/2/jobs?per_page=100&page=2',),
        ])

    def test_rejects_other_workflows_refs_events_and_repositories(self):
        for metadata in [
            run(path='.github/workflows/unrelated.yml'),
            run(head_branch='feature'),
            run(event='pull_request'),
            run(head_repository={'full_name': 'fork/hyperstream'}),
        ]:
            with self.subTest(metadata=metadata):
                api = Mock()
                api.request.return_value = metadata
                with self.assertRaises(ReleaseError):
                    fetch_report(api, REPOSITORY, metadata['id'])
                api.request.assert_called_once()


if __name__ == '__main__':
    unittest.main()
