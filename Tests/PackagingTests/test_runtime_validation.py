# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import validate_runtime as runtime


class RuntimeValidationTests(unittest.TestCase):
    def test_ready_requires_running_build_not_just_the_version_name(self):
        manifest = {'version': '1.2.3', 'build': '42'}
        ready = {'version': '1.2.3', 'buildNumber': '42', 'recoveryHealthy': True}
        self.assertTrue(runtime.bundle.matches_running_build(ready, manifest))
        for change in [{'version': '1.2.2'}, {'buildNumber': '41'}, {'buildNumber': None}, {'recoveryHealthy': False}]:
            self.assertFalse(runtime.bundle.matches_running_build({**ready, **change}, manifest))

    def test_launch_uses_the_managed_copy_and_rejects_a_replacement_pid(self):
        bundle = runtime.bundle
        for managed in (False, True):
            manifest = {'installer_managed': managed, 'version': '1', 'build': '2'}
            target = (bundle.INSTALLED_APP if managed else bundle.APP) / 'Contents/MacOS/LidKeep'
            self.assertEqual(bundle.runtime_executable(manifest), target)
            status = {'snapshot': {'version': '1', 'buildNumber': '2', 'recoveryHealthy': True}}
            with patch.object(runtime, 'read_receipt', return_value=manifest), patch.object(
                runtime, 'json_probe', return_value=status
            ), patch.object(runtime, 'gui_pids', return_value=[19]):
                self.assertEqual(runtime.ready(None, 19), status['snapshot'])
                with self.assertRaisesRegex(RuntimeError, 'GUI changed'):
                    runtime.ready(None, 21)

    def test_a_late_healthy_snapshot_cannot_complete_startup(self):
        manifest = {'version': '1', 'build': '2'}
        status = {'snapshot': {'version': '1', 'buildNumber': '2', 'recoveryHealthy': True}}
        with patch.object(runtime, 'read_receipt', return_value=manifest), patch.object(
            runtime, 'json_probe', return_value=status
        ) as query, patch.object(runtime, 'gui_pids', return_value=[7]), patch.object(
            runtime.time, 'monotonic', side_effect=[0, 20, 25, 26, 26]
        ):
            with self.assertRaisesRegex(RuntimeError, 'did not become ready'):
                runtime.ready(None, 7)
            query.assert_called_once_with(None, 'status', timeout=5)

    def testActiveValidationRequiresKnownDesktopCompatibilityAndAnIdleOpenMac(self):
        healthy = {'mode': 'paused', 'protocolVersion': 8, 'control': {'idle': {'id': 'A'}},
                    'ownsSleepSetting': False, 'canStartWithCurrentApplications': True, 'desktopAllowsControl': True,
                   'recoveryHealthy': True, 'power': {'sleepDisabled': False, 'lidClosed': False,
                                                      'onAC': True, 'batteryPercent': 80, 'thermal': 0}}
        runtime.require_open_idle_mac(healthy)
        runtime.require_open_idle_mac({**healthy, 'protocolVersion': 5, 'control': None})
        for control in (None, {}, {'transitioning': {}}, {'idle': {}}, {'idle': {'id': ''}}, {'running': {}}):
            with self.subTest(control=control), self.assertRaises(RuntimeError):
                runtime.require_open_idle_mac({**healthy, 'control': control})
        for change in ({'canStartWithCurrentApplications': False}, {'canStartWithCurrentApplications': None},
                       {'desktopAllowsControl': False}, {'mode': 'timed'}, {'ownsSleepSetting': True}, {'power': {}},
                       {'recoveryHealthy': False}):
            with self.subTest(change=change), self.assertRaises(RuntimeError):
                runtime.require_open_idle_mac({**healthy, **change})
        for change in ({'lidClosed': True}, {'sleepDisabled': True}, {'onAC': None}, {'thermal': 2},
                       {'thermal': None}, {'batteryPercent': None}, {'batteryPercent': 101}):
            with self.subTest(change=change), self.assertRaises(RuntimeError):
                runtime.require_open_idle_mac({**healthy, 'power': {**healthy['power'], **change}})

    def testRecoveryAdmissionDistinguishesMissingProofFromExplicitDenial(self):
        for health, admission, pattern in (
                ({'recoveryHealthy': False, 'recoveryHeartbeatAge': 5.000110}, {}, r'unavailable.*5\.000110'),
                ({'recoveryHealthy': False}, {'desktopAllowsControl': False}, 'unavailable'),
                ({}, {'desktopAllowsControl': True}, 'unavailable'),
                ({'recoveryHealthy': True}, {}, 'did not report'),
                ({'recoveryHealthy': True}, {'desktopAllowsControl': 1}, 'did not report'),
                ({'recoveryHealthy': True}, {'desktopAllowsControl': False}, 'denied')):
            with self.subTest(health=health, admission=admission), self.assertRaisesRegex(RuntimeError, pattern):
                runtime.require_open_idle_mac({'canStartWithCurrentApplications': True, **health, **admission})

    def testPublicationGapRequiresDropOnEngineAndReceiptFromWatchdog(self):
        events = [(4, 'bound-current', 100.01), (5, 'bound-old', 99), (5, 'accepted', 102.3),
                  (2, 'dropped', 100.2), (3, 'dropped', 100.3), (3, 'peer-published', 101.1),
                  (2, 'peer-published', 101.2), (4, 'accepted', 102.5), (4, 'accepted', 103.3),
                  (4, 'extended', 98), (4, 'extended', 99.25), (4, 'extended', 100.015), (5, 'extended', 100.4),
                  (3, 'extended', 101.2), (4, 'extended', 102.1), (3, 'accepted', 104), (4, 'accepted', 109), (2, 'renew-before', 106),
                  (4, 'renew-before', 105), (2, 'engine-verified', 104), (3, 'recovery-verified', 103)]
        records = [{'eventMessage': f'fault event={name} at={when}', 'processID': pid,
                    'processImagePath': '/bin/LidKeepEngine' if pid in (2, 4, 5) else '/bin/LidKeepRecovery'}
                   for pid, name, when in events]
        observed, child = runtime.timed_events(records, 100, 7, 1, {'engine': 2, 'recovery': 3}, 'current', 'publication-gap')
        self.assertEqual(child, 4)
        with self.assertRaisesRegex(RuntimeError, 'ambiguous watchdog'):
            runtime.timed_events(records, 100, 7, 1, {'engine': 2, 'recovery': 3}, 'missing', 'publication-gap')
        self.assertEqual(observed, {'dropped': [.2], 'peer-published': [1.1], 'accepted': [2.5, 3.3],
                                    'extended': [.015, 2.1], 'renew-before': [5], 'engine-verified': [4], 'recovery-verified': [3]})

    def testPowerMarkersMustComeFromTheInjectedProcessAndGeneration(self):
        for case, owner in [('power-expiry', 2), ('remote-power-expiry', 3)]:
            marks = [(4, 'bound-new', 100.1), (4, 'bound-new', 95), (owner, 'power-signal-new', 100.5),
                     (owner, 'power-signal-old', 100.6), (5-owner, 'power-signal-new', 100.7),
                     (owner, 'power-events-done-new', 107), (owner, 'power-signal-new', 99.99)]
            marks += [(owner, 'return-start', 105.5), (5, 'return-start', 105.6)]
            records = [dict(processID=pid, processImagePath='/bin/LidKeepEngine',
                            eventMessage=f'fault event={key} at={when}') for pid, key, when in marks]
            args = (100, 9, 1, {'engine': 2, 'recovery': 3}, 'new', case)
            observed, _ = runtime.timed_events(records, *args)
            agent = 'engine' if owner == 2 else 'recovery'
            self.assertEqual(observed, {'power-signal': [.5], 'power-events-done': [7], agent + '-return-start': [5.5]})
            with self.assertRaisesRegex(RuntimeError, 'repeated'):
                runtime.timed_events(records + [dict(records[-1], processID=4)], *args)
            with self.assertRaisesRegex(RuntimeError, 'ambiguous watchdog'):
                runtime.timed_events(records + records[:1], *args)

    def testOneProbeWindowBindsBothDecisionAndPipeClosureToTheirOwnProcess(self):
        generation = '11952E31-9E77-4494-9B7D-26C05169710E'
        lines = [(4, f'fault event=bound-{generation} at=100.1'),
                 (4, f'lease-end generation={generation} source=engine at=101 cause=recoveryLost'),
                 (2, f'lease-end generation={generation} source=engine at=106 cause=recoveryLost'),
                 (5, f'lease-end generation={generation} source=watchdog at=106 cause=pipe closed')]
        for case, sender in [('recovery-stop', 5), ('watchdog-pipe-close', 5), ('watchdog-pipe-close', 4)]:
            lines[-1] = (sender, lines[-1][1])
            result = dict(generation=generation, began=100, seconds_from_request=7, timing={}, observed={})
            with patch.object(runtime, 'run') as command:
                command.return_value.stdout = '\n'.join(json.dumps(dict(processID=pid, processImagePath='/bin/LidKeepEngine',
                    eventMessage=text)) for pid, text in lines)
                runtime.collect_trace(case, result, 1, {'engine': 2, 'recovery': 3}, 17566.4)
                command.assert_called_once()
                args = command.call_args.args[0]
                self.assertEqual(args[args.index('--start') + 1], '@17566')
                self.assertIn(generation, args[-1])
            if case == 'recovery-stop': self.assertEqual(result['timing']['decision'], 106)
            else: self.assertIs(result['pipe_closed'], sender == 4)

    def testLogTimeoutPreservesPhysicalRecoveryAndFailsTheGate(self):
        result = dict(generation='11952E31-9E77-4494-9B7D-26C05169710E', began=100, seconds_from_request=7,
                      timing=dict(requested=100, off=106), sleep_restored=True, app_survived=True)
        with patch.object(runtime, 'run', side_effect=subprocess.TimeoutExpired('log', 15)):
            runtime.collect_trace('recovery-stop', result, 1, {}, 17566.4)
        self.assertEqual(result['timing'], dict(requested=100, off=106))
        self.assertTrue(result['sleep_restored'] and result['app_survived'])
        self.assertEqual(runtime.fault_issue('recovery-stop', result), 'trace collection')

    def testMissingLogsDoNotTurnIntoAProductStopOrEraseTheProbe(self):
        result = {'generation': 'A', 'began': 12, 'seconds_from_request': 8.6, 'stop_reason': 'systemStateUnknown'}
        with patch.object(runtime, 'session_records', return_value=[]), \
                patch.object(runtime, 'timed_events', return_value=({'power-signal': [.05]}, 4)):
            runtime.collect_trace('power-expiry', result, 1, {'engine': 2}, 17566)
        self.assertEqual(result['events'], {'power-signal': [.05]})
        self.assertEqual(result['stop_reason'], 'systemStateUnknown')
        self.assertEqual(runtime.fault_issue('power-expiry', result), 'trace collection')
        self.assertNotIn('decision', result)

    def testFailureBeforeAnActiveGenerationRetainsItsOwnCause(self):
        result = {'activation_error': 'unconfirmed', 'reply_seconds': .273, 'start_acknowledged': False}
        with patch.object(runtime, 'timed_events') as events, patch('builtins.print'):
            runtime.collect_trace('power-expiry', result, 1, {}, 17566)
            events.assert_not_called()
            report = runtime.report_fault('power-expiry', result, {'binary_sha256': {}}, ['Engine.swift'])
        self.assertEqual(report['failed_check'], 'activation before observation')
        self.assertFalse(report['passed'])
        self.assertEqual(report['reply_seconds'], .273)
        self.assertEqual(report['activation_error'], 'unconfirmed')
        self.assertNotIn('generation', report)
        self.assertNotIn('sleep_restored', report)

    def testAnAbortedProbeIsRecordedWithoutPermittingAFollowingCase(self):
        cases = {}
        with patch.object(runtime, 'fault_case', side_effect=RuntimeError('probe exited')):
            with self.assertRaisesRegex(RuntimeError, 'probe exited'):
                runtime.record_fault(cases, 'power-stall', None, None, None, None)
        report = cases['power-stall']
        self.assertFalse(report['passed'])
        self.assertIn('probe exited', report['runner_error'])
        self.assertEqual(runtime.fault_issue('power-stall', report), 'incomplete run')

    def testFailedReportRetainsStructuredEvidence(self):
        with patch('builtins.print'):
            report = runtime.report_fault('power-expiry', {'events': {'power-signal': [.25]}},
                                          {'binary_sha256': {}}, ['worker.swift'])
        self.assertFalse(report['passed'])
        self.assertEqual(report['events']['power-signal'], [.25])

    def testStopDecisionMustComeFromTheExactSessionAndSource(self):
        log = ('time lease-end generation=aa source=engine at=60 cause=recoveryLost\n'
               'time lease-end generation=a source=engine at=61 cause=clientLost\n'
               'time lease-end generation=a source=watchdog at=62.255 renewBefore=62 restoreBy=62.25 cause=timeout')
        self.assertIsNone(runtime.stop_event(log, 'a', source='engine'))
        self.assertIsNone(runtime.stop_event(log, 'aa', source='watchdog'))

    def testTransactionStallRequiresTheWatchdogEvenWhenEngineDetectsExpiryFirst(self):
        engine = 'time lease-end generation=a source=engine at=62 cause=recoveryLost'
        watchdog = 'time lease-end generation=a source=watchdog at=62.255 renewBefore=62 restoreBy=62.25 cause=timeout'
        for log in (engine + '\n' + watchdog, watchdog + '\n' + engine):
            self.assertEqual(runtime.stop_event(log, 'a', source=runtime.DEADLINE_CASES['recovery-lock-stall']),
                             dict(source='watchdog', decision=62.255, renew_before=62, restore_by=62.25))
            self.assertEqual(runtime.stop_event(log, 'a', source=runtime.DEADLINE_CASES['recovery-stop']),
                             dict(source='engine', decision=62))

    def testWatchdogReceiptsAreScopedToTheDisarmedGeneration(self):
        log = 'time Watchdog disarmed generation=aa count=3 minimum=0.76 longestDelivery=0.004'
        self.assertIsNone(runtime.watchdog_event(log, 'a'))
        self.assertEqual(runtime.watchdog_event(log, 'aa'), dict(count=3, minimum=.76, delivery=.004))

    def testEveryFaultHasAnExactTemporaryAnchorAndRestoresOnFailure(self):
        originals = {p.relative_to(runtime.ROOT): p.read_bytes()
                     for p in (runtime.ROOT / 'Sources').rglob('*.swift') if b'// fault-point:' in p.read_bytes()}
        with tempfile.TemporaryDirectory(prefix='LidKeep-fault-anchor-') as directory:
            root = Path(directory)
            for name, data in originals.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            for case in runtime.FAULT_CASES:
                with self.subTest(case=case):
                    with self.assertRaisesRegex(RuntimeError, 'simulated build failure'):
                        with runtime.fault_variant(case, root) as injected:
                            self.assertTrue(injected)
                            for name in injected:
                                text = (root / name).read_text()
                                self.assertIn('#if DEBUG\n' + runtime.MARKER + '\n', text)
                            raise RuntimeError('simulated build failure')
                    self.assertEqual(originals, {name: (root / name).read_bytes() for name in originals})

    def testFaultSitesSurviveRefactoringButRejectAmbiguityAndOmission(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            file = root / 'Sources/Moved.swift'
            file.parent.mkdir()
            point = '// fault-point: engine.claimed\n'
            original = 'runNewTransaction()\n' + point + 'return\n'
            file.write_text(original)
            with runtime.fault_variant('after-journal', root):
                self.assertIn('raise(SIGKILL)', file.read_text())
            self.assertEqual(file.read_text(), original)
            for bad in (point * 2, point.replace('claimed', 'claimed-other')):
                file.write_text(bad)
                with self.assertRaisesRegex(RuntimeError, 'fault point'):
                    with runtime.fault_variant('after-journal', root):
                        self.fail('ambiguous injection was accepted')
                self.assertEqual(file.read_text(), bad)

    def testConcurrentEditDoesNotSkipOtherFaultCleanup(self):
        paths = ('Sources/LidKeepSystem/Session/EngineController.swift',
                 'Sources/LidKeepRecovery/RecoveryHealthSession.swift',
                 'Sources/LidKeepSystem/Session/SessionGuardian.swift',
                 'Sources/LidKeepSystem/Services/ServiceReadLane.swift')
        with tempfile.TemporaryDirectory(prefix='LidKeep-fault-conflict-') as directory:
            root = Path(directory)
            for name in paths:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes((runtime.ROOT / name).read_bytes())
            health = root / paths[1]
            original_health = health.read_bytes()
            with self.assertRaisesRegex(RuntimeError, 'Source changed concurrently'):
                with runtime.fault_variant('both-stop', root):
                    engine = root / paths[0]
                    edited = engine.read_text() + '\n// concurrent user edit\n'
                    engine.write_text(edited)
            self.assertEqual(engine.read_text(), edited)
            self.assertEqual(health.read_bytes(), original_health)
