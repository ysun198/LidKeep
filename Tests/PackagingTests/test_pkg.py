# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

from itertools import product
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'packaging'))
sys.path.insert(0, str(ROOT / 'script'))

import app_bundle
import build_pkg as pkg
import generate_update_feed as feed
import publish_github_updates as publish
import release_installer as release
import release_candidate as candidate
from app_bundle import copy_resource_bundles, discard_development_backup, installed_job_matches, installer_services
from bundle_layout import DAEMON_EXECUTABLES, RESOURCE_BUNDLES, embedded_daemon
from sign_sparkle_framework import sign_sparkle_framework, sparkle_sdk_entries, strip_sparkle_sdk
from validation import file_sha256
from update_source import APPCAST_URL, ASSET_URL_PREFIX, validate_update_feed


class PackageTests(unittest.TestCase):
    def test_staged_payload_is_user_accessible_without_touching_link_targets(self):
        with tempfile.TemporaryDirectory() as directory:
            parent = Path(directory)
            root = parent / 'root'
            macos = root / 'Applications/LidKeep.app/Contents/MacOS'
            macos.mkdir(parents=True)
            tool = macos / 'LidKeep'
            tool.write_bytes(b'executable')
            info = macos.parent / 'Info.plist'
            info.write_bytes(b'metadata')
            outside = parent / 'private'
            outside.touch()
            outside.chmod(0o600)
            (macos / 'link').symlink_to(outside)
            for path in (root, macos.parent, macos, tool):
                path.chmod(0o700)
            info.chmod(0o600)
            with self.assertRaisesRegex(ValueError, 'permissions'):
                pkg.payload_permissions(root)
            pkg.payload_permissions(root, prepare=True)
            pkg.payload_permissions(root)
            self.assertEqual([p.stat().st_mode & 0o777 for p in (root, macos.parent, macos, tool, info, outside)],
                             [0o755, 0o755, 0o755, 0o755, 0o644, 0o600])

    def test_postinstall_requires_one_unambiguous_arm64_cdhash(self):
        digest = 'a' * 40
        with patch.object(pkg.subprocess, 'run') as run:
            run.return_value.stderr = f'CandidateCDHash sha256={digest}\nCDHash={digest}\n'
            self.assertEqual(pkg.app_cdhash('LidKeep.app'), digest)
            self.assertIn('--arch', run.call_args.args[0])
            self.assertIn('arm64', run.call_args.args[0])
            for text in ('', 'CDHash=123', 'CDHash=' + 'z' * 40, 'CDHash=' + digest + 'x',
                         f'CDHash={digest}\nCDHash={digest}'):
                run.return_value.stderr = text
                with self.assertRaises(ValueError): pkg.app_cdhash('LidKeep.app')

    @patch.object(pkg, 'app_cdhash', return_value='a' * 40)
    def test_payload_is_checked_against_update_resources_jobs_links_and_scripts(self, identity):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            app = work / 'LidKeep.app'
            app.mkdir()
            (app / 'icon').write_bytes(b'original')
            (app / 'link').symlink_to('icon')
            pkg.payload_permissions(app, prepare=True)
            source = work / 'fixture/LidKeepApp.pkg'
            payload = source / 'Payload'
            packed = payload / 'Applications/LidKeep.app'
            shutil.copytree(app, packed, symlinks=True)
            jobs = payload / 'Library/LaunchDaemons'
            jobs.mkdir(parents=True)
            for role, data in pkg.daemon_files().items():
                (jobs / f'{pkg.APP_ID}.{role}.plist').write_bytes(data)
            pkg.payload_permissions(payload, prepare=True)
            scripts = source / 'Scripts'
            scripts.mkdir()
            pkg.write_installer_scripts(scripts, app)
            package = work / 'signed.pkg'

            def expand(tool, action, path, output):
                self.assertEqual((tool, action, path), ('/usr/sbin/pkgutil', '--expand-full', package))
                shutil.copytree(source.parent, output, symlinks=True)

            with patch.object(pkg, 'run', side_effect=expand), patch.object(pkg, 'verify_release_app') as verify:
                def check(): pkg.verify_payload(package, app)
                check()
                verify.assert_called_once()
                identity.assert_called_with(app)
                for path, mode in [(jobs, 0o700), (packed, 0o700), (packed / 'icon', 0o600), (app, 0o777)]:
                    with self.subTest(path=path):
                        before = path.stat().st_mode & 0o777
                        path.chmod(mode)
                        with self.assertRaisesRegex(ValueError, 'permissions'): check()
                        path.chmod(before)
                identity.return_value = 'b' * 40
                with self.assertRaisesRegex(ValueError, 'postinstall'): check()
                identity.return_value = 'a' * 40
                (packed / 'icon').write_bytes(b'different')
                with self.assertRaisesRegex(ValueError, 'icon'): check()
                (packed / 'icon').write_bytes(b'original')
                (packed / 'link').unlink()
                (packed / 'link').symlink_to('another')
                with self.assertRaisesRegex(ValueError, 'link'): check()
                (packed / 'link').unlink()
                (packed / 'link').symlink_to('icon')
                (jobs / 'extra.plist').touch()
                with self.assertRaisesRegex(ValueError, 'extra.plist'): check()
                (jobs / 'extra.plist').unlink()
                (scripts / 'engine.plist').write_bytes(b'different')
                with self.assertRaisesRegex(ValueError, 'engine.plist'): check()
                pkg.write_installer_scripts(scripts, app)
                (scripts / 'preinstall').chmod(0o644)
                with self.assertRaisesRegex(ValueError, 'preinstall'): check()
                (scripts / 'preinstall').chmod(0o755)
                (scripts / 'postinstall').unlink()
                with self.assertRaisesRegex(ValueError, 'postinstall'): check()
                pkg.write_installer_scripts(scripts, app)
                (source.parent / 'other.pkg').mkdir()
                with self.assertRaisesRegex(ValueError, 'LidKeepApp'): check()
                verify.assert_called_once()

    def test_local_packages_cannot_overwrite_release_files_even_through_directory_aliases(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(pkg, 'PROJECT', Path(directory)):
            dist = Path(directory) / 'dist'
            for folder in ('releases', 'update-feed'):
                published = dist / folder
                published.mkdir(parents=True)
                alias = dist / ('alias-' + folder)
                alias.symlink_to(published, target_is_directory=True)
                for parent in (published, alias):
                    with self.assertRaisesRegex(ValueError, '发行目录'):
                        pkg.local_output(parent / 'LidKeep.pkg')
            local = dist / 'LidKeep.pkg'
            self.assertEqual(pkg.local_output(local), local)
            local.with_suffix('.build.json').symlink_to(dist / 'releases/LidKeep.build.json')
            with self.assertRaises(ValueError):
                pkg.local_output(local)

    def test_packaging_ignores_stale_resource_bundles(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            products, resources = root / 'products', root / 'resources'
            resources.mkdir()
            for name in (*RESOURCE_BUNDLES, 'RemovedDependency.bundle'):
                (products / name).mkdir(parents=True)
            copy_resource_bundles(products, resources)
            self.assertEqual({path.name for path in resources.iterdir()}, set(RESOURCE_BUNDLES))

    def test_direct_release_actions_require_the_current_build(self):
        with patch.object(release, 'preflight', side_effect=ValueError('stale build')):
            with self.assertRaisesRegex(ValueError, 'stale build'):
                release.package()
            with self.assertRaisesRegex(ValueError, 'stale build'):
                release.notarize(Path('dist/releases/LidKeep.pkg'))

    def test_sparkle_signing_follows_the_current_framework_version(self):
        with tempfile.TemporaryDirectory() as directory:
            framework = Path(directory) / 'Sparkle.framework'
            version = framework / 'Versions/C'
            nested = [version / name for name in (
                'XPCServices/Installer.xpc', 'XPCServices/Downloader.xpc', 'Autoupdate', 'Updater.app',
            )]
            for path in nested:
                path.mkdir(parents=True)
            (version.parent / 'Current').symlink_to(version.name)
            with patch('sign_sparkle_framework.subprocess.run') as codesign:
                sign_sparkle_framework(framework, 'test identity', timestamp=False)
            commands = [invocation.args[0] for invocation in codesign.call_args_list]
            self.assertEqual([Path(command[-1]).resolve() for command in commands[:-1]],
                             [path.resolve() for path in (*nested, framework)])
            self.assertIn('--preserve-metadata=entitlements', commands[1])
            self.assertEqual(commands[-1][1:4], ['--verify', '--deep', '--strict'])

    def test_embedded_sparkle_strips_sdk_files_and_keeps_runtime_entries(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / 'LidKeep.app'
            framework = app / 'Contents/Frameworks/Sparkle.framework'
            version = framework / 'Versions/C'
            version.mkdir(parents=True)
            (version.parent / 'Current').symlink_to(version.name)
            for name in ('Headers', 'PrivateHeaders', 'Modules'):
                (version / name).mkdir()
                (version / name / 'fixture').touch()
                (framework / name).symlink_to('Versions/Current/' + name)
            runtime_entries = ('Sparkle', 'Autoupdate', 'Updater.app', 'Resources', 'XPCServices')
            for name in runtime_entries:
                (version / name).touch()
                (framework / name).symlink_to('Versions/Current/' + name)

            with self.assertRaisesRegex(ValueError, 'Sparkle SDK material'):
                release.verify_release_app(app)
            self.assertEqual(len(list(sparkle_sdk_entries(framework))), 6)
            strip_sparkle_sdk(framework)
            self.assertEqual(list(sparkle_sdk_entries(framework)), [])
            self.assertTrue(all((framework / name).is_file() for name in runtime_entries))

    def test_workers_relaunch_on_crash_and_recovery_can_restore_before_login(self):
        for role, data in pkg.daemon_files().items():
            value = plistlib.loads(data)
            identifier = pkg.APP_ID + '.' + role
            program = 'Contents/MacOS/' + DAEMON_EXECUTABLES[role]
            services = {identifier: True}
            if role == 'recovery':
                services[identifier + '.application'] = True
            shared = dict(Label=identifier, UserName='root', MachServices=services, ProcessType='Standard',
                          ExitTimeOut=20, AssociatedBundleIdentifiers=[pkg.APP_ID])
            constraint = {'team-identifier': pkg.SIGNING_TEAM_ID, 'signing-identifier': identifier}
            installed = dict(shared, Program='/Applications/LidKeep.app/' + program, KeepAlive={'SuccessfulExit': False},
                             RunAtLoad=role == 'recovery', SpawnConstraint=constraint)
            standalone = dict(shared, BundleProgram=program, KeepAlive=True, RunAtLoad=True)
            # plistlib preserves the type distinction that Python equality loses for True and 1.
            self.assertEqual(plistlib.dumps(value), plistlib.dumps(installed))
            self.assertEqual(plistlib.dumps(embedded_daemon(role, data)), plistlib.dumps(standalone))

    def test_development_replacement_requires_either_no_jobs_or_the_complete_original_pair(self):
        for engine in [True, False, FileNotFoundError()]:
            for recovery in [True, False, FileNotFoundError()]:
                with patch('app_bundle.installed_job_matches', side_effect=[engine, recovery]):
                    if engine is True and recovery is True:
                        self.assertEqual(installer_services(), pkg.SIGNING_TEAM_ID)
                    elif isinstance(engine, FileNotFoundError) and isinstance(recovery, FileNotFoundError):
                        self.assertIsNone(installer_services())
                    else:
                        with self.assertRaises(SystemExit):
                            installer_services()

    def test_installed_job_matching_uses_exact_trusted_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            file = Path(directory) / 'job'
            link = Path(directory) / 'link'
            link.symlink_to(file)
            owner = os.getuid()
            for role, data in pkg.daemon_files().items():
                file.write_bytes(data)
                file.chmod(0o644)
                self.assertTrue(installed_job_matches(file, data, owner))
                self.assertFalse(installed_job_matches(file, data, owner + 1))
                with self.assertRaises(OSError):
                    installed_job_matches(link, data, owner)
                file.chmod(0o664)
                self.assertFalse(installed_job_matches(file, data, owner))
                file.chmod(0o644)
                value = plistlib.loads(data)
                for key, invalid in [('ExitTimeOut', 0), ('ProcessType', 'Background'), ('ThrottleInterval', 30),
                                     ('RunAtLoad', int(value['RunAtLoad'])), ('KeepAlive', {'SuccessfulExit': 0}),
                                     ('MachServices', dict.fromkeys(value['MachServices'], 1))]:
                    with self.subTest(role=role, key=key):
                        file.write_bytes(plistlib.dumps({**value, key: invalid}))
                        self.assertFalse(installed_job_matches(file, data, owner))
                for key in value:
                    file.write_bytes(plistlib.dumps({k: v for k, v in value.items() if k != key}))
                    self.assertFalse(installed_job_matches(file, data, owner))
                file.write_bytes(data + b'\n')
                self.assertFalse(installed_job_matches(file, data, owner))
            file.unlink()
            os.mkfifo(file)
            self.assertFalse(installed_job_matches(file, data, owner))

    def test_distribution_copy_uses_only_installer_owned_services(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / 'LidKeep.app'
            contents = app / 'Contents'
            embedded = contents / 'Library/LaunchDaemons'
            embedded.mkdir(parents=True)
            (embedded / 'old.plist').write_text('developer registration')
            info = contents / 'Info.plist'
            info.write_bytes(plistlib.dumps({'CFBundleIdentifier': pkg.APP_ID}))
            with patch.object(pkg, 'run') as sign:
                pkg.prepare_app(app, 'Developer ID Application: Test')
            self.assertTrue(plistlib.loads(info.read_bytes())[pkg.MANAGED_KEY])
            self.assertFalse(embedded.exists())
            self.assertEqual(sign.call_count, 2)

    def test_notarized_installer_app_is_not_modified_or_resigned(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / 'LidKeep.app'
            contents = app / 'Contents'
            contents.mkdir(parents=True)
            info = contents / 'Info.plist'
            original = plistlib.dumps({'CFBundleIdentifier': pkg.APP_ID, pkg.MANAGED_KEY: True})
            info.write_bytes(original)
            with patch.object(pkg, 'run') as sign:
                pkg.prepare_app(app, 'Developer ID Application: Test', timestamp=True)
            sign.assert_not_called()
            self.assertEqual(info.read_bytes(), original)

    def test_reused_build_number_cannot_select_a_different_release_before_github(self):
        info = {'CFBundleShortVersionString': '1.0', 'CFBundleVersion': '1'}
        manifest = dict(version='1.0', build='1', source_commit='a' * 40, binary_sha256={'App': 'verified'},
                        source_sha256={'a.swift': 'current'}, installer_managed=False)
        quality = {'test.swift': 'current'}
        record = dict(manifest, installer_managed=True, team=candidate.SIGNING_TEAM_ID, quality_inputs=quality,
                      app_archive_sha256='prepared',
                      archive_update_channel=pkg.archive_update_channel())
        with tempfile.TemporaryDirectory() as directory, patch.object(candidate, 'PROJECT', Path(directory)), patch.object(
            candidate, 'current_build', return_value=(manifest, info, 'identity')
        ), patch.object(candidate, 'quality_inputs', return_value=quality), patch.object(
            publish, 'gh'
        ) as gh, patch.object(candidate.notarization, 'require_accepted') as acceptance:
            package = Path(directory) / 'dist/releases' / (candidate.release_stem(info) + '.pkg')
            package.parent.mkdir(parents=True)
            path = package.with_suffix('.build.json')
            path.write_text(json.dumps(record))
            self.assertEqual(candidate.release_record(package, manifest), record)
            # The prepared App digest is checked against the archive and notary, not the source manifest.
            for key in record.keys() - {'app_archive_sha256'}:
                with self.subTest(field=key):
                    path.write_text(json.dumps({**record, key: 'different'}))
                    with self.assertRaisesRegex(ValueError, '当前验收构建'):
                        publish.main()
            gh.assert_not_called()
            acceptance.assert_not_called()

    def test_publication_checks_local_signature_and_exact_release_before_github(self):
        info = dict(CFBundleShortVersionString='1.0', CFBundleVersion='1', LSMinimumSystemVersion='15.0')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'dist/update-feed'
            output.mkdir(parents=True)
            archive = root / 'dist/releases/LidKeep-1.0-1-arm64.zip'
            archive.parent.mkdir()
            archive.write_bytes(b'reviewed')
            record = dict(archive_update_channel='fixture', pub_date='date', source_commit='b' * 40,
                          update_archive_sha256=file_sha256(archive))
            reviewed = feed.release_item(info, record, archive, 'signature')
            document = ET.fromstring('<rss><channel/></rss>')
            document.find('channel').append(reviewed)
            local = output / 'appcast.xml'
            local.write_bytes(ET.tostring(document))
            with patch.object(feed, 'verified_update', return_value=(info, record, archive)), patch.object(
                feed, 'signing_tool', return_value='sign_update'
            ), patch.object(feed, 'PROJECT', root), patch.object(feed.subprocess, 'run') as verify, patch.object(
                publish, 'gh'
            ) as gh:
                _, staged, item, commit = feed.prepare_update(root, reviewed=True)
                self.assertEqual(commit, record['source_commit'])
                self.assertTrue(feed.same_release(item, reviewed))
                self.assertEqual(staged.read_bytes(), b'reviewed')
                self.assertEqual(verify.call_args_list, [
                    call(['sign_update', '--verify', str(root / 'candidate.xml')], check=True),
                    call(['sign_update', '--verify', str(staged), 'signature'], check=True)])
                archive.write_bytes(b'wrong')
                with self.assertRaisesRegex(ValueError, '公证记录'):
                    publish.main()
                archive.write_bytes(b'reviewed')
                reviewed.find('{' + feed.SPARKLE_NS + '}channel').text = 'wrong'
                local.write_bytes(ET.tostring(document))
                with self.assertRaisesRegex(ValueError, '清单首项'):
                    publish.main()
                gh.assert_not_called()

    def test_debug_app_has_no_update_feed(self):
        self.assertIsNone(validate_update_feed({}, None))
        with self.assertRaisesRegex(ValueError, '构建清单'):
            validate_update_feed({'SUFeedURL': 'https://example.test/appcast.xml'}, None)

    def test_release_feed_requires_an_https_address_and_signature_policy(self):
        url = APPCAST_URL
        info = plistlib.loads((ROOT / 'Resources/Info.plist').read_bytes())
        info['SUFeedURL'] = url
        self.assertEqual(validate_update_feed(info, url), url)
        for address in ('http://example.test/appcast.xml', 'https://example.test/index.html',
                        'https://user@example.test/appcast.xml', url + '?token=test', url + '#fragment'):
            with self.subTest(address=address), self.assertRaises(ValueError):
                validate_update_feed({**info, 'SUFeedURL': address}, address)
        for key in (None, 5, 'public key', 'YWJj', info['SUPublicEDKey'] + ' '):
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate_update_feed({**info, 'SUPublicEDKey': key}, url)
        for key in ('SUPublicEDKey', 'SURequireSignedFeed', 'SUVerifyUpdateBeforeExtraction'):
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate_update_feed({**info, key: False}, url)
        for interval in (None, False, '0', -1, 1728000):
            with self.subTest(interval=interval), self.assertRaises(ValueError):
                validate_update_feed({**info, 'SUSignedFeedFailureExpirationInterval': interval}, url)

    def test_feed_references_a_signed_app_archive_in_the_update_repository(self):
        with tempfile.TemporaryDirectory() as directory:
            update = Path(directory) / 'LidKeep-0.32.4-181-arm64.zip'
            update.write_bytes(b'app archive')
            info = {'CFBundleShortVersionString': '0.32.4', 'CFBundleVersion': '181', 'LSMinimumSystemVersion': '15.0'}
            channel = pkg.archive_update_channel()
            # Existing packages use this exact channel. A change needs an explicit PKG migration.
            self.assertEqual(channel, 'managed-507aa478c13094a5635550bdd9062754ab7e1e1b4371e18db25b86098e23fa58')
            record = {'pub_date': 'date', 'archive_update_channel': channel}
            item = feed.release_item(info, record, update, 'update-signature')
            ns = '{' + feed.SPARKLE_NS + '}'
            self.assertEqual(item.findtext(ns + 'version'), '181')
            self.assertEqual(item.findtext(ns + 'minimumSystemVersion'), '15.0')
            self.assertEqual(item.findtext(ns + 'channel'), channel)
            files = pkg.daemon_files()
            for role in files:
                with patch('bundle_layout.daemon_files', return_value={**files, role: files[role] + b'\n'}):
                    self.assertNotEqual(channel, pkg.archive_update_channel())
            enclosure = item.find('enclosure')
            self.assertIsNone(enclosure.get(ns + 'installationType'))
            self.assertEqual(enclosure.get('url'), ASSET_URL_PREFIX + update.name)
            self.assertEqual(enclosure.get('length'), str(update.stat().st_size))
            root = ET.fromstring('<rss><channel/></rss>')
            root.find('channel').append(item)
            self.assertEqual(feed.signed_archives(root), {update.name: 'update-signature'})
            enclosure.set('url', 'https://files.example.test/' + update.name)
            with self.assertRaises(ValueError):
                feed.signed_archives(root)

    def test_history_is_verified_before_use(self):
        name = 'LidKeep-0.32.4-181-arm64.zip'
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'appcast.xml'
            prior = (
                f'<rss xmlns:sparkle="{feed.SPARKLE_NS}"><channel><item>'
                f'<enclosure url="{ASSET_URL_PREFIX}{name}" sparkle:edSignature="expected"/>'
                '</item></channel></rss>'
            ).encode()
            with patch.object(feed.subprocess, 'run') as verify:
                tree = feed.read_history(path, Path('sign_update'), prior)
            verify.assert_called_once_with(['sign_update', '--verify', str(path)], check=True)
            self.assertEqual(feed.signed_archives(tree), {name: 'expected'})
            self.assertEqual(path.read_bytes(), prior)

    def test_unverified_or_missing_zip_cannot_move_the_feed(self):
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            archive = stage / 'LidKeep-0.32.4-181-arm64.zip'
            archive.write_bytes(b'correct ZIP')
            unexpected = {'name': archive.name, 'state': 'uploaded', 'digest': 'sha256:wrong'}
            with patch.object(publish, 'release_id', return_value=1), patch.object(
                publish, 'release_assets', return_value={archive.name: unexpected}
            ), patch.object(publish, 'gh') as gh, patch.object(publish, 'wait_for_download') as wait:
                with self.assertRaisesRegex(ValueError, '同名'):
                    publish.publish_archive(archive, {archive.name})
                with self.assertRaisesRegex(ValueError, '只能引用当前'):
                    publish.publish_archive(archive, {archive.name, 'previous.zip'})
            gh.assert_not_called()
            wait.assert_not_called()

    def test_publication_waits_for_zip_before_replacing_only_the_feed(self):
        archive_name = 'LidKeep-0.32.4-181-arm64.zip'
        document = (
            f'<rss xmlns:sparkle="{feed.SPARKLE_NS}"><channel><item>'
            f'<enclosure url="{ASSET_URL_PREFIX}{archive_name}" sparkle:edSignature="expected"/>'
            '</item></channel></rss>'
        ).encode()

        def write_feed(stage, tool, item, previous):
            self.assertEqual(previous, b'prior feed')
            return document

        with patch.object(publish, 'gh', return_value=json.dumps(
            {'visibility': 'public', 'default_branch': 'main'}
        )), patch.object(publish, 'remote_feed', return_value=('prior-sha', b'prior feed')), patch.object(
            publish, 'prepare_update', return_value=('tool', Path(archive_name), 'item', 'a' * 40)
        ), patch.object(publish, 'publication_feed', side_effect=write_feed
        ), patch.object(publish, 'require_published_source') as source, patch.object(publish, 'publish_archive', return_value=[]) as archive, patch.object(
            publish, 'commit_feed'
        ) as commit, patch.object(publish, 'wait_for_download') as wait, patch.object(publish, 'print', create=True):
            operations = Mock()
            operations.attach_mock(source, 'source')
            operations.attach_mock(archive, 'archive')
            operations.attach_mock(commit, 'commit')
            operations.attach_mock(wait, 'verify')
            publish.main()
        self.assertEqual([entry[0] for entry in operations.mock_calls], ['source', 'archive', 'commit', 'verify'])
        self.assertEqual(archive.call_args.args[0].name, archive_name)
        self.assertEqual(archive.call_args.args[1], {archive_name})
        self.assertEqual(commit.call_args, call(document, 'prior-sha'))

    def test_source_gate_requires_the_exact_public_file_before_writing_github(self):
        archive = Path('LidKeep-1.0-1-arm64.zip')
        commit = 'c' * 40
        info = dict(CFBundleShortVersionString='1.0', CFBundleVersion='1')
        files = [('Resources/Info.plist', plistlib.dumps(info), False)]
        with patch.object(publish, 'prepare_update', return_value=('tool', archive, 'item', commit)), patch.object(
            publish, 'source_files', return_value=files
        ), patch.object(publish, 'source_commit', return_value=commit) as revision, patch.object(
            publish, 'gh', return_value=commit + '\n'
        ) as gh, patch.object(publish, 'download', return_value=False) as download, patch.object(
            publish, 'verify_github_archive', side_effect=ValueError('bad archive')
        ) as verify, patch.object(publish, 'publish_archive') as upload:
            with self.assertRaisesRegex(ValueError, '无法下载'):
                publish.main()
            tag = 'repos/ysun198/LidKeep/commits/refs/tags/installer-1.0-1'
            gh.assert_called_once_with('api', tag, '--jq', '.sha')
            self.assertEqual(download.call_args.args[0], publish.source_url(archive.stem))
            verify.assert_not_called()
            download.return_value = True
            with self.assertRaisesRegex(ValueError, 'bad archive'):
                publish.main()
            verify.assert_called_once_with(download.call_args.args[1], files)
            gh.return_value = 'd' * 40
            with self.assertRaisesRegex(ValueError, '源码标签'):
                publish.main()
            self.assertEqual(gh.call_args_list, [call('api', tag, '--jq', '.sha')] * 3)
            gh.reset_mock()
            revision.return_value = 'e' * 40
            with self.assertRaisesRegex(ValueError, '提交'):
                publish.main()
            revision.return_value = commit
            files[0] = (files[0][0], plistlib.dumps(dict(info, CFBundleVersion='2')), False)
            with self.assertRaisesRegex(ValueError, '源码版本'):
                publish.main()
            self.assertEqual(download.call_count, 2)
            gh.assert_not_called()
            upload.assert_not_called()

    def test_first_upload_posts_the_zip_to_the_release_asset_endpoint(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / 'LidKeep-0.32.4-181-arm64.zip'
            archive.write_bytes(b'verified ZIP')
            checksum = file_sha256(archive)
            uploaded = dict(name=archive.name, digest=f'sha256:{checksum}', state='uploaded')
            with patch.object(publish, 'release_id', return_value=7), patch.object(
                publish, 'release_assets', return_value={}
            ), patch.object(publish, 'gh', return_value=json.dumps(uploaded)) as gh, patch.object(
                publish, 'wait_for_download'
            ) as wait:
                publish.publish_archive(archive, {archive.name})
            gh.assert_called_once_with(
                'api', '--hostname', 'github.com', '--method', 'POST',
                f'https://uploads.github.com/{publish.API}/releases/7/assets?name={archive.name}',
                '--header', 'Content-Type: application/zip', '--input', str(archive),
            )
            wait.assert_called_once_with(ASSET_URL_PREFIX + archive.name, checksum)

    def test_shared_source_proof_skips_only_the_download_and_rechecks_remote_tag(self):
        archive = Path('LidKeep-1.0-1-arm64.zip')
        commit = 'c' * 40
        files = [('Resources/Info.plist', plistlib.dumps(dict(CFBundleShortVersionString='1.0', CFBundleVersion='1')), False)]
        with patch.object(publish, 'source_files', return_value=files), patch.object(
            publish, 'source_commit', return_value=commit
        ), patch.object(publish, 'gh', return_value=commit) as remote, patch.object(
            publish, 'download', return_value=True
        ) as download, patch.object(publish, 'verify_github_archive') as verify:
            proof = publish.require_published_source(Path('.'), archive, commit)
            publish.require_published_source(Path('.'), archive, commit, proof)
            download.assert_called_once()
            verify.assert_called_once()
            self.assertEqual(remote.call_count, 2)
            remote.return_value = 'a' * 40
            with self.assertRaisesRegex(ValueError, '源码标签'):
                publish.require_published_source(Path('.'), archive, commit, proof)

    def test_publication_reuses_signed_bytes_and_rejects_remote_downgrade(self):
        def document(version):
            return (f'<rss xmlns:sparkle="{feed.SPARKLE_NS}"><channel><item>'
                    f'<sparkle:version>{version}</sparkle:version>'
                    f'<enclosure url="{ASSET_URL_PREFIX}v{version}.zip" sparkle:edSignature="key"/>'
                    '</item></channel></rss>').encode()
        with tempfile.TemporaryDirectory() as directory, patch.object(feed.subprocess, 'run') as verify:
            stage = Path(directory)
            local = document(2)
            (stage / 'candidate.xml').write_bytes(local)
            item = ET.fromstring(local).find('./channel/item')
            self.assertEqual(feed.publication_feed(stage, 'tool', item, document(1)), local)
            self.assertEqual(feed.publication_feed(stage, 'tool', item, local), local)
            with self.assertRaisesRegex(ValueError, '构建号'):
                feed.publication_feed(stage, 'tool', item, document(3))
            self.assertTrue(all(c.args[0][1] == '--verify' for c in verify.call_args_list))

    def test_only_older_named_update_archives_are_retired(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / 'LidKeep-0.34.2-199-arm64.zip'
            archive.write_bytes(b'current')
            names = ['LidKeep-0.34.1-198-arm64.zip', 'LidKeep-0.34.3-200-arm64.zip',
                     'LidKeep-0.33.0-194-x86_64.zip', 'other.zip', 'LidKeep-0.34.1-198-arm64.app.zip']
            assets = {name: dict(name=name) for name in names}
            assets[archive.name] = dict(name=archive.name, state='uploaded', digest='sha256:' + file_sha256(archive))
            with patch.object(publish, 'release_id', return_value=1), patch.object(
                publish, 'release_assets', return_value=assets
            ), patch.object(publish, 'gh') as gh, patch.object(publish, 'wait_for_download'):
                self.assertEqual(publish.publish_archive(archive, {archive.name}), [assets[names[0]]])
                gh.assert_not_called()

    def test_update_cleanup_requires_public_feed_and_resumes_after_interruption(self):
        archive = Path('LidKeep-0.34.2-199-arm64.zip')
        old = [dict(id=5, name='previous.zip'), dict(id=6, name='older.zip')]
        with tempfile.TemporaryDirectory() as directory, patch.object(
            publish, 'remote_feed'
        ) as remote, patch.object(publish, 'gh') as gh, patch.object(
            publish, 'publish_archive', return_value=old
        ) as inventory, patch.object(publish, 'publication_feed') as write, patch.object(
            publish, 'wait_for_download'
        ) as wait, patch.object(publish, 'commit_feed') as commit:
            stage = Path(directory)
            path = stage / 'appcast.xml'
            data = (f'<rss xmlns:sparkle="{feed.SPARKLE_NS}"><channel><item>'
                    f'<enclosure url="{ASSET_URL_PREFIX}{archive.name}" sparkle:edSignature="key"/>'
                    '</item></channel></rss>').encode()
            write.return_value = data
            repo = json.dumps(dict(visibility='public', default_branch='main'))
            gh.return_value = repo
            remote.return_value = ('current', data)
            wait.side_effect = TimeoutError('CDN')
            with self.assertRaises(TimeoutError):
                publish.publish_feed(stage, 'tool', archive, 'item')
            gh.assert_called_once_with('api', publish.API)
            wait.side_effect = None
            remote.side_effect = [('current', data), ('newer', b'changed')]
            with self.assertRaisesRegex(ValueError, '清单已变化'):
                publish.publish_feed(stage, 'tool', archive, 'item')
            self.assertEqual(gh.call_count, 2)
            remote.side_effect = None
            gh.side_effect = [repo, '', TimeoutError('second delete')]
            with patch.object(publish, 'print', create=True) as report:
                self.assertFalse(publish.publish_feed(stage, 'tool', archive, 'item'))
                self.assertEqual(report.call_args_list[0].args[0], 'LIDKEEP_UPDATE_PUBLISHED')
                self.assertEqual(report.call_args.args[0], 'LIDKEEP_CLEANUP_PENDING')
            inventory.return_value = old[1:]
            gh.reset_mock(side_effect=True)
            publish.publish_feed(stage, 'tool', archive, 'item')
            self.assertEqual(gh.call_args_list, [call('api', publish.API),
                             call('api', publish.API + '/releases/assets/6', '--method', 'DELETE')])
            commit.assert_not_called()

    def test_launchd_query_failure_is_not_evidence_of_absence(self):
        for status in (0, 113, 5, -9):
            with patch.object(app_bundle.subprocess, 'run', return_value=SimpleNamespace(returncode=status)):
                if status in (0, 113):
                    self.assertEqual(app_bundle.service_job('test', 'engine').returncode, status)
                else:
                    with self.assertRaises(RuntimeError):
                        app_bundle.service_job('test', 'engine')

    def test_developer_build_publishes_complete_directories_and_rolls_back_on_receipt_failure(self):
        for managed, previous, fail in product((False, True), repeat=3):
            with self.subTest(managed=managed, previous=previous, fail=fail), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                app = root / 'dist/LidKeep.app'
                app.parent.mkdir()
                installed = root / 'Applications/LidKeep.app'
                stage = root / 'stage/LidKeep.app'
                manifest = root / 'new.json'
                if not fail:
                    manifest.write_text('new')
                receipt = app.parent / 'current-build.json'
                receipt.write_text('old')
                info = plistlib.dumps({'CFBundleIdentifier': pkg.APP_ID, pkg.MANAGED_KEY: managed})
                for path in (stage, *([app] if previous else []), *([installed] if managed else [])):
                    (path / 'Contents').mkdir(parents=True)
                    (path / 'Contents/Info.plist').write_bytes(info)
                    (path / 'version').write_text('new' if path == stage else 'old')

                def command(args, **kwargs):
                    if args[0] == '/usr/bin/ditto':
                        shutil.copytree(*args[1:])

                jobs = pkg.SIGNING_TEAM_ID if managed else None
                with patch.multiple(app_bundle, APP=app, INSTALLED_APP=installed, command=command,
                                    installer_services=lambda: jobs, verify_publisher=Mock(),
                                    service_job=Mock(return_value=SimpleNamespace(returncode=113)),
                                    owned_pids=Mock(return_value=[]), stop=Mock()), patch.object(
                    Path, 'home', return_value=root
                ), patch.object(Path, 'rename', side_effect=AssertionError('Nonatomic bundle replacement')):
                    if fail:
                        with self.assertRaises(FileNotFoundError):
                            app_bundle.replace_bundle(stage, manifest)
                    else:
                        app_bundle.replace_bundle(stage, manifest)
                self.assertEqual(receipt.read_text(), 'old' if fail else 'new')
                self.assertEqual(app.exists(), previous or not fail)
                if app.exists():
                    self.assertEqual((app / 'version').read_text(), receipt.read_text())
                if managed:
                    self.assertEqual((installed / 'version').read_text(), receipt.read_text())
                    self.assertEqual(list(installed.parent.iterdir()), [installed])

    def test_development_cleanup_preserves_mixed_owner_installed_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            backup = Path(directory) / 'LidKeep.app'
            backup.mkdir()
            protected = backup / 'root-owned-file'
            protected.touch()
            original_stat = Path.lstat

            def stat(path):
                if path == protected:
                    return SimpleNamespace(st_uid=os.getuid() + 1)
                return original_stat(path)

            with patch.object(Path, 'lstat', stat), patch('app_bundle.shutil.rmtree') as remove:
                self.assertFalse(discard_development_backup(backup))
                remove.assert_not_called()
            self.assertTrue(discard_development_backup(backup))
            self.assertFalse(backup.exists())

    def test_feed_build_is_immutable_but_exact_retry_reuses_it(self):
        tree = ET.ElementTree(ET.fromstring('<rss><channel/></rss>'))

        def item(build, title):
            entry = ET.Element('item')
            ET.SubElement(entry, f'{{{feed.SPARKLE_NS}}}version').text = str(build)
            ET.SubElement(entry, 'title').text = title
            return entry

        self.assertTrue(feed.set_release(tree, item(180, 'LidKeep 0.32.4')))
        self.assertFalse(feed.set_release(tree, item(180, 'LidKeep 0.32.4')))
        for build in (180, 179):
            with self.assertRaises(ValueError):
                feed.set_release(tree, item(build, 'Different content'))
        self.assertTrue(feed.set_release(tree, item(181, 'LidKeep 0.32.5')))
        self.assertEqual(len(tree.findall('./channel/item')), 1)
        # A multi-version feed can be compacted without changing the published build.
        tree.find('channel').append(item(180, 'LidKeep 0.32.4'))
        self.assertTrue(feed.set_release(tree, item(181, 'LidKeep 0.32.5')))
        self.assertEqual([entry.findtext(f'{{{feed.SPARKLE_NS}}}version')
                          for entry in tree.findall('./channel/item')], ['181'])
        self.assertFalse(feed.set_release(tree, item(181, 'LidKeep 0.32.5')))


if __name__ == '__main__':
    unittest.main()
