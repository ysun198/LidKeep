#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Signed local runtime acceptance using the one fixed App.

--faults creates temporary Debug source variants, never a production fault API.
The final Release is rebuilt from restored inputs. Run on an open-lid Mac whose
LidKeep session is paused; no physical lid, battery or thermal test is implied.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import selectors
import shutil
import signal
import statistics
import subprocess
import tempfile
import time

import app_bundle as bundle
from validation import (ROOT, FAULT_CASES, DEADLINE_CASES, ACTIVATION_CASES, valid_activation, RUNTIME_RECEIPT, runtime_inputs, safety_inputs,
                        read_receipt, write_receipt, runtime_environment, complete_case, saw_fault,
                        READINESS_STEPS, valid_readiness, validated_faults, TIMED_FAULTS, WATCHDOG_RECEIPTS)

MARKER = '// LIDKEEP_TEMPORARY_RUNTIME_FAULT'
APP_PREFERENCES = (
    'autoCloseMinutes', 'countdownDurationMinutes', 'batteryBehavior', 'batteryStopPercent', 'interruptionHistory',
)


def run(args, **kwargs):
    return subprocess.run(list(map(str, args)), cwd=ROOT, check=True, **kwargs)


def json_probe(client, mode, *args, timeout=25):
    try:
        return json.loads(run([client, '--probe', mode, *args], capture_output=True, text=True, timeout=timeout).stdout)
    except subprocess.CalledProcessError as error:
        raise RuntimeError(f'{mode}: {error.stderr.strip()}') from error


def settled_idle(status):
    if status.get('mode') != 'paused' or status.get('ownsSleepSetting') is not False:
        return False
    # The first desktop admission may come from an older App. Protocol 6
    # distinguishes an in-flight activation from a settled idle period.
    if status.get('protocolVersion') == 5:
        return True
    control = status.get('control')
    if not isinstance(control, dict) or set(control) != {'idle'}:
        return False
    idle = control['idle']
    return isinstance(idle, dict) and isinstance(idle.get('id'), str) and bool(idle['id'])


def require_open_idle_mac(status):
    if status.get('canStartWithCurrentApplications') is not True:
        raise RuntimeError('Active runtime validation unavailable: ' + (status.get('conflictingApplication') or 'desktop compatibility unknown'))
    if status.get('recoveryHealthy') is not True:
        age = status.get('recoveryHeartbeatAge')
        detail = f' (heartbeat age {age:.6f}s)' if type(age) in (int, float) else ''
        raise RuntimeError('Recovery proof unavailable for active validation' + detail)
    if status.get('desktopAllowsControl') is False:
        raise RuntimeError('Recovery denied desktop admission for active validation')
    if status.get('desktopAllowsControl') is not True:
        raise RuntimeError('Recovery did not report desktop admission for active validation')
    power = status.get('power', {})
    if (type(power.get('thermal')) is not int or power['thermal'] not in (0, 1)
            or type(power.get('onAC')) is not bool or type(power.get('batteryPercent')) is not int
            or not 0 <= power['batteryPercent'] <= 100):
        raise RuntimeError('Active runtime validation requires known power and normal thermal conditions')
    if (not settled_idle(status)
            or power.get('sleepDisabled') is not False or power.get('lidClosed') is not False):
        raise RuntimeError('Active runtime validation requires an open lid, a paused session and normal sleep')


def desktop_status():
    return json.loads(run([bundle.runtime_executable(), '--status'], capture_output=True, text=True, timeout=10).stdout)


def check_desktop():
    require_open_idle_mac(desktop_status())


def verify_idle_readers():
    before = desktop_status()
    if not settled_idle(before) or not before.get('recoveryHealthy'):
        raise RuntimeError('Read-only stress requires a paused App with healthy Recovery')

    def observation(status):
        monitor = status['monitoring']
        return (status.get('control'), status['mode'], status['ownsSleepSetting'], status['recoveryHealthy'], status['power']['sleepDisabled'],
                status['canStartWithCurrentApplications'], status['desktopAllowsControl'], monitor['instance'], monitor['ownershipWrites'])

    expected = observation(before)

    def read(_):
        start = time.monotonic()
        if observation(desktop_status()) != expected:
            raise RuntimeError('Session, service instance or ownership changed during read-only stress')
        return (time.monotonic() - start) * 1000

    with ThreadPoolExecutor(max_workers=8) as readers:
        times = sorted(readers.map(read, range(128)))
    print(json.dumps({'readers': len(times), 'concurrency': 8, 'owner_writes_during_test': 0,
                      'p50_ms': round(statistics.median(times), 1), 'p95_ms': round(times[121], 1),
                      'conflict': before.get('conflictingApplication')}, ensure_ascii=False))


def preferences():
    data = subprocess.check_output(['defaults', 'export', bundle.APP_ID, '-'])
    values = plistlib.loads(data)
    return {key: values.get(key) for key in APP_PREFERENCES}


def restore_preferences(choices):
    # The GUI persists session preferences and records observed interruptions.
    # Restore those keys while it is stopped, including originally absent keys.
    for key, value in choices.items():
        if value is None:
            subprocess.run(['defaults', 'delete', bundle.APP_ID, key], capture_output=True)
        elif isinstance(value, bytes):
            run(['defaults', 'write', bundle.APP_ID, key, '-data', value.hex()], capture_output=True)
        else:
            kind = '-string' if isinstance(value, str) else '-int'
            run(['defaults', 'write', bundle.APP_ID, key, kind, value], capture_output=True)
    if preferences() != choices: raise RuntimeError('Could not restore saved user choices')


