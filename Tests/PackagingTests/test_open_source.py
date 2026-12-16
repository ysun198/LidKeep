# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import build_community as community
import export_distribution as distribution
from export_source import source_commit, source_files
from bundle_layout import APP_ICON, IDENTITY_FILE, LEGAL_FILES, MANAGED_KEY, PROJECT, daemon_files, release_stem
from source_notice import notices, source_url, verify_notices
from sync_release_links import updated_documents


class OpenSourceTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix='lidkeep-licensing-')
        self.addCleanup(work.cleanup)
        self.root = Path(work.name) / 'LidKeep'
        self.info = plistlib.loads((PROJECT / 'Resources/Info.plist').read_bytes())

    def test_installer_links_and_source_use_the_same_release(self):
        self.assertFalse(updated_documents(), 'Run python3 -B script/sync_release_links.py')
        for name in ('README.md', 'README.en.md', 'docs/GUIDE.md', 'docs/GUIDE.en.md'):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes((PROJECT / name).read_bytes())
        info = dict(self.info, CFBundleShortVersionString='1.2.3', CFBundleVersion='456')
        (self.root / 'Resources').mkdir()
        (self.root / 'Resources/Info.plist').write_bytes(plistlib.dumps(info))
        base = 'https://github.com/ysun198/LidKeep/releases/download/installer-1.2.3-456/LidKeep-1.2.3-456-arm64'
        self.assertEqual(source_url(release_stem(info)), base + '.source.zip')
        changed = updated_documents(self.root)
        self.assertEqual(len(changed), 4)
        for path, text in changed.items():
            self.assertEqual(text.count(base + '.pkg'), 1)
            self.assertEqual(text.count('1.2.3'), 3)
            path.write_text(text)
        self.assertEqual(updated_documents(self.root), {})
        (self.root / 'README.md').write_text('No installer link')
        with self.assertRaisesRegex(ValueError, 'README.md'):
            updated_documents(self.root)

    def test_community_identities_are_consistent_without_official_assets_or_feed(self):
        team = 'X012345678'
        identifier = 'org.lidkeep.community.x012345678'
        originals = daemon_files()
        original = (PROJECT / IDENTITY_FILE).read_text()
        community.prepare(self.root, team)
        self.assertEqual(daemon_files(), originals)
        self.assertEqual((PROJECT / IDENTITY_FILE).read_text(), original)
        self.assertFalse((self.root / APP_ICON).exists())
        info = plistlib.loads((self.root / 'Resources/Info.plist').read_bytes())
        self.assertFalse(any(k.startswith('SU') for k in info))
        self.assertNotIn('CFBundleIconFile', info)
        self.assertNotIn(MANAGED_KEY, info)
        self.assertEqual(info['CFBundleIdentifier'], identifier)
        self.assertNotEqual(info['CFBundleIdentifier'], self.info['CFBundleIdentifier'])
        identity = (self.root / IDENTITY_FILE).read_text()
        changed = {a.split(' = ')[0].split()[-1] for a, b in zip(
            original.splitlines(), identity.splitlines()) if a != b}
        self.assertEqual(changed, {'appID', 'signingTeamID', 'installedAppPath', 'stateDirectory'})
        self.assertEqual(len(identity.splitlines()), len(original.splitlines()))
        self.assertIn(f'"/Library/Application Support/{identifier}"', identity)
        self.assertIn(f'"{team}"', identity)
        self.assertIn(f'"{identifier}"', identity)
        self.assertNotIn(self.info['CFBundleIdentifier'], identity)
        for role, data in daemon_files(self.root).items():
            job = plistlib.loads(data)
            name = identifier + '.' + role
            self.assertEqual(job['Label'], name)
            self.assertEqual(job['SpawnConstraint'], {'team-identifier': team, 'signing-identifier': name})
            self.assertEqual(job['AssociatedBundleIdentifiers'], [identifier])
            expected = [name, name + '.application'] if role == 'recovery' else [name]
            self.assertEqual(job['MachServices'], dict.fromkeys(expected, True))
            self.assertTrue(job['Program'].startswith('/Applications/' + community.BUNDLE_NAME + '/'))
        # The child must see the generated Swift identity, not the parent's imported constants.
        subprocess.run([sys.executable, '-B', '-c', (
            'import sys;sys.path.insert(0,"script");from bundle_layout import *;'
            'assert IS_COMMUNITY;[embedded_daemon(k,v) for k,v in daemon_files().items()]'
        )], cwd=self.root, check=True)

    def test_community_identity_requires_one_matching_swift_constant(self):
        declaration = '    public static let appID = "example.app"\n'
        for text in ('', declaration * 2, declaration.replace('let', 'var')):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, 'appID'):
                community.set_community_identity(text, {'appID': 'other.app'})

    def test_invalid_teams_and_occupied_destinations_never_trigger_a_build(self):
        for team in ('', 'abcdefghi1', 'BAD STRING', 'X012345678\n', 'X012345678"'):
            with self.assertRaises(ValueError):
                community.prepare(self.root, team)
        self.assertFalse(self.root.exists())
        self.root.mkdir()
        (self.root / community.BUNDLE_NAME).mkdir()
        with patch.object(community, 'APP', self.root / 'LidKeep.app'), patch.object(community, 'prepare') as prepare:
            with self.assertRaises(FileExistsError):
                community.build('X012345678')
            prepare.assert_not_called()

    def test_official_distribution_has_version_specific_notices(self):
        resources = self.root / 'Contents/Resources'
        resources.mkdir(parents=True)
        files = notices(self.info, official=True)
        self.assertEqual(set(files), {*LEGAL_FILES, 'ThirdPartyNotices.txt', 'SOURCE.txt'})
        url = source_url(release_stem(self.info)).encode()
        self.assertIn(url, files['SOURCE.txt'])
        self.assertNotIn(url, notices(self.info, official=False)['SOURCE.txt'])
        for name, data in files.items():
            (resources / name).write_bytes(data)
        verify_notices(self.root, self.info, official=True)
        for name, data in files.items():
            (resources / name).write_bytes(b'other version')
            with self.assertRaisesRegex(ValueError, name):
                verify_notices(self.root, self.info, official=True)
            (resources / name).write_bytes(data)

    def test_source_tag_and_binary_pin_must_match(self):
        with patch.object(distribution, 'binary_dependencies', return_value={}):
            with self.assertRaisesRegex(ValueError, 'Sparkle'):
                distribution.dependencies(PROJECT)
        with patch.object(distribution.subprocess, 'check_output', return_value='different\n'):
            with self.assertRaisesRegex(ValueError, 'revision'):
                list(distribution.upstream_files(self.root, 'Sparkle', 'expected'))

    def test_source_export_pins_bytes_modes_and_commit_even_if_version_is_unchanged(self):
        def git(*args):
            return subprocess.check_output([
                'git', '-c', 'user.name=LidKeep', '-c', 'user.email=test@local.invalid',
                '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null', *args,
            ], cwd=self.root, text=True).strip()

        for name, data, executable in source_files(PROJECT):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            path.chmod(0o755 if executable else 0o644)
        with self.assertRaisesRegex(ValueError, 'Git'):
            source_commit(self.root, source_files(self.root))
        git('init', '-q')
        git('add', '-f', '.')
        git('commit', '-qm', 'fixture')
        head = git('rev-parse', 'HEAD')
        stem = release_stem(self.info)
        record = self.root / 'dist/releases' / (stem + '.build.json')
        record.parent.mkdir(parents=True)
        record.write_text(json.dumps({'source_commit': head}))

        def revision():
            return distribution.release_revision(self.root, stem, source_files(self.root))

        self.assertEqual(revision(), head)
        path = self.root / 'Package.swift'
        original = path.read_bytes()
        path.chmod(0o755)
        with self.assertRaisesRegex(ValueError, 'Git'):
            revision()
        path.chmod(0o644)
        path.write_bytes(original + b'\n')
        with self.assertRaisesRegex(ValueError, 'Git'):
            revision()
        git('add', 'Package.swift')
        path.write_bytes(original)
        with self.assertRaisesRegex(ValueError, 'Git'):
            revision()
        git('add', 'Package.swift')
        self.assertEqual(revision(), head)
        git('commit', '--allow-empty', '-qm', 'same files, different commit')
        with self.assertRaisesRegex(ValueError, '发行提交'):
            distribution.export(self.root, self.root)
        self.assertFalse((self.root / (stem + '.source.zip')).exists())

    def test_source_archive_includes_dependency_sources_and_checks_license_text(self):
        self.root.mkdir()
        files = {'KeyboardShortcuts': ('url', '3.1.0', 'revision'), 'Sparkle': ('url', '2.10.1', 'revision')}
        fixture = [('LICENSE', b'MIT License', False), ('Sources/file.swift', b'source', False)]
        with patch.object(distribution, 'release_revision', return_value='a' * 40), patch.object(
            distribution, 'dependencies', return_value=files
        ), patch.object(
            distribution.subprocess, 'run'
        ), patch.object(distribution, 'upstream_files', return_value=fixture) as upstream:
            path, digest, commit = distribution.export(self.root)
            self.assertEqual(digest, hashlib.sha256(path.read_bytes()).hexdigest())
            self.assertEqual(path.name, release_stem(self.info) + '.source.zip')
            with zipfile.ZipFile(path) as archive:
                self.assertIn(commit.encode(), archive.read('LidKeep/Dependencies/SOURCES.txt'))
                for name in files:
                    self.assertEqual(archive.read(f'LidKeep/Dependencies/{name}/Sources/file.swift'), b'source')
            upstream.return_value = [('LICENSE', b'new license', False)]
            with self.assertRaisesRegex(ValueError, 'license'):
                distribution.export(self.root)
