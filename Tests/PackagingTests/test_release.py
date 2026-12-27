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
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import app_bundle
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
        self.update = use(patch.object(flow.updates, 'main', return_value=True))
        self.prune_symbols = use(patch.object(flow, 'prune_debug_symbols'))
        use(patch.object(flow.updates, 'gh', side_effect=self.github))
        use(patch.object(flow.updates, 'download', side_effect=self.source_zip))
        self.download = use(patch.object(flow.updates, 'wait_for_download', side_effect=self.public_download))
        self.preview = use(redirect_stdout(io.StringIO()))
        self.assets = {}
        self.releases = []
        self.interrupt = False

    def assets_stem(self):
        return next(Path(name).stem for name in self.assets if name.endswith('.pkg'))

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
        self.prune_symbols.assert_not_called()

    def test_interrupted_upload_reuses_commit_and_assets_before_notifying_users(self):
        self.interrupt = True
        with self.assertRaises(TimeoutError):
            flow.release(self.version, '改进下载')
        commit = self.remote_commit(self.tag)
        self.assertEqual(self.remote_commit('main'), self.base)
        self.update.assert_not_called()
        self.prune_symbols.assert_not_called()
        self.interrupt = False
        flow.release(self.version, '改进下载')
        self.assertEqual(self.commands.call_count, 2)
        self.commands.assert_called_with(sys.executable, '-B', flow.PROJECT / 'script/validate_runtime.py', '--release')
        self.assertFalse((flow.PROJECT / '.local/rollback').exists())
        self.assertEqual(flow.updated_documents(flow.PROJECT), {})
        self.assertEqual(self.remote_commit('main'), commit)
        self.assertEqual(flow.git('rev-parse', 'HEAD'), commit)
        self.assertEqual(self.download.call_count, 2)
        self.update.assert_called_once_with(verified_source=(self.assets_stem(), self.remote_commit(self.tag)))

    def test_download_failure_holds_main_and_different_bytes_never_replace_a_release(self):
        self.download.side_effect = TimeoutError('download')
        with self.assertRaises(TimeoutError):
            flow.release(self.version, '')
        self.releases[0]['assets'][0]['digest'] = 'different'
        with self.assertRaisesRegex(ValueError, '同名'):
            flow.release(self.version, '')
        self.assertEqual(self.remote_commit('main'), self.base)
        self.update.assert_not_called()
        self.prune_symbols.assert_not_called()

    def test_retry_after_feed_failure_keeps_the_published_installation(self):
        self.update.side_effect = TimeoutError('feed')
        with patch.object(flow, 'prune_installers') as prune, patch.object(
            flow.installer.release_files, 'prune_previous'
        ) as local:
            with self.assertRaises(TimeoutError):
                flow.release(self.version, '')
            prune.assert_not_called()
            local.assert_not_called()
            self.prune_symbols.assert_not_called()
        self.base = self.remote_commit(self.tag)
        self.assertEqual(self.remote_commit('main'), self.base)
        self.update.reset_mock(side_effect=True)
        flow.release(self.version, '')
        self.update.assert_called_once_with(verified_source=(self.assets_stem(), self.remote_commit(self.tag)))
        self.prune_symbols.assert_called_once_with({'source_commit': self.base})
        self.assertEqual(len(self.releases), 1)
        self.assertEqual(flow.git('rev-parse', 'HEAD'), self.base)
        self.assertEqual(self.commands.call_count, 2)


    def test_release_reuses_an_exact_runtime_result_without_replacing_the_app(self):
        with patch.object(flow, 'require_runtime') as validate:
            flow.release(self.version, '')
        validate.assert_called_once_with(flow.PROJECT)
        self.commands.assert_called_once_with(flow.PROJECT / 'script/check.sh')
        self.update.assert_called_once()

    def test_housekeeping_failure_is_distinct_from_publication_failure(self):
        self.prune_symbols.side_effect = ValueError('missing symbols')
        with patch.object(flow.sys, 'stderr', io.StringIO()) as errors:
            flow.release(self.version, '')
            self.assertIn('LIDKEEP_CLEANUP_PENDING', errors.getvalue())
        self.assertIn('LIDKEEP_RELEASE_PUBLISHED', self.preview.getvalue())
        self.assertEqual(self.remote_commit('main'), self.remote_commit(self.tag))


