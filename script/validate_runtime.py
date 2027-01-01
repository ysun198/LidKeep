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
import math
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
from validation import (ROOT, FAULT_CASES, DEADLINE_CASES, DEADLINE_SIGNALS, ACTIVATION_CASES, valid_activation, RUNTIME_RECEIPT, runtime_inputs, safety_inputs,
                        read_receipt, write_receipt, runtime_environment, complete_case, fault_issue, saw_fault,
                        READINESS_STEPS, valid_readiness, validated_faults, TIMED_FAULTS, POWER_HOLD,
                        IDENTITY_HOLD, RETURN_HOLD, WATCHDOG_RECEIPTS, STOP_REASONS)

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
        # Wait for the build itself. A wall-clock timeout on the wrapper
        # can orphan a compiler that still owns the shared build directory.
        run(args, stdout=stream, stderr=subprocess.STDOUT, env=env)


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


def inject_power_fault(case, inject):
    """One real notification queue, one generation, one job on each selected reader."""
    inject('reader.imports', 'import notify')
    remote = case == 'remote-power-expiry'
    queued = 1.2 if case == 'power-queue-expiry' else 0
    delay = POWER_HOLD[case]
    # A native notification already in flight must not be mistaken for the injected one.
    inject('telemetry.fields', """
    private var faultSignal: TimeInterval?
    package func injectSignal(_ generation: String, deliver: @escaping @ServiceActor @Sendable (PowerChangeObserver.Change) -> Void) {
        let at = ContinuousTime.now()
        guard observationDeadline == .infinity, !events.busy, !confirmation.busy, signals.receive(at: at) else { return }
        ServiceReadLane.mark("power-signal-" + generation, at: at)
        ServiceActor.queue.asyncAfter(deadline: .now() + """ + str(queued) + """) { [self] in
            ServiceActor.assumeIsolated {
                guard let change = self.signals.take() else { return }
                if change.first == at, !self.events.busy, !self.confirmation.busy, self.pending == nil {
                    self.faultSignal = at
                    self.events.delayedGeneration = generation
                    """ + ("" if case == 'power-stall' else "self.confirmation.delayedGeneration = generation") + """
                    ServiceReadLane.mark("power-delivered-" + generation)
                }
                deliver(change)
            }
        }
    }""")
    if remote:
        inject('recovery.approved', """
            let generation = admission.lease.generation
            ServiceActor.queue.asyncAfter(deadline: .now() + 0.4) {
                ServiceActor.assumeIsolated {
                    guard self.controller.activeLease?.generation == generation else { return }
                    self.runtime.power.injectSignal(generation) { change in self.runtime.observePower(change) }
                }
            }""")
    else:
        inject('engine.publishing', """
            if let generation = snapshot.runningGeneration, published?.runningGeneration != generation {
                ServiceActor.queue.asyncAfter(deadline: .now() + 0.4) {
                    ServiceActor.assumeIsolated {
                        guard self.controller.activeLease?.generation == generation else { return }
                        self.power.injectSignal(generation) { change in self.synchronizePower(change) }
                    }
                }
            }""")
    inject('reader.admitted', 'let delayed = delayedGeneration; delayedGeneration = nil')
    hold = f'ServiceReadLane.hold({delay})'
    if case == 'control-stall':
        # Hold the journal inspection after the sample, not the entire event actor.
        inject('telemetry.preparing', 'let stall = faultSignal != nil && pending?.since == faultSignal')
        inject('telemetry.inspection', 'if stall { ' + hold + ' }')
        hold = ''
    inject('reader.acquire', """
            if let delayed {
                ServiceReadLane.mark(self.name + "-" + delayed)
                """ + hold + """
            }""")
    inject('reader.completed', """
            if let delayed {
                ServiceReadLane.mark(self.name + "-done-" + delayed)
                notify_post(Configuration.appID + ".validation." + delayed + "." + self.name)
            }""")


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
    if case == 'silent-power-stop':
        # Halt inside the first notification, before it can reach either peer.
        inject('recovery.approved', """
            ServiceActor.queue.asyncAfter(deadline: .now() + 0.5) {
                ServiceActor.assumeIsolated {
                    let at = ContinuousTime.now()
                    _ = self.runtime.power.signals.receive(at: at)
                    ServiceReadLane.mark("unforwarded", at: at)
                    _ = raise(SIGSTOP)
                }
            }""")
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
               '                        reply(permitsWrite ? .allowed : .waiting, instance, window.deadline, window.pending)\n'
               '                    }\n'
               '                    return\n'
               '                }')
    if case == 'deadline-before-write':
        inject('engine.before-write', 'Thread.sleep(forTimeInterval: 1.1)')
    if case == 'deadline-after-write':
        inject('setting.confirmed', 'Thread.sleep(forTimeInterval: 1.1)')
    if case in POWER_HOLD:
        inject_power_fault(case, inject)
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
               '    let generation = snapshot.sessionGeneration\n'
               '    ServiceActor.queue.asyncAfter(deadline: .now() + 0.4) {\n'
               '        ServiceActor.assumeIsolated {\n'
               '            guard let generation, self.controller.activeLease?.generation == generation else { return }\n'
               '            ServiceReadLane.mark("power-veto-" + generation)\n'
               '            self.power.deliverThermalPair()\n'
               '            ServiceReadLane.mark("power-pair-done-" + generation)\n'
               '        }\n'
               '    }\n'
               '}')
    if case == 'opening-spike':
        # receive() answers whether to enqueue, not whether the event was
        # accepted. A pending system notification can carry the same close.
        inject('engine.opening-state', 'private var injectedOpening: (generation: String, closed: TimeInterval, queued: Bool)?')
        inject('engine.opening-handled', """
        if let injected = injectedOpening, let closed = change?.closedAt,
           closed == injected.closed, injected.generation == controller.activeLease?.generation {
            ServiceReadLane.mark("power-opening-" + injected.generation, at: closed)
            ServiceReadLane.mark((injected.queued ? "power-coalesced-" : "power-direct-") + injected.generation)
            injectedOpening = nil
        }""")
        inject('engine.publishing', """
        if let generation = snapshot.runningGeneration, published?.runningGeneration != generation {
            let signals = power.signals
            let at = ContinuousTime.now()
            let first = signals.receive(at: at, closed: true)
            let second = signals.receive(at: ContinuousTime.now(), closed: false)
            if !second { injectedOpening = (generation, at, !first) }
            if first, let change = signals.take() {
                self.synchronizePower(change)
            }
        }""")
    if case in TIMED_FAULTS or case in DEADLINE_CASES or case == 'watchdog-pipe-close':
        # Only the Debug variant emits these intervals. Bound the query below
        # to this run's continuous clock window, even if a PID gets reused.
        inject('watchdog.binding', 'ServiceReadLane.mark("bound-" + permit.generation)')
        inject('reader.fields', r"""
    private var attempts = 0
    package var delayedGeneration: String?
    package nonisolated static let gate = DispatchSemaphore(value: 0)
    // A background sleep can acquire enough timer leeway to turn two
    // 2.1 s stalls into 4.5 s. Still measure the actual interval at both ends.
    package nonisolated static func hold(_ seconds: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
        timer.setEventHandler { done.signal() }
        timer.schedule(deadline: .now() + seconds)
        timer.activate()
        done.wait()
        timer.cancel()
    }
    package nonisolated static func mark(_ event: String, at: TimeInterval = ContinuousTime.now()) {
        let log = Logger(subsystem: Configuration.appID, category: "runtime-proof")
        log.notice("fault event=\(event, privacy: .public) at=\(at, privacy: .public)")
    }""")
    if STOP_REASONS.get(case) in ('systemStateUnknown', 'recoveryLost'):
        # Both services can restore at the same deadline. If Recovery wins,
        # the child may finish at restoreBy without a disarm message.
        inject('watchdog.waiting', 'defer { ServiceReadLane.mark("renew-before", at: deadlines.renewBefore) }')
    if STOP_REASONS.get(case) == 'systemStateUnknown':
        inject('engine.verified', 'ServiceReadLane.mark("engine-verified")')
        inject('recovery.verified', 'ServiceReadLane.mark("recovery-verified")')
    if case in {'local-expiry', 'remote-expiry'}:
        inject('engine.armed', 'ServiceReadLane.mark("engine-armed", at: now)')
    if case in WATCHDOG_RECEIPTS:
        inject('engine.advanced', 'ServiceReadLane.mark("engine-advanced")')
    if case in WATCHDOG_RECEIPTS | {'local-expiry', 'remote-expiry'}:
        inject('watchdog.submitted', '''
            if next.renewBefore > deadlines.renewBefore {
                ServiceReadLane.mark(request == nil ? "engine-limit" : "engine-proof", at: now)
            }''')
        inject('watchdog.accepted', '''
            ServiceReadLane.mark(frame.request > 0 ? "accepted" : "extended", at: received)
            ServiceReadLane.mark(frame.request > 0 ? "watchdog-proof" : "watchdog-limit", at: frame.submitted)''')
    if case == 'publication-gap':
        inject('engine.stream-fields', '    private var dropOne = true')
        inject('engine.evidence', 'if dropOne { dropOne = false; ServiceReadLane.mark("dropped"); return }')
    if case in {'local-expiry', 'remote-expiry', 'serial-reads'}:
        # Use the decision timestamp. XPC can deliver before the sender runs again.
        inject('recovery.published', 'ServiceReadLane.mark(update.verified == nil ? "power-only" : "peer-published", at: continuous)')

    def delay(event, seconds):
        return (f'ServiceReadLane.mark("{event}-start")\n'
                f'ServiceReadLane.hold({seconds})\n'
                f'ServiceReadLane.mark("{event}-end")')

    # Delay the first local opportunity without blocking the service actor.
    # The progress message can stall independently of the local observation.
    dispatch = {'renewal-latency': 1.1, 'parallel-proofs': 2.2, 'local-expiry': 4.3}.get(case)
    progress = {'renewal-latency': 1.5, 'opening-spike': 1.1}.get(case)
    fields = []
    if dispatch:
        fields.append('    private var postponed: Bool?')
        inject('engine.next-check', f"""
        if postponed == nil && now >= stream.evidence.nextInspection {{
            postponed = true
            ServiceReadLane.mark("engine-dispatch-start")
            queue.asyncAfter(deadline: .now() + {dispatch}) {{ [weak self] in
                ServiceActor.assumeIsolated {{
                    ServiceReadLane.mark("engine-dispatch-end")
                    self?.postponed = false
                    self?.scheduleInspection?()
                }}
            }}
        }}
        if postponed == true {{ return nil }}""")
    if progress:
        fields.append('    private nonisolated let heldProgress = Atomic(false)')
        inject('engine.progress', 'if !self.heldProgress.exchange(true, ordering: .relaxed) { '
               + delay('engine-progress', progress) + ' }')
    if fields:
        inject('engine.stream-fields', '\n'.join(fields))

    stalls = {
        'opening-spike': {'recovery-identity': (IDENTITY_HOLD,)},
        'renewal-latency': {'recovery-identity': (IDENTITY_HOLD,)},
        'parallel-proofs': {'recovery-identity': (1.8,)},
        'parallel-checks': dict.fromkeys(('recovery-identity', 'renewal-claims'), (1.8,)),
        'remote-expiry': {'recovery-identity': (4.3,)},
        'conflict-during-proof': {'recovery-identity': (3.5,)},
        'observation-stall': {'owner-read': (6.8,)},
        'serial-reads': {'recovery-identity': (IDENTITY_HOLD,) * 2},
    }.get(case)
    if stalls:
        inject('reader.admitted', 'attempts += 1; let attempt = attempts')
        reads = []
        for lane, durations in stalls.items():
            for attempt, seconds in enumerate(durations, start=1):
                event = lane if attempt == 1 else lane.replace('-identity', '-next')
                reads.append(f'if attempt == {attempt} && self.name == "{lane}" {{ {delay(event, seconds)} }}')
        inject('reader.acquire', '\n'.join(reads))
    if case == 'control-freeze':
        inject('engine.stream-fields', '    private var frozen = false')
        inject('engine.evidence', 'if !frozen { frozen = true; ' + delay('engine-freeze', 1.1) + ' }')
    if case == 'evidence-delivery':
        inject('engine.receiver-fields', '    private let delayed = Atomic(false)')
        inject('engine.receiving', 'if revoked == nil && !delayed.exchange(true, ordering: .relaxed) { '
               + delay('engine-delivery', 1.1) + ' }')
    if case == 'watchdog-delivery':
        inject('watchdog.waiting', 'var holdFirstProof = true')
        inject('watchdog.receiving', 'if frame.request > 0 && holdFirstProof { holdFirstProof = false; ' +
               delay('watchdog-delivery', .45) + ' }')
    if case == 'scheduled-conflict':
        # Force the scheduled assertion check itself to refuse while the
        # identity read remains in flight. No independent event is sent.
        inject('reader.admitted', 'attempts += 1; let initial = attempts == 1')
        inject('reader.acquire', """
            if initial && self.name == "recovery-identity" {
                ServiceReadLane.mark("recovery-identity-start")
                ServiceReadLane.gate.signal()
                ServiceReadLane.hold(3.5)
                ServiceReadLane.mark("recovery-identity-end")
            }""")
        inject('access.scheduled', """
                if request == .renewal && ServiceReadLane.gate.wait(timeout: .now() + 2) == .success {
                    ServiceReadLane.mark("claim")
                    return .observed([42])
                }""")
    if case == 'conflict-during-proof':
        inject('access.verify', """
        if request == .renewal {
            ServiceActor.queue.asyncAfter(deadline: .now() + 0.4) {
                ServiceActor.assumeIsolated {
                    ServiceReadLane.gate.signal()
                    self.observeActiveAccess(for: SystemIdentity.consoleUID())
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
            ServiceReadLane.hold(6.3)
            ServiceReadLane.mark("desktop-end")
        }""")
    if case == 'recovery-lock-stall':
        # An enabled kernel bit can precede Engine's commit. Pause a real
        # transaction after a verified heartbeat, before publishing it.
        inject('recovery.heartbeat', """
        try store.withLock {
            guard let journal = try store.switchJournal(), journal.stage == .applied,
                journal.duty.generation == incoming.generation, journal.duty.activationID == id
            else { return }
            ServiceReadLane.mark("recovery-locked")
            ServiceReadLane.hold(12)
        }""")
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
        # Omit only the byte. The real defer closes the pipe and the
        # controller must still reply to the outstanding pause request.
        inject('watchdog.disarming', '        if commands.fileHandleForWriting.fileDescriptor >= 0 { return }')
    if case == 'power-expiry':
        # Hold the transaction owner across restoreBy. Whichever service
        # submits the return first, the child must independently finish it.
        inject('setting.return-submitted', delay('return', RETURN_HOLD))
        inject('watchdog.restored', '                ServiceReadLane.mark("watchdog-restored")')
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
    details = {**result, 'injected_sources': injected,
               'instrumented_binary_sha256': manifest['binary_sha256'], 'configuration': 'debug'}
    issue = fault_issue(case, details)
    details['passed'] = issue is None
    if issue: details['failed_check'] = issue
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


