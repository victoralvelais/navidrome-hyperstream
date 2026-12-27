"""Report timings for explicitly selected HyperStream Actions runs."""

import argparse
from datetime import datetime
import json
from pathlib import Path
import re
import sys

if __name__ == '__main__':
    sys.dont_write_bytecode = True
if __package__ in (None, ''):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from tools.release import GitHub, ReleaseError, git, github_token, official_run, repository_from_remote


WORKFLOWS = {'.github/workflows/ios-sideload.yml', '.github/workflows/build-benchmark.yml'}
JOB_LANES = {
    'Verify release branch and commit': ('linux', 'preflight'),
    'Unsigned iPhone and iPad release': ('macos', 'device'),
    'macOS release checks': ('macos', 'checks'),
    'Windows x64 release': ('windows', 'release'),
}
CRITICAL_STEPS = {
    'Set up Flutter',
    'Retry Flutter setup',
    'Set up the pinned extension runtime compiler',
    'Restore and save Cargo crate downloads',
    'Restore and save compiled Rust targets',
    'Test the extension runtime',
    'Restore locked dependencies',
    'Check Dart formatting',
    'Analyze and test',
    'Build for physical iPhones and iPads',
    'Package unsigned IPA',
    'Launch app in iOS simulator',
    'Build Windows release',
    'Bundle Windows runtime and package',
}
CACHE_MARKERS = {'cargo_downloads': 'Cargo downloads', 'compiled_rust': 'Compiled Rust'}


def timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace('Z', '+00:00'))
    except ValueError:
        return None
    return parsed if parsed.tzinfo is not None else None


def seconds_between(start, end):
    if start is None or end is None or end < start:
        return None
    return (end - start).total_seconds()


def cancelled_before_assignment(job):
    return (
        job.get('status') == 'completed'
        and job.get('conclusion') == 'cancelled'
        and not job.get('runner_name')
        and not job.get('steps')
    )


def duration(record):
    if record.get('status') != 'completed' or record.get('conclusion') == 'skipped':
        return None
    return seconds_between(timestamp(record.get('started_at')), timestamp(record.get('completed_at')))


def job_identity(job):
    # Reusable workflows prepend the calling job's name. Matrix jobs may
    # append their values in parentheses; labels identify the actual runner.
    leaf = job.get('name', '').rsplit(' / ', 1)[-1]
    leaf = re.sub(r' \([^()]+\)$', '', leaf)
    labels = {label.lower() for label in (job.get('labels') or [])}
    platform, lane = JOB_LANES.get(leaf, ('unknown', 'unknown'))
    if platform == 'unknown' and any(label.startswith('macos-') for label in labels):
        platform = 'macos'
    architecture = None
    if labels & {'arm64', 'aarch64'}:
        architecture = 'arm64'
    elif labels & {'x64', 'x86_64'} or any(label.endswith('-intel') for label in labels):
        architecture = 'x64'
    elif 'macos-26' in labels:
        architecture = 'arm64'
    elif platform == 'windows' and 'windows-2022' in labels:
        architecture = 'x64'
    return platform, lane, architecture


def cache_signal(steps, prefix):
    signals = [signal for signal in ('hit', 'miss') if any(
        step.get('name') == f'{prefix} cache {signal}'
        and step.get('status') == 'completed' and step.get('conclusion') == 'success'
        for step in steps
    )]
    return signals[0] if len(signals) == 1 else None


def summarize(run, jobs):
    preflight = [
        job for job in jobs
        if job_identity(job)[1] == 'preflight' and job.get('conclusion') == 'success'
        and duration(job) is not None
    ]
    preflight_end = timestamp(preflight[0].get('completed_at')) if len(preflight) == 1 else None
    records = []
    job_ends = []
    complete_job_times = True
    mac_times = []
    for job in jobs:
        platform, lane, architecture = job_identity(job)
        steps = job.get('steps') or []
        skipped = job.get('conclusion') == 'skipped'
        unassigned = cancelled_before_assignment(job)
        job_end = timestamp(job.get('completed_at'))
        job_seconds = None if unassigned else duration(job)
        if not skipped:
            if job_seconds is not None or (unassigned and job_end is not None):
                job_ends.append(job_end)
            else:
                complete_job_times = False
        wait = None
        if platform == 'macos' and not skipped:
            if unassigned:
                wait = seconds_between(preflight_end, job_end)
            else:
                mac_times.append(job_seconds)
                if steps or job.get('runner_name'):
                    wait = seconds_between(preflight_end, timestamp(job.get('started_at')))
        records.append({
            'platform': platform,
            'lane': lane,
            'architecture': architecture,
            'status': job.get('status'),
            'conclusion': job.get('conclusion'),
            'cancelled_before_assignment': unassigned,
            'duration_seconds': job_seconds,
            'post_preflight_wait_seconds': wait,
            'rust_cache': {key: cache_signal(steps, marker) for key, marker in CACHE_MARKERS.items()},
            'critical_steps': [
                {'name': step['name'], 'status': step.get('status'),
                 'conclusion': step.get('conclusion'), 'duration_seconds': duration(step)}
                for step in steps if step.get('name') in CRITICAL_STEPS
            ],
        })

    completed = run.get('status') == 'completed'
    last_job_end = max(job_ends) if completed and complete_job_times and job_ends else None
    return {
        'run_id': run['id'],
        'run_attempt': run['run_attempt'],
        'workflow': run['path'].rsplit('/', 1)[-1],
        'status': run.get('status'),
        'conclusion': run.get('conclusion'),
        'commit': run.get('head_sha'),
        'elapsed_seconds': seconds_between(timestamp(run.get('created_at')), last_job_end),
        'combined_mac_runner_seconds': (
            sum(mac_times) if completed and mac_times and None not in mac_times else None
        ),
        'jobs': records,
    }


