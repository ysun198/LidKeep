# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

import hashlib
import plistlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import validation as gate
from check_quality import reusable_checks, run_check, summarized_check

DISCOVERED = ['LidKeepCoreTests.CoreTests/testA', 'LidKeepCoreTests.CoreTests/testB',
              'LidKeepCoreTests.PolicyTests/testMatrix', 'LidKeepAppTests.AppTests/testA',
              'LidKeepAppTests.AppTests/testB']
PASSED = ''.join(f"Test Case '-[{name.replace('/', ' ')}]' passed (0.01 seconds).\n" for name in DISCOVERED)
SWIFT_RUN = PASSED + f"""Test Suite 'LidKeepCoreTests.xctest' passed
    Executed 3 tests, with 0 failures
POLICY_MATRIX cases=12441600
MANAGED_CHANNEL {gate.archive_update_channel()}
PROTOCOL_MODEL states=3 transitions=4 safety=passed
PROTOCOL_MODEL recovery_paths=2 ranking=passed
Test Suite 'LidKeepAppTests.xctest' passed
    Executed 2 tests, with 0 failures
""" + ''.join(f'PROTOCOL_MUTATION {name}: counterexample\n' for name in sorted(gate.PROTOCOL_MUTATIONS))


class ValidationTests(unittest.TestCase):
    def test_fixture_leak_rejects_an_otherwise_successful_run(self):
        leak = 'import os, pathlib; pathlib.Path(os.environ["LIDKEEP_TEST_ROOT"], "leak").touch()'
        with self.assertRaisesRegex(RuntimeError, 'left 1 test fixture'):
            run_check('format', [sys.executable, '-c', leak])

    def setUp(self):
        self.work = tempfile.TemporaryDirectory(prefix='LidKeep-receipt-test-')
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.environment = {'architecture': 'arm64', 'macos': 'test OS', 'os_build': 'test build',
                            'swift_version': 'test Swift', 'sdk_version': 'test SDK'}
        environment = patch.object(gate, 'runtime_environment', return_value=self.environment)
        environment.start()
        self.addCleanup(environment.stop)
        for folder in ('Sources/LidKeepCore', 'Tests', 'script', 'packaging', 'dist/LidKeep.app/Contents/MacOS'):
            (self.root / folder).mkdir(parents=True)
        for name in ('Package.swift', 'Package.resolved', '.swift-format', 'Sources/LidKeepCore/Core.swift',
                     'Tests/CoreTests.swift', *gate.LEGAL_FILES, gate.APP_ICON):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        binaries = {}
        for name in ('LidKeep', 'LidKeepEngine', 'LidKeepRecovery'):
            data = name.encode()
            (self.root / 'dist/LidKeep.app/Contents/MacOS' / name).write_bytes(data)
            binaries[name] = hashlib.sha256(data).hexdigest()
        self.build = {'configuration': 'release', 'binary_sha256': binaries,
                      'swift_version': 'test Swift', 'sdk_version': 'test SDK'}
        isolation = gate.ISOLATION_CASES
        outputs = {'format': '', 'debug': SWIFT_RUN, 'release': SWIFT_RUN,
                   'isolation': ''.join(f'PASS: {case}\n' for case in isolation),
                   'packaging': ''.join('SPARKLE_PROBE ' + case + '\n' for case in gate.SPARKLE_PROBES)
                   + 'Ran 10 tests in 0.05s\n\nOK\n'}
        self.quality = {'status': 'passed', 'inputs': gate.quality_inputs(self.root), 'swift_version': 'test Swift',
                        'environment': self.environment,
                        'checks': {k: summarized_check(k, v, discovered=DISCOVERED) for k, v in outputs.items()}}
        normal = {'passed': True, 'quit_from_active': True, 'auxiliary_client_alive': True,
                  'service_processes_stopped': True, 'start_without_gui_rejected': True, 'quit_exit_code': 0,
                  'rapid_start_pause_cycles': 10, 'stale_rejections': {'start': 10, 'pause': 9, 'duration': 9, 'policy': 9},
                  'flow': {'instance_unchanged': True, 'edits': 100,
                           'latency': {name: {'samples': 20} for name in gate.FLOW_STEPS}},
                  'idle': {'seconds': 5}}
        fault = {'passed': True, 'configuration': 'debug', 'app_survived': True,
                 'injected_sources': {'source.swift': 'fixture'}, 'instrumented_binary_sha256': binaries.copy()}
        self.runtime = {'status': 'passed', 'inputs': gate.runtime_inputs(self.root), 'environment': self.environment,
                        'binary_sha256': binaries, 'normal': normal, 'identity_passes': 6,
                        'faults': {'inputs': gate.safety_inputs(self.root), 'environment': self.environment,
                                   'cases': {k: fault.copy() for k in gate.FAULT_CASES}}}
        cases = self.runtime['faults']['cases']
        for name, events in gate.PROCESS_OBSERVATIONS.items():
            cases[name].update(start_acknowledged=name not in gate.PRE_ENABLE_EXITS, sleep_restored=True,
                               seconds_from_request=1, observed={event: True for event in events})
        for name in gate.DEADLINE_CASES:
            timing = dict(requested=50, proof=52, on=52.05, source='engine', decision=57.01, off=57.09)
            if gate.DEADLINE_CASES[name] == 'watchdog':
                timing.update(source='watchdog', renew_before=57, restore_by=57.25, decision=57.26, off=57.35)
            if name in gate.DEADLINE_SIGNALS: timing['signal'] = 52.45
            cases[name].update(seconds_from_request=7.5, timing=timing)
        cases['power-veto'].update(seconds_from_request=7.3, first_off=0.5,
                                   events={'power-veto': [.42], 'power-pair-done': [.46]})
        def trace(name, readings, arrivals, remaining, **extra):
            events = {'accepted': arrivals}
            for lane, start, end in readings:
                events[lane + '-start'] = [start]
                events[lane + '-end'] = [end]
            cases[name].update(seconds_from_request=6.9 if name == 'observation-stall' else 7.4,
                               renewals=len(arrivals), headroom=remaining + .01, first_off=None, events=events,
                               watchdog=dict(count=len(arrivals), minimum=remaining, delivery=.01), **extra)
        trace('observation-stall', [('owner-read', .02, 6.84)], [1.7, 3.4, 5.1, 6.7], 3.2)
        trace('control-freeze', [('engine-freeze', 1.7, 2.81)], [2.82, 3.4, 5.1], 2.1, evidence_queue=1.11)
        trace('evidence-delivery', [('engine-delivery', 1.7, 2.81)], [2.82, 3.4, 5.1], 2.1, evidence_delivery=1.11)
        peer = ('recovery-identity', 1.98, 4.11)
        trace('serial-reads', [peer, ('recovery-next', 4.12, 6.26)], [4.12, 6.27], 1.69)
        cases['serial-reads']['events'].update({'power-only': [2.5], 'extended': [2.51]})
        cases['serial-reads']['watchdog']['count'] = 3
        trace('renewal-latency', [peer, ('engine-dispatch', 1.98, 3.09), ('engine-progress', 3.10, 4.61)],
              [4.12, 6.1], 1.82, lateness=1.12, recovery_check=2.13)
        trace('opening-spike', [peer, ('engine-progress', 2, 3.11)], [4.12, 6.1], 1.82,
              lateness=.01, recovery_check=2.15)
        cases['opening-spike']['events'].update({'power-opening': [.015], 'power-direct': [.016]})
        trace('watchdog-delivery', [('watchdog-delivery', 1.8, 2.26)], [2.27, 3.4, 5.1], 2.53)
        cases['watchdog-delivery'].update(headroom=2.99)
        cases['watchdog-delivery']['watchdog']['delivery'] = .46
        for name in ('parallel-checks', 'desktop-stall', 'parallel-proofs', 'publication-gap'):
            cases[name].update(seconds_from_request=7.3, renewals=3, headroom=1.1, first_off=None,
                               watchdog=dict(count=3, minimum=1.09, delivery=.01))
        cases['parallel-checks']['events'] = {'recovery-identity-start': [2], 'recovery-identity-end': [3.81],
                                               'accepted': [3.83, 4.11, 6.1],
                                               'renewal-claims-start': [2.01], 'renewal-claims-end': [3.82]}
        cases['parallel-proofs']['events'] = {'engine-dispatch-start': [2], 'engine-dispatch-end': [4.21],
                                              'recovery-identity-start': [2.01], 'recovery-identity-end': [3.83],
                                              'accepted': [4.22, 4.31, 5.31]}
        cases['publication-gap']['events'] = {'dropped': [2.01], 'accepted': [4.1, 4.11, 6.1]}
        cases['local-expiry'].update(seconds_from_request=7.3, first_off=6.05, events={
            'engine-dispatch-start': [2], 'engine-dispatch-end': [6.31], 'peer-published': [2.01], 'extended': [2.5], 'renew-before': [5.99]})
        cases['remote-expiry'].update(seconds_from_request=7.3, first_off=6.04, events={
            'recovery-identity-start': [2], 'recovery-identity-end': [6.31], 'power-only': [2.5], 'extended': [2.51], 'renew-before': [6]})
        for name, hold in [('power-stall', 6.8), ('control-stall', 3.3), ('power-queue-expiry', 5.5),
                           ('remote-power-expiry', 5.6), ('power-expiry', 6.8)]:
            queued = name == 'power-queue-expiry'
            stop = name in gate.STOP_REASONS
            first = 1.27 if queued else .07
            events = {'power-signal': [.05], 'power-delivered': [first - .01],
                      'power-events': [first], 'power-events-done': [first + hold + .01]}
            if name == 'power-expiry':
                events.update({'engine-return-start': [5.07], 'watchdog-restored': [5.31], 'engine-return-end': [5.73]})
            if name != 'power-stall':
                events.update({'power-confirmation': [2.06], 'power-confirmation-done': [2.07 + hold]})
            if stop:
                events.update({'engine-verified': [1.7, 3.4], 'recovery-verified': [1.8, 3.5], 'renew-before': [5.05]})
            else:
                events.update(accepted=[2.1, 4.2, 6.12])
                cases[name].update(watchdog=dict(count=3, minimum=1.97, delivery=.01))
            cases[name].update(seconds_from_request=max(7.4, 2.22 + hold), read_seconds=hold+.01, events=events,
                               queue_delay=1.21 if queued else .01, renewals=2 if stop else 3, headroom=2,
                               first_off=5.09 if stop else None)
        cases['desktop-stall']['events'] = {'desktop-start': [0], 'desktop-end': [6.31], 'accepted': [2, 4, 6]}
        cases['scheduled-conflict'].update(seconds_from_request=7.3, first_off=2.2, events={
            'recovery-identity-start': [2], 'recovery-identity-end': [5.51], 'claim': [2.04]})
        cases['conflict-during-proof'].update(seconds_from_request=7.3, first_off=2.5, events={
            'recovery-identity-start': [2], 'recovery-identity-end': [5.51], 'claim': [2.4]})
        for name in gate.TIMED_FAULTS:
            case = cases[name]
            events = case['events']
            off = case['first_off']
            case.update(generation='current', ack=.02, sampled_at=case['seconds_from_request']-.05,
                        last_on=off-.07 if off else case['seconds_from_request']-.05,
                        expirations=int(name in gate.POWER_EXPIRY))
            if name in gate.STOP_REASONS:
                case.update(stop_generation='current', stop_reason=gate.STOP_REASONS[name])
            if 'renew-before' in events:
                case['decision'] = events['renew-before'][0] + .001
                case['decision_reason'] = gate.STOP_REASONS[name]
            if name in ('local-expiry', 'remote-expiry'):
                events['engine-armed'] = [.01]
                case.update(renewals=0, headroom=2.5)
            if name in gate.WATCHDOG_RECEIPTS:
                events['engine-advanced'] = events['accepted'].copy()
            for kind, arrivals in [('proof', 'accepted'), ('limit', 'extended')]:
                if arrivals in events:
                    delay = case.get('watchdog', {}).get('delivery', .005) if kind == 'proof' else .005
                    sent = [round(t-delay, 6) for t in events[arrivals]]
                    events['engine-' + kind] = sent
                    events['watchdog-' + kind] = sent.copy()
        cases['watchdog-pipe-close']['observed']['engineExited'] = False
        cases['watchdog-pipe-close'].update(engine_survived=True, pipe_closed=True)
        cases['watchdog-readiness'].update(engine_survived=True, attempts=[
            {'name': name, 'paused': True, 'journal_writes': 2 if opens else 1, 'reply_seconds': 2.4,
             'flag_at_reply': opens, 'start_acknowledged': opens, 'error': None if opens else '保护服务尚未准备好，请稍后重试。'}
            for name, opens in gate.READINESS_STEPS])
        for step in cases['watchdog-readiness']['attempts']:
            if step['name'] == 'retry-after-deadline':
                step['handoff_seconds'] = 3.1
        for case, modes in gate.ACTIVATION_CASES.items():
            self.runtime['faults']['cases'][case]['attempts'] = {
                mode: {
                    'power_write_seen': mode == 'activation-foreign' or case == 'deadline-after-write',
                    'start_acknowledged': mode == 'activation-foreign', 'paused': True, 'engine_survived': True,
                    'journal_writes': 1 if case == 'activation-cancellation' and mode != 'activation-foreign' else 2,
                    'pending_reservation': True, 'foreign_rejections': 3, 'pause_seconds': 0.1,
                    'flag_at_reply': mode == 'activation-foreign',
                } for mode in modes}
        self.save()

    def save(self):
        gate.write_receipt(self.root / 'dist' / gate.QUALITY_RECEIPT, self.quality)
        gate.write_receipt(self.root / 'dist' / gate.RUNTIME_RECEIPT, self.runtime)

    def testCyclesRequireIndependentStaleRejectionsOnTheSameConnection(self):
        normal = self.runtime['normal']
        expected = normal['stale_rejections'].copy()
        for key in expected:
            for invalid in (0, expected[key] - 1, float(expected[key]), None):
                with self.subTest(key=key, invalid=invalid), self.assertRaisesRegex(ValueError, 'lifecycle'):
                    normal['stale_rejections'] = {**expected, key: invalid}
                    self.save()
                    gate.require_runtime(self.root, self.build)

    def testCurrentCompleteEvidenceIsAccepted(self):
        gate.require_distribution(self.root, self.build)

    def testSkippedTargetsModelsOrZeroTestsCannotBecomeAPass(self):
        checks = self.quality['checks']
        for output in (SWIFT_RUN.replace('LidKeepAppTests', 'OtherTests'),
                       SWIFT_RUN.replace('3 tests', '0 tests'), SWIFT_RUN.replace('3 tests', '2 tests'),
                       SWIFT_RUN.replace('safety=passed', 'safety=failed'),
                       SWIFT_RUN.replace('ranking=passed', 'ranking=skipped'),
                       SWIFT_RUN.replace('cases=12441600', 'cases=0'),
                       SWIFT_RUN.replace('publishAfterCancellation: counterexample', 'publishAfterCancellation: missing')):
            with self.subTest(output=output), self.assertRaises(ValueError):
                gate.require_checks({**checks, 'release': summarized_check('release', output, discovered=DISCOVERED)})
        for label, output in [('packaging', 'Ran 0 tests in 0.001s\nOK'), ('isolation', 'PASS: positive')]:
            with self.subTest(label=label), self.assertRaises(ValueError):
                gate.require_checks({**checks, label: summarized_check(label, output)})

    def testCombinedAndSeparateXCTestBundlesProveTheSameCases(self):
        combined = SWIFT_RUN.replace("Test Suite 'LidKeepCoreTests.xctest' passed\n    Executed 3 tests, with 0 failures\n", '')
        combined = combined.replace('LidKeepAppTests.xctest', 'LidKeepPackageTests.xctest').replace('2 tests', '5 tests')
        result = summarized_check('debug', combined, discovered=DISCOVERED[::-1])
        self.assertEqual(result, self.quality['checks']['debug'])

    def testEveryDiscoveredTestMustPassExactlyOnceEvenWithMatchingCounts(self):
        first = PASSED.splitlines(keepends=True)[0]
        for output, cases in [(SWIFT_RUN.replace(first, ''), DISCOVERED),
                              (SWIFT_RUN.replace('testA', 'testB', 1), DISCOVERED),
                              (SWIFT_RUN.replace('testA', 'testC', 1), DISCOVERED),
                              (SWIFT_RUN, DISCOVERED + DISCOVERED[:1]), (SWIFT_RUN, [])]:
            with self.subTest(output=output, cases=cases), self.assertRaises(ValueError):
                summarized_check('debug', output, discovered=cases)

    def testModesCannotTradeOnePassingCaseForAnotherInTheSameTarget(self):
        cases = [name.replace('testB', 'testC') for name in DISCOVERED]
        release = summarized_check('release', SWIFT_RUN.replace('testB', 'testC'), discovered=cases)
        self.assertEqual(release['suites'], self.quality['checks']['debug']['suites'])
        with self.assertRaises(ValueError):
            gate.require_checks({**self.quality['checks'], 'release': release})

    def testCountsAloneCannotStandInForASignedSwapOrRejection(self):
        checks = self.quality['checks']
        for case in gate.SPARKLE_PROBES:
            probes = sorted(gate.SPARKLE_PROBES - {case}) + ['unrelated']
            packaging = dict(checks['packaging'], sparkle=probes)
            with self.subTest(case=case), self.assertRaisesRegex(ValueError, 'Sparkle'):
                gate.require_checks({**checks, 'packaging': packaging})

    def testFaultAndLifecycleNeedMoreThanAPassFlag(self):
        self.runtime['normal']['flow']['edits'] = 0
        self.save()
        with self.assertRaisesRegex(ValueError, 'lifecycle'): gate.require_runtime(self.root, self.build)
        self.runtime['normal']['flow']['edits'] = 100
        self.runtime['faults']['cases'][gate.FAULT_CASES[0]] = {'passed': True}
        self.save()
        with self.assertRaisesRegex(ValueError, 'fault matrix'): gate.require_runtime(self.root, self.build)

    def testProcessFaultsRequireTheObservedFailureAndRestoration(self):
        cases = self.runtime['faults']['cases']
        for name, events in gate.PROCESS_OBSERVATIONS.items():
            with self.subTest(case=name):
                case = cases[name]
                self.assertTrue(gate.complete_case(name, case))
                for event in events:
                    with patch.dict(case['observed'], {event: False}):
                        self.assertFalse(gate.complete_case(name, case))
                for change in ({'start_acknowledged': not case['start_acknowledged']},
                               {'seconds_from_request': 14}, {'sleep_restored': False}):
                    self.assertFalse(gate.complete_case(name, {**case, **change}))
        with patch.dict(cases['recovery-lock-stall'], seconds_from_request=11):
            self.assertFalse(gate.complete_case('recovery-lock-stall', cases['recovery-lock-stall']))

    def testRuntimeRequiresActualOverlapAndOrdering(self):
        cases = self.runtime['faults']['cases']
        for name in gate.TIMED_FAULTS:
            case = cases[name]
            for key in case['events']:
                for bad in ([], [float('nan')], [True], [-1], [case['seconds_from_request']]):
                    events = {**case['events'], key: bad}
                    self.assertFalse(gate.complete_case(name, {**case, 'events': events}))
        for name, changes in [('parallel-checks', {'renewal-claims-start': [3.6]}),
                              ('parallel-checks', {'recovery-identity-start': [3.4]}),
                              ('local-expiry', {'extended': [6.1]}),
                              ('parallel-proofs', {'accepted': [4.1, 5.1]}),
                              ('parallel-proofs', {'engine-dispatch-start': [3.1]}),
                              ('publication-gap', {'accepted': [2, 5, 6.5]}),
                              ('local-expiry', {'accepted': [2.5]}),
                              ('local-expiry', {'peer-published': [6.1]}),
                              ('remote-expiry', {'accepted': [4]}),
                              ('remote-expiry', {'engine-armed': [.021]}),
                              ('opening-spike', {'power-opening': [.03]}),
                              ('remote-expiry', {'renew-before': [5.0]}),
                              ('remote-expiry', {'power-only': [6.1]}),
                              ('power-expiry', {'watchdog-restored': [5.29]}),
                              ('power-expiry', {'watchdog-restored': [5.74]}),
                              ('power-expiry', {'engine-return-end': [5.4]}),
                              ('power-expiry', {'recovery-return-start': [5.09]}),
                              ('remote-power-expiry', {'renew-before': [6.0]}),
                              ('remote-power-expiry', {'power-signal': [.01]}),
                              ('remote-power-expiry', {'power-events-done': [5.1]}),
                              ('conflict-during-proof', {'claim': [2.6]}),
                              ('scheduled-conflict', {'claim': [2.3]}),
                              ('scheduled-conflict', {'recovery-identity-end': [2.1]}),
                              ('desktop-stall', {'accepted': [0, 3, 3, 6.5]})]:
            case = cases[name]
            events = {**case['events'], **changes}
            self.assertFalse(gate.complete_case(name, {**case, 'events': events}))
        for off in (None, 1.9, 5.6):
            candidate = {**cases['conflict-during-proof'], 'first_off': off}
            self.assertFalse(gate.complete_case('conflict-during-proof', candidate))

    def testPowerStallsNeedIndependentReadAndHardwareEvidence(self):
        cases = self.runtime['faults']['cases']
        for name in ('power-stall', 'power-expiry', 'power-queue-expiry', 'control-stall', 'power-veto'):
            case = cases[name]
            self.assertTrue(gate.complete_case(name, case))
            self.assertFalse(gate.complete_case(name, {k: v for k, v in case.items() if k != 'first_off'}))
            for key, bad in (('first_off', 5.9), ('seconds_from_request', 5)):
                self.assertFalse(gate.complete_case(name, {**case, key: bad}))
            if name != 'power-veto':
                for key, bad in (('read_seconds', 3.29), ('renewals', -1), ('headroom', 0)):
                    self.assertFalse(gate.complete_case(name, {**case, key: bad}))
                if name not in gate.POWER_EXPIRY:
                    self.assertFalse(gate.complete_case(name, {**case, 'renewals': 1}))

    def testPowerExpiryMeasuresBothInspectionsAndTheWatchdogCutoff(self):
        for name in gate.POWER_EXPIRY:
            case = self.runtime['faults']['cases'][name]
            self.assertTrue(gate.complete_case(name, {**case, 'renewals': 1}))
            self.assertTrue(gate.complete_case(name, {**case, 'renewals': 0, 'headroom': 5}))
            self.assertFalse(gate.complete_case(name, {**case, 'renewals': 0, 'headroom': 0}))
            for key, bad in [('engine-verified', [1.7]), ('recovery-verified', [1.7, 1.7]),
                             ('engine-verified', [1.7, 5.05]), ('recovery-verified', [1.7, 5.2]),
                             ('renew-before', [5.1]), ('renew-before', [3])]:
                events = {**case['events'], key: bad}
                self.assertFalse(gate.complete_case(name, {**case, 'events': events}))

    def testEachTimedFaultHasExactlyOneExpectedOutcome(self):
        self.assertEqual(len(gate.FAULT_CASES), 40)
        self.assertFalse(gate.WATCHDOG_RECEIPTS.intersection(gate.STOP_REASONS))
        self.assertEqual(gate.WATCHDOG_RECEIPTS,
                         {name for name, required in gate.PROCESS_OBSERVATIONS.items() if 'sameActivation' in required})
        self.assertEqual(set(gate.STOP_REASONS),
                         {name for name, required in gate.PROCESS_OBSERVATIONS.items() if 'lateReadDiscarded' in required})
        for name in gate.TIMED_FAULTS:
            case = self.runtime['faults']['cases'][name]
            self.assertFalse(gate.complete_case(name, {**case, 'evidence_error': 'missing source'}))

    def testOpeningMustReachExactlyOneConsumerBeforeProgress(self):
        case = self.runtime['faults']['cases']['opening-spike']
        events = case['events'].copy()
        events.pop('power-direct')
        def accepted(extra):
            return gate.complete_case('opening-spike', {**case, 'events': {**events, **extra}})
        for kind in ('power-direct', 'power-coalesced'):
            self.assertTrue(accepted({kind: [.016]}))
            self.assertFalse(accepted({kind: [.014]}))
            self.assertFalse(accepted({kind: [2.5]}))
        self.assertFalse(accepted({}))
        self.assertFalse(accepted({'power-direct': [.016], 'power-coalesced': [.017]}))

    def testWatchdogFramesAndProofAdvancesAreTwoSeparateLedgers(self):
        for name in ('opening-spike', 'renewal-latency'):
            original = self.runtime['faults']['cases'][name]
            events = {**original['events'], 'engine-advanced': [4.12, 4.13, 5.5, 6.1],
                      'extended': [.015, 2.51], 'engine-limit': [.012, 2.505], 'watchdog-limit': [.012, 2.505]}
            receipt = {**original['watchdog'], 'count': 4}
            case = {**original, 'renewals': 4, 'events': events, 'watchdog': receipt}
            self.assertTrue(gate.complete_case(name, case))
            # The observed 4/3/2 split, including two closely spaced receipt times.
            split = {**events, 'accepted': [4.12, 4.121, 6.1],
                     'engine-proof': [4.11, 4.1205, 6.09], 'watchdog-proof': [4.11, 4.1205, 6.09]}
            self.assertTrue(gate.complete_case(name, {**case, 'events': split, 'watchdog': {**receipt, 'count': 5}}))
            # Four common proof advances, two extensions. A power cap can make
            # the other two metadata only. No unrelated message may substitute.
            lean = {k: v for k, v in events.items() if k not in ('extended', 'engine-limit', 'watchdog-limit')}
            self.assertTrue(gate.complete_case(name, {**case, 'events': lean, 'watchdog': {**receipt, 'count': 2}}))
            for bad in ({'watchdog-proof': [4.11, 6]}, {'watchdog-limit': [.012, 2.507]},
                        {'engine-limit': [2.505]}, {'engine-advanced': [4.1, 5.5]}, {'accepted': [4.1, 6.1]},
                        {'extended': [.015, .015]}, {'engine-proof': [4.11, 6], 'watchdog-proof': [4.11, 6.2]}):
                self.assertFalse(gate.complete_case(name, {**case, 'events': {**events, **bad}}), bad)

    def testEveryTimedVerdictIsBoundToTheObservedGeneration(self):
        for name in gate.TIMED_FAULTS:
            case = self.runtime['faults']['cases'][name]
            for change in ({'generation': ''}, {'stop_generation': 'previous'}, {'stop_reason': 'paused'},
                           {'last_on': None}, {'sampled_at': .01}, {'ack': -1},
                           {'observed': {**case['observed'], 'sameActivation': True, 'sameSessionStopped': True}}):
                self.assertFalse(gate.complete_case(name, {**case, **change}), (name, change))
            if name in gate.STOP_REASONS:
                self.assertFalse(gate.complete_case(name, {**case, 'stop_generation': None}))
                self.assertFalse(gate.complete_case(name, {**case, 'last_on': case['first_off']}))

    def testPowerDeadlineStartsAtSignalAndWaitsForBothReturns(self):
        for name in gate.POWER_EXPIRY | {'remote-power-expiry'}:
            case = self.runtime['faults']['cases'][name]
            events = case['events']
            for key in ('power-signal', 'power-delivered', 'power-confirmation', 'power-events',
                        'power-events-done', 'power-confirmation-done'):
                missing = {k: t for k, t in events.items() if k != key}
                self.assertFalse(gate.complete_case(name, {**case, 'events': missing}), (name, key))
            for bad in ({'power-events': [.045]}, {'power-confirmation': [1.8]}, {'power-signal': [.01]},
                        {'power-confirmation-done': [case['sampled_at']+.01]}):
                self.assertFalse(gate.complete_case(name, {**case, 'events': {**events, **bad}}), bad)
            for bad in ({'decision': 5.32}, {'decision': 4.98}, {'decision_reason': 'recoveryLost'},
                        {'stop_reason': 'recoveryLost'},
                        {'expirations': 2}, {'last_on': 4.5}):
                self.assertFalse(gate.complete_case(name, {**case, **bad}), bad)
            # Moving admission and the entire physical trace together changes no safety budget.
            offset = .48
            shifted = {**case, 'events': {k: [x + offset for x in v] for k, v in events.items()}}
            for key in ('ack', 'sampled_at', 'last_on', 'first_off', 'decision', 'seconds_from_request'):
                shifted[key] += offset
            self.assertTrue(gate.complete_case(name, shifted))
            shifted['events']['power-signal'] = events['power-signal']
            self.assertFalse(gate.complete_case(name, shifted))

    def testQueuedPowerAndWatchdogProofsNeedIndependentTimestamps(self):
        cases = self.runtime['faults']['cases']
        queued = cases['power-queue-expiry']
        for change in ({'queue_delay': None}, {'queue_delay': 0}, {'first_off': 6.2}):
            self.assertFalse(gate.complete_case('power-queue-expiry', {**queued, **change}))
        for name in ('opening-spike', 'watchdog-delivery'):
            case = cases[name]
            for bad in ({'count': 1}, {'minimum': 0}, {'delivery': float('nan')}):
                receipt = {**case['watchdog'], **bad}
                self.assertFalse(gate.complete_case(name, {**case, 'watchdog': receipt}))
            self.assertFalse(gate.complete_case(name, {**case, 'watchdog': None}))
        spike = cases['opening-spike']
        for invalid in ({'recovery_check': .1}, {'headroom': .99}, {'watchdog': {**spike['watchdog'], 'minimum': .99}}):
            self.assertFalse(gate.complete_case('opening-spike', {**spike, **invalid}))
        delivery = cases['watchdog-delivery']
        for bad in ({'minimum': 2.98}, {'delivery': .1}):
            receipt = {**delivery['watchdog'], **bad}
            self.assertFalse(gate.complete_case('watchdog-delivery', {**delivery, 'watchdog': receipt}))

    def testStallsCannotHideBehindStartupOrTheHarnessTimeout(self):
        cases = self.runtime['faults']['cases']
        self.assertFalse(gate.valid_stop_timing('recovery-stop', cases['both-stop']['timing'], 7.5))
        self.assertFalse(gate.valid_stop_timing('recovery-lock-stall', cases['recovery-stop']['timing'], 7.5))
        for name in gate.DEADLINE_CASES:
            case = cases[name]
            self.assertTrue(gate.complete_case(name, case))
            self.assertFalse(gate.complete_case(name, {**case, 'timing': None}))
            for invalid in ({'off': 63.8}, {'off': 56.9}, {'decision': 58}, {'decision': 56.7},
                            {'proof': None}, {'on': float('nan')}, {'on': True}, {'source': 'unknown'}):
                with self.subTest(name=name, invalid=invalid):
                    bad = {**case, 'seconds_from_request': 13.9, 'timing': {**case['timing'], **invalid}}
                    self.assertFalse(gate.complete_case(name, bad))
            if gate.DEADLINE_CASES[name] == 'watchdog':
                for invalid in ({'renew_before': 57.1}, {'restore_by': 57.5}, {'source': 'engine'}):
                    self.assertFalse(gate.valid_stop_timing(name, {**case['timing'], **invalid}, 7.5))

    def testFaultTriggerMustFollowActivationAndPrecedeTheOriginalCutoff(self):
        for name in ('silent-power-stop', 'recovery-lock-stall'):
            case = self.runtime['faults']['cases'][name]
            for signal in (None, True, float('nan'), 51, 52.04, 57):
                timing = {**case['timing'], 'signal': signal}
                self.assertFalse(gate.complete_case(name, {**case, 'timing': timing}))

    def testPipeRetirementIsObservableBeforeQueryingItsCause(self):
        name = 'watchdog-pipe-close'
        case = self.runtime['faults']['cases'][name]
        live = {'watchdogRetired': True, 'engineExited': False}
        self.assertTrue(gate.saw_fault(name, live))
        self.assertTrue(gate.complete_case(name, {**case, 'observed': live}))
        for key in ('pipe_closed', 'engine_survived'):
            self.assertFalse(gate.complete_case(name, {k: v for k, v in case.items() if k != key}))
        self.assertFalse(gate.complete_case(name, {**case, 'observed': {**live, 'watchdogRetired': False}}))

    def testRenewalRequiresTheRightInjectionAndActualChildReceipts(self):
        cases = self.runtime['faults']['cases']
        for name in gate.RENEWAL_TRACES:
            case = cases[name]
            self.assertTrue(gate.complete_case(name, case), name)
            for event, stamps in case['events'].items():
                for invalid in ([], stamps * 2, [0]):
                    self.assertFalse(gate.complete_case(name, {**case, 'events': {**case['events'], event: invalid}}),
                                     (name, event, invalid))
            for change in ({'first_off': 2}, {'watchdog': None}, {'renewals': 5},
                           {'watchdog': {**case['watchdog'], 'delivery': .92}}):
                self.assertFalse(gate.complete_case(name, {**case, **change}))
        for name, value in [('renewal-latency', .478), ('serial-reads', 1.499930), ('observation-stall', 2.49)]:
            case = cases[name]
            self.assertFalse(gate.complete_case(name, {**case, 'watchdog': {**case['watchdog'], 'minimum': value}}))
        for name, metric in [('evidence-delivery', 'evidence_delivery'), ('control-freeze', 'evidence_queue')]:
            self.assertFalse(gate.complete_case(name, {**cases[name], metric: .1}))
        case = cases['serial-reads']
        with patch.dict(case['events'], {'extended': [.015, 2.51], 'engine-limit': [.012, 2.505],
                                        'watchdog-limit': [.012, 2.505]}), patch.dict(case['watchdog'], count=4):
            self.assertTrue(gate.complete_case('serial-reads', case))
        for count in (2, 4):
            self.assertFalse(gate.complete_case('serial-reads', {**case, 'watchdog': {**case['watchdog'], 'count': count}}))
        for key in ('power-only', 'extended'):
            events = {k: v for k, v in case['events'].items() if k != key}
            self.assertFalse(gate.complete_case('serial-reads', {**case, 'events': events}))
        case = cases['renewal-latency']
        for wrong in [{'engine-dispatch-start': [1.65, 3.33]}, {'engine-progress-start': [4.2]},
                      {'accepted': [4.48, 5.1, 6.7]}, {'recovery-identity-start': [2.9]}]:
            self.assertFalse(gate.complete_case('renewal-latency', {**case, 'events': {**case['events'], **wrong}}))

    def testStalledObservationRequiresTimelyIndependentProofs(self):
        name = 'observation-stall'
        case = self.runtime['faults']['cases'][name]
        for change in ({'renewals': 1}, {'headroom': 0}, {'seconds_from_request': 6.7}, {'seconds_from_request': 8.02}):
            self.assertFalse(gate.complete_case(name, {**case, **change}))

    def testWatchdogReadinessRequiresBothRetriesInOrder(self):
        name = 'watchdog-readiness'
        case = self.runtime['faults']['cases'][name]
        attempts = case['attempts']
        with patch.dict(attempts[-1], reply_seconds=1.9):
            self.assertFalse(gate.complete_case(name, case))
        for missing in ([], attempts[:-1], attempts[::-1]):
            self.assertFalse(gate.complete_case(name, {**case, 'attempts': missing}))
        for item in attempts:
            with patch.dict(item, flag_at_reply=not item['flag_at_reply']):
                self.assertFalse(gate.complete_case(name, case))

    def testWatchdogRequiresBindingTimeoutAndRetryBeforeFixtureCanExpire(self):
        case = self.runtime['faults']['cases']['watchdog-readiness']
        steps = {step['name']: step for step in case['attempts']}
        with patch.dict(steps['deadline'], reply_seconds=1.9):
            self.assertFalse(gate.complete_case('watchdog-readiness', case))
        for elapsed in (None, 1.9, 10.0, float('nan')):
            with patch.dict(steps['retry-after-deadline'], handoff_seconds=elapsed):
                self.assertFalse(gate.complete_case('watchdog-readiness', case))

    def testLateIdentityNeedsBothMeasuredChecksAndPositiveHeadroom(self):
        name = 'renewal-latency'
        case = self.runtime['faults']['cases'][name]
        for change in ({'lateness': 0.1}, {'lateness': None}, {'recovery_check': 2}, {'recovery_check': None}, {'renewals': 1}, {'headroom': 0}):
            self.assertFalse(gate.complete_case(name, {**case, **change}))

    def testOneHundredRepeatedHeartbeatsCannotSubstituteForTheEditSequence(self):
        self.runtime['normal']['flow']['latency'] = {'heartbeat': {'samples': 100}}
        self.save()
        with self.assertRaisesRegex(ValueError, 'lifecycle'):
            gate.require_runtime(self.root, self.build)

    def testDeadlineCasesRequireOppositeWriteEvidenceAndSameSafeOutcome(self):
        for case in ['deadline-before-write', 'deadline-after-write']:
            evidence = self.runtime['faults']['cases'][case]
            attempt = evidence['attempts']['activation-expire']
            self.assertTrue(gate.complete_case(case, evidence))
            for field in ['power_write_seen', 'start_acknowledged', 'paused', 'engine_survived']:
                with self.subTest(case=case, field=field):
                    with patch.dict(attempt, {field: not attempt[field]}):
                        self.assertFalse(gate.complete_case(case, evidence))
        with patch.dict(attempt, flag_at_reply=True):
            self.assertFalse(gate.complete_case('deadline-after-write', evidence))

    def testTwoIdenticalSwiftChannelsMustStillMatchThePackage(self):
        checks = self.quality['checks']
        channel = gate.archive_update_channel()
        wrong = 'managed-' + 'f' * 64
        for change in ['', f'MANAGED_CHANNEL {channel}\nMANAGED_CHANNEL {channel}', f'MANAGED_CHANNEL {wrong}']:
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, 'channel'):
                output = SWIFT_RUN.replace(f'MANAGED_CHANNEL {channel}', change)
                result = summarized_check('debug', output, discovered=DISCOVERED)
                gate.require_checks({**checks, 'debug': result, 'release': result})

    def testTwoIdenticallyIncompleteModelRunsDoNotPass(self):
        checks = self.quality['checks']
        for bad in [*(SWIFT_RUN.replace(name, 'extraMutation') for name in gate.PROTOCOL_MUTATIONS),
                    SWIFT_RUN.replace('cases=12441600', 'cases=777600')]:
            with self.assertRaises(ValueError):
                result = summarized_check('debug', bad, discovered=DISCOVERED)
                gate.require_checks({**checks, 'debug': result, 'release': result})

    def testValidationAndIdentityChangesInvalidateFaultReuse(self):
        for name in ('Resources/Info.plist', 'script/validate_xpc.sh'):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            baseline = gate.safety_inputs(self.root)
            path.write_text('changed')
            path.chmod(0o755)
            self.assertNotEqual(gate.safety_inputs(self.root), baseline)

    def test_publication_changes_only_need_the_packaging_suite(self):
        previous = dict(self.quality, environment=self.environment)
        for name in (*gate.PUBLISH_TOOLS, 'Tests/PackagingTests/test_publish.py'):
            file = self.root / name
            file.parent.mkdir(exist_ok=True, parents=True)
            file.write_text('new release tooling')
            with self.subTest(name=name):
                self.assertEqual(set(reusable_checks(previous, gate.quality_inputs(self.root), self.environment)),
                                 {'format', 'isolation', 'debug', 'release'})
                gate.require_runtime(self.root, self.build)
                with self.assertRaises(ValueError):
                    gate.require_quality(self.root, self.build)
        self.assertFalse(reusable_checks(previous, gate.quality_inputs(self.root), dict(self.environment, sdk_version='new')))
        self.assertFalse(reusable_checks(dict(previous, status='failed'), gate.quality_inputs(self.root), self.environment))

    def test_signing_installation_or_unknown_tools_require_all_checks(self):
        previous = dict(self.quality, environment=self.environment)
        for name in ('script/release_signing.py', 'packaging/scripts/postinstall', 'packaging/release_installer.py',
                     'script/unknown.py', 'Sources/LidKeepCore/Core.swift', 'Sources/LidKeepApp/Services/NativeLidLock.swift'):
            file = self.root / name
            file.parent.mkdir(exist_ok=True, parents=True)
            original = file.read_bytes() if file.exists() else None
            file.write_text('changed')
            file.chmod(0o755)
            with self.subTest(name=name):
                self.assertFalse(reusable_checks(previous, gate.quality_inputs(self.root), self.environment))
                self.assertFalse(gate.validated_faults(self.runtime, gate.safety_inputs(self.root), self.environment))
                with self.assertRaisesRegex(ValueError, 'current inputs'):
                    gate.require_runtime(self.root, self.build)
            file.unlink()
            if original is not None:
                file.write_bytes(original)

    def test_version_and_settings_changes_preserve_only_complete_fault_results(self):
        info = self.root / 'Resources/Info.plist'
        info.parent.mkdir()
        values = dict(CFBundleVersion='100', CFBundleShortVersionString='0.1.0', CFBundleIdentifier='test')
        info.write_bytes(plistlib.dumps(values))
        self.runtime['inputs'] = gate.runtime_inputs(self.root)
        self.runtime['faults']['inputs'] = gate.safety_inputs(self.root)
        self.save()
        settings = self.root / 'Sources/LidKeepApp/Settings/Layout.swift'
        settings.parent.mkdir(parents=True)
        settings.write_text('new layout')
        info.write_bytes(plistlib.dumps(dict(values, CFBundleVersion='101', CFBundleShortVersionString='0.1.1')))
        with self.assertRaisesRegex(ValueError, 'current inputs'):
            gate.require_runtime(self.root, self.build)
        safety = gate.safety_inputs(self.root)
        self.assertTrue(gate.validated_faults(self.runtime, safety, self.environment))
        self.assertFalse(gate.validated_faults(dict(self.runtime, status='failed'), safety, self.environment))
        self.assertFalse(gate.validated_faults(self.runtime, safety, dict(self.environment, os_build='other')))
        info.write_bytes(plistlib.dumps(dict(values, CFBundleIdentifier='other')))
        self.assertNotEqual(safety, gate.safety_inputs(self.root))
        del self.runtime['faults']['cases']['observation-stall']
        self.assertFalse(gate.validated_faults(self.runtime, safety, self.environment))

    def testChangingOnlyATestInvalidatesTheReceipt(self):
        (self.root / 'Tests/CoreTests.swift').write_text('changed test')
        with self.assertRaises(ValueError): gate.require_quality(self.root, self.build)

    def test_losing_script_execute_access_invalidates_unchanged_bytes(self):
        script = self.root / 'script/check.sh'
        script.touch(mode=0o755)
        self.quality['inputs'] = gate.quality_inputs(self.root)
        self.save()
        gate.require_quality(self.root, self.build)
        script.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'executable bit'):
            gate.require_quality(self.root, self.build)

    def testAppArtworkIsPartOfTheReleaseInputs(self):
        (self.root / gate.APP_ICON).write_bytes(b'new icon')
        with self.assertRaises(ValueError): gate.require_quality(self.root, self.build)

    def testGeneratedMetadataDoesNotInvalidateTheReceipt(self):
        (self.root / 'packaging/.DS_Store').write_bytes(b'Finder metadata')
        gate.require_quality(self.root, self.build)

    def testMissingCheckCannotBecomeAPass(self):
        del self.quality['checks']['isolation']; self.save()
        with self.assertRaises(ValueError): gate.require_quality(self.root, self.build)

    def testReplacedBinaryIsRejectedEvenWithTheOldManifest(self):
        (self.root / 'dist/LidKeep.app/Contents/MacOS/LidKeepEngine').write_bytes(b'changed')
        with self.assertRaises(ValueError): gate.require_runtime(self.root, self.build)

    def testMissingProductCannotPassWithTwoMatchingButIncompleteReceipts(self):
        del self.build['binary_sha256']['LidKeepRecovery']
        self.save()
        with self.assertRaisesRegex(ValueError, 'three executables'):
            gate.require_runtime(self.root, self.build)

    def testIncompleteFaultMatrixIsRejected(self):
        del self.runtime['faults']['cases'][gate.FAULT_CASES[0]]; self.save()
        with self.assertRaises(ValueError): gate.require_runtime(self.root, self.build)

    def testDifferentToolchainAndDebugArtifactAreRejected(self):
        with self.assertRaises(ValueError): gate.require_quality(self.root, {**self.build, 'swift_version': 'other'})
        with self.assertRaises(ValueError): gate.require_runtime(self.root, {**self.build, 'configuration': 'debug'})

    def testFailedLatestAttemptCannotReuseAnOlderPass(self):
        self.runtime['status'] = 'failed'; self.save()
        with self.assertRaises(ValueError): gate.require_runtime(self.root, self.build)

    def testFaultsFromAnotherEnvironmentCannotBeReused(self):
        self.runtime['faults']['environment'] = {**self.environment, 'os_build': 'older build'}
        self.save()
        with self.assertRaises(ValueError): gate.require_runtime(self.root, self.build)
