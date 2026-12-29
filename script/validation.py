# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Local validation receipts, bound to their actual inputs and artifact.

These receipts prevent accidental stale acceptance; they are not an attestation
against somebody who can edit the source and the receipts themselves.
"""
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import tempfile
from check_isolation import CASES as ISOLATION_CASES
from bundle_layout import APP_ICON, EXECUTABLES, LEGAL_FILES, PROJECT, archive_update_channel

ROOT = PROJECT
QUALITY_RECEIPT = 'quality-check.json'
RUNTIME_RECEIPT = 'runtime-check.json'
POLICY_CASES = 5 * 18 * 4 * 2 * 80 * 216
SPARKLE_PROBES = {'signed_feed', 'verified_swap', 'signature_rejected', 'truncated', 'untagged',
                  'delayed_download', 'helper_retry', 'launch_routing', 'quiet_relaunch', 'single_instance_handoff'}
PROTOCOL_MUTATIONS = {
    'missingGuardian', 'missingAck', 'skipFence', 'forgetPreference', 'revive',
    'restoreReservation', 'skipWriteIntent', 'ignoreCancellation', 'publishAfterCancellation',
    'rewriteAfterHandoff', 'forgetLidRequest',
}
ACTIVATION_CASES = {
    'activation-cancellation': ('activation-pause', 'activation-disconnect', 'activation-expire', 'activation-foreign'),
    'deadline-before-write': ('activation-expire',),
    'deadline-after-write': ('activation-expire',),
}
PRE_ENABLE_EXITS = ('after-journal', 'after-guardian', 'after-arm', 'after-write-intent', 'after-preference')
# Each process case needs a specific observation in addition to a restored power setting.
TIMED_FAULTS = {'parallel-checks', 'conflict-during-proof', 'desktop-stall',
                'parallel-proofs', 'local-expiry', 'pressure-stall'}
WATCHDOG_RECEIPTS = {'opening-spike', 'watchdog-delivery', 'parallel-checks', 'desktop-stall',
                     'parallel-proofs', 'pressure-stall'}
PROCESS_OBSERVATIONS = {
    'parallel-proofs': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'pressure-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'sampleAdvanced'),
    'local-expiry': ('sameEngine', 'sameSessionStopped', 'proofExpired', 'lateReadDiscarded'),
    'parallel-checks': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'desktop-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'conflict-during-proof': ('sameEngine', 'sameSessionStopped', 'conflictVeto', 'lateReadDiscarded'),
    **{name: ('engineExited',) for name in PRE_ENABLE_EXITS},
    'engine-stop': ('engineStopped',),
    'recovery-stop': ('recoveryStopped',),
    'both-stop': ('engineStopped', 'recoveryStopped'),
    'recovery-lock-stall': ('engineExited',),
    'power-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'confirmedIndependently'),
    'power-expiry': ('sameEngine', 'sameSessionStopped', 'unknownPower', 'lateReadDiscarded', 'renewalsContinued'),
    'power-queue-expiry': ('sameEngine', 'sameSessionStopped', 'unknownPower', 'lateReadDiscarded', 'renewalsContinued'),
    'watchdog-delivery': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'opening-spike': ('sameEngine', 'sameActivation', 'firstExpedited', 'renewalsContinued', 'withinDeadline'),
    'control-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'power-veto': ('sameEngine', 'sameSessionStopped', 'thermalVeto', 'lateReadDiscarded'),
    'observation-stall': ('sameEngine', 'sameActivation', 'readerDelayed', 'renewalsContinued', 'withinDeadline'),
    'renewal-latency': ('sameEngine', 'sameActivation', 'expedited', 'renewalsContinued', 'withinDeadline'),
    'before-restore': ('engineExited',),
    'after-switch-return': ('engineStopped', 'returnedWhileStopped', 'engineExited', 'idleReplacement'),
    'edit-before-commit': ('sameSessionStopped', 'recoveryAppliedOldLimit', 'batterySample', 'noRelaxation', 'sameEngine'),
    'after-restore': ('engineExited',),
    'watchdog-pipe-close': ('watchdogRetired',),
}
READINESS_STEPS = (('slow', True), ('early-exit', False), ('retry-after-exit', True),
                   ('deadline', False), ('retry-after-deadline', True), ('cold-launch', True))
FAULT_CASES = (*PROCESS_OBSERVATIONS, 'watchdog-readiness', *ACTIVATION_CASES)
FLOW_STEPS = {'duration', 'battery', 'duration-off', 'restore-policy', 'heartbeat'}


def file_sha256(path):
    checksum = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            checksum.update(block)
    return checksum.hexdigest()


def input_files(root, folders, files=()):
    paths = [root / name for name in files]
    paths += [p for folder in folders for p in (root / folder).rglob('*')
              if p.is_file() and p.name != '.DS_Store' and '__pycache__' not in p.parts
              and p.suffix not in {'.pyc', '.pyo'}]
    return sorted(paths)


def hashes(root, folders, files=()):
    return {p.relative_to(root).as_posix(): file_sha256(p) for p in input_files(root, folders, files)}


def quality_files(root=ROOT):
    return input_files(root, ('Sources', 'Tests', 'Resources', 'script', 'packaging'),
                       ('Package.swift', 'Package.resolved', '.swift-format', *LEGAL_FILES))


def quality_inputs(root=ROOT):
    inputs = {}
    paths = quality_files(root)
    icon = root / APP_ICON
    if os.path.lexists(icon):
        if icon.resolve() != root.resolve() / APP_ICON or not icon.is_file():
            raise ValueError('Expected a local, regular App icon')
        paths.append(icon)
    for path in paths:
        name = path.relative_to(root).as_posix()
        if (path.suffix == '.sh' or name.startswith('packaging/scripts/')) and not path.stat().st_mode & 0o100:
            raise ValueError(f'Missing script executable bit: {name}')
        inputs[name] = file_sha256(path)
    return inputs


# Limit the build manifest to files actually used to assemble the App.
BUILD_TOOLS = (
    'script/app_bundle.py', 'script/atomic_directory.py', 'script/build_and_run.sh', 'script/bundle_layout.py',
    'script/release_signing.py', 'script/sign_sparkle_framework.py', 'script/source_notice.py',
    'script/update_source.py',
)
# Only explicitly listed distribution tools may skip the Swift and device
# checks. Unknown tools, installer scripts and signing code take the full path.
PUBLISH_TOOLS = {
    'script/release.py', 'script/sync_release_links.py', 'script/export_source.py', 'script/source-files.txt',
    'packaging/generate_update_feed.py', 'packaging/publish_github_updates.py', 'packaging/release_files.py',
}


def packaging_only(name):
    return name in PUBLISH_TOOLS or name.startswith('Tests/PackagingTests/')


def runtime_inputs(root=ROOT):
    return {name: digest for name, digest in quality_inputs(root).items()
            if not packaging_only(name) and not name.startswith('Tests/') and name != '.swift-format'}


def safety_inputs(root=ROOT):
    # Cosmetic settings and display versions can reuse fault observations.
    # Normal lifecycle checks always bind the exact shipped build inputs.
    inputs = {name: digest for name, digest in runtime_inputs(root).items()
              if not name.startswith('Sources/LidKeepApp/Settings/')}
    info = 'Resources/Info.plist'
    if info in inputs:
        try:
            metadata = plistlib.loads((root / info).read_bytes())
        except plistlib.InvalidFileException:
            return inputs
        for key in ('CFBundleVersion', 'CFBundleShortVersionString'):
            metadata.pop(key, None)
        inputs[info] = hashlib.sha256(plistlib.dumps(metadata)).hexdigest()
    return inputs


def runtime_environment():
    commands = {'macos': ['sw_vers', '-productVersion'], 'os_build': ['sw_vers', '-buildVersion'],
                'swift_version': ['xcrun', 'swift', '--version'],
                'sdk_version': ['xcrun', '--sdk', 'macosx', '--show-sdk-version']}
    return {'architecture': platform.machine(),
            **{k: subprocess.check_output(v, text=True).strip() for k, v in commands.items()}}


def write_receipt(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(value, stream, ensure_ascii=False, indent=2)
            stream.write('\n')
            stream.close()
            os.replace(temporary, path)
        finally: temporary.unlink(missing_ok=True)


def read_receipt(path):
    try: return json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise ValueError(f'Missing or unreadable validation: {path.name}') from error


def require_checks(checks):
    required = {'format', 'debug', 'isolation', 'release', 'packaging'}
    if not required.issubset(checks) or any(checks[k].get('status') != 'passed' for k in required):
        raise ValueError('The local quality gate is incomplete.')
    swift = checks['debug']
    suites = swift.get('suites', {})
    model = swift.get('protocol_model', {})
    if (swift != checks['release'] or not {'LidKeepCoreTests', 'LidKeepAppTests'}.issubset(suites)
            or not re.fullmatch('[a-f0-9]{64}', swift.get('test_ids_sha256', ''))
            or any(count <= 0 for count in suites.values()) or sum(suites.values()) != swift.get('tests')
            or any(model.get(key, 0) <= 0 for key in ('states', 'transitions', 'recovery_paths'))
            or swift.get('policy_cases', 0) < POLICY_CASES
            or not PROTOCOL_MUTATIONS.issubset(swift.get('mutations', []))):
        raise ValueError('Missing or inconsistent Debug and Release suite or model evidence.')
    if swift.get('archive_update_channel') != archive_update_channel():
        raise ValueError('Compiled service definitions disagree with the installer update channel.')
    packaging = checks['packaging']
    if (not ISOLATION_CASES.keys() <= set(checks['isolation'].get('cases', []))
            or packaging.get('tests', 0) < len(SPARKLE_PROBES)
            or not SPARKLE_PROBES.issubset(packaging.get('sparkle', []))):
        raise ValueError('Missing isolation, packaging or Sparkle results.')


def require_quality(root=ROOT, build=None):
    receipt = read_receipt(root / 'dist' / QUALITY_RECEIPT)
    if receipt.get('status') != 'passed' or receipt.get('inputs') != quality_inputs(root):
        raise ValueError('Run script/check.sh for the current source and tests before distribution.')
    require_checks(receipt.get('checks', {}))
    if receipt.get('environment') != runtime_environment():
        raise ValueError('Quality checks belong to another OS or toolchain environment.')
    if build and receipt.get('swift_version') != build.get('swift_version'):
        raise ValueError('Quality checks and App were built with different Swift toolchains.')
    return receipt


def valid_activation(case, mode, result):
    # Missing the deadline before submission must leave power untouched.
    # Missing it in the native call must undo the write before replying.
    opens = mode == 'activation-foreign'
    writes = opens or case == 'deadline-after-write'
    pause = result.get('pause_seconds')
    return (result.get('power_write_seen') is writes and result.get('start_acknowledged') is opens
            and result.get('paused') is True and result.get('engine_survived') is True
            and result.get('journal_writes') == (2 if opens or case != 'activation-cancellation' else 1)
            and (not opens or result.get('foreign_rejections') == 3)
            and (mode == 'activation-expire' or result.get('pending_reservation') is True)
            and (mode != 'activation-pause' or (type(pause) in (int, float) and 0 <= pause < 0.8))
            and result.get('flag_at_reply') is opens)


def valid_readiness(result, expected_start):
    minimum = {'cold-launch': 2.3, 'deadline': 2}.get(result.get('name'))
    if minimum is not None:
        seconds = result.get('reply_seconds')
        if type(seconds) not in (int, float) or not minimum <= seconds < 8:
            return False
    if result.get('name') == 'retry-after-deadline':
        seconds = result.get('handoff_seconds')
        if type(seconds) not in (int, float) or not 2 <= seconds < 10:
            return False
    return (result.get('start_acknowledged') is expected_start and result.get('flag_at_reply') is expected_start
            and result.get('paused') is True and result.get('journal_writes') == (2 if expected_start else 1)
            and (expected_start or result.get('error') == '保护服务尚未准备好，请稍后重试。'))


def saw_fault(name, observed):
    return all(observed.get(event) is True for event in PROCESS_OBSERVATIONS[name])


# Four controlled stalls prevent a second proof. Read the policy deadline,
# the service decision and the independent native observation separately.
DEADLINE_CASES = {'engine-stop', 'both-stop', 'recovery-stop', 'recovery-lock-stall'}


def valid_stop_timing(name, timing, elapsed):
    if not isinstance(timing, dict) or type(elapsed) not in (int, float): return False
    keys = ('requested', 'proof', 'on', 'decision', 'off')
    watchdog = timing.get('source') == 'watchdog'
    if watchdog: keys += ('renew_before', 'restore_by')
    values = [timing.get(key) for key in keys]
    if not all(type(t) in (float, int) and math.isfinite(t) and t >= 0 for t in values): return False
    request, proof, on, decision, off = values[:5]
    # 14s is only a harness timeout. Start-up and process discovery cannot
    # consume the restoration allowance. Probe samples the flag every 100 ms.
    due = proof + 5
    if not request <= proof <= on < due or off - request > elapsed + .002: return False
    if watchdog:
        before, restore = values[5:]
        # Clock translation samples uptime and continuous time back-to-back.
        if abs(before - due) > .025 or abs(restore - before - .25) > .0001: return False
        due = restore
    elif name != 'recovery-stop' or timing.get('source') != 'engine':
        return False
    return due - .025 <= decision <= due + .25 and decision <= off <= due + .5


def valid_intervals(name, events, elapsed, off):
    """All offsets are relative to the same acknowledged session."""
    if not isinstance(events, dict): return False
    for key, times in events.items():
        if not isinstance(times, list) or not times or (key != 'accepted' and len(times) != 1): return False
        if not all(type(t) in (float, int) and -.5 < t < elapsed for t in times): return False
    def at(key):
        return events.get(key, [math.nan])[0]

    if name in {'desktop-stall', 'pressure-stall'}:
        lane, minimum = ('desktop', 6.25) if name == 'desktop-stall' else ('pressure-hint', 3.25)
        start, end = at(lane + '-start'), at(lane + '-end')
        receipts = {t for t in events.get('accepted', []) if start < t < end}
        return off is None and end - start >= minimum and len(receipts) >= 2
    local, done = at('engine-identity-start'), at('engine-identity-end')
    if name == 'local-expiry':
        return (type(off) in (int, float) and 4.8 <= off <= 5.5 and local < off < done
                and done - local >= 4.25 and 'accepted' not in events and local < at('peer-replied') < off)
    start, end = at('recovery-identity-start'), at('recovery-identity-end')
    if name == 'parallel-proofs':
        receipts = events.get('accepted', [])
        return (off is None and done - local >= 2.15 and end - start >= 1.75
                and min(done, end) - max(local, start) >= 1.5
                and len(set(receipts)) >= 2 and min(receipts) >= max(done, end))
    if name == 'conflict-during-proof':
        return (type(off) in (float, int) and end - start >= 3.45
                and start < at('claim') <= off < min(end, 5))
    other_start, other_end = at('renewal-claims-start'), at('renewal-claims-end')
    return (off is None and start < end and other_start < other_end
            and min(end, other_end) - max(start, other_start) >= 1.5)


def complete_case(name, case):
    if (case.get('passed') is not True or case.get('configuration') != 'debug'
            or case.get('app_survived') is not True or not case.get('injected_sources')
            or set(case.get('instrumented_binary_sha256', {})) != set(EXECUTABLES)):
        return False
    if name in ACTIVATION_CASES:
        attempts = case.get('attempts', {})
        return all(valid_activation(name, mode, attempts.get(mode, {})) for mode in ACTIVATION_CASES[name])
    if name == 'watchdog-readiness':
        attempts = case.get('attempts', [])
        return (case.get('engine_survived') is True and len(attempts) == len(READINESS_STEPS)
                and all(item.get('name') == label and valid_readiness(item, expected)
                        for item, (label, expected) in zip(attempts, READINESS_STEPS)))
    elapsed = case.get('seconds_from_request')
    observed = case.get('observed', {})
    if name in DEADLINE_CASES and not valid_stop_timing(name, case.get('timing'), elapsed): return False
    power_cases = TIMED_FAULTS | {'power-stall', 'power-expiry', 'power-queue-expiry', 'control-stall', 'power-veto', 'watchdog-delivery'}
    if name in power_cases:
        if 'first_off' not in case or type(elapsed) not in (float, int) or not 7 <= elapsed < 10: return False
        off = case['first_off']
        if name in TIMED_FAULTS:
            if not valid_intervals(name, case.get('events'), elapsed, off): return False
        elif name == 'power-veto':
            if type(off) not in (int, float) or not 0 <= off < 5: return False
        elif name == 'watchdog-delivery':
            if off is not None: return False
        else:
            stalled = case.get('read_seconds')
            minimum = {'control-stall': 3.3, 'power-queue-expiry': 5.5}.get(name, 6.8)
            if name == 'power-queue-expiry':
                delay = case.get('queue_delay')
                if type(delay) not in (float, int) or not 1.15 <= delay < 3: return False
            if type(stalled) not in (float, int) or not minimum <= stalled <= elapsed + .25: return False
            if name in {'power-expiry', 'power-queue-expiry'}:
                if type(off) not in (int, float) or not 4.8 <= off <= 5.5: return False
            elif off is not None: return False
    if name in {'observation-stall', 'renewal-latency', 'opening-spike'} or (name in power_cases and name not in {'power-veto', 'conflict-during-proof', 'local-expiry'}):
        renewals, headroom = case.get('renewals'), case.get('headroom')
        lower, upper = (6.8, 8) if name == 'observation-stall' else (6, 12)
        if not (type(elapsed) in (int, float) and lower <= elapsed < upper
                and type(renewals) is int and renewals >= 2
                and type(headroom) in (int, float) and 0 < headroom < 5):
            return False
        if name in WATCHDOG_RECEIPTS:
            receipt = case.get('watchdog')
            if not isinstance(receipt, dict): return False
            remaining, delivery = receipt.get('minimum'), receipt.get('delivery')
            if not (type(receipt.get('count')) is int and receipt['count'] >= renewals
                    and type(remaining) in (int, float) and 0 < remaining < 5
                    and type(delivery) in (int, float) and 0 <= delivery < 5):
                return False
            if name == 'watchdog-delivery' and not (delivery >= 0.45 and remaining < headroom - 0.35):
                return False
        if name in {'renewal-latency', 'opening-spike'}:
            late, count, prepare = case.get('lateness'), case.get('expedited'), case.get('preparation')
            trip, verified, local = case.get('round_trip'), case.get('verification'), case.get('local_check')
            if not (all(type(x) in (int, float) for x in (late, prepare, trip, verified, local))
                    and 2.1 <= trip <= verified < 5 and 1.1 <= local <= verified and type(count) is int and count >= 1):
                return False
            if name == 'renewal-latency':
                if not (1.1 <= prepare < 4 and 1.1 <= late < 4): return False
            elif not (0 <= prepare < 1 and min(headroom, remaining) >= 1):
                return False
    return (name in PROCESS_OBSERVATIONS and saw_fault(name, observed)
            and case.get('start_acknowledged') is (name not in PRE_ENABLE_EXITS)
            and case.get('sleep_restored') is True
            and type(elapsed) in (float, int) and 0 <= elapsed < (11 if name == 'recovery-lock-stall' else 14)
            and (name != 'watchdog-pipe-close' or
                 (case.get('engine_survived') is True and observed.get('engineExited') is False)))


def complete_flow(flow):
    latency = flow.get('latency', {})
    return (flow.get('instance_unchanged') is True and set(latency) == FLOW_STEPS
            and all(latency[step].get('samples') == 20 for step in FLOW_STEPS)
            and flow.get('edits') == 20 * len(FLOW_STEPS))


def complete_cycles(normal):
    cycles = normal.get('rapid_start_pause_cycles')
    if type(cycles) is not int or cycles < 10:
        return False
    expected = {'start': cycles, 'pause': cycles - 1, 'duration': cycles - 1, 'policy': cycles - 1}
    observed = normal.get('stale_rejections')
    return observed == expected and all(type(n) is int for n in observed.values())


def validated_faults(receipt, inputs, environment):
    faults = receipt.get('faults', {})
    if (receipt.get('status') != 'passed' or faults.get('inputs') != inputs
            or faults.get('environment') != environment):
        return None
    cases = faults.get('cases', {})
    if all(complete_case(name, cases.get(name, {})) for name in FAULT_CASES):
        return faults
    return None


def require_runtime(root=ROOT, build=None):
    build = build or read_receipt(root / 'dist/current-build.json')
    receipt = read_receipt(root / 'dist' / RUNTIME_RECEIPT)
    if build.get('configuration') != 'release' or receipt.get('status') != 'passed':
        raise ValueError('A complete Release runtime validation is required.')
    environment = runtime_environment()
    if receipt.get('environment') != environment:
        raise ValueError('Runtime validation belongs to another OS or toolchain environment.')
    if any(build.get(k) != environment[k] for k in ('swift_version', 'sdk_version')):
        raise ValueError('The App and runtime validation used different toolchains or SDKs.')
    if receipt.get('inputs') != runtime_inputs(root):
        raise ValueError('Runtime validation does not match the current inputs.')
    binaries = build.get('binary_sha256')
    if not isinstance(binaries, dict) or set(binaries) != set(EXECUTABLES):
        raise ValueError('The App manifest must identify all three executables.')
    if receipt.get('binary_sha256') != binaries:
        raise ValueError('Runtime validation does not match the current App binaries.')
    for name, expected in binaries.items():
        actual = file_sha256(root / 'dist/LidKeep.app/Contents/MacOS' / name)
        if actual != expected: raise ValueError(f'The validated binary changed: {name}')
    normal = receipt.get('normal', {})
    lifecycle = ('passed', 'quit_from_active', 'auxiliary_client_alive', 'service_processes_stopped',
                 'start_without_gui_rejected')
    flow = normal.get('flow', {})
    if (any(normal.get(key) is not True for key in lifecycle) or normal.get('quit_exit_code') != 0
            or not complete_cycles(normal) or normal.get('idle', {}).get('seconds', 0) < 5
            or not complete_flow(flow)
            or receipt.get('identity_passes') != 6):
        raise ValueError('Normal lifecycle or XPC identity validation is incomplete.')
    if not validated_faults(receipt, safety_inputs(root), environment):
        raise ValueError('Run the runtime fault matrix for the current safety implementation.')
    return receipt


def require_distribution(root=ROOT, build=None):
    build = build or read_receipt(root / 'dist/current-build.json')
    require_quality(root, build)
    require_runtime(root, build)
