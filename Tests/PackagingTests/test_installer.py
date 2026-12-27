# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Exercise the rendered PKG scripts with a disposable filesystem and local shell functions."""
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'packaging'))
from build_pkg import APP_ID, daemon_files, publisher_requirement, write_installer_scripts


# No root commands, global launchd mutations or testing hooks in the shipping scripts.
STUBS = r'''
exec 3>&1
step=0
DELAY=0
record() {
    printf '%s\n' "$1" >&3
    step=$((step + 1))
    [ "$step" != "$INTERRUPT" ] || exit 90
    [ "$1" != "$FAIL" ]
}
stub_stat() { printf '%s\n' "$CONSOLE"; }
stub_codesign() {
    case "$*" in
      *Contents/MacOS/LidKeepRecovery) record protector ;;
      *) record signature && [ "${STALE:-}" != yes ] ;;
    esac
}
stub_plutil() { printf '%s\n' "$MANAGED"; }
stub_chgrp() { record "group-$2"; }
stub_chown() { record "owner-$2"; }
stub_chmod() { record "mode-$2"; }
stub_pgrep() {
    record workers
    if [ "$DRAIN" -gt 0 ]; then DRAIN=$((DRAIN - 1)); return 0; fi
    return "$WORKERS"
}
stub_sleep() {
    [ "$1" = 0.2 ] || exit 96
    record wait
    ticks=$((ticks - TICK_COST))
    if [ "$RESTORE" -gt 0 ]; then
        RESTORE=$((RESTORE - 1))
        if [ "$RESTORE" = 0 ]; then /bin/rm "$duty"; fi
    fi
    DELAY=$((DELAY - 1))
    if [ "$DELAY" -eq 0 ]; then
        case "${WAITING:-}" in
          *.engine) ENGINE="$AFTER_ENGINE" ;;
          *.recovery) RECOVERY="$AFTER_RECOVERY" ;;
        esac
    fi
    case "$CHANGE" in
      claim) : > "$duty" ;;
      replace) echo changed > ./Library/LaunchDaemons/com.ysun.lidkeep.recovery.plist ;;
      reload) ENGINE=0 ;;
      disappear) RECOVERY=113 ;;
      missing) /bin/rm -f ./Library/LaunchDaemons/com.ysun.lidkeep.recovery.plist ;;
      other_app) STALE=yes ;;
    esac
}
stub_launchctl() {
    case "$1" in
      kill) record "resume-$3" ;;
      kickstart) [ "$#" = 2 ] && record "start-$2" ;;
      print)
        record "query-$2" || return 5
        case "$2" in
          *.engine) return "$ENGINE" ;;
          *.recovery) return "$RECOVERY" ;;
          *) return 99 ;;
        esac ;;
      bootout)
        WAITING="$2"
        status=0
        record "remove-$2" || status=1
        case "$2" in
          *.engine) DELAY="$ENGINE_DELAY"; if [ "$DELAY" = 0 ]; then ENGINE="$AFTER_ENGINE"; fi ;;
          *.recovery) DELAY="$RECOVERY_DELAY"; if [ "$DELAY" = 0 ]; then RECOVERY="$AFTER_RECOVERY"; fi ;;
          *) return 99 ;;
        esac
        if [ "$CLAIM" = yes ]; then : > "$duty"; fi
        return "$status" ;;
      bootstrap)
        record "load-$2-$3" || return 1
        case "$3" in
          *.recovery.plist) [ "$RECOVERY" = 113 ] || return 1; RECOVERY=0 ;;
          *.engine.plist)
            [ "$ENGINE" = 113 ] || return 1
            ENGINE=0
            case "$CHANGE" in
              unload) RECOVERY=113 ;;
              claim) : > "$duty" ;;
              query_error) RECOVERY=5 ;;
              replace) echo changed > ./Library/LaunchDaemons/com.ysun.lidkeep.recovery.plist ;;
              other_app) STALE=yes ;;
            esac ;;
          *) return 99 ;;
        esac ;;
      asuser)
        [ "$2 $3 $4 $5 $6" = "$CONSOLE stub_sudo -H -u #$CONSOLE" ] || return 98
        shift 6
        record "$*" || return 1
        if [ "$2" = --stop-services ] && [ "$FIRST_STOP" = fail ]; then FIRST_STOP=done; return 1; fi
        if [ "$2" = --stop-services ] && [ "$CHANGE" = stop ]; then /bin/rm "$duty"; fi ;;
      *) return 97 ;;
    esac
}
'''

