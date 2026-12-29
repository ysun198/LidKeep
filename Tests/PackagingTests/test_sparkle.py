# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Exercise real Sparkle and the app's update adapter inside disposable bundles."""
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
from threading import Thread
import time
import unittest
import uuid
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'packaging'), str(ROOT / 'script')]
import generate_update_feed as feed
from app_bundle import sparkle_framework
from sign_sparkle_framework import current_version, sign_sparkle_framework, strip_sparkle_sdk
from validation import file_sha256


class Appcast(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append(self.path)
        if self.path not in self.server.files:
            self.send_error(404)
            return
        data = self.server.files[self.path]
        self.send_response(200)
        self.send_header('Content-Type', 'application/xml' if self.path.endswith('.xml') else 'application/zip')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        if self.path.endswith('.zip'):
            if self.server.delay:
                time.sleep(self.server.delay)
            if self.server.truncate:
                data = data[:len(data) // 2]
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def clear_probes(names):
    # cfprefsd may flush an empty plist asynchronously after the probe exits.
    library = Path.home() / 'Library'
    pending = {library / 'Preferences' / (name + '.plist') for name in names}
    until = time.monotonic() + 10
    while pending and time.monotonic() < until:
        for path in list(pending):
            if path.is_file() and not path.is_symlink() and plistlib.loads(path.read_bytes()) == {}:
                path.unlink(missing_ok=True)
                pending.remove(path)
        if pending: time.sleep(0.1)
    for name in names:
        for folder in ('Caches', 'HTTPStorages'):
            shutil.rmtree(library / folder / name, ignore_errors=True)


def contents(bundle):
    return {p.relative_to(bundle): file_sha256(p) for p in bundle.rglob('*') if p.is_file()}


def instrument_installer(framework, directory):
    # Polling a running helper can miss Sparkle's first message. Only the
    # disposable, ad hoc fixture holds the installer at its entry point.
    executable = current_version(framework) / 'Autoupdate'
    installer = executable.with_name('FixtureAutoupdate')
    executable.rename(installer)
    markers = {'STALL': directory / 'stall', 'WAITING': directory / 'waiting', 'INSTALLER': installer}
    defines = [f'-D{name}={json.dumps(str(value))}' for name, value in markers.items()]
    subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', *defines, Path(__file__).with_name('FixtureInstaller.c'),
                    '-o', executable], check=True)
    sign_sparkle_framework(framework, '-', False)


class SparkleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix='lidkeep-feed-')
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        cls.binary = cls.root / 'FeedProbe'
        framework = sparkle_framework(ROOT)
        subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-swift-version', '6', '-warnings-as-errors',
                        '-F', framework.parent, '-Xlinker', '-rpath', '-Xlinker', '@executable_path/../Frameworks',
                        '-Xlinker', '-rpath', '-Xlinker', framework.parent,
                        ROOT / 'Sources/LidKeepSystem/Power/ContinuousTime.swift',
                        ROOT / 'Sources/LidKeepApp/App/ApplicationHandoff.swift',
                        ROOT / 'Sources/LidKeepApp/App/ApplicationLaunch.swift',
                        ROOT / 'Sources/LidKeepApp/Models/PreferenceStore.swift',
                        ROOT / 'Sources/LidKeepApp/Updates/LidKeepUpdater.swift',
                        Path(__file__).with_name('FeedProbe.swift'), '-o', cls.binary], check=True)
        cls.runtime = cls.root / 'Sparkle.framework'
        subprocess.run(['/usr/bin/ditto', framework, cls.runtime], check=True)
        strip_sparkle_sdk(cls.runtime)
        sign_sparkle_framework(cls.runtime, '-', False)
        cls.names = []
        cls.addClassCleanup(clear_probes, cls.names)
        policy = plistlib.loads((ROOT / 'Resources/Info.plist').read_bytes())
        cls.policy = {k: v for k, v in policy.items() if (k.startswith('SU') and k != 'SUDefaultsDomain') or k.startswith('LS')}

    def setUp(self):
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Appcast)
        self.server.files = {}
        self.server.requests = []
        self.server.truncate = False
        self.server.delay = 0
        self.addCleanup(self.server.server_close)
        Thread(target=self.server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True).start()
        self.addCleanup(self.server.shutdown)
        self.endpoint = f'http://127.0.0.1:{self.server.server_port}'
        self.seed = os.urandom(32)
        self.key = self.sign(self.binary)[0]
        self.archive = self.root / 'sample.zip'

    def sign(self, path, seed=None):
        return subprocess.check_output([self.binary, 'sign', path], input=seed or self.seed).decode().splitlines()

    def signed_feed(self, channel='fixture', invalid_signature=False):
        info = dict(CFBundleVersion='2', CFBundleShortVersionString='2.0', LSMinimumSystemVersion='15.0')
        record = dict(pub_date='Mon, 01 Dec 2025 12:00:00 GMT', archive_update_channel=channel)
        signature = self.sign(self.archive, os.urandom(32) if invalid_signature else self.seed)[1]
        item = feed.release_item(info, record, self.archive, signature)
        if channel is None:
            item.remove(item.find('{' + feed.SPARKLE_NS + '}channel'))
        item.find('enclosure').set('url', self.endpoint + '/sample.zip')
        tree = ET.fromstring('<rss version="2.0"><channel><title>Fixture</title></channel></rss>')
        tree.find('channel').append(item)
        xml = ET.tostring(tree, encoding='utf-8', xml_declaration=True)
        path = self.root / 'appcast.xml'
        path.write_bytes(xml)
        signature = self.sign(path)[1]
        return xml + f'<!-- sparkle-signatures:\nedSignature: {signature}\nlength: {len(xml)}\n-->\n'.encode()

    def new_id(self):
        name = 'local.lidkeepcheck.' + str(uuid.uuid4())
        self.names.append(name)
        return name

    def bundle(self, name, version, install, *, stall=False):
        app = self.root / name / version / 'FeedProbe.app'
        contents = app / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        shutil.copy2(self.binary, contents / 'MacOS' / self.binary.name)
        config = dict(self.policy, CFBundleExecutable=self.binary.name, CFBundleName='FeedProbe', CFBundleIdentifier=name,
                      CFBundleVersion=version, CFBundleShortVersionString=version + '.0', CFBundlePackageType='APPL',
                      SUPublicEDKey=self.key,
                      SUFeedURL=self.endpoint + '/appcast.xml', SUEnableAutomaticChecks=False)
        if not install:
            config['SUAutomaticallyUpdate'] = False
        (contents / 'Info.plist').write_bytes(plistlib.dumps(config))
        if install:
            framework = contents / 'Frameworks/Sparkle.framework'
            subprocess.run(['/usr/bin/ditto', self.runtime, framework], check=True)
            if stall:
                instrument_installer(framework, app.parent)
            subprocess.run(['/usr/bin/codesign', '--force', '-s', '-', '--timestamp=none', app], check=True)
        return app

    def run_probe(self, app, mode):
        result = subprocess.run([app / 'Contents/MacOS' / self.binary.name, mode], timeout=30,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def launch_event(self, app):
        trace = app.parent / 'launch.txt'
        deadline = time.monotonic() + 12
        while not trace.is_file() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(trace.is_file(), 'The test app did not report a launch')
        value = trace.read_text().rsplit(' ', 1)
        trace.unlink()
        return value

    def assert_quiet_until_reopen(self, app, reason):
        event, pid = self.launch_event(app)
        self.assertEqual(event, reason + ' quiet')
        subprocess.run(['/usr/bin/open', app], check=True, timeout=10)
        self.assertEqual(self.launch_event(app), ['reopen', pid])

    def test_install_launch_then_reopen_and_ordinary_cold_open(self):
        app = self.bundle(self.new_id(), '1', True)
        pid = self.run_probe(app, 'handoff')
        self.assertTrue(pid.isdigit())
        self.assert_quiet_until_reopen(app, '后台启动')
        subprocess.run(['/usr/bin/open', '-n', app], check=True, timeout=10)
        self.assertEqual(self.launch_event(app)[0], '主动打开 show')
        print('\nSPARKLE_PROBE launch_routing', flush=True)

    def test_single_instance_handoff(self):
        name = self.new_id()
        apps = [self.bundle(name, version, True) for version in ('1', '2')]
        previous = None
        for step in range(100):
            app = apps[step % 2]
            pid = self.run_probe(app, 'handoff')
            self.assertNotEqual(pid, previous)
            self.assertEqual(self.launch_event(app), ['后台启动 quiet', pid])
            if step == 0:
                other = apps[1] / 'Contents/MacOS' / self.binary.name
                blocked = subprocess.run([other, 'occupied'], timeout=5, capture_output=True)
                self.assertEqual(blocked.returncode, 1)
                self.assertFalse((app.parent / 'launch.txt').exists())
            subprocess.run(['/usr/bin/open', app], check=True, timeout=10)
            self.assertEqual(self.launch_event(app), ['reopen', pid])
            previous = pid
        print('\nSPARKLE_PROBE single_instance_handoff', flush=True)

    def test_signed_swap_relaunches_quietly_until_reopened(self):
        app, replacement = self.prepare_update()
        self.run_probe(app, 'restart')
        self.assert_installed(app, replacement)
        self.assert_quiet_until_reopen(app, '更新重启')
        print('\nSPARKLE_PROBE quiet_relaunch', flush=True)

    def test_channel_and_signed_feed_after_prolonged_validation_failure(self):
        self.archive.write_bytes(b'never downloaded')
        signed = self.signed_feed()

        def probe(data, channel='fixture', version='1'):
            self.server.files['/appcast.xml'] = data
            return self.run_probe(self.bundle(self.new_id(), version, False), channel)

        self.assertEqual(probe(signed), '0 1 2')
        self.assertEqual(probe(signed, channel='other'), '1001 1 none')
        self.assertEqual(probe(signed, version='2'), '1001 1 none')
        self.assertEqual(probe(signed.replace(b'Fixture', b'Changed')), '1000 -1 none')
        self.assertEqual(self.server.requests, ['/appcast.xml'] * 4)
        print('\nSPARKLE_PROBE signed_feed', flush=True)

    def prepare_update(self, channel='fixture', invalid_signature=False, *, stall=False):
        name = self.new_id()
        app = self.bundle(name, '1', True, stall=stall)
        replacement = self.bundle(name, '2', True)
        self.archive.unlink(missing_ok=True)
        subprocess.run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', replacement, self.archive],
                       check=True)
        self.server.files = {'/appcast.xml': self.signed_feed(channel, invalid_signature),
                             '/sample.zip': self.archive.read_bytes()}
        return app, replacement

    def assert_installed(self, app, replacement):
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            info = app / 'Contents/Info.plist'
            if info.exists() and plistlib.loads(info.read_bytes())['CFBundleVersion'] == '2':
                break
            time.sleep(0.05)
        self.assert_intact(app, contents(replacement))

    def assert_intact(self, app, target):
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True)
        self.assertEqual(contents(app), target)

    def exercise_update(self, channel='fixture', invalid_signature=False, truncate=False):
        app, replacement = self.prepare_update(channel, invalid_signature)
        self.server.truncate = truncate
        previous = contents(app)
        result = self.run_probe(app, 'install')
        self.assertEqual(self.server.requests[0], '/appcast.xml')
        self.assertEqual('/sample.zip' in self.server.requests, channel == 'fixture')
        if invalid_signature:
            self.assertEqual(result, '更新验证失败')
        elif truncate:
            self.assertEqual(result, '更新下载失败')
        elif channel != 'fixture':
            self.assertEqual(result, '暂时无法检查更新')
        else:
            self.assertEqual(result, 'ready 2')
            self.assert_installed(app, replacement)
            return
        self.assert_intact(app, previous)

    def test_helper_timeout_preserves_the_app_and_allows_manual_retry(self):
        app, replacement = self.prepare_update(stall=True)
        previous = contents(app)
        stall, waiting = app.parent / 'stall', app.parent / 'waiting'
        stall.touch()
        try:
            self.assertEqual(self.run_probe(app, 'install'), '未能准备更新')
            self.assertTrue(waiting.exists(), 'The installer did not stay blocked until the failure callback')
        finally:
            stall.unlink(missing_ok=True)
        deadline = time.monotonic() + 5
        while waiting.exists() and time.monotonic() < deadline:
            time.sleep(.05)
        self.assertFalse(waiting.exists(), 'Fixture installer failed to retire')
        self.assert_intact(app, previous)
        self.server.requests.clear()
        self.assertEqual(self.run_probe(app, 'install'), 'ready 2')
        self.assertIn('/appcast.xml', self.server.requests)
        self.assert_installed(app, replacement)
        print('\nSPARKLE_PROBE helper_retry', flush=True)

    def test_download_longer_than_five_seconds_can_finish(self):
        self.server.delay = 6
        self.exercise_update()
        print('\nSPARKLE_PROBE delayed_download', flush=True)

    def test_verified_archive_installs_on_quit(self):
        self.exercise_update()
        print('\nSPARKLE_PROBE verified_swap', flush=True)

    def test_wrong_archive_signature_keeps_previous_app(self):
        self.exercise_update(invalid_signature=True)
        print('\nSPARKLE_PROBE signature_rejected', flush=True)

    def test_interrupted_download_keeps_previous_app(self):
        self.exercise_update(truncate=True)
        print('\nSPARKLE_PROBE truncated', flush=True)

    def test_untagged_update_is_rejected_before_download(self):
        self.exercise_update(channel=None)
        print('\nSPARKLE_PROBE untagged', flush=True)