def job_pid(role):
    text = subprocess.check_output(['/bin/launchctl', 'print', 'system/' + bundle.APP_ID + '.' + role], text=True)
    match = re.search(r'^\s*pid = (\d+)', text, re.M)
    if not match: raise RuntimeError('No running ' + role)
    return int(match[1])


def state(pid):
    return subprocess.run(['/bin/ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()


def gui_pids():
    return bundle.owned_pids(bundle.runtime_executable())


def ready(client, pid):
    manifest = read_receipt(ROOT/'dist/current-build.json')
    until = time.monotonic() + 25
    while (remaining := until - time.monotonic()) > 0:
        try:
            value = json_probe(client, 'status', timeout=remaining)['snapshot']
        except (subprocess.SubprocessError, ValueError, RuntimeError):
            value = {}
        if gui_pids() != [pid]:
            raise RuntimeError('The GUI changed during service startup')
        if time.monotonic() < until and bundle.matches_running_build(value, manifest):
            return value
        time.sleep(min(.2, max(0, until - time.monotonic())))
    raise RuntimeError('The signed helpers did not become ready')


def build(configuration, log, identity, source=None):
    env = {**os.environ, 'LIDKEEP_SIGNING_IDENTITY': identity}
    args = [ROOT/'script/build_and_run.sh', configuration, '--build']
    if source is not None: args += ['--debug-source', source]
    with log.open('w') as stream:
        run(args, stdout=stream, stderr=subprocess.STDOUT, env=env, timeout=240)


def copy_fault_sources(destination):
    # SwiftPM resolves test target sources alongside the three executable products.
    paths = [*bundle.source_hashes()['source_sha256'],
             *[p.relative_to(ROOT) for p in (ROOT / 'Tests').rglob('*.swift')]]
    for relative in paths:
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / relative, target)
    if bundle.source_hashes(destination) != bundle.source_hashes():
        raise RuntimeError('Sources changed while preparing the fault fixture')


@contextmanager
def fault_variant(case, source):
    if case not in FAULT_CASES: raise ValueError('Unknown runtime fault: ' + case)
    # Comments mark transaction boundaries. Never match implementation text
    # or expose a runtime fault switch. Reject ambiguous or missing sites.
    originals = {}
    changed = {}
    sites = {}
    for path in (source / 'Sources').rglob('*.swift'):
        text = path.read_bytes()
        for match in re.finditer(rb'(?m)^ *// fault-point: ([a-z.-]+) *$', text):
            name = match[1].decode()
            if name in sites: raise RuntimeError('Duplicate fault point: ' + name)
            sites[name] = path, match[0]
            originals[path] = text

    def inject(name, code):
        if name not in sites: raise RuntimeError('Missing fault point: ' + name)
        path, marker = sites.pop(name)
        block = f'#if DEBUG\n{MARKER}\n{code}\n#endif'.encode()
        changed[path] = re.sub(rb'(?m)^' + re.escape(marker) + rb'$', lambda _: block,
                               changed.get(path, originals[path]), count=1)

    kill = '_ = raise(SIGKILL)'
    stall = 'ServiceActor.queue.asyncAfter(deadline: .now() + 0.5) { _ = raise(SIGSTOP) }'
    if case == 'after-journal': inject('engine.claimed', kill)
    if case == 'after-guardian':
        inject('engine.guardian-ready', kill)
    if case == 'after-arm': inject('engine.authorized', kill)
    if case == 'after-write-intent':
        inject('store.write-durable', kill)
    if case == 'after-preference': inject('setting.submitted', kill)
    if case in {'engine-stop', 'both-stop'}:
        inject('engine.applied', stall)
    if case in {'recovery-stop', 'both-stop'}:
        inject('recovery.approved', stall)
    if case == 'edit-before-commit':
        # Only the Recovery address space arms this one-shot sample. Keep the
        # real IOKit sleep state and lid, and deliver approval after inspection.
        inject('telemetry.fields', '    package static var testBatteryEvent = false')
        inject('telemetry.accepted', '        if Self.testBatteryEvent {\n'
               '            Self.testBatteryEvent = false\n'
               '            current.onAC = false\n'
               '            current.batteryPercent = 21\n'
               '        }')
        inject('recovery.before-reply', '                if admission.editID != nil && permitsWrite {\n'
               '                    PowerSnapshotCache.testBatteryEvent = true\n'
               '                    self.runtime.refreshPower()\n'
               '                    self.runtime.synchronize()\n'
               '                    self.runtime.refreshPower()\n'
               '                }')
    if case == 'activation-cancellation':
        inject('recovery.before-reply', '                if self.controller.activeLease != nil {\n'
               '                    let instance = self.controller.instanceID\n'
               '                    self.runtime.scheduleSynchronization(after: 0.2)\n'
               '                    ServiceActor.queue.asyncAfter(deadline: .now() + 1.25) {\n'
               '                        reply(true, permitsWrite, instance)\n'
               '                    }\n'
               '                    return\n'
               '                }')
    if case == 'deadline-before-write':
        inject('engine.before-write', 'Thread.sleep(forTimeInterval: 1.1)')
    if case == 'deadline-after-write':
        inject('setting.confirmed', 'Thread.sleep(forTimeInterval: 1.1)')
    if case == 'control-stall':
        # Hold a *started* inspection across the normal renewal window.
        # Both the primary and confirmation must run outside the actor.
        inject('engine.publishing',
               'if snapshot.keepAwakeApplied && published?.keepAwakeApplied != true {\n'
               '    ServiceActor.queue.asyncAfter(deadline: .now() + 1.9) {\n'
               '        ServiceActor.assumeIsolated { self.synchronizePower() }\n'
               '    }\n'
               '}')
        inject('telemetry.inspection',
               'if sample.sleepDisabled == true { Thread.sleep(forTimeInterval: 3.3) }')
    if case == 'power-veto':
        # Two independent completions in one actor turn. Only the thermal
        # value is synthetic. Check the signed service's actual switch below.
        inject('telemetry.fields', """
    package func deliverThermalPair() {
        let normal = current
        var hot = normal
        hot.thermal = .critical
        for value in [hot, normal] {
            accept(PowerObservation(started: ContinuousTime.now(), sample: value,
                consoleUID: SystemIdentity.consoleUID(), control: store?.observeSwitch() ?? .unsettled))
        }
    }""")
        inject('engine.publishing',
               'if snapshot.keepAwakeApplied && published?.keepAwakeApplied != true {\n'
               '    ServiceActor.queue.asyncAfter(deadline: .now() + 0.4) {\n'
               '        ServiceActor.assumeIsolated { self.power.deliverThermalPair() }\n'
               '    }\n'
               '}')
    if case in {'power-stall', 'power-expiry'}:
        # Trigger the normal event path after acquisition. Delay the operating
        # system read, never the code that maintains the safety deadline.
        inject('engine.publishing',
               'if snapshot.keepAwakeApplied && published?.keepAwakeApplied != true { synchronizePower() }')
        lanes = ['power-events'] if case == 'power-stall' else ['power-events', 'power-confirmation']
        inject('reader.acquire',
               f'if {json.dumps(lanes)}.contains(self.name) {{ Thread.sleep(forTimeInterval: 6.8) }}')
    if case == 'power-queue-expiry':
        # Hold delivery, not the control queue. Both readings finish after the original expiry.
        inject('engine.publishing', """
        if snapshot.keepAwakeApplied && published?.keepAwakeApplied != true {
            let signals = PowerChangeObserver.Signals()
            _ = signals.receive(at: ContinuousTime.now())
            ServiceActor.queue.asyncAfter(deadline: .now() + 1.2) {
                ServiceActor.assumeIsolated { self.synchronizePower(signals.take()) }
            }
        }""")
        inject('reader.acquire', 'if ["power-events", "power-confirmation"].contains(self.name) { Thread.sleep(forTimeInterval: 5.5) }')
    if case == 'watchdog-delivery':
        inject('watchdog.receiving', 'if frame.request > 0 { Thread.sleep(forTimeInterval: 0.45) }')
    if case == 'opening-spike':
        # The first live request encounters both delays. There is no warm-up warning.
        inject('engine.publishing', """
        if snapshot.keepAwakeApplied && published?.keepAwakeApplied != true {
            let signals = PowerChangeObserver.Signals()
            _ = signals.receive(at: ContinuousTime.now(), closed: true)
            _ = signals.receive(at: ContinuousTime.now(), closed: false)
            self.synchronizePower(signals.take())
        }""")
        inject('reader.fields', '    private var firstRead = true')
        inject('reader.admitted', '        let first = firstRead; firstRead = false')
        inject('reader.acquire', """
            if first && self.name == "engine-identity" { Thread.sleep(forTimeInterval: 1.1) }
            if first && self.name == "recovery-identity" { Thread.sleep(forTimeInterval: 2.1) }""")
    if case in TIMED_FAULTS:
        # Only the Debug variant emits these intervals. Bound the query below
        # to this run's continuous clock window, even if a PID gets reused.
        inject('reader.fields', r"""
    private var attempts = 0
    package nonisolated static let gate = DispatchSemaphore(value: 0)
    package nonisolated static func mark(_ event: String) {
        let log = Logger(subsystem: Configuration.appID, category: "runtime-proof")
        log.notice("fault event=\(event, privacy: .public) at=\(ContinuousTime.now(), privacy: .public)")
    }""")
    if case in {'parallel-proofs', 'local-expiry', 'pressure-stall'}:
        # Observe the actual watcher. An Engine send alone cannot prove the
        # two results joined before the watcher accepted the next deadline.
        inject('watchdog.accepted', 'if frame.request > 0 { ServiceReadLane.mark("accepted") }')
        if case == 'pressure-stall':
            inject('pressure.sample', '        level = UInt32(DispatchSource.MemoryPressureEvent.critical.rawValue)')
            # First sample starts the faster schedule. Stall only the second.
            inject('reader.admitted', 'attempts += 1; let second = attempts == 2')
            inject('reader.acquire', """
            if self.name == "pressure-hint" && second {
                ServiceReadLane.mark(self.name + "-start")
                Thread.sleep(forTimeInterval: 3.3)
                ServiceReadLane.mark(self.name + "-end")
            }""")
        if case == 'local-expiry':
            inject('recovery.replied', 'if data != nil && accepted && allowed { ServiceReadLane.mark("peer-replied") }')
    if case in {'parallel-proofs', 'parallel-checks', 'conflict-during-proof', 'local-expiry'}:
        inject('reader.admitted', 'attempts += 1; let initial = attempts == 1')
        lanes, stall_time = {
            'parallel-checks': (['recovery-identity', 'renewal-claims'], '1.8'),
            'parallel-proofs': (['engine-identity', 'recovery-identity'], 'self.name == "engine-identity" ? 2.2 : 1.8'),
            'local-expiry': (['engine-identity'], '4.3'),
            'conflict-during-proof': (['recovery-identity'], '3.5'),
        }[case]
        inject('reader.acquire', f"""
            if initial && {json.dumps(lanes)}.contains(self.name) {{
                ServiceReadLane.mark(self.name + "-start")
                Thread.sleep(forTimeInterval: {stall_time})
                ServiceReadLane.mark(self.name + "-end")
            }}""")
    if case == 'conflict-during-proof':
        inject('access.verify', """
        if request == .renewal {
            ServiceActor.queue.asyncAfter(deadline: .now() + 0.4) {
                ServiceActor.assumeIsolated {
                    ServiceReadLane.gate.signal()
                    self.observeActiveAccess(for: self.currentConsole)
                }
            }
        }""")
        inject('access.claims', """
        if request == nil && ServiceReadLane.gate.wait(timeout: .now()) == .success {
            ServiceReadLane.mark("claim")
            return .observed([42])
        }""")
    if case == 'desktop-stall':
        inject('desktop.applied', """
        if value.keepAwakeApplied && wasPaused {
            ServiceReadLane.mark("desktop-start")
            Thread.sleep(forTimeInterval: 6.3)
            ServiceReadLane.mark("desktop-end")
        }""")
        inject('watchdog.accepted', 'if frame.request > 0 { ServiceReadLane.mark("accepted") }')
    if case == 'observation-stall':
        # Block the owner's filesystem observation beyond one entire proof.
        # Each independent Recovery check also crosses its warning threshold.
        inject('reader.acquire', '            if self.name == "owner-read" { Thread.sleep(forTimeInterval: 6.8) }\n'
               '            if self.name == "recovery-identity" { Thread.sleep(forTimeInterval: 2.1) }')
    if case == 'renewal-latency':
        # A slow local check accelerates the next cycle. Then hold the actual
        # submission, independently of the two concurrent identity checks.
        inject('engine.renewing', 'if health.diagnostics.count == 1 { Thread.sleep(forTimeInterval: 1.1) }')
        inject('reader.fields', '    private var faultReads = 0')
        inject('reader.admitted', '        faultReads += 1\n        let cycle = faultReads')
        inject('reader.acquire', '            if self.name == "engine-identity" && cycle == 1 { Thread.sleep(forTimeInterval: 0.45) }\n'
               '            if self.name == "engine-identity" && cycle == 2 { Thread.sleep(forTimeInterval: 1.1) }\n'
               '            if self.name == "recovery-identity" && cycle == 2 { Thread.sleep(forTimeInterval: 2.1) }')
    if case == 'recovery-lock-stall':
        inject('recovery.transaction', '            if permission.live != nil && power.readSleepDisabled() == true {\n'
               '                logger.notice("Runtime test stalled while holding the transaction lock.")\n'
               '                Thread.sleep(forTimeInterval: 12)\n'
               '            }')
    if case == 'before-restore':
        inject('engine.restoring', 'if duty.guardian != nil { ' + kill + ' }')
    if case == 'after-switch-return':
        # This file is linked into all workers. Pause only Engine, after its return receipt
        # is durable and before the separate sleep request, with the transaction lock held.
        inject('store.receipt', '            if fact == .returned, CommandLine.arguments.count == 1,\n'
               '                Bundle.main.executableURL?.lastPathComponent == "LidKeepEngine" { _ = raise(SIGSTOP) }')
    if case == 'after-restore':
        inject('engine.restored', 'if duty.guardian != nil { ' + kill + ' }')
    if case == 'watchdog-pipe-close':
        inject('engine.restored', '            if duty.guardian != nil {\n                state = .idle()\n                return\n            }')
    if case == 'watchdog-readiness':
        inject('watchdog.fields', '    private static var readinessProbeAttempt = 0')
        inject('watchdog.spawn', '            Self.readinessProbeAttempt += 1\n'
               '            var environment = ProcessInfo.processInfo.environment\n'
               '            environment["LIDKEEP_DEBUG_READINESS_PROBE"] = String(Self.readinessProbeAttempt)\n'
               '            task.environment = environment')
        inject('watchdog.decoded', '            if ProcessInfo.processInfo.environment["LIDKEEP_DEBUG_READINESS_PROBE"] == "6" {\n'
               '                Thread.sleep(forTimeInterval: 2.3)\n'
               '            }')
        # Hold the real activation lock until the retry has its own reservation.
        # A fixed sleep leaves only a scheduler-dependent window to observe the
        # old child. Bound the fixture in case the test driver disappears.
        inject('watchdog.binding', '            switch ProcessInfo.processInfo.environment["LIDKEEP_DEBUG_READINESS_PROBE"] {\n'
               '            case "1": Thread.sleep(forTimeInterval: 0.75)\n'
               '            case "2": exit(1)\n'
               '            case "4":\n'
               '                let stop = bindBy + Configuration.engineRequestTimeout\n'
               '                while getppid() == parent && ContinuousTime.now() < stop {\n'
               '                    if case .reserved(let retry) = store.evidence(), retry.duty != duty { break }\n'
               '                    Thread.sleep(forTimeInterval: 0.01)\n'
               '                }\n'
               '            default: break\n'
               '            }')
    try:
        for path, data in changed.items():
            if data != originals[path]: path.write_bytes(data)
        yield {p.relative_to(source).as_posix(): hashlib.sha256(v).hexdigest()
               for p, v in changed.items() if v != originals[p]}
    finally:
        conflicts = []
        for path in changed:
            data = originals[path]
            if path.read_bytes() != changed[path]:
                conflicts.append(str(path))
            else:
                path.write_bytes(data)
        if conflicts: raise RuntimeError('Source changed concurrently; preserved edits in ' + ', '.join(conflicts))


def watchdog_readiness(client, base, apps, engine, executable):
    attempts = []
    writes = base['monitoring']['ownershipWrites']
    delayed_watchdog = None
    for name, expected_start in READINESS_STEPS:
        if name == 'deadline':
            stalled_at = time.monotonic()
        result = json_probe(client, 'readiness')
        attempt = {'name': name, **result, 'journal_writes': result['journal_writes'] - writes}
        if name == 'retry-after-deadline':
            # Completing before the fixture's escape timeout proves the retry
            # made progress while the old watchdog was waiting for it.
            attempt['handoff_seconds'] = time.monotonic() - stalled_at
        if not valid_readiness(attempt, expected_start):
            raise RuntimeError(f'Unexpected watchdog readiness outcome ({name}): {attempt}')
        if job_pid('engine') != engine or gui_pids() != apps:
            raise RuntimeError('Watchdog startup replaced the writer or GUI')
        if name == 'deadline':
            remaining = set(bundle.owned_pids(executable)) - {engine}
            if len(remaining) != 1:
                raise RuntimeError(f'Expected one timed-out watchdog before retry, found {len(remaining)}')
            delayed_watchdog, = remaining
        writes = result['journal_writes']
        attempts.append(attempt)
    if delayed_watchdog in bundle.owned_pids(executable):
        raise RuntimeError('The old watchdog retained its lock after the retry')
    return {'attempts': attempts, 'engine_survived': True, 'app_survived': True}


def report_fault(case, result, manifest, injected):
    details = {'passed': True, **result, 'injected_sources': injected,
               'instrumented_binary_sha256': manifest['binary_sha256'], 'configuration': 'debug'}
    if not complete_case(case, details): raise RuntimeError(f'Incomplete fault observations ({case}): {result}')
    print(json.dumps({'case': case, **details}, ensure_ascii=False), flush=True)
    return details


def compile_faults():
    """Check every temporary variant without launching a product or issuing a runtime receipt."""
    with tempfile.TemporaryDirectory(prefix='LidKeep-fault-build-') as directory:
        source = Path(directory) / 'LidKeep'
        copy_fault_sources(source)
        for case in FAULT_CASES:
            with fault_variant(case, source) as injected:
                if not injected: raise RuntimeError('No source changed for ' + case)
                subprocess.run(['xcrun', 'swift', 'build', '-c', 'debug'], cwd=source, check=True)
            print('COMPILED: ' + case, flush=True)


def stop_event(text, generation):
    prefix = 'lease-end generation=' + generation + ' '
    for line in text.splitlines():
        if prefix not in line: continue
        fields = dict(re.findall(r'(\w+)=([^ ]+)', line.partition(prefix)[2]))
        if fields.get('source') == 'watchdog':
            return {'source': 'watchdog', 'decision': float(fields['at']),
                    'renew_before': float(fields['renewBefore']), 'restore_by': float(fields['restoreBy'])}
        if fields.get('source') == 'engine' and fields.get('cause') == 'recoveryLost':
            return {'source': 'engine', 'decision': float(fields['at'])}
    return None


def watchdog_event(text, generation):
    prefix = 'Watchdog disarmed generation=' + generation + ' '
    for line in text.splitlines():
        if prefix not in line: continue
        fields = dict(re.findall(r'(\w+)=([^ ]+)', line.partition(prefix)[2]))
        return {'count': int(fields['count']), 'minimum': float(fields['minimum']),
                'delivery': float(fields['longestDelivery'])}
    return None


def read_session_event(generation, kind='lease-end', parse=stop_event):
    if not re.fullmatch(r'[0-9A-Fa-f-]{36}', generation): raise RuntimeError('Invalid session generation')
    predicate = f'subsystem == "{bundle.APP_ID}" AND eventMessage CONTAINS "{kind} generation={generation} "'
    for _ in range(3):
        output = run(['/usr/bin/log', 'show', '--last', '2m', '--style', 'compact', '--predicate', predicate],
                     text=True, capture_output=True, timeout=15).stdout
        event = parse(output, generation)
        if event: return event
        time.sleep(.3)
    raise RuntimeError(f'Missing {kind} for {generation}')


def timed_events(began, duration, gui, pids):
    predicate = f'subsystem == "{bundle.APP_ID}" AND category == "runtime-proof"'
    output = run(['/usr/bin/log', 'show', '--last', '2m', '--style', 'ndjson', '--predicate', predicate],
                 text=True, capture_output=True, timeout=15).stdout
    events = {}
    for line in output.splitlines():
        record = json.loads(line)
        match = re.fullmatch(r'fault event=([\w-]+) at=([\d.]+)', record.get('eventMessage', ''))
        if not match: continue
        event, at = match[1], float(match[2]) - began
        if not -.5 < at < duration: continue
        if event == 'accepted':
            if not record['processImagePath'].endswith('/LidKeepEngine'): continue
        else:
            worker = 'engine' if event.startswith(('engine-', 'pressure-')) else 'recovery'
            if record['processID'] != (gui if event.startswith('desktop') else pids[worker]): continue
        events.setdefault(event, []).append(round(at, 6))
    return events


def fault_case(case, client, work, identity, source):
    process = None
    with fault_variant(case, source) as injected:
        build('debug', work/(case+'.log'), identity, source=source)
        base = ready(client, bundle.launch(background=True))
        check_desktop()
        if not settled_idle(base) or json_probe(client, 'power')['sleepDisabled'] is not False:
            raise RuntimeError('Runtime validation requires a paused session')
        apps = gui_pids()
        if len(apps) != 1: raise RuntimeError('Expected one exact GUI process')
        pids = {role: job_pid(role) for role in ('engine', 'recovery')}
        manifest = read_receipt(ROOT/'dist/current-build.json')
        executable = (bundle.INSTALLED_APP if manifest['installer_managed'] else bundle.APP) / 'Contents/MacOS/LidKeepEngine'
        if case == 'watchdog-readiness':
            result = watchdog_readiness(client, base, apps, pids['engine'], executable)
            return report_fault(case, result, manifest, injected)
        if case in TIMED_FAULTS or case in {'edit-before-commit', 'observation-stall', 'renewal-latency', 'power-stall', 'power-expiry',
                    'control-stall', 'power-veto', 'power-queue-expiry', 'opening-spike', 'watchdog-delivery'}:
            result = json_probe(client, case)
            if case in TIMED_FAULTS:
                result['events'] = timed_events(result['began'], result['seconds_from_request'], apps[0], pids)
            if case in WATCHDOG_RECEIPTS:
                result['watchdog'] = read_session_event(result['generation'], 'Watchdog disarmed', watchdog_event)
            if (gui_pids() != apps or any(job_pid(role) != pid for role, pid in pids.items())
                    or json_probe(client, 'power')['sleepDisabled'] is not False):
                raise RuntimeError('Unexpected process or power change after ' + case)
            return report_fault(case, {**result, 'app_survived': True}, manifest, injected)
        if case in ACTIVATION_CASES:
            attempts = {}
            for mode in ACTIVATION_CASES[case]:
                result = json_probe(client, mode)
                if (not valid_activation(case, mode, result)
                        or job_pid('engine') != pids['engine'] or gui_pids() != apps):
                    raise RuntimeError(f'Unexpected activation cancellation ({mode}): {result}')
                attempts[mode] = result
            return report_fault(case, {'attempts': attempts, 'app_survived': True}, manifest, injected)
        pipe_close = case == 'watchdog-pipe-close'
        pause_fault = case in {'before-restore', 'after-switch-return', 'after-restore'} or pipe_close
        selector = selectors.DefaultSelector()
        try:
            mode = 'pause-fault' if pause_fault else 'hold'
            began = time.monotonic()
            process = subprocess.Popen([str(client), '--probe', mode], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            selector.register(process.stdout, selectors.EVENT_READ)
            buffer = b''
            flag = None
            accepted = None
            timing = {}
            generation = None
            pause_acknowledged = False
            observed = {'engineStopped': False, 'recoveryStopped': False, 'engineExited': False}
            samples = []
            recovered = None
            while time.monotonic() - began < 14:
                for key, _ in selector.select(.05):
                    chunk = os.read(key.fd, 65536)
                    if not chunk: continue
                    buffer += chunk
                    while b'\n' in buffer:
                        line, buffer = buffer.split(b'\n', 1)
                        message = json.loads(line)
                        if 'ok' in message:
                            accepted = message['ok']
                            if accepted:
                                snapshot = message['snapshot']
                                flag = snapshot['power']['sleepDisabled']
                                if case in DEADLINE_CASES:
                                    generation = snapshot['sessionGeneration']
                                    timing['requested'] = message['requested']
                                    timing['proof'] = snapshot['observedAt'] - snapshot['recoveryHeartbeatAge']
                        if 'pause_acknowledged' in message: pause_acknowledged = message['pause_acknowledged']
                        if 'power' in message:
                            flag = message['power']
                            if case in DEADLINE_CASES and type(flag) is bool:
                                timing.setdefault('on' if flag else 'off', message['at'])
                if gui_pids() != apps: raise RuntimeError('GUI exited during helper failure')
                states = {role: state(pid) for role, pid in pids.items()}
                observed['engineStopped'] |= 'T' in states['engine']
                observed['recoveryStopped'] |= 'T' in states['recovery']
                observed['engineExited'] |= not states['engine'] or states['engine'].startswith('Z')
                if case == 'after-switch-return' and 'T' in states['engine'] and not observed.get('returnedWhileStopped'):
                    # Do not reuse the previous flag sample or wait for the blocked pause RPC.
                    off = json_probe(client, 'power')['sleepDisabled'] is False
                    observed['returnedWhileStopped'] = off and 'T' in state(pids['engine'])
                if case == 'after-switch-return' and observed['engineExited'] and flag is False:
                    current = ready(client, apps[0])
                    observed['idleReplacement'] = (
                        settled_idle(current) and current['power']['sleepDisabled'] is False
                        and current['monitoring']['instance'] != base['monitoring']['instance']
                        and job_pid('engine') != pids['engine'])
                if pipe_close and observed['engineExited']:
                    raise RuntimeError('The watchdog fenced the writer after its activation was closed')
                if pipe_close:
                    observed['watchdogRetired'] = pause_acknowledged and bundle.owned_pids(executable) == [pids['engine']]
                samples.append({'seconds': round(time.monotonic()-began, 3), 'flag': flag, 'states': states})
                if saw_fault(case, observed) and flag is False:
                    recovered = samples[-1]['seconds']; break
                time.sleep(.05)
            if recovered is None: raise RuntimeError('Fault did not converge: ' + json.dumps(samples[-5:]))
            for _ in range(4):
                time.sleep(.2)
                if json_probe(client, 'power')['sleepDisabled'] is not False or gui_pids() != apps:
                    raise RuntimeError('Recovered session resurrected or GUI exited')
            if pipe_close and job_pid('engine') != pids['engine']:
                raise RuntimeError('The writer did not survive watchdog retirement')
            result = {'seconds_from_request': recovered, 'start_acknowledged': accepted,
                      'observed': observed, 'app_survived': True, 'sleep_restored': True}
            if case in DEADLINE_CASES and generation:
                result['timing'] = {**timing, **read_session_event(generation)}
            if pipe_close: result['engine_survived'] = True
            return report_fault(case, result, manifest, injected)
        finally:
            selector.close()
            if process is not None and process.poll() is None:
                process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired: process.kill(); process.wait()


def process_sample(client, pids):
    native = json_probe(client, 'metrics', *map(str, pids))['processes']
    for item in native:
        output = subprocess.check_output(['/bin/ps', '-o', 'rss=,time=', '-p', str(item['pid'])], text=True).strip()
        rss, cpu = output.split()
        chunks = list(map(float, cpu.split(':')))
        item['rss_bytes'] = int(rss) * 1024
        item['ps_cpu_seconds'] = sum(part * 60**i for i, part in enumerate(reversed(chunks)))
    return native


def normal_run(client, seconds):
    app = subprocess.Popen([str(bundle.runtime_executable()), '--background'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    owner = None
    try:
        ready(client, app.pid)
        pids = [app.pid, job_pid('engine'), job_pid('recovery')]
        before = process_sample(client, pids)
        begin = time.monotonic()
        time.sleep(seconds)
        duration = time.monotonic()-begin
        after = process_sample(client, pids)
        check_desktop()
        flow = json_probe(client, 'flow')
        latency = {name: {'samples': len(values), 'p50_ms': statistics.median(values),
                          'p95_ms': sorted(values)[int((len(values)-1)*.95)]}
                   for name, values in flow['latency_ms'].items()}
        check_desktop()
        cycles = json_probe(client, 'cycles')
        check_desktop()
        owner = subprocess.Popen([str(client), '--probe', 'hold'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        active = json.loads(owner.stdout.readline())
        if active.get('ok') is not True or active['snapshot']['power']['sleepDisabled'] is not True:
            raise RuntimeError('Normal quit did not start from an acknowledged active session: ' + json.dumps(active))
        app.send_signal(signal.SIGTERM)
        code = app.wait(timeout=45)
        if owner.poll() is not None: raise RuntimeError('The auxiliary client exited before the GUI quit was verified')
        if code != 0: raise RuntimeError('Normal GUI quit failed: ' + str(code))
        if json_probe(client, 'power')['sleepDisabled'] is not False: raise RuntimeError('Normal quit left sleep disabled')
        if owner.poll() is not None: raise RuntimeError('The auxiliary client exited before final lifecycle verification')
        rejected = subprocess.Popen([str(client), '--probe', 'hold'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            answer = json.loads(rejected.stdout.readline())
            if answer.get('ok') is not False:
                raise RuntimeError('A client started keep-awake after the GUI exited')
        finally:
            rejected.terminate(); rejected.wait(timeout=3)
            rejected.stdout.close(); rejected.stderr.close()
        owner.terminate(); owner.wait(timeout=3)
        until = time.monotonic()+35
        while any(re.search(r'^\s+pid = [1-9][0-9]*$', bundle.service_job(bundle.APP_ID, role).stdout, re.M)
                  for role in ('engine', 'recovery')):
            if time.monotonic() >= until: raise RuntimeError('A helper survived normal quit')
            time.sleep(.1)
        if json_probe(client, 'power')['sleepDisabled'] is not False: raise RuntimeError('Sleep changed during retirement')
        cpu = 100 * sum(b['ps_cpu_seconds']-a['ps_cpu_seconds'] for a,b in zip(before, after)) / duration
        return {'passed': True, 'quit_from_active': True, 'auxiliary_client_alive': True,
                'quit_exit_code': code, 'service_processes_stopped': True,
                'registrations_preserved': bool(bundle.installer_services()), 'start_without_gui_rejected': True,
                'rapid_start_pause_cycles': cycles['cycles'], 'stale_rejections': cycles['stale_rejections'],
                'flow': {'instance_unchanged': True, 'journal_writes': flow['opened']['monitoring']['ownershipWrites'],
                         'edits': sum(data['samples'] for data in latency.values()), 'latency': latency, 'on_ac': flow['opened']['power']['onAC'],
                         'battery_edit_allows_battery': flow['battery_edit_allows_battery'],
                         'battery_edit_stop_percent': flow['battery_edit_stop_percent']},
                'idle': {'seconds': duration, 'cpu_percent_one_core': cpu, 'rss_bytes': sum(x['rss_bytes'] for x in after),
                         'before': before, 'after': after,
                         'note': 'Root rusage may be denied; unavailable wakeups are not reported as zero.'}}
    finally:
        if app.poll() is None: app.terminate(); app.wait(timeout=45)
        if owner is not None:
            if owner.poll() is None: owner.terminate(); owner.wait(timeout=3)
            owner.stdout.close(); owner.stderr.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--compile-faults', action='store_true', help='only compile temporary Debug variants, without installation or power changes')
    mode.add_argument('--faults', action='store_true', help='run the temporary Debug fault matrix')
    mode.add_argument('--release', action='store_true', help='run all missing checks for a release')
    mode.add_argument('--read-only', action='store_true', help='stress idle status readers without starting a power session')
    parser.add_argument('--idle-seconds', type=float, default=30)
    args = parser.parse_args()
    if args.compile_faults:
        compile_faults()
        return
    if args.read_only:
        verify_idle_readers()
        return
    if not 5 <= args.idle_seconds <= 120: parser.error('idle duration must be between 5 and 120 seconds')
    check_desktop()
    before = runtime_inputs()
    safety = safety_inputs()
    environment = runtime_environment()
    choices = preferences()
    path = ROOT/'dist'/RUNTIME_RECEIPT
    try: old = read_receipt(path)
    except ValueError: old = {}
    old_faults = validated_faults(old, safety, environment)
    receipt = {'status': 'running', 'inputs': before, 'environment': environment,
               'faults': old_faults or {}}
    write_receipt(path, receipt)
    identity = bundle.signing_identity('release')
    restored = False
    choices_restored = False
    with tempfile.TemporaryDirectory(prefix='LidKeep-runtime-') as directory:
        work = Path(directory)
        try:
            run(['xcrun', 'swift', 'build', '--product', 'LidKeepValidation'], stdout=subprocess.DEVNULL)
            products = run(['xcrun', 'swift', 'build', '--show-bin-path'], capture_output=True, text=True).stdout.strip()
            client = work/'client'
            shutil.copy2(Path(products)/'LidKeepValidation', client)
            run(['/usr/bin/codesign', '--force', '--timestamp=none', '--options', 'runtime', '--sign', identity,
                 '--identifier', bundle.APP_ID, client], stdout=subprocess.DEVNULL)
            current_team = subprocess.check_output(['/usr/bin/codesign', '-dv', '--verbose=4', bundle.APP], stderr=subprocess.STDOUT, text=True)
            client_team = subprocess.check_output(['/usr/bin/codesign', '-dv', '--verbose=4', client], stderr=subprocess.STDOUT, text=True)
            if re.search(r'^TeamIdentifier=(.+)$', current_team, re.M)[1] != re.search(r'^TeamIdentifier=(.+)$', client_team, re.M)[1]:
                raise RuntimeError('Runtime signer must match the current App Team')
            # Before the first replacement the running version may predate this
            # build. Confirm admission again and require exact builds thereafter.
            check_desktop()
            if json_probe(client, 'power')['sleepDisabled'] is not False:
                raise RuntimeError('Runtime validation requires a paused session')
            baseline = work/'baseline'
            build('release', work/'baseline-release.log', identity)
            restored = True
            if args.faults or (args.release and not old_faults):
                baseline.mkdir()
                run(['/usr/bin/ditto', bundle.APP, baseline/'LidKeep.app'])
                shutil.copy2(ROOT/'dist/current-build.json', baseline/'current-build.json')
                restored = False
                source = work / 'source'
                copy_fault_sources(source)
                cases = {case: fault_case(case, client, work, identity, source) for case in FAULT_CASES}
                receipt['faults'] = {'inputs': safety, 'environment': environment, 'cases': cases}
                build('release', work/'release.log', identity)
                restored = True
            receipt['normal'] = normal_run(client, args.idle_seconds)
            restore_preferences(choices)
            choices_restored = True
            ready(client, bundle.launch(background=True))
            gates = run([ROOT/'script/validate_xpc.sh', 'release'], capture_output=True, text=True)
            receipt['identity_passes'] = len(re.findall(r'^PASS:', gates.stdout, re.M))
            if receipt['identity_passes'] != 6: raise RuntimeError('The full XPC identity gate did not run')
            if runtime_inputs() != before: raise RuntimeError('Validation inputs changed during runtime acceptance')
            if runtime_environment() != environment: raise RuntimeError('Runtime environment changed during acceptance')
            if preferences() != choices: raise RuntimeError('Runtime validation changed saved user choices')
            manifest = read_receipt(ROOT/'dist/current-build.json')
            receipt['binary_sha256'] = manifest['binary_sha256']
            receipt['version'] = manifest['version']; receipt['build'] = manifest['build']
            cases = receipt['faults'].get('cases', {})
            receipt['status'] = 'passed' if all(complete_case(k, cases.get(k, {})) for k in FAULT_CASES) else 'partial'
        except BaseException as error:
            receipt['status'] = 'failed'; receipt['error'] = str(error)
            raise
        finally:
            try:
                if not restored and (work/'baseline/LidKeep.app').exists():
                    # Do not leave the fixed path holding an instrumented Debug App.
                    try:
                        if runtime_inputs() != before: raise RuntimeError('Validation inputs changed')
                        build('release', work/'restore-release.log', identity)
                    except BaseException:
                        if not (work/'baseline/LidKeep.app').exists(): raise
                        bundle.install_bundle(work/'baseline/LidKeep.app', work/'baseline/current-build.json')
                        receipt['restored_baseline'] = True
                    restored = True
                if restored:
                    if not choices_restored:
                        run([ROOT/'script/build_and_run.sh', '--stop'], stdout=subprocess.DEVNULL, timeout=90)
                        restore_preferences(choices)
                    if not gui_pids(): bundle.launch(background=True)
            except BaseException as error:
                receipt['status'] = 'failed'
                receipt['cleanup_error'] = str(error)
                raise
            finally:
                receipt['checked_at'] = datetime.now(timezone.utc).isoformat()
                write_receipt(path, receipt)
    print(json.dumps({'runtime': receipt['status'], 'normal': receipt.get('normal'),
                      'fault_cases': len(receipt.get('faults', {}).get('cases', {}))}), flush=True)


if __name__ == '__main__':
    main()
