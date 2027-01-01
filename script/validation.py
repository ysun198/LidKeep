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
# Live probe conditions must be observable before collecting the process logs.
POWER_EXPIRY = {'power-expiry', 'power-queue-expiry'}
RENEWAL_TRACES = {'observation-stall', 'renewal-latency', 'control-freeze', 'serial-reads', 'evidence-delivery',
                  'opening-spike', 'watchdog-delivery'}
WATCHDOG_RECEIPTS = RENEWAL_TRACES | {'parallel-checks', 'desktop-stall', 'power-stall', 'control-stall',
                     'parallel-proofs', 'publication-gap'}
STOP_REASONS = {
    **dict.fromkeys(POWER_EXPIRY | {'remote-power-expiry'}, 'systemStateUnknown'),
    **dict.fromkeys(('local-expiry', 'remote-expiry'), 'recoveryLost'),
    **dict.fromkeys(('scheduled-conflict', 'conflict-during-proof'), 'conflictingTool'),
    'power-veto': 'thermal',
}
TIMED_FAULTS = WATCHDOG_RECEIPTS | set(STOP_REASONS)
POWER_HOLD = {'control-stall': 3.3, 'power-stall': 6.8, 'power-expiry': 6.8, 'power-queue-expiry': 5.5,
              'remote-power-expiry': 5.6}
