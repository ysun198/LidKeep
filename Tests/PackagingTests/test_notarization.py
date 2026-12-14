# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "script"))
sys.path.insert(0, str(ROOT / "packaging"))
import notarization as notary
from validation import file_sha256

REQUEST_ID = "12345678-1234-4321-8765-123456789abc"


class FakeApple:
    def __init__(self):
        self.calls = []
        self.interrupt_wait = False
        self.interrupt_staple = False
        self.status = "Accepted"

    def __call__(self, args):
        self.calls.append(args)
        operation = args[1:3]
        if operation == ["notarytool", "submit"]:
            return json.dumps({"id": REQUEST_ID, "status": "In Progress"})
        if operation == ["notarytool", "wait"]:
            if self.interrupt_wait:
                self.interrupt_wait = False
                raise subprocess.CalledProcessError(1, args)
            return json.dumps({"id": REQUEST_ID, "status": self.status})
        if operation == ["stapler", "validate"]:
            if not Path(args[3]).read_bytes().endswith(b"ticket"):
                raise subprocess.CalledProcessError(65, args)
            return "valid"
        if operation == ["stapler", "staple"]:
            path = Path(args[3])
            path.write_bytes(path.read_bytes() + b"ticket")
            if self.interrupt_staple:
                self.interrupt_staple = False
                raise subprocess.CalledProcessError(1, args)
            return "stapled"
        raise AssertionError(args)

    @property
    def submissions(self):
        return sum(args[1:3] == ["notarytool", "submit"] for args in self.calls)


class NotarizationTests(unittest.TestCase):
    def setUp(self):
        output = patch.object(notary, "print", create=True)
        output.start()
        self.addCleanup(output.stop)
        self.directory = tempfile.TemporaryDirectory(prefix="lidkeep-notary-test-")
        self.addCleanup(self.directory.cleanup)
        self.package = Path(self.directory.name) / "LidKeep-test.pkg"
        self.package.write_bytes(b"signed archive")
        self.source = file_sha256(self.package)
        notary.write_checksum(self.package, self.source)
        self.apple = FakeApple()

    def assert_checksum_matches(self):
        expected = self.package.with_name(self.package.name + ".sha256").read_text().split()[0]
        self.assertEqual(expected, file_sha256(self.package))

    def test_replacing_file_and_checksum_cannot_change_the_release_input(self):
        self.package.write_bytes(b"another signed installer")
        notary.write_checksum(self.package, file_sha256(self.package))
        with self.assertRaisesRegex(ValueError, "发行记录"):
            notary.notarize(self.package, "test-profile", self.source, self.apple)
        self.assertEqual(self.apple.calls, [])

    def test_prior_acceptance_is_bound_to_the_original_signed_input(self):
        notary.notarize(self.package, "test-profile", self.source, self.apple)
        notary.require_accepted(self.package, self.source)
        with self.assertRaisesRegex(ValueError, "发行记录"):
            notary.notarize(self.package, "", file_sha256(self.package), self.apple)
        self.assertEqual(self.apple.submissions, 1)

    def test_interrupted_wait_resumes_existing_submission(self):
        self.apple.interrupt_wait = True
        with self.assertRaises(subprocess.CalledProcessError):
            notary.notarize(self.package, "test-profile", self.source, self.apple)
        notary.notarize(self.package, "test-profile", self.source, self.apple)
        self.assertEqual(self.apple.submissions, 1)
        self.assert_checksum_matches()

    def test_stapling_failure_keeps_original_archive_and_resumes_acceptance(self):
        self.apple.interrupt_staple = True
        with self.assertRaises(subprocess.CalledProcessError):
            notary.notarize(self.package, "test-profile", self.source, self.apple)
        self.assertEqual(self.package.read_bytes(), b"signed archive")
        self.assert_checksum_matches()
        notary.notarize(self.package, "", self.source, self.apple)
        self.assertEqual(self.apple.submissions, 1)
        self.assertEqual(self.package.read_bytes(), b"signed archiveticket")
        self.assert_checksum_matches()

    def test_retry_after_later_validation_failure_needs_no_new_upload_or_credentials(self):
        notary.notarize(self.package, "test-profile", self.source, self.apple)
        previous = len(self.apple.calls)
        notary.notarize(self.package, "", self.source, self.apple)
        self.assertEqual(self.apple.calls[previous:], [["/usr/bin/xcrun", "stapler", "validate", self.package]])
        self.assert_checksum_matches()

    def test_crash_between_archive_and_checksum_replacements_is_recoverable(self):
        with patch.object(notary, "write_checksum", side_effect=OSError("interrupted commit")):
            with self.assertRaises(OSError):
                notary.notarize(self.package, "test-profile", self.source, self.apple)
        notary.notarize(self.package, "", self.source, self.apple)
        self.assertEqual(self.apple.submissions, 1)
        self.assert_checksum_matches()

    def test_unrecognized_archive_change_is_rejected(self):
        notary.notarize(self.package, "test-profile", self.source, self.apple)
        self.package.write_bytes(b"different archive")
        with self.assertRaises(ValueError):
            notary.notarize(self.package, "test-profile", self.source, self.apple)
        self.assertEqual(self.apple.submissions, 1)

    def test_rejected_submission_preserves_original_archive(self):
        self.apple.status = "Invalid"
        with self.assertRaises(ValueError):
            notary.notarize(self.package, "test-profile", self.source, self.apple)
        self.assertEqual(self.package.read_bytes(), b"signed archive")
        self.assert_checksum_matches()

    def test_app_archive_resumes_acceptance_without_trying_to_staple_the_zip(self):
        archive = Path(self.directory.name) / 'LidKeep-test.app.zip'
        archive.write_bytes(b'signed application')
        source = file_sha256(archive)
        notary.write_checksum(archive, file_sha256(archive))
        self.apple.interrupt_wait = True
        with self.assertRaises(subprocess.CalledProcessError):
            notary.notarize_app_archive(archive, 'test-profile', source, self.apple)
        notary.notarize_app_archive(archive, 'test-profile', source, self.apple)
        notary.notarize_app_archive(archive, '', source, self.apple)
        self.assertEqual(self.apple.submissions, 1)
        self.assertEqual(archive.read_bytes(), b'signed application')
        self.assertFalse(any(args[1] == 'stapler' for args in self.apple.calls))

    def test_changed_app_archive_cannot_reuse_a_prior_acceptance(self):
        archive = Path(self.directory.name) / 'LidKeep-test.app.zip'
        archive.write_bytes(b'signed application')
        source = file_sha256(archive)
        notary.write_checksum(archive, file_sha256(archive))
        notary.notarize_app_archive(archive, 'test-profile', source, self.apple)
        archive.write_bytes(b'another application')
        notary.write_checksum(archive, file_sha256(archive))
        with self.assertRaises(ValueError):
            notary.notarize_app_archive(archive, 'test-profile', source, self.apple)
        self.assertEqual(self.apple.submissions, 1)


if __name__ == "__main__":
    unittest.main()