def stop_event(text, generation, *, source, cause='recoveryLost'):
    prefix = 'lease-end generation=' + generation + ' '
    for line in text.splitlines():
        if prefix not in line: continue
        fields = dict(re.findall(r'(\w+)=([^ ]+)', line.partition(prefix)[2]))
        if fields.get('source') != source: continue
        if source == 'watchdog':
            return {'source': 'watchdog', 'decision': float(fields['at']),
                    'renew_before': float(fields['renewBefore']), 'restore_by': float(fields['restoreBy'])}
        if source == 'engine':
            event = {'source': 'engine', 'decision': float(fields['at'])}
            if cause is None: return {**event, 'cause': fields.get('cause')}
            if fields.get('cause') == cause: return event
    return None


def watchdog_event(text, generation):
    prefix = 'Watchdog disarmed generation=' + generation + ' '
    for line in text.splitlines():
        if prefix not in line: continue
        fields = dict(re.findall(r'(\w+)=([^ ]+)', line.partition(prefix)[2]))
        return {'count': int(fields['count']), 'minimum': float(fields['minimum']),
                'delivery': float(fields['longestDelivery'])}
    return None


def session_records(generation, started):
    """One narrow snapshot for both the injected events and the native decisions."""
    if not re.fullmatch(r'[0-9A-Fa-f-]{36}', generation or ''): raise RuntimeError('Invalid session generation')
    predicate = (f'subsystem == "{bundle.APP_ID}" AND '
                 f'(category == "runtime-proof" OR eventMessage CONTAINS "generation={generation} ")')
    output = run(['/usr/bin/log', 'show', '--start', f'@{int(started)}', '--style', 'ndjson',
                  '--predicate', predicate], text=True, capture_output=True, timeout=15).stdout
    return [json.loads(line) for line in output.splitlines() if line]


