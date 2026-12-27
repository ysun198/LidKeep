#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Run the inexpensive local gate and atomically record its real inputs."""
import argparse
from collections import Counter
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from bundle_layout import sparkle_artifact
from validation import (ROOT, QUALITY_RECEIPT, packaging_only, quality_inputs, read_receipt,
                        require_checks, runtime_environment, write_receipt)

SWIFT_TEST = ['xcrun', 'swift', 'test']


def xctest_results(output, discovered):
    # SwiftPM may link all targets into one test bundle. Test identifiers
    # retain their declaring module regardless of the physical bundle layout.
    passed = [f'{suite}/{method}' for suite, method in re.findall(
        r"^Test Case '-\[(\w+\.\w+) (\w+)\]' passed\b", output, re.M)]
    actual = set(passed)
    expected = set(discovered)
    if not expected or len(expected) != len(discovered) or len(actual) != len(passed):
        raise ValueError('Empty discovery or duplicate XCTest identifier')
    if actual != expected:
        raise ValueError(f'XCTest mismatch: missing {sorted(expected - actual)}, unexpected {sorted(actual - expected)}')
    bundles = re.findall(r"^Test Suite '([^']+\.xctest)' passed[^\n]*\n\s*Executed (\d+) tests?, with 0 failures",
                         output, re.M)
    if len(dict(bundles)) != len(bundles) or sum(int(n) for _, n in bundles) != len(actual):
        raise ValueError('Incomplete or duplicate XCTest bundle results')
    return {
        'suites': dict(Counter(name.partition('.')[0] for name in actual)),
        'tests': len(actual),
        'test_ids_sha256': hashlib.sha256('\n'.join(sorted(actual)).encode()).hexdigest(),
    }


def summarized_check(label, output, *, discovered=()):
    details = {'status': 'passed'}
    if label in {'debug', 'release'}:
        details.update(xctest_results(output, discovered))
        channels = re.findall(r'^MANAGED_CHANNEL (managed-[0-9a-f]{64})$', output, re.M)
        if len(channels) != 1:
            raise ValueError('Missing or duplicate managed update channel')
        details['archive_update_channel'] = channels[0]
        safety = re.findall(r'^PROTOCOL_MODEL states=(\d+) transitions=(\d+) safety=passed$', output, re.M)
        ranking = re.findall(r'^PROTOCOL_MODEL recovery_paths=(\d+) ranking=passed$', output, re.M)
        matrix = re.findall(r'^POLICY_MATRIX cases=(\d+)$', output, re.M)
        if len(safety) != 1 or len(ranking) != 1 or len(matrix) != 1:
            raise ValueError('Incomplete XCTest or protocol-model run')
        mutations = re.findall(r'^PROTOCOL_MUTATION (\w+): (?!missing$).+', output, re.M)
        states, transitions = safety[0]
        details.update(policy_cases=int(matrix[0]), mutations=sorted(set(mutations)),
                       protocol_model={'states': int(states), 'transitions': int(transitions),
                                       'recovery_paths': int(ranking[0])})
    elif label == 'isolation':
        details['cases'] = sorted(set(re.findall(r'^PASS: (\w+)$', output, re.M)))
    elif label == 'packaging':
        result = re.search(r'^Ran (\d+) tests? in [^\n]+\n\s*OK\s*\Z', output, re.M)
        if not result: raise ValueError('Incomplete packaging run')
        details['tests'] = int(result[1])
        details['sparkle'] = sorted(set(re.findall(r'^SPARKLE_PROBE (\w+)$', output, re.M)))
    return details


def run_check(label, command):
    # Keep each run's simulated system journals separate, including the writer
    # subprocesses. A passing assertion cannot excuse an unreleased fixture.
    with tempfile.TemporaryDirectory(prefix='LidKeep-fixtures-') as directory:
        env = {**os.environ, 'LIDKEEP_TEST_ROOT': directory}
        # Keep compiler warnings from interleaving with buffered XCTest evidence.
        result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, env=env)
        print(result.stdout, end='', flush=True)
        print(result.stderr, file=sys.stderr, end='', flush=True)
        if result.returncode: raise RuntimeError(f'{label} failed (exit {result.returncode})')
        discovered = ()
        if label in {'debug', 'release'}:
            listing = [*SWIFT_TEST, 'list', '--skip-build', *command[len(SWIFT_TEST):]]
            discovered = subprocess.check_output(listing, cwd=ROOT, text=True, env=env).splitlines()
        remaining = len(list(Path(directory).iterdir()))
        if remaining: raise RuntimeError(f'{label} left {remaining} test fixtures behind')
        return summarized_check(label, result.stdout + '\n' + result.stderr, discovered=discovered)


def reusable_checks(previous, inputs, environment):
    if previous.get('status') != 'passed' or previous.get('environment') != environment:
        return {}
    old = previous.get('inputs', {})
    if not old:
        return {}
    changed = {k for k in old.keys() | inputs.keys() if old.get(k) != inputs.get(k)}
    if not changed or not all(map(packaging_only, changed)):
        return {}
    checks = previous.get('checks', {})
    try:
        require_checks(checks)
    except ValueError:
        return {}
    return {name: result for name, result in checks.items() if name != 'packaging'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--full', action='store_true', help='rerun all checks even for publication-only changes')
    args = parser.parse_args()
    before = quality_inputs()
    environment = runtime_environment()
    path = ROOT / 'dist' / QUALITY_RECEIPT
    try:
        previous = read_receipt(path) if not args.full and path.is_file() else {}
    except ValueError:
        previous = {}
    reused = reusable_checks(previous, before, environment)
    receipt = {'status': 'running', 'inputs': before, 'swift_version': environment['swift_version'],
               'environment': environment, 'reused': sorted(reused), 'checks': reused}
    write_receipt(path, receipt)
    checks = [
        ('format', ['xcrun', 'swift-format', 'lint', '--strict', '--recursive', '--configuration',
                    '.swift-format', 'Sources', 'Tests', 'Package.swift', 'packaging/render_welcome.swift']),
        ('debug', [*SWIFT_TEST, '-Xswiftc', '-warnings-as-errors']),
        ('isolation', [sys.executable, '-B', 'script/check_isolation.py']),
        ('release', [*SWIFT_TEST, '-c', 'release', '-Xswiftc', '-warnings-as-errors']),
        ('packaging', [sys.executable, '-B', '-m', 'unittest', 'discover', '-s', 'Tests/PackagingTests']),
    ]
    try:
        if reused:
            # The Sparkle integration tests still need the pinned framework after a cache cleanup.
            try:
                sparkle_artifact(ROOT)
            except ValueError:
                subprocess.run(['xcrun', 'swift', 'package', 'resolve'], cwd=ROOT, check=True)
        for label, command in checks:
            if label in reused:
                print('Reusing verified result:', label, flush=True)
            else:
                receipt['checks'][label] = run_check(label, command)
        require_checks(receipt['checks'])
        if quality_inputs() != before: raise RuntimeError('Validation inputs changed during the gate')
        receipt['status'] = 'passed'
    except BaseException as error:
        receipt['status'] = 'failed'
        receipt['error'] = str(error)
        raise
    finally:
        receipt['checked_at'] = datetime.now(timezone.utc).isoformat()
        write_receipt(path, receipt)


if __name__ == '__main__':
    main()