# One tick is 200 ms. Scheduling or disk stalls can advance several ticks.
CLOCK = r"""
start_timer() { ticks=$(($1 * 5)); }
time_left() { [ "$ticks" -gt 0 ]; }
stop_timer() { :; }
"""

# The transition matrix uses known-good files. Exercise ownership, modes
# and byte comparisons separately against the unmodified system tools.
FILE_CHECKS = r"""
if [ "$INSPECT" = no ]; then
    job_matches() { :; }
fi
"""


def run_scenario(name, source, *, cwd, env, volume='/', idle=10, total=30):
    """Measure progress even when a command's stdout and stderr are redirected."""
    command = ['/bin/sh', '-c', source, str(name), 'LidKeep.pkg', '/', volume]
    start = progress = time.monotonic()
    events = []
    with tempfile.TemporaryFile() as errors, subprocess.Popen(
            command, env=env, cwd=cwd, stdout=subprocess.PIPE, stderr=errors, start_new_session=True) as proc:
        try:
            pending = b''
            while True:
                now = time.monotonic()
                budget = min(progress + idle, start + total) - now
                if budget <= 0 or not select.select([proc.stdout], [], [], budget)[0]:
                    raise subprocess.TimeoutExpired(name, total)
                data = os.read(proc.stdout.fileno(), 8192)
                if not data:
                    proc.wait(timeout=max(0, min(progress + idle, start + total) - time.monotonic()))
                    break
                *lines, pending = (pending + data).split(b'\n')
                if lines:
                    progress = time.monotonic()
                    events.extend((line.decode(), round(progress - start, 3)) for line in lines)
        except subprocess.TimeoutExpired:
            now = time.monotonic()
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            raise AssertionError(f'{name} stalled after {now-start:.2f}s, idle {now-progress:.2f}s, '
                                 f'recent steps (s) {events[-5:]}') from None
        errors.seek(0)
        return proc.returncode, events, errors.read().decode()


ENGINE = 'system/com.ysun.lidkeep.engine'
RECOVERY = 'system/com.ysun.lidkeep.recovery'
APP = './Applications/LidKeep.app'
BINARY = APP + '/Contents/MacOS/LidKeep'
QUERIES = ['query-' + ENGINE, 'query-' + RECOVERY]
REMOVALS = ['remove-' + ENGINE, 'remove-' + RECOVERY]
CHECK_RECOVERY = [QUERIES[1]]
DRAIN_ENGINE = [QUERIES[0], REMOVALS[0], QUERIES[0]]
DRAIN_RECOVERY = [QUERIES[1], REMOVALS[1], QUERIES[1]]
REMOVED = CHECK_RECOVERY + DRAIN_ENGINE + [QUERIES[0]] + DRAIN_RECOVERY + QUERIES
LOADS = ['load-system-./Library/LaunchDaemons/com.ysun.lidkeep.' + role + '.plist' for role in ('recovery', 'engine')]