def timed_events(records, began, duration, gui, pids, generation, case):
    marks = []
    for record in records:
        match = re.fullmatch(r'fault event=([\w-]+) at=([\d.]+)', record.get('eventMessage', ''))
        if not match: continue
        offset = float(match[2]) - began
        if 0 <= offset < duration:
            marks.append((record['processID'], record['processImagePath'], match[1], offset))
    bindings = [(pid, t) for pid, path, event, t in marks if event == 'bound-' + generation
                and path.endswith('/LidKeepEngine') and pid not in pids.values()]
    if len(bindings) != 1:
        raise RuntimeError('Missing or ambiguous watchdog for ' + generation)
    watchdog, bound = bindings[0]
    services = {pid: role for role, pid in pids.items()}
    events = {}
    for pid, _, event, at in marks:
        if event.startswith('bound-'): continue
        if event in ('return-start', 'return-end'):
            if pid == watchdog: raise RuntimeError('Watchdog repeated the submitted return')
            if pid not in services: continue
            event = services[pid] + '-' + event
        if event.startswith('power-') and event != 'power-only':
            if not event.endswith('-' + generation): continue
            event = event.removesuffix('-' + generation)
            owner = pids['recovery' if case == 'remote-power-expiry' else 'engine']
        elif event in {'accepted', 'extended', 'renew-before'} or event.startswith('watchdog-'):
            if at < bound: continue
            owner = watchdog
        elif event.startswith('desktop'):
            owner = gui
        else:
            owner = pids['engine' if event.startswith(('engine-', 'owner-')) or event == 'dropped' else 'recovery']
        if pid == owner:
            events.setdefault(event, []).append(round(at, 6))
    return events, watchdog


