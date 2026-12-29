# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

from pathlib import Path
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
        healthy = {'mode': 'paused', 'protocolVersion': 6, 'control': {'idle': {'id': 'A'}},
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

    def testStopDecisionMustComeFromTheExactSession(self):
        log = ('time lease-end generation=b source=engine at=60 cause=recoveryLost\n'
               'time lease-end generation=a source=engine at=61 cause=clientLost\n'
               'time lease-end generation=a source=watchdog at=62.255 renewBefore=62 restoreBy=62.25 cause=timeout')
        self.assertIsNone(runtime.stop_event(log, 'c'))
        self.assertEqual(runtime.stop_event(log, 'b'), {'source': 'engine', 'decision': 60})
        self.assertEqual(runtime.stop_event(log, 'a'), {'source': 'watchdog', 'decision': 62.255,
                                                       'renew_before': 62, 'restore_by': 62.25})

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
                 'Sources/LidKeepRecovery/RecoveryHealthSession.swift')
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