# Durations are shared with the injector. The acceptance bounds below
# describe the contract independently of the measured hold times.
IDENTITY_HOLD = 2.1
RETURN_HOLD = .65
STOP_GRACE = .25
TRACE_PRECISION = .00001
PROCESS_OBSERVATIONS = {
    'parallel-proofs': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'publication-gap': ('sameEngine', 'sameActivation', 'renewalsContinued', 'skippedPublication'),
    'local-expiry': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    'remote-expiry': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    'remote-power-expiry': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    'parallel-checks': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'desktop-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'conflict-during-proof': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    'scheduled-conflict': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    **{name: ('engineExited',) for name in PRE_ENABLE_EXITS},
    'engine-stop': ('engineStopped',),
    'recovery-stop': ('recoveryStopped',),
    'silent-power-stop': ('recoveryStopped',),
    'both-stop': ('engineStopped', 'recoveryStopped'),
    'recovery-lock-stall': ('engineExited',),
    'power-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'confirmedIndependently'),
    'power-expiry': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    'power-queue-expiry': ('sameEngine', 'sameSessionStopped', 'lateReadDiscarded'),
    'watchdog-delivery': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'opening-spike': ('sameEngine', 'sameActivation', 'independentChecks', 'renewalsContinued', 'withinDeadline'),
    'control-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'noExpiry'),
    'power-veto': ('sameEngine', 'sameSessionStopped', 'criticalSample', 'lateReadDiscarded'),
    'observation-stall': ('sameEngine', 'sameActivation', 'renewalsContinued', 'withinDeadline'),
    **{case: ('sameEngine', 'sameActivation', 'independentChecks', 'renewalsContinued', 'withinDeadline')
       for case in ('renewal-latency', 'control-freeze', 'serial-reads', 'evidence-delivery')},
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


# Several processes can report expiry for the same generation. Require the
# decision from the process responsible for returning the setting in this test.
DEADLINE_CASES = {
    'engine-stop': 'watchdog',
    'both-stop': 'watchdog',
    'recovery-stop': 'engine',
    'silent-power-stop': 'engine',
    'recovery-lock-stall': 'watchdog',
}


DEADLINE_SIGNALS = {'silent-power-stop': 'unforwarded', 'recovery-lock-stall': 'recovery-locked'}


def valid_stop_timing(name, timing, elapsed):
    if not isinstance(timing, dict) or type(elapsed) not in (int, float): return False
    if timing.get('source') != DEADLINE_CASES[name]: return False
    keys = ('requested', 'proof', 'on', 'decision', 'off')
    watchdog = timing.get('source') == 'watchdog'
    if watchdog: keys += ('renew_before', 'restore_by')
    values = [timing.get(key) for key in keys]
    if not all(type(t) in (float, int) and math.isfinite(t) and t >= 0 for t in values): return False
    request, proof, on, decision, off = values[:5]
    # 14s is only a harness timeout. Start-up and process discovery cannot
    # consume the restoration allowance. Probe samples the flag every 100 ms.
    # With no further publication the independent power window closes first.
    due = proof + 5
    if name in DEADLINE_SIGNALS:
        signal = timing.get('signal')
        if type(signal) not in (int, float) or not on <= signal < due: return False
    if not request <= proof <= on < due or off - request > elapsed + .002: return False
    if watchdog:
        before, restore = values[5:]
        # Clock translation samples uptime and continuous time back-to-back.
        if abs(before - due) > .025 or abs(restore - before - STOP_GRACE) > .0001: return False
        due = restore
    return due - .025 <= decision <= due + STOP_GRACE and decision <= off <= due + .5


def matched_extensions(events, receipt):
    """Pair each submission with the child's copy and its consumption time."""
    delivery = []
    for kind, received in [('proof', 'accepted'), ('limit', 'extended')]:
        sent = events.get('engine-' + kind, [])
        arrivals = events.get(received, [])
        if sent != events.get('watchdog-' + kind, []) or len(sent) != len(arrivals): return False
        delivery.extend(end - start for start, end in zip(sent, arrivals))
    if not delivery or min(delivery) < 0: return False
    if receipt is None: return True
    return (isinstance(receipt, dict) and type(receipt.get('count')) is int and receipt['count'] == len(delivery)
            and type(receipt.get('delivery')) in (int, float) and 0 <= receipt['delivery'] < 5
            and abs(max(delivery) - receipt['delivery']) <= TRACE_PRECISION)


def valid_power_trace(name, at, events, off, sampled):
    signal, delivered = at('power-signal'), at('power-delivered')
    queued = name == 'power-queue-expiry'
    if not 0 < signal <= delivered <= at('power-events'): return False
    if queued and not 1.15 <= delivered - signal < 3: return False
    duration = POWER_HOLD[name]
    lanes = ['power-events'] if name == 'power-stall' else ['power-events', 'power-confirmation']
    for lane in lanes:
        start, done = at(lane), at(lane + '-done')
        if not (delivered <= start and duration - TRACE_PRECISION <= done - start and done <= sampled): return False
    if name == 'power-stall': return off is None
    if not signal + 1.975 <= at('power-confirmation') < signal + 5: return False
    if name == 'control-stall': return off is None
    cutoff = at('renew-before')
    if name == 'power-expiry':
        owners = [role for role in ('engine', 'recovery') if role + '-return-start' in events]
        if len(owners) != 1: return False
        start, end = (at(owners[0] + '-return-' + step) for step in ('start', 'end'))
        if not (cutoff - .025 <= start < cutoff + STOP_GRACE <= at('watchdog-restored') < end <= sampled
                and end - start >= RETURN_HOLD - TRACE_PRECISION): return False
    return (type(off) in (int, float) and 4.975 <= cutoff - signal <= 5.025
            and cutoff - .025 <= off <= cutoff + .5
            and all(at(lane) < cutoff and off < at(lane + '-done') for lane in lanes)
            and all(sum(signal < t < min(cutoff, off) for t in events.get(k, [])) >= 2
                    for k in ('engine-verified', 'recovery-verified')))


def valid_intervals(name, events, elapsed, off, sampled):
    """One continuous clock from start submission, including the initial binding."""
    if not isinstance(events, dict): return False
    repeated = {'accepted', 'extended', 'peer-published', 'power-only', 'engine-verified', 'recovery-verified',
                'engine-proof', 'engine-limit', 'watchdog-proof', 'watchdog-limit', 'engine-advanced'}
    for key, times in events.items():
        if not isinstance(times, list) or not times or (key not in repeated and len(times) != 1): return False
        if not all(type(t) in (float, int) and 0 <= t < elapsed for t in times): return False
        if times != sorted(set(times)): return False

    def at(key):
        return events.get(key, [math.nan])[0]

    extensions = events.get('extended', [])
    if name in POWER_HOLD:
        return valid_power_trace(name, at, events, off, sampled)
    if name == 'power-veto':
        return type(off) in (float, int) and 0 < at('power-veto') <= off < 5 and at('power-veto') <= at('power-pair-done') <= sampled
    if name in RENEWAL_TRACES:
        arrivals = events.get('accepted', [])
        if off is not None or len(arrivals) < 2:
            return False

        def stall(lane, duration):
            start, end = at(lane + '-start'), at(lane + '-end')
            return start > 0 and end - start >= duration - TRACE_PRECISION

        first = arrivals[0]
        if name == 'observation-stall':
            return (stall('owner-read', 6.8)
                    and sum(at('owner-read-start') < t < at('owner-read-end') for t in set(arrivals)) >= 2)
        if name in {'control-freeze', 'evidence-delivery', 'watchdog-delivery'}:
            lane = {'control-freeze': 'engine-freeze', 'evidence-delivery': 'engine-delivery',
                    'watchdog-delivery': 'watchdog-delivery'}[name]
            return stall(lane, .45 if name == 'watchdog-delivery' else 1.1) and at(lane + '-end') <= first
        remote = at('recovery-identity-end')
        if not stall('recovery-identity', IDENTITY_HOLD) or first < remote: return False
        if name == 'serial-reads':
            return (stall('recovery-next', IDENTITY_HOLD) and remote <= at('recovery-next-start')
                    and len(events.get('power-only', [])) == 1
                    and at('recovery-identity-start') < at('power-only')
                    and sum(at('power-only') <= t < remote for t in extensions) == 1
                    and first < at('recovery-next-end') <= max(arrivals))
        if name == 'opening-spike':
            handled = events.get('power-direct', []) + events.get('power-coalesced', [])
            return (len(handled) == 1 and 0 < at('power-opening') <= handled[0] < at('engine-progress-start')
                    and stall('engine-progress', 1.1) and at('engine-progress-end') <= first)
        return (stall('engine-dispatch', 1.1) and stall('engine-progress', 1.5)
                and at('recovery-identity-start') < at('engine-dispatch-end') <= at('engine-progress-start')
                and at('engine-progress-start') < remote <= first < at('engine-progress-end'))

    if name == 'publication-gap':
        accepted = set(events.get('accepted', []))
        return off is None and len(accepted) >= 2 and 0 < at('dropped') < min(accepted)
    if name == 'desktop-stall':
        lane, minimum = 'desktop', 6.25
        start, end = at(lane + '-start'), at(lane + '-end')
        receipts = {t for t in events.get('accepted', []) if start < t < end}
        return off is None and end - start >= minimum and len(receipts) >= 2
    local, done = at('engine-dispatch-start'), at('engine-dispatch-end')
    if name in {'local-expiry', 'remote-expiry'}:
        if name == 'remote-expiry':
            local, done = at('recovery-identity-start'), at('recovery-identity-end')
            witness = 'power-only'
        else:
            witness = 'peer-published'
        cutoff = at('renew-before')
        return (matched_extensions(events, None) and type(off) in (int, float) and 0 < at('engine-armed') < local
                and 5.975 <= cutoff - at('engine-armed') <= 6.025 and cutoff - .025 <= off <= cutoff + .5
                and local < off < done <= sampled and done - local >= 4.25 and 'accepted' not in events
                and any(0 < at(witness) <= t < cutoff for t in extensions))
    start, end = at('recovery-identity-start'), at('recovery-identity-end')
    if name == 'parallel-proofs':
        receipts = events.get('accepted', [])
        return (off is None and done - local >= 2.15 and end - start >= 1.75
                and min(done, end) - max(local, start) >= 1.5
                and len(set(receipts)) >= 2 and min(receipts) >= max(done, end))
    if name in {'conflict-during-proof', 'scheduled-conflict'}:
        return (type(off) in (float, int) and end - start >= 3.45
                and start < at('claim') <= off < min(end, 5) and end <= sampled)
    lanes = ('recovery-identity', 'renewal-claims')
    if not all(key + suffix in events for key in lanes for suffix in ('-start', '-end')): return False
    return off is None and len(events.get('accepted', [])) >= 2 and min(at(k + '-end') for k in lanes) - max(at(k + '-start') for k in lanes) >= 1.5


def valid_observation(name, case, elapsed):
    """A probe can report a stop only for its own, previously observed, active generation."""
    ack, sampled, on = (case.get(k) for k in ('ack', 'sampled_at', 'last_on'))
    generation, observed = case.get('generation'), case.get('observed', {})
    minimum = 6.8 if name == 'observation-stall' else 7
    if not (isinstance(generation, str) and generation and 'first_off' in case
            and all(type(t) in (int, float) for t in (ack, sampled, elapsed, on))
            and 0 <= ack <= on <= sampled <= elapsed < 14 and sampled - ack >= minimum):
        return False
    events, off = case.get('events'), case['first_off']
    if elapsed - ack >= (8 if name == 'observation-stall' else 12): return False
    if not valid_intervals(name, events, elapsed, off, sampled): return False
    if name == 'opening-spike' and events['power-opening'][0] > ack: return False
    if name in {'local-expiry', 'remote-expiry'} and events['engine-armed'][0] > ack: return False
    cause = STOP_REASONS.get(name)
    if cause:
        if not (case.get('stop_generation') == generation and case.get('stop_reason') == cause
                and observed.get('sameActivation') is not True
                and type(off) in (float, int) and on < off <= sampled): return False
    elif (off is not None or case.get('stop_generation') is not None or case.get('stop_reason') is not None
          or observed.get('sameSessionStopped') is True):
        return False
    if cause in ('systemStateUnknown', 'recoveryLost'):
        cutoff, decision = events['renew-before'][0], case.get('decision')
        if not (case.get('decision_reason') == cause
                and type(decision) in (float, int) and cutoff - .025 <= decision <= cutoff + STOP_GRACE
                and off - on <= .5): return False
        count, remaining = case.get('renewals'), case.get('headroom')
        if type(count) is not int or count < 0 or type(remaining) not in (int, float): return False
        if cause == 'recoveryLost' and count != 0: return False
        if name == 'remote-power-expiry' and count < 2: return False
        if type(case.get('expirations')) is not int or case['expirations'] != int(name in POWER_EXPIRY): return False
        if not 0 < remaining <= 5 or (count and remaining >= 5): return False
    if name in POWER_HOLD and name != 'remote-power-expiry':
        stalled = case.get('read_seconds')
        minimum = POWER_HOLD[name]
        if type(stalled) not in (float, int) or not minimum <= stalled <= elapsed + .25: return False
        if name == 'power-queue-expiry':
            delay = case.get('queue_delay')
            if type(delay) not in (float, int) or not 1.15 <= delay < 3: return False
    return True


def valid_renewals(name, case):
    if name not in WATCHDOG_RECEIPTS: return True
    renewals, headroom = case.get('renewals'), case.get('headroom')
    if not (type(renewals) is int and renewals >= 2
            and type(headroom) in (int, float) and 0 < headroom < 5):
        return False
    receipt = case.get('watchdog')
    if not isinstance(receipt, dict): return False
    remaining, delivery = receipt.get('minimum'), receipt.get('delivery')
    events = case['events']
    if not matched_extensions(events, receipt) or not events.get('accepted'): return False
    if len(events.get('engine-advanced', [])) != renewals: return False
    if type(remaining) not in (int, float) or not 0 < remaining < 5: return False
    if name in RENEWAL_TRACES:
        # Two consecutive 2.1s reads leave at most 1.8s of the first proof.
        if name == 'serial-reads':
            if min(remaining, headroom) < 1.5 or max(remaining, headroom) > 1.8 + TRACE_PRECISION: return False
        elif min(remaining, headroom) < (2.5 if name == 'observation-stall' else 1):
            return False
        delay = {'control-freeze': 'evidence_queue', 'evidence-delivery': 'evidence_delivery'}.get(name)
        if delay and not (type(case.get(delay)) in (int, float) and 1.1 <= case[delay] < 5):
            return False
    if name == 'watchdog-delivery' and not (delivery >= 0.45 and remaining < headroom - 0.35):
        return False
    if name in {'renewal-latency', 'opening-spike'}:
        late, remote = case.get('lateness'), case.get('recovery_check')
        if not (all(type(x) in (int, float) for x in (late, remote))
                and IDENTITY_HOLD <= remote < 5 and 0 <= late < 4):
            return False
        if name == 'renewal-latency' and late < 1.1: return False
    return True


def complete_case(name, case):
    return case.get('passed') is True and fault_issue(name, case) is None


def fault_issue(name, case):
    # The live runner and the saved-receipt gate share the same checks.
    if 'runner_error' in case: return 'incomplete run'
    if 'activation_error' in case: return 'activation before observation'
    if case.get('evidence_error'): return 'trace collection'
    if name in TIMED_FAULTS:
        if not isinstance(case.get('observed'), dict): return 'missing observation'
        if not valid_observation(name, case, case.get('seconds_from_request')): return 'session or timing evidence'
        if not valid_renewals(name, case): return 'renewal or watchdog evidence'
    if not valid_outcome(name, case): return 'fault outcome or cleanup'
    return None


def valid_outcome(name, case):
    if (case.get('configuration') != 'debug'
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
    return (name in PROCESS_OBSERVATIONS and saw_fault(name, observed)
            and case.get('start_acknowledged') is (name not in PRE_ENABLE_EXITS)
            and case.get('sleep_restored') is True
            and type(elapsed) in (float, int) and 0 <= elapsed < (11 if name == 'recovery-lock-stall' else 14)
            and (name != 'watchdog-pipe-close' or
                 (case.get('pipe_closed') is True and case.get('engine_survived') is True
                  and observed.get('engineExited') is False)))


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