def collect_trace(case, result, app, pids, started):
    """Keep the probe, including independent off samples, when logging fails."""
    if 'activation_error' in result: return
    try:
        generation = result['generation']
        began = result['began']
        records = session_records(generation, started)
        result['events'], watchdog = timed_events(
            records, began, result['seconds_from_request'], app, pids, generation, case)

        def messages(pid):
            return '\n'.join(r['eventMessage'] for r in records if r.get('processID') == pid)

        if case in DEADLINE_CASES:
            source = DEADLINE_CASES[case]
            decision = stop_event(messages(watchdog if source == 'watchdog' else pids['engine']), generation, source=source)
            if not decision: raise RuntimeError('Missing stop decision from ' + source)
            result['timing'].update(decision)
            if case in DEADLINE_SIGNALS:
                signals = result['events'].get(DEADLINE_SIGNALS[case], [])
                if len(signals) != 1: raise RuntimeError('Missing or ambiguous fault trigger')
                result['timing']['signal'] = began + signals[0]
        elif case == 'watchdog-pipe-close':
            prefix = f'lease-end generation={generation} source=watchdog '
            result['pipe_closed'] = any(
                line.startswith(prefix) and line.endswith('cause=pipe closed') for line in messages(watchdog).splitlines())
        elif case in WATCHDOG_RECEIPTS:
            result['watchdog'] = watchdog_event(messages(watchdog), generation)
            if not result['watchdog']: raise RuntimeError('Missing watchdog receipt')
        elif STOP_REASONS.get(case) in ('systemStateUnknown', 'recoveryLost'):
            event = stop_event(messages(pids['engine']), generation, source='engine', cause=None)
            if not event: raise RuntimeError('Missing stop decision from engine')
            result['decision'] = event['decision'] - began
            result['decision_reason'] = event['cause']
    except (KeyError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
        result['evidence_error'] = str(error)


def record_fault(cases, case, client, work, identity, source):
    """Retain the failed attempt even if the process never returned an observation."""
    try:
        cases[case] = fault_case(case, client, work, identity, source)
    except Exception as error:
        cases[case] = {'passed': False, 'failed_check': 'incomplete run',
                       'runner_error': f'{type(error).__name__}: {error}'}
        raise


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
        started = time.time()
        if case in TIMED_FAULTS or case == 'edit-before-commit':
            result = json_probe(client, case)
            if case in TIMED_FAULTS:
                collect_trace(case, result, apps[0], pids, started)
            result['app_survived'] = (gui_pids() == apps and all(job_pid(role) == pid for role, pid in pids.items()))
            result['sleep_restored'] = (result.get('sleep_restored') is True
                                        and json_probe(client, 'power')['sleepDisabled'] is False)
            return report_fault(case, result, manifest, injected)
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
            activation_error = None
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
                                if case in DEADLINE_CASES or pipe_close:
                                    generation = snapshot['sessionGeneration']
                                    timing['requested'] = message['requested']
                                    timing['proof'] = snapshot['observedAt'] - snapshot['recoveryHeartbeatAge']
                            else:
                                activation_error = message.get('error')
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
            if case in DEADLINE_CASES or pipe_close:
                result.update(generation=generation, began=timing.get('requested'), timing=timing)
                if not accepted: result['activation_error'] = activation_error or 'Missing activation acknowledgement'
                collect_trace(case, result, apps[0], pids, started)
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
                cases = {}
                receipt['faults'] = {'inputs': safety, 'environment': environment, 'cases': cases}
                for case in FAULT_CASES:
                    record_fault(cases, case, client, work, identity, source)
                    write_receipt(path, receipt)
                    if not cases[case]['passed']:
                        # A diagnostic run may collect further independent cases
                        # only after verified cleanup. Release still fails fast.
                        if not (args.faults and cases[case].get('app_survived') is True
                                and cases[case].get('sleep_restored') is True):
                            raise RuntimeError(f"{case}: {cases[case]['failed_check']}")
                        check_desktop()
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
            if args.faults and receipt['status'] != 'passed':
                failed = [k for k in FAULT_CASES if not complete_case(k, cases.get(k, {}))]
                raise RuntimeError('Fault validation failed: ' + ', '.join(failed))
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
