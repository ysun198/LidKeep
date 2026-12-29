# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

import hashlib
import os
from pathlib import Path
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import export_source as source
from validation import LEGAL_FILES, file_sha256, quality_files


class SourceExportTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix='lidkeep-source-test-')
        self.addCleanup(work.cleanup)
        self.work = Path(work.name)
        self.archive = self.work / 'source.zip'

    def test_exports_exact_inputs_and_scripts_with_no_git_or_workstation_files(self):
        digest = source.export(self.archive)
        self.assertEqual(digest, source.export(self.work / 'second.zip'))
        with self.assertRaises(FileExistsError):
            source.export(self.archive)
        self.assertEqual(digest, hashlib.sha256(self.archive.read_bytes()).hexdigest())
        inputs = {p.relative_to(source.PROJECT).as_posix(): file_sha256(p) for p in quality_files()}
        files = {}
        with zipfile.ZipFile(self.archive) as archive:
            self.assertIsNone(archive.testzip())
            for entry in archive.infolist():
                name = Path(entry.filename).relative_to('LidKeep').as_posix()
                files[name] = hashlib.sha256(archive.read(entry)).hexdigest()
                if name.endswith('.sh') or name.startswith('packaging/scripts/'):
                    self.assertTrue(entry.external_attr >> 16 & 0o111, name)
        self.assertEqual(set(files), set(inputs) | source.DOCUMENTS)
        self.assertEqual({name: files[name] for name in inputs}, inputs)
        self.assertTrue(set(LEGAL_FILES) <= files.keys())
        self.assertFalse(any(name.startswith('marketing/') or name.endswith('.icns') for name in files))
        self.assertEqual(files['LICENSE'], '3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986')
        self.assertIn('SPDX-License-Identifier: GPL-3.0-only', (source.PROJECT / 'NOTICE').read_text())

    def test_checkout_matches_the_source_manifest(self):
        if not (source.PROJECT / '.git').exists():
            return  # An extracted ZIP has no Git index.
        # Check precisely this working copy, including new and removed files.
        # Exporting a commit separately checks the exact Git tree and blobs.
        paths = subprocess.check_output(
            ['git', 'ls-files', '--cached', '--others', '--exclude-standard', '-z'],
            cwd=source.PROJECT).decode().split('\0')[:-1]
        names = [path for path in paths if (source.PROJECT / path).exists()]
        self.assertEqual(sorted(names), (source.PROJECT / source.MANIFEST).read_text().splitlines())

    def test_documents_resolve_inside_the_standalone_tree(self):
        files = {name: data for name, data, _ in source.source_files(source.PROJECT)}
        for name in source.DOCUMENTS | set(LEGAL_FILES):
            if not name.endswith('.md'): continue
            for link in re.findall(r'\]\(([^)]+)\)', files[name].decode()):
                if link.startswith(('https://', '#')): continue
                path = posixpath.normpath(posixpath.join(posixpath.dirname(name), link.split('#')[0]))
                self.assertTrue(path in files or any(key.startswith(path + '/') for key in files), (name, link))

    def test_source_epoch_is_reproducible_and_rejects_invalid_zip_dates(self):
        with patch.dict(os.environ, SOURCE_DATE_EPOCH='1735689600'):
            source.export(self.archive)
        with zipfile.ZipFile(self.archive) as archive:
            self.assertEqual({entry.date_time for entry in archive.infolist()}, {(2025, 1, 1, 0, 0, 0)})
        with patch.dict(os.environ, SOURCE_DATE_EPOCH='0'), self.assertRaises(ValueError):
            source.export(self.work / 'invalid.zip')

    def test_unreviewed_files_links_and_private_material_never_reach_an_archive(self):
        root = self.work / 'tree'
        for name, _, _ in source.source_files(source.PROJECT):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source.PROJECT / name, path)
        extra = root / 'Sources/unknown.swift'
        extra.touch()
        with self.assertRaisesRegex(ValueError, 'manifest'):
            source.export(self.archive, root)
        extra.unlink()
        readme = root / 'README.md'
        readme.unlink()
        readme.symlink_to(self.work / 'private')
        readme.resolve().write_text('outside')
        with self.assertRaisesRegex(ValueError, 'linked'):
            source.export(self.archive, root)
        readme.unlink()
        readme.write_text('-----BEGIN ' + 'PRIVATE KEY-----')
        with self.assertRaisesRegex(ValueError, 'private content'):
            source.export(self.archive, root)
        self.assertFalse(self.archive.exists())