def fetch_report(api, repository, run_id):
    run_path = f'/actions/runs/{run_id}'
    run = api.request(run_path)
    head_repository = (run.get('head_repository') or {}).get('full_name') or repository
    if (run.get('id') != run_id or run.get('path') not in WORKFLOWS
            or not official_run(run) or head_repository.lower() != repository.lower()):
        raise ReleaseError(f'Run {run_id} must be a main dispatch of an allowed workflow in origin.')
    attempt = run.get('run_attempt')
    if not isinstance(attempt, int) or attempt < 1:
        raise ReleaseError(f'GitHub did not supply an attempt number for run {run_id}.')

    jobs = []
    job_ids = set()
    total = None
    page = 1
    while True:
        response = api.request(f'{run_path}/attempts/{attempt}/jobs?per_page=100&page={page}')
        batch = response.get('jobs')
        count = response.get('total_count')
        if not isinstance(batch, list) or not isinstance(count, int) or count < 0:
            raise ReleaseError(f'GitHub did not supply job metadata for run {run_id}.')
        batch_ids = {job.get('id') for job in batch}
        if (total not in (None, count) or len(jobs) + len(batch) > count
                or None in batch_ids or len(batch_ids) != len(batch) or job_ids & batch_ids):
            raise ReleaseError(f'Job metadata for run {run_id} changed while reading it. Try again.')
        jobs.extend(batch)
        job_ids.update(batch_ids)
        if len(jobs) == count:
            return summarize(run, jobs)
        if not batch:
            raise ReleaseError(f'GitHub returned an incomplete job list for run {run_id}. Try again.')
        total = count
        page += 1


def display_seconds(value):
    return 'unavailable' if value is None else f'{value:g}s'


def format_report(report):
    result = report['conclusion'] or report['status']
    lines = [
        f"Run {report['run_id']} attempt {report['run_attempt']} | {report['workflow']} | {result}",
        f"  Creation to last job {display_seconds(report['elapsed_seconds'])}"
        f" | Combined Mac runner time {display_seconds(report['combined_mac_runner_seconds'])}",
    ]
    if report['run_attempt'] > 1:
        lines.append('  Job times cover this attempt. Run creation predates the retry.')
    for job in report['jobs']:
        result = job['conclusion'] or job['status']
        wait_label = 'Post-preflight wait'
        if job['cancelled_before_assignment']:
            result = 'cancelled before runner assignment'
            wait_label += ' until cancellation'
        architecture = f" ({job['architecture']})" if job['architecture'] else ''
        line = (f"  {job['platform']}/{job['lane']}{architecture} | {result}"
                f" | {display_seconds(job['duration_seconds'])}")
        if job['platform'] == 'macos':
            line += f" | {wait_label} {display_seconds(job['post_preflight_wait_seconds'])}"
        lines.append(line)
        for cache, signal in job['rust_cache'].items():
            if signal is not None:
                lines.append(f"    {cache.replace('_', ' ')} cache | {signal}")
        for step in job['critical_steps']:
            result = step['conclusion'] or step['status']
            lines.append(f"    {step['name']} | {result} | {display_seconds(step['duration_seconds'])}")
    return '\n'.join(lines)


def positive_run_id(value):
    if not re.fullmatch(r'[1-9][0-9]{0,19}', value):
        raise argparse.ArgumentTypeError('expected a positive numeric Actions run ID')
    return int(value)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run_ids', metavar='RUN_ID', nargs='+', type=positive_run_id)
    parser.add_argument('--json', action='store_true', help='Print a JSON array with times in seconds.')
    args = parser.parse_args(argv)
    try:
        repository = repository_from_remote(git('remote', 'get-url', 'origin'))
        api = GitHub(repository, github_token(repository))
        reports = [fetch_report(api, repository, run_id) for run_id in args.run_ids]
    except ReleaseError as error:
        print(error, file=sys.stderr)
        return 1
    print(json.dumps(reports, indent=2) if args.json else '\n\n'.join(map(format_report, reports)))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
