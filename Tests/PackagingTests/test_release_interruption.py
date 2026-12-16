# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Abruptly stop isolated writers. No notary, keychain, GitHub or installed App access."""
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'script'))
sys.path.insert(0, str(ROOT / 'packaging'))
import generate_update_feed as feed
import notarization as notary
import release_candidate as candidate
import release_files as files
import release_installer as installer
from validation import file_sha256, read_receipt

INFO = {'CFBundleShortVersionString': '1.0', 'CFBundleVersion': '23'}
MANIFEST = {'version': '1.0', 'build': '23', 'source_commit': 'a' * 40, 'source_sha256': {'app': 'tested'}}
ARTIFACTS = {'.app.zip': b'signed app', '.zip': b'first update', '.pkg': b'first installer'}
EXIT = 84


def target(root):
    return root / 'dist/releases' / (candidate.release_stem(INFO) + '.pkg')


def interrupt_at(destination, boundary):
    """Exit after the syscall, without Python's exceptions, context managers or rollback."""
    def wrap(fn, index):
        def call(*args, **kwargs):
            value = fn(*args, **kwargs)
            if Path(args[index]) == destination.parent / boundary:
                os._exit(EXIT)
            return value
        return call
    files.install_directory = wrap(files.install_directory, 1)
    os.link = wrap(os.link, 1)
    notary.atomic_write = wrap(notary.atomic_write, 0)


def prepare(root, phase):
    destination = target(root)
    destination.parent.mkdir(parents=True, exist_ok=True)
    output = candidate.APP_OUTPUTS if phase == 'app' else candidate.INSTALLER_OUTPUTS
    if phase == 'app':
        record = dict(MANIFEST, team=candidate.SIGNING_TEAM_ID, installer_managed=True,
                      archive_update_channel=candidate.build_pkg.archive_update_channel(),
                      quality_inputs={'fixture': 'current'})
    else:
        record = read_receipt(destination.with_suffix('.build.json'))
        record['installed_binary_sha256'] = {'App': 'signed'}
    with tempfile.TemporaryDirectory(dir=root) as work:
        for suffix, key in output.items():
            path = Path(work) / destination.with_suffix(suffix).name
            path.write_bytes(ARTIFACTS[suffix])
            record[key] = file_sha256(path)
        files.commit(destination, MANIFEST, record, Path(work))


def accept_app(destination):
    archive = destination.with_suffix('.app.zip')
    receipt = {'id': '11111111-1111-1111-1111-111111111111', 'input_sha256': file_sha256(archive), 'status': 'Accepted'}
    archive.with_name(archive.name + '.notary.json').write_text(json.dumps(receipt))


class ReleaseInterruptionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='LidKeep release ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.destination = target(self.root)
        self.stub(candidate, 'quality_inputs', return_value={'fixture': 'current'})
        self.stub(installer, 'quality_inputs', return_value={'fixture': 'current'})
        self.stub(installer, 'PROJECT', self.root)
        self.stub(installer, 'preflight', return_value=(MANIFEST, INFO, 'app', 'team'))
        self.stub(installer, 'installer_identity', return_value='installer')
        self.stub(installer, 'run')
        self.payload = self.stub(candidate, 'validate_update_archive')
        self.stub(candidate, 'subprocess')
        self.stub(installer.build_pkg, 'set_file_icon')
        self.sign = self.stub(installer.build_pkg, 'build', side_effect=AssertionError('unexpected rebuild'))
        self.submit = self.stub(notary, 'notarize_app_archive', side_effect=AssertionError('unexpected upload'))
        self.notarize = self.stub(notary, 'notarize')
        self.stub(installer, 'print', create=True)

    def stub(self, obj, name, *args, **kwargs):
        edit = patch.object(obj, name, *args, **kwargs)
        self.addCleanup(edit.stop)
        return edit.start()

    def interrupt(self, root, phase, boundary):
        result = subprocess.run([sys.executable, '-B', __file__, 'interrupt', root, phase, boundary],
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, EXIT, result.stderr)
        self.assertTrue(files.pending(target(root)).exists())

    def test_process_death_after_every_commit_step_resumes_the_original_bytes(self):
        for phase, outputs in [('app', candidate.APP_OUTPUTS), ('installer', candidate.INSTALLER_OUTPUTS)]:
            paths = [self.destination.with_suffix(k + ext).name for k in outputs for ext in ('.sha256', '')]
            for index, boundary in enumerate([files.pending(self.destination).name, *paths,
                                              self.destination.with_suffix('.build.json').name]):
                with self.subTest(phase=phase, after=boundary):
                    root = self.root / (phase + str(index))
                    dest = target(root)
                    if phase == 'installer':
                        prepare(root, 'app')
                        accept_app(dest)
                    self.interrupt(root, phase, boundary)
                    originals = {p.name: p.stat().st_ino for p in files.pending(dest).iterdir() if p.name in paths}
                    with patch.object(installer, 'PROJECT', root):
                        if phase == 'app':
                            installer.package()
                        else:
                            installer.notarize(dest)
                    self.assertFalse(files.pending(dest).exists())
                    self.assertFalse(files.resume(dest, MANIFEST))
                    record = candidate.release_record(dest, MANIFEST)
                    for name, ino in originals.items():
                        self.assertEqual((dest.parent / name).stat().st_ino, ino)
                    for suffix, key in outputs.items():
                        path = dest.with_suffix(suffix)
                        self.assertEqual(path.read_bytes(), ARTIFACTS[suffix])
                        self.assertEqual(record[key], hashlib.sha256(ARTIFACTS[suffix]).hexdigest())
                        notary.verified_artifact(path, record[key])
        self.assertEqual(self.payload.call_count, 6)
        self.assertEqual(self.notarize.call_count, 6)
        self.submit.assert_not_called()
        self.sign.assert_not_called()

    def test_corrupt_or_conflicting_pending_output_never_publishes_a_partial_batch(self):
        for action in ('pending', 'foreign', 'link', 'approval', 'inputs', 'extra'):
            with self.subTest(action=action):
                root = self.root / action
                dest = target(root)
                prepare(root, 'app')
                accept_app(dest)
                stage = files.pending(dest)
                self.interrupt(root, 'installer', stage.name)
                if action == 'pending':
                    (stage / dest.name).write_bytes(b'unapproved')
                elif action == 'foreign':
                    dest.write_bytes(b'unrelated')
                elif action == 'link':
                    dest.symlink_to('missing')
                elif action == 'approval':
                    dest.with_suffix('.app.zip').write_bytes(b'replaced')
                elif action == 'extra':
                    (stage / 'unknown').touch()
                manifest = dict(MANIFEST, build='24') if action == 'inputs' else MANIFEST
                with self.assertRaises(ValueError):
                    files.resume(dest, manifest)
                self.assertTrue(stage.is_dir())
                self.assertFalse(dest.with_suffix('.zip').exists())
                if action == 'foreign': self.assertEqual(dest.read_bytes(), b'unrelated')
                if action == 'link': self.assertTrue(dest.is_symlink())

    def test_only_a_complete_matching_pair_can_reach_the_notary_or_feed(self):
        dest = self.destination
        prepare(self.root, 'app')
        accept_app(dest)
        with self.assertRaisesRegex(ValueError, '尚未完成'):
            candidate.verify_delivery(dest, candidate.release_record(dest, MANIFEST), INFO, accepted=True)
        prepare(self.root, 'installer')
        self.payload.side_effect = ValueError('mismatched payload')
        with self.assertRaisesRegex(ValueError, 'mismatched payload'):
            installer.notarize(dest)
        self.notarize.assert_not_called()
        self.payload.reset_mock()
        with self.assertRaisesRegex(ValueError, '尚未通过公证'):
            candidate.verify_delivery(dest, candidate.release_record(dest, MANIFEST), INFO, accepted=True)
        self.payload.assert_not_called()

    def test_lost_or_unrelated_outputs_never_trigger_automatic_replacement(self):
        dest = self.destination
        prepare(self.root, 'app')
        accept_app(dest)
        update = dest.with_suffix('.zip')
        update.write_bytes(b'other build')
        with self.assertRaises(ValueError): installer.notarize(dest)
        self.assertEqual(update.read_bytes(), b'other build')
        update.unlink()
        prepare(self.root, 'installer')
        dest.unlink()
        with self.assertRaises(ValueError): installer.notarize(dest)
        self.assertEqual(update.read_bytes(), ARTIFACTS['.zip'])
        self.notarize.assert_not_called()
        self.submit.assert_not_called()
        self.sign.assert_not_called()

    def test_only_one_concurrent_writer_can_reserve_the_destination(self):
        first, second = self.root / 'first', self.root / 'second'
        for source in (first, second):
            source.mkdir()
            (source / 'name').write_text(source.name)
        dest = self.root / 'out'
        start = Barrier(2)

        def compete(source):
            start.wait(timeout=5)
            try:
                files.install_directory(source, dest)
                return True
            except FileExistsError:
                return False

        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(compete, [first, second]))
        self.assertEqual(sum(results), 1)
        winner, loser = (first, second) if results[0] else (second, first)
        self.assertEqual((dest / 'name').read_text(), winner.name)
        self.assertEqual((loser / 'name').read_text(), loser.name)

    def test_feed_directory_is_always_a_complete_old_or_new_pair(self):
        parent = self.root / 'dist'
        output = parent / 'update-feed'
        parent.mkdir()

        def stage(folder):
            (folder / 'new.zip').write_bytes(b'new')
            return 'tool', None, None, MANIFEST['source_commit']

        def write(folder, tool, item, previous):
            self.assertEqual(previous, b'old')
            (folder / feed.FEED_FILE).write_bytes(b'new')

        def read_pair():
            return {p.name: p.read_bytes() for p in output.iterdir()}

        def swap(source, dest, *, replace):
            self.assertTrue(replace)
            self.assertEqual(read_pair(), old)
            files.install_directory(source, dest, replace=replace)
            self.assertEqual(read_pair(), new)
            raise InterruptedError('after swap')

        self.stub(feed, 'PROJECT', self.root)
        self.stub(feed, 'prepare_update', side_effect=stage)
        self.stub(feed, 'write_feed', side_effect=write)
        old = {feed.FEED_FILE: b'old', 'old.zip': b'old'}
        new = {feed.FEED_FILE: b'new', 'new.zip': b'new'}
        output.mkdir()
        for name, data in old.items(): (output / name).write_bytes(data)
        for stop, expected in [(InterruptedError('before swap'), old), (swap, new)]:
            with patch.object(feed, 'install_directory', side_effect=stop), self.assertRaises(InterruptedError):
                feed.export_feed()
            self.assertEqual(read_pair(), expected)


if __name__ == '__main__' and sys.argv[1:2] == ['interrupt']:
    root, phase, boundary = sys.argv[2:]
    interrupt_at(target(Path(root)), boundary)
    with patch.object(candidate, 'quality_inputs', return_value={'fixture': 'current'}):
        prepare(Path(root), phase)
    raise RuntimeError('Expected interruption did not occur')
