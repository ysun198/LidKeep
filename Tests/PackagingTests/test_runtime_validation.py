# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import validate_runtime as runtime


class RuntimeValidationTests(unittest.TestCase):
    def test_ready_requires_running_build_not_just_the_version_name(self):
        manifest = {'version': '1.2.3', 'build': '42'}
        ready = {'version': '1.2.3', 'buildNumber': '42', 'recoveryHealthy': True}
        self.assertTrue(runtime.bundle.matches_running_build(ready, manifest))
        for change in [{'version': '1.2.2'}, {'buildNumber': '41'}, {'buildNumber': None}, {'recoveryHealthy': False}]:
            self.assertFalse(runtime.bundle.matches_running_build({**ready, **change}, manifest))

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

    def testEveryFaultHasAnExactTemporaryAnchorAndRestoresOnFailure(self):
        paths = ('Sources/LidKeepSystem/Session/EngineController.swift',
                 'Sources/LidKeepRecovery/RecoveryHealthSession.swift',
                 'Sources/LidKeepSystem/Power/PowerSnapshotCache.swift',
                 'Sources/LidKeepSystem/Session/RecoveryController.swift',
                 'Sources/LidKeepSystem/Session/RootStore.swift',
                 'Sources/LidKeepSystem/Session/SessionGuardian.swift',
                 'Sources/LidKeepSystem/Services/ServiceReadLane.swift',
                 'Sources/LidKeepSystem/Power/GlobalSleepSetting.swift')
        originals = {name: (runtime.ROOT / name).read_bytes() for name in paths}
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
                                self.assertIn(runtime.MARKER, (root / name).read_text())
                            raise RuntimeError('simulated build failure')
                    self.assertEqual(originals, {name: (root / name).read_bytes() for name in paths})

    def testConcurrentEditDoesNotSkipOtherFaultCleanup(self):
        paths = ('Sources/LidKeepSystem/Session/EngineController.swift',
                 'Sources/LidKeepRecovery/RecoveryHealthSession.swift',
                 'Sources/LidKeepSystem/Power/PowerSnapshotCache.swift',
                 'Sources/LidKeepSystem/Session/RecoveryController.swift',
                 'Sources/LidKeepSystem/Session/RootStore.swift',
                 'Sources/LidKeepSystem/Session/SessionGuardian.swift',
                 'Sources/LidKeepSystem/Services/ServiceReadLane.swift',
                 'Sources/LidKeepSystem/Power/GlobalSleepSetting.swift')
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
