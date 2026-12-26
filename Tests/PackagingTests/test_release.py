# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Exercise release ordering against a local Git remote, with no network or installed App."""
from contextlib import ExitStack, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import release as flow


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        use = stack.enter_context
        use(patch.dict(os.environ, GIT_ALLOW_PROTOCOL='file', GIT_CONFIG_GLOBAL=os.devnull,
                       GIT_AUTHOR_NAME='test', GIT_COMMITTER_NAME='test',
                       GIT_AUTHOR_EMAIL='test@example.invalid', GIT_COMMITTER_EMAIL='test@example.invalid'))
        directory = Path(use(tempfile.TemporaryDirectory())).resolve()
        self.remote = directory / 'remote.git'
        root = directory / 'project'
        for name, data, executable in flow.source_files(flow.PROJECT):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            path.chmod(0o755 if executable else 0o644)
        use(patch.object(flow, 'PROJECT', root))
        use(patch.object(flow.updates, 'PROJECT', root))
        flow.git('init', '-q', '-b', 'main')
        flow.git('init', '-q', '--bare', str(self.remote))
        flow.git('remote', 'add', 'origin', str(self.remote))
        flow.git('add', '-f', '.')
        flow.git('commit', '-qm', 'public source')
        flow.git('push', '-q', 'origin', 'main')
        self.base = flow.git('rev-parse', 'HEAD')
        info = plistlib.loads((root / 'Resources/Info.plist').read_bytes())
        series, patch_number = info['CFBundleShortVersionString'].rsplit('.', 1)
        self.version = f'{series}.{int(patch_number) + 1}'
        self.tag = f"installer-{self.version}-{int(info['CFBundleVersion']) + 1}"
        with self.assertRaisesRegex(ValueError, 'origin'):
            flow.check_origin()
        use(patch.object(flow, 'check_origin'))
        self.commands = use(patch.object(flow.installer, 'run'))
        use(patch.object(flow.installer, 'package'))
        use(patch.object(flow.installer, 'notarize', side_effect=self.package))
        use(patch.object(flow.installer.generate_update_feed, 'export_feed'))
        self.update = use(patch.object(flow.updates, 'main'))
        use(patch.object(flow.updates, 'gh', side_effect=self.github))
        use(patch.object(flow.updates, 'download', side_effect=self.source_zip))
        self.download = use(patch.object(flow.updates, 'wait_for_download', side_effect=self.public_download))
        self.preview = use(redirect_stdout(io.StringIO()))
        self.assets = {}
        self.releases = []
        self.interrupt = False

    def remote_commit(self, ref):
        return flow.git('--git-dir', str(self.remote), 'rev-parse', ref)

    def package(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.with_suffix('.build.json').write_text(json.dumps({'source_commit': flow.git('rev-parse', 'HEAD')}))
        path.write_bytes(b'test installer')
        path.with_suffix('.pkg.sha256').write_text(f'{flow.file_sha256(path)}  {path.name}\n')

    def source_zip(self, url, destination):
        self.assertTrue(url.endswith('/' + self.tag + '.zip'))
        flow.git('--git-dir', str(self.remote), 'archive', '--format=zip', '--prefix=LidKeep/',
                 '-o', str(destination), self.tag)
        return True

    def github(self, command, endpoint, *args, data=None):
        self.assertEqual(command, 'api')
        if '/commits/refs/tags/' in endpoint:
            return self.remote_commit(endpoint.split('/commits/')[1])
        if endpoint == '--hostname':
            path = Path(args[-1])
            self.assertTrue(self.releases[0]['draft'])
            self.assertNotIn(path.name, self.assets)
            self.assets[path.name] = path.read_bytes()
            asset = dict(name=path.name, state='uploaded', digest='sha256:' + flow.file_sha256(path))
            self.releases[0]['assets'].append(asset)
            if self.interrupt:
                raise TimeoutError('upload')
            return json.dumps(asset)
        if 'POST' in args:
            self.assertFalse(self.releases)
            self.releases.append(dict(json.loads(data), id=42, prerelease=False, assets=[]))
            return json.dumps(self.releases[0])
        if 'PATCH' in args:
            self.assertEqual(len(self.assets), 2)
            self.releases[0].update(json.loads(data))
            return ''
        self.assertEqual(endpoint, flow.API + '/releases')
        return json.dumps([self.releases])

    def public_download(self, url, digest):
        self.assertFalse(self.releases[0]['draft'])
        self.assertFalse(self.update.called)
        self.assertEqual(self.remote_commit('main'), self.base)
        self.assertEqual(hashlib.sha256(self.assets[url.split('/')[-1]]).hexdigest(), digest)

    def test_preview_and_conflicts_leave_source_untouched(self):
        flow.release(self.version, '', dry_run=True)
        self.assertIn(self.tag, self.preview.getvalue())
        self.assertEqual(flow.git('status', '--porcelain'), '')
        self.assertEqual(flow.git('rev-parse', 'HEAD'), self.base)
        self.assertEqual(flow.git('tag'), '')
        flow.git('tag', self.tag, self.base)
        with self.assertRaisesRegex(ValueError, '同名'):
            flow.release(self.version, '')
        flow.git('push', '-q', 'origin', 'refs/tags/' + self.tag)
        with self.assertRaisesRegex(ValueError, '已发布'):
            flow.release(self.version, '')
        self.commands.assert_not_called()
        self.update.assert_not_called()

    def test_interrupted_upload_reuses_commit_and_assets_before_notifying_users(self):
        self.interrupt = True
        with self.assertRaises(TimeoutError):
            flow.release(self.version, '改进下载')
        commit = self.remote_commit(self.tag)
        self.assertEqual(self.remote_commit('main'), self.base)
        self.update.assert_not_called()
        self.interrupt = False
        flow.release(self.version, '改进下载')
        self.assertEqual(self.commands.call_count, 2)  # Quality and runtime checks ran once each.
        self.assertFalse((flow.PROJECT / '.local/rollback').exists())
        self.assertEqual(flow.updated_documents(flow.PROJECT), {})
        self.assertEqual(self.remote_commit('main'), commit)
        self.assertEqual(flow.git('rev-parse', 'HEAD'), commit)
        self.assertEqual(self.download.call_count, 2)
        self.update.assert_called_once_with()

    def test_download_failure_holds_main_and_different_bytes_never_replace_a_release(self):
        self.download.side_effect = TimeoutError('download')
        with self.assertRaises(TimeoutError):
            flow.release(self.version, '')
        self.releases[0]['assets'][0]['digest'] = 'different'
        with self.assertRaisesRegex(ValueError, '同名'):
            flow.release(self.version, '')
        self.assertEqual(self.remote_commit('main'), self.base)
        self.update.assert_not_called()

    def test_retry_after_feed_failure_keeps_the_published_installation(self):
        self.update.side_effect = TimeoutError('feed')
        with self.assertRaises(TimeoutError):
            flow.release(self.version, '')
        self.base = self.remote_commit(self.tag)
        self.assertEqual(self.remote_commit('main'), self.base)
        self.update.reset_mock(side_effect=True)
        flow.release(self.version, '')
        self.update.assert_called_once_with()
        self.assertEqual(len(self.releases), 1)
        self.assertEqual(flow.git('rev-parse', 'HEAD'), self.base)
        self.assertEqual(self.commands.call_count, 2)