class InstallerTests(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory(prefix='LidKeep installer ')
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.duty = self.root / 'Library/Application Support/LidKeep/owned-switch'
        self.duty.parent.mkdir(parents=True)
        self.app = self.root / APP
        self.app.parent.mkdir()
        self.scripts = self.root / 'Installer scripts'
        self.scripts.mkdir()
        with patch('build_pkg.app_cdhash', return_value='a' * 40):
            write_installer_scripts(self.scripts, self.app)
        helper = self.scripts / 'verify-jobs'
        source = helper.read_text().replace('/Library/', './Library/').replace('0:*[', f'{os.getuid()}:*[')
        self.assertNotIn('"/Library/', source)
        source = source.replace('/bin/launchctl', 'stub_launchctl').replace('/bin/sleep', 'stub_sleep')
        helper.write_text(source + CLOCK + FILE_CHECKS)
        self.jobs = self.root / 'Library/LaunchDaemons'
        self.jobs.mkdir()

    def add_jobs(self):
        for role, data in daemon_files().items():
            file = self.jobs / f'{APP_ID}.{role}.plist'
            file.write_bytes(data)
            file.chmod(0o644)

    def add_app(self):
        binary = self.root / BINARY
        binary.parent.mkdir(parents=True)
        binary.touch(mode=0o700)

    def script(self, name, *, success=True, volume='/', inspect_jobs=False, **settings):
        source = (self.scripts / name).read_text()
        policy = publisher_requirement(APP_ID, distribution=name == 'postinstall')
        if name == 'postinstall':
            policy += ' and cdhash H"' + 'a' * 40 + '"'
        self.assertIn("-R='" + policy + "'", source)
        if name == 'preinstall':
            protector = publisher_requirement(APP_ID + '.recovery', distribution=True)
            self.assertIn("-R='" + protector + "'", source)
        for path in ('/usr/bin/stat', '/usr/bin/codesign', '/usr/bin/plutil', '/usr/bin/pgrep', '/usr/bin/open', '/usr/bin/sudo',
                     '/bin/launchctl', '/bin/sleep', '/usr/sbin/chown', '/usr/bin/chgrp', '/bin/chmod'):
            source = source.replace(path, 'stub_' + Path(path).name)
        source = source.replace('/Applications/LidKeep.app', APP).replace('/Library/', './Library/')
        self.assertFalse(re.search(r'/(?:usr/)?s?bin/', source.split('\n', 1)[1]))
        inspect = inspect_jobs or settings.get('CHANGE') == 'replace'
        registered = '0' if name == 'preinstall' else '113'
        status, events, errors = run_scenario(
            self.scripts / name, STUBS + source, volume=volume, cwd=self.root,
            env={'PATH': '/nonexistent', 'INSPECT': 'yes' if inspect else 'no', 'TICK_COST': '1', 'CONSOLE': '501',
                 'FAIL': '', 'WORKERS': '1', 'CLAIM': 'no', 'DRAIN': '0', 'FIRST_STOP': 'ok',
                 'ENGINE_DELAY': '0', 'RECOVERY_DELAY': '0', 'CHANGE': '', 'RESTORE': '0', 'MANAGED': 'true',
                 'ENGINE': registered, 'RECOVERY': registered, 'INTERRUPT': '', 'AFTER_ENGINE': '113',
                 'AFTER_RECOVERY': '113', **settings})
        expected = 90 if settings.get('INTERRUPT') else (0 if success else 1)
        self.assertEqual(status, expected, (name, settings, events[-5:], errors))
        return [name for name, _ in events]

    def test_real_timer_expires_during_a_slow_operation_and_can_be_cancelled(self):
        # Source only the timing functions without replacing sleep.
        helper = ROOT / 'packaging/scripts/verify-jobs'
        subprocess.run(['/bin/sh', '-c', r"""
            . "$1"
            start_timer 0.05
            /bin/sleep 0.15
            if time_left; then exit 2; fi
            stop_timer
            start_timer 20
            time_left
            stop_timer
            if time_left; then exit 3; fi
            exit 0
        """, 'clock-test', helper], cwd=self.root, timeout=30, check=True)

    def test_progressing_scenario_can_exceed_five_seconds(self):
        command = 'for i in 1 2 3; do echo "$i"; /bin/sleep 1.8; done; echo done'
        status, events, _ = run_scenario('slow', command, cwd=self.root, env={})
        self.assertEqual(status, 0)
        self.assertEqual([step for step, _ in events], ['1', '2', '3', 'done'])
        self.assertGreater(events[-1][1], 5)

    def test_timed_out_fixture_does_not_count_as_an_expected_rejection(self):
        for idle, total in [(0.1, 30), (10, 0.1)]:
            with self.assertRaisesRegex(AssertionError, 'blocked.*idle'):
                run_scenario('blocked', '/bin/sleep 60', cwd=self.root, env={}, idle=idle, total=total)

    def test_slow_polls_consume_elapsed_budget_without_replaying_commands(self):
        log = self.script('preinstall', success=False, TICK_COST='25', ENGINE_DELAY='5')
        self.assertEqual(log.count('wait'), 4)
        self.assertEqual([e for e in log if e in REMOVALS], REMOVALS[:1])
        self.add_app()
        self.add_jobs()
        self.duty.touch()
        log = self.script('postinstall', success=False, TICK_COST='51', RESTORE='3')
        self.assertEqual(log.count('wait'), 2)
        self.assertEqual([e for e in log if e in LOADS], LOADS[:1])
        self.assertTrue(self.duty.exists())

    def test_valid_job_pair_passes_both_real_file_checks(self):
        self.add_app()
        self.add_jobs()
        self.script('preinstall', inspect_jobs=True)
        self.script('postinstall', inspect_jobs=True)

    def test_volume_and_bundle_checks_precede_any_mutation(self):
        self.app.symlink_to('missing')
        for name in ['preinstall', 'postinstall']:
            self.assertEqual(self.script(name, success=False, volume='/Volumes/Secondary'), [])
            self.assertEqual(self.script(name, success=False), [])
        self.app.unlink()
        self.add_app()
        for name in ['preinstall', 'postinstall']:
            self.assertEqual(self.script(name, success=False, FAIL='signature'), ['signature'])

    def test_upgrade_requires_stop_and_durable_restoration_before_removal(self):
        self.add_app()
        recovery = self.root / 'Library/LaunchDaemons/com.ysun.lidkeep.recovery.plist'
        recovery.write_bytes(daemon_files()['recovery'])
        stop = BINARY + ' --stop-services'
        prefix = ['signature', 'resume-' + RECOVERY, stop]
        self.assertEqual(self.script('preinstall', success=False, CONSOLE='0'), prefix[:-1])
        self.assertEqual(self.script('preinstall', success=False, FAIL=stop), prefix + [QUERIES[0]])
        self.assertEqual(self.script('preinstall'), prefix + REMOVED)
        self.assertEqual(self.script('preinstall', success=False, CLAIM='yes'), prefix + CHECK_RECOVERY + DRAIN_ENGINE + [QUERIES[0]])
        log = self.script('preinstall', success=False, WORKERS='0')
        self.assertIn(stop, log)
        self.assertFalse(set(log).intersection(REMOVALS))

    def test_legacy_stop_can_retry_once_only_after_orphan_retirement(self):
        self.add_app()
        self.add_jobs()
        stop = BINARY + ' --stop-services'
        for delay in (1, 3, 10):
            log = self.script('preinstall', FIRST_STOP='fail', ENGINE='113', DRAIN=str(delay))
            self.assertEqual(log.count(stop), 2)
            self.assertEqual(log.count('signature'), 2)
            self.assertEqual(log.count('wait'), delay)
            self.assertNotIn(REMOVALS[0], log)
            self.assertEqual(log[-len(DRAIN_RECOVERY + QUERIES):], DRAIN_RECOVERY + QUERIES)
        for override in ({'ENGINE': '0'}, {'ENGINE': '5'}, {'RECOVERY': '113'}, {'RECOVERY': '5'},
                         {'DRAIN': '0'}, {'DRAIN': '11'}, {'WORKERS': '2'}, {'CHANGE': 'claim'},
                         {'CHANGE': 'reload'}, {'CHANGE': 'replace'}, {'FAIL': stop}):
            with self.subTest(override=override):
                self.duty.unlink(missing_ok=True)
                self.add_jobs()
                settings = dict(FIRST_STOP='fail', ENGINE='113', DRAIN='2')
                log = self.script('preinstall', success=False, **{**settings, **override})
                self.assertEqual(log.count(stop), 2 if override.get('FAIL') else 1)
                self.assertFalse(set(log).intersection(REMOVALS))

    def test_finder_orphans_must_be_idle_and_have_no_pending_duty(self):
        for state in ['0', '2']:
            self.assertEqual(self.script('preinstall', success=False, WORKERS=state), ['workers'])
        self.duty.symlink_to('missing')
        self.assertEqual(self.script('preinstall', success=False), ['workers'] + CHECK_RECOVERY)
        self.duty.unlink()
        self.assertEqual(self.script('preinstall'), ['workers'] + REMOVED)

    def test_only_absence_allows_a_missing_job_or_concurrent_removal(self):
        for engine in ['0', '5', '113']:
            for recovery in ['0', '5', '113']:
                valid = '5' not in (engine, recovery)
                log = self.script('preinstall', success=valid, ENGINE=engine, RECOVERY=recovery)
                expected = [event for event, state in zip(REMOVALS, [engine, recovery]) if state == '0']
                self.assertEqual([event for event in log if event in REMOVALS], expected if valid else [])
                if valid:
                    self.assertEqual(log[-2:], QUERIES)

    def test_removal_requires_observed_absence_even_if_bootout_returns_success(self):
        for index, role in enumerate(['AFTER_ENGINE', 'AFTER_RECOVERY']):
            for recheck in ['0', '5', '113']:
                gone = recheck == '113'
                for fail in ['', REMOVALS[index]]:
                    with self.subTest(role=role, status=recheck, failure=fail):
                        log = self.script('preinstall', success=gone, FAIL=fail, **{role: recheck})
                        expected = REMOVALS if gone else REMOVALS[:index + 1]
                        self.assertEqual([event for event in log if event in REMOVALS], expected)
                        self.assertEqual(log.count('wait'), 100 if recheck == '0' else 0)
                        if gone:
                            self.assertEqual(log, ['workers'] + REMOVED)
                        else:
                            self.assertEqual(log[-1], QUERIES[index])

    def test_retirement_waits_for_each_job_but_never_resubmits_a_stop(self):
        for index, role in enumerate(['ENGINE_DELAY', 'RECOVERY_DELAY']):
            for delay in (1, 2, 99, 100, 101):
                for fail in ['', REMOVALS[index]]:
                    log = self.script('preinstall', success=delay <= 100, FAIL=fail, **{role: str(delay)})
                    remaining = min(delay, 100)
                    start = log.index(REMOVALS[index]) + 1
                    query = QUERIES[index]
                    self.assertEqual(log[start:start + 2 * remaining + 1], [query, 'wait'] * remaining + [query])
                    self.assertEqual(log.count('wait'), remaining)
                    expected = REMOVALS if delay <= 100 else REMOVALS[:index + 1]
                    self.assertEqual([e for e in log if e in REMOVALS], expected)

    def test_late_claim_or_replacement_keeps_recovery_and_reload_blocks_install(self):
        for change in ['claim', 'replace']:
            self.duty.unlink(missing_ok=True)
            self.add_jobs()
            log = self.script('preinstall', success=False, CHANGE=change, ENGINE_DELAY='2')
            self.assertIn(REMOVALS[0], log)
            self.assertNotIn(REMOVALS[1], log)
        self.add_jobs()
        log = self.script('preinstall', success=False, CHANGE='reload', RECOVERY_DELAY='1')
        self.assertEqual(log[-1], QUERIES[0])

    def test_unknown_existing_job_blocks_stop_and_unverified_payload_blocks_both_starts(self):
        self.add_app()
        for role, data in daemon_files().items():
            self.add_jobs()
            file = self.jobs / f'{APP_ID}.{role}.plist'
            for change in ('wrong bytes', 'reformatted', 'writable', 'symlink', 'dangling', 'directory', 'pipe'):
                with self.subTest(role=role, change=change):
                    file.unlink()
                    if change == 'wrong bytes':
                        file.write_bytes(data[:-1] + b' ')
                    elif change == 'reformatted':
                        file.write_bytes(data + b'\n')
                    elif change == 'writable':
                        file.write_bytes(data)
                        file.chmod(0o664)
                    elif change == 'symlink':
                        file.symlink_to(self.scripts / f'{role}.plist')
                    elif change == 'dangling':
                        file.symlink_to('missing')
                    elif change == 'directory':
                        file.mkdir()
                    else:
                        os.mkfifo(file)
                    for stage in ('preinstall', 'postinstall'):
                        self.assertEqual(self.script(stage, success=False, inspect_jobs=True), ['signature'])
                    if change == 'directory':
                        file.rmdir()
                        file.touch()
            file.unlink()
            self.assertEqual(self.script('postinstall', success=False, inspect_jobs=True), ['signature'])

    def test_desktop_readiness_requires_both_services_and_a_verified_app(self):
        self.add_app()
        self.add_jobs()
        common = ['signature', *QUERIES, 'owner-501:admin', 'mode-775', LOADS[0], 'signature',
                  QUERIES[1], QUERIES[0], LOADS[1], 'signature', *QUERIES]
        interactive = common + ['stub_open -g -n ' + APP + ' --args --background',
                                BINARY + ' --verify-installation', 'stub_open ' + APP]
        self.assertEqual(self.script('postinstall'), interactive)
        self.assertEqual(self.script('postinstall', COMMAND_LINE_INSTALL='1'), common)
        self.assertEqual(self.script('postinstall', CONSOLE='0'), ['signature', *QUERIES, 'group-admin'] + common[4:])
        for event in dict.fromkeys(interactive):
            self.assertEqual(self.script('postinstall', success=False, FAIL=event),
                             interactive[:interactive.index(event) + 1])

    def test_both_jobs_and_this_build_must_still_match_after_bootstrap(self):
        self.add_app()
        for mode in ({}, {'COMMAND_LINE_INSTALL': '1'}, {'CONSOLE': '0'}):
            for change in ['unload', 'query_error', 'replace', 'other_app', 'claim']:
                with self.subTest(mode=mode, change=change):
                    self.duty.unlink(missing_ok=True)
                    self.add_jobs()
                    log = self.script('postinstall', success=False, CHANGE=change, **mode)
                    self.assertEqual([event for event in log if event in LOADS], LOADS)
                    self.assertFalse(any('stub_open' in event for event in log))
                    self.assertEqual(log[-1], QUERIES[1] if change in ('unload', 'query_error', 'claim') else 'signature')

    def test_retry_after_each_interrupted_install_step_rebuilds_the_pair_in_order(self):
        # The files were delivered. Re-run both stages with the registrations
        # left by completed commands. The old App's stop has to succeed first.
        self.add_app()
        self.add_jobs()
        installed = self.script('postinstall')
        for index in range(len(installed)):
            with self.subTest(next_step=installed[index], position=index):
                log = self.script('postinstall', success=False, INTERRUPT=str(index + 1))
                self.assertEqual(log, installed[:index + 1])
                completed = log[:-1]
                loaded = [event for event in completed if event in LOADS]
                retry = self.script('preinstall', ENGINE='0' if LOADS[1] in loaded else '113',
                                    RECOVERY='0' if LOADS[0] in loaded else '113')
                self.assertEqual([e for e in retry if e in REMOVALS], REMOVALS[2 - len(loaded):])
                self.assertEqual(retry[-2:], QUERIES)
                self.assertEqual(self.script('postinstall'), installed)

    def test_pending_recovery_can_finish_before_an_interrupted_upgrade_retries(self):
        self.add_app()
        self.add_jobs()
        stop = BINARY + ' --stop-services'
        for engine, recovery in [('113', '113'), ('113', '0'), ('0', '113'), ('0', '0')]:
            for delay in (1, 5, 100):
                with self.subTest(engine=engine, recovery=recovery, delay=delay):
                    self.duty.touch()
                    log = self.script('preinstall', ENGINE=engine, RECOVERY=recovery, RESTORE=str(delay))
                    action = LOADS[0] if recovery == '113' else 'start-' + RECOVERY
                    self.assertEqual(log.count(action), 1)
                    self.assertLess(log.index('protector'), log.index(action))
                    self.assertNotIn(LOADS[1], log)
                    self.assertEqual(log.count('wait'), delay)
                    self.assertLess(log.index(action), log.index('wait'))
                    self.assertLess(max(i for i, e in enumerate(log) if e == 'wait'), log.index(stop))
                    self.assertLess(log.index(stop), log.index(REMOVALS[1]))
                    self.assertEqual(log[-2:], QUERIES)

    def test_repair_needs_a_known_previous_install_and_confirmed_recovery(self):
        self.add_app()
        self.duty.touch()
        for override in ({'FAIL': 'protector'}, {'MANAGED': 'false'}, {'ENGINE': '5'}, {'RECOVERY': '5'},
                         {'FAIL': LOADS[0]}, {'RECOVERY': '0', 'FAIL': 'start-' + RECOVERY},
                         {'RESTORE': '101'}, {'CHANGE': 'disappear'}, {'CHANGE': 'replace'},
                         {'CHANGE': 'other_app'}, {'CHANGE': 'missing'}, {'CHANGE': 'reload'}):
            with self.subTest(override=override):
                self.add_jobs()
                self.duty.touch()
                settings = dict(ENGINE='113', RECOVERY='113', RESTORE='2')
                log = self.script('preinstall', success=False, **{**settings, **override})
                self.assertFalse(set(log).intersection([*REMOVALS, LOADS[1], BINARY + ' --stop-services']))
                if override.get('RESTORE'):
                    self.assertEqual(log.count('wait'), 100)
                    self.assertTrue(self.duty.exists())
                if not ('CHANGE' in override or 'RESTORE' in override or 'FAIL' in override):
                    self.assertNotIn(LOADS[0], log)
        self.add_jobs()
        self.duty.unlink(missing_ok=True)
        self.duty.symlink_to('missing')
        self.assertNotIn(LOADS[0], self.script('preinstall', success=False, ENGINE='113', RECOVERY='113'))
        self.duty.unlink()
        self.duty.touch()
        (self.jobs / f'{APP_ID}.recovery.plist').unlink()
        self.assertNotIn(LOADS[0], self.script('preinstall', success=False, ENGINE='113', RECOVERY='113'))

    def test_installed_recovery_must_finish_before_starting_the_writer(self):
        self.add_app()
        for delay in (1, 100, 101):
            self.add_jobs()
            self.duty.touch()
            log = self.script('postinstall', success=delay <= 100, RESTORE=str(delay))
            self.assertEqual(log.count('wait'), min(delay, 100))
            self.assertLess(log.index(LOADS[0]), log.index('wait'))
            if delay > 100:
                self.assertNotIn(LOADS[1], log)
                self.assertTrue(self.duty.exists())
            else:
                self.assertLess(max(i for i, e in enumerate(log) if e == 'wait'), log.index(LOADS[1]))
        for change in ('disappear', 'replace', 'other_app', 'missing', 'reload'):
            self.add_jobs()
            self.duty.touch()
            log = self.script('postinstall', success=False, CHANGE=change, RESTORE='2')
            self.assertNotIn(LOADS[1], log)
            self.assertFalse(any('stub_open' in event for event in log))

    def test_existing_or_unknown_jobs_block_payload_handoff(self):
        self.add_app()
        self.add_jobs()
        for job in ('ENGINE', 'RECOVERY'):
            for state in ('5', '0'):
                log = self.script('postinstall', success=False, **{job: state})
                self.assertFalse(set(log).intersection(LOADS))
                self.assertFalse(any(e.startswith('owner-') for e in log))

    def test_a_live_pair_uses_normal_shutdown_and_does_not_restart_recovery(self):
        self.add_app()
        for managed in (False, True):
            if managed:
                self.add_jobs()
            self.duty.touch()
            log = self.script('preinstall', WORKERS='0', CHANGE='stop')
            self.assertNotIn('start-' + RECOVERY, log)
            self.assertNotIn(LOADS[0], log)
            self.assertLess(log.index(BINARY + ' --stop-services'), log.index(REMOVALS[0]))

    def test_interrupted_repair_resumes_from_observed_state(self):
        self.add_app()
        self.add_jobs()
        self.duty.touch()
        actions = self.script('preinstall', ENGINE='113', RECOVERY='113', RESTORE='2')
        for index in range(actions.index(LOADS[0]), actions.index(BINARY + ' --stop-services') + 1):
            self.duty.touch()
            self.script('preinstall', success=False, ENGINE='113', RECOVERY='113', RESTORE='2',
                        INTERRUPT=str(index + 1))
            loaded = index > actions.index(LOADS[0])
            pending = self.duty.exists()
            retry = self.script('preinstall', ENGINE='113', RECOVERY='0' if loaded else '113', RESTORE='2')
            self.assertEqual(LOADS[0] in retry, not loaded)
            self.assertEqual(('start-' + RECOVERY) in retry, loaded and pending)
            self.assertNotIn(LOADS[1], retry)
            self.assertFalse(self.duty.exists())
            self.assertEqual(retry[-2:], QUERIES)