class RetentionTests(unittest.TestCase):
    def test_release_notes_do_not_parse_markdown_or_assume_a_pin_count(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / 'Package.resolved'
            pin = {'location': 'https://github.com/example/AppTools.git',
                   'state': {'version': '3.0', 'revision': 'a' * 40}}
            path.write_text(json.dumps({'pins': [pin, dict(pin, location='https://github.com/example/Extra')]}))
            with patch.object(flow, 'binary_dependencies', return_value={'Sparkle': {'version': '2.10.1'}}):
                links = flow.dependency_links(root)
                self.assertEqual(len(links), 3)
                self.assertIn('AppTools/tree/' + 'a' * 40, links[0])
                self.assertIn('Extra/tree/', links[1])
                self.assertIn('Sparkle/tree/', links[2])
            with patch.object(flow, 'binary_dependencies', return_value={'Sparkle': {'version': 'unreviewed'}}):
                with self.assertRaisesRegex(ValueError, 'Sparkle'):
                    flow.dependency_links(root)

    def test_only_old_installer_releases_are_removed_and_source_tags_survive(self):
        current = Path('LidKeep-0.34.2-199-arm64.pkg')

        def release(build, **overrides):
            name = f'LidKeep-0.34.1-{build}-arm64.pkg'
            return dict(id=build, tag_name=f'installer-0.34.1-{build}', draft=False, prerelease=False,
                        assets=[dict(name=name), dict(name=name + '.sha256')]) | overrides

        releases = [release(198), release(199), release(200), release(197, draft=True),
                    release(196, prerelease=True), release(195, immutable=True), release(194, tag_name='beta')]
        custom = release(193)
        custom['assets'].append(dict(name='notes.pdf'))
        releases.append(custom)
        with patch.object(flow, 'installer_releases', return_value=releases), patch.object(flow.updates, 'gh') as gh:
            gh.return_value = json.dumps({'tag_name': 'installer-0.34.3-200'})
            with self.assertRaisesRegex(ValueError, '最新版本已变化'):
                flow.prune_installers(current)
            self.assertEqual(gh.call_count, 1)
            gh.reset_mock()
            gh.return_value = json.dumps({'tag_name': flow.release_tag(current.stem)})
            flow.prune_installers(current)
            self.assertEqual(gh.call_count, 2)
            gh.assert_called_with('api', flow.API + '/releases/198', '--method', 'DELETE')

    def test_local_pruning_leaves_pending_current_and_unrelated_files(self):
        files = flow.installer.release_files
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def package(build, status='Accepted'):
                p = root / f'LidKeep-0.34.0-{build}-arm64.pkg'
                p.touch()
                digest = flow.file_sha256(p)
                record = dict(version='0.34.0', build=str(build), app_archive_sha256=digest,
                              **dict.fromkeys(files.DELIVERY_KEYS, 'ok'))
                p.with_suffix('.build.json').write_text(json.dumps(record))
                ticket = dict(status=status, input_sha256='ok', output_sha256=digest)
                p.with_suffix('.pkg.notary.json').write_text(json.dumps(ticket))
                return p

            old, pending, current, newer = map(package, range(197, 201))
            unfinished = package(196, 'In Progress')
            changed = package(195)
            changed.write_bytes(b'replaced')
            interrupted = package(194)
            interrupted.unlink()
            files.pending(pending).mkdir()
            notes = old.with_suffix('.notes')
            notes.touch()
            old.with_suffix('.app.zip').touch()
            files.prune_previous(current)
            files.prune_previous(current)
            self.assertFalse(old.exists() or old.with_suffix('.app.zip').exists() or old.with_suffix('.build.json').exists())
            self.assertFalse(interrupted.with_suffix('.build.json').exists())
            self.assertTrue(all(p.exists() for p in (pending, current, newer, notes, unfinished, changed)))


class SymbolRetentionTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        use = stack.enter_context
        root = Path(use(tempfile.TemporaryDirectory())).resolve()
        self.symbols = root / 'debug-symbols'
        app = root / 'LidKeep.app'
        self.binaries = app / 'Contents/MacOS'
        self.binaries.mkdir(parents=True)
        use(patch.object(app_bundle, 'APP', app))
        use(patch.object(app_bundle, 'macho_uuid', side_effect=Path.read_text))
        self.current = {}
        for name in app_bundle.EXECUTABLES:
            identifier = str(uuid4()).upper()
            (self.binaries / name).write_text(identifier)
            self.current[name] = self.symbol(name, identifier)
        self.record = dict(binary_sha256={name: flow.file_sha256(self.binaries / name) for name in self.current})
        self.old = self.symbol('LidKeep', str(uuid4()).upper())

    def symbol(self, name, identifier):
        folder = self.symbols / f'{name}-{identifier}.dSYM'
        dwarf = folder / 'Contents/Resources/DWARF' / name
        dwarf.parent.mkdir(parents=True)
        dwarf.write_text(identifier)
        return folder

    def test_only_verified_lidkeep_symbols_are_pruned_and_retry_is_safe(self):
        unrelated = self.symbol('Other', str(uuid4()).upper())
        renamed = self.symbol('LidKeepEngine', str(uuid4()).upper())
        (renamed / 'Contents/Resources/DWARF/LidKeepEngine').write_text('different')
        link = self.symbols / ('LidKeep-' + str(uuid4()).upper() + '.dSYM')
        link.symlink_to(self.current['LidKeep'])
        for _ in range(2):
            flow.prune_debug_symbols(self.record)
            self.assertEqual(set(self.symbols.iterdir()), {*self.current.values(), unrelated, renamed, link})

    def test_missing_or_mismatched_current_symbols_leave_every_old_bundle_intact(self):
        dwarf = self.current['LidKeepRecovery'] / 'Contents/Resources/DWARF/LidKeepRecovery'
        dwarf.unlink()
        for missing in (True, False):
            if not missing:
                dwarf.write_text('other build')
            with self.assertRaisesRegex(ValueError, '缺失或不匹配'):
                flow.prune_debug_symbols(self.record)
            self.assertTrue(self.old.exists())

    def test_a_different_local_build_cannot_retire_the_published_symbols(self):
        (self.binaries / 'LidKeep').write_text('different build')
        with self.assertRaisesRegex(ValueError, 'executable changed'):
            flow.prune_debug_symbols(self.record)
        self.assertTrue(self.old.exists())

    def test_redirected_symbol_directory_is_never_cleaned(self):
        external = self.symbols.with_name('external')
        self.symbols.rename(external)
        self.symbols.symlink_to(external)
        with self.assertRaisesRegex(ValueError, '符号链接'):
            flow.prune_debug_symbols(self.record)
        self.assertTrue((external / self.old.name).exists())
