# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'script'))
import app_bundle
import release_signing as signing


class ReleaseSigningTests(unittest.TestCase):
    def test_nested_components_cannot_raise_the_minimum_os(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / 'App'
            contents = app / 'Contents'
            contents.mkdir(parents=True)
            (contents / 'Info.plist').write_bytes(plistlib.dumps({'LSMinimumSystemVersion': '15.0'}))
            for name in ('App', 'Updater'):
                (contents / name).touch(mode=0o755)
            primary = ' platform 1\n    minos 15.0.0\n'
            with patch.object(signing.subprocess, 'check_output') as load_commands:
                load_commands.return_value = primary + ' platform 1\n    minos 12.0\n'
                signing.require_deployment_targets(app, 2)
                for other in ['', ' platform 1\n    minos 15.0.1\n', ' platform 2\n    minos 12.0\n']:
                    load_commands.return_value = primary + other
                    with self.assertRaises(ValueError):
                        signing.require_deployment_targets(app, 2)

    def test_release_rejects_runtime_exceptions_on_any_slice(self):
        hardened = b'CodeDirectory v=20500 size=400 flags=0x10000(runtime) hashes=1+2\n'
        leaf = b'Authority=Developer ID Application: Publisher\n'
        output = subprocess.CompletedProcess([], 0, b'', hardened + leaf)
        exceptions = (
            {'com.apple.security.get-task-allow': True},
            {'com.apple.security.cs.disable-library-validation': True},
            {'com.apple.security.cs.allow-dyld-environment-variables': True},
        )
        for entitlements in exceptions:
            second_slice = subprocess.CompletedProcess([], 0, plistlib.dumps(entitlements), hardened + leaf)
            with self.subTest(entitlements=entitlements), patch.object(
                signing.subprocess, 'run', side_effect=[output, second_slice]
            ), self.assertRaisesRegex(ValueError, r'Unexpected release entitlements: Sparkle \(x86_64\)'):
                signing.require_release_runtime(Path('Sparkle'), ('arm64', 'x86_64'))

    def test_developer_id_without_hardened_runtime_is_rejected(self):
        details = b'CodeDirectory v=20500 size=400 flags=0x0(none) hashes=1+2\n'
        details += b'Authority=Developer ID Application: Publisher\n'
        signed = subprocess.CompletedProcess([], 0, b'', details)
        with patch.object(signing.subprocess, 'run', return_value=signed):
            with self.assertRaisesRegex(ValueError, 'Missing Hardened Runtime'):
                signing.require_release_runtime(Path('LidKeep'), ('arm64',))

    def test_adhoc_copy_with_the_right_role_is_not_the_publisher(self):
        with tempfile.TemporaryDirectory() as temporary:
            executable = Path(temporary) / 'publisher-check'
            subprocess.run(['/bin/cp', '/usr/bin/true', executable], check=True)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--identifier', signing.APP_ID, executable],
                           check=True, capture_output=True)
            with self.assertRaises(subprocess.CalledProcessError):
                signing.verify_publisher(executable, signing.APP_ID, distribution=True)

    def test_explicit_signer_cannot_override_the_team(self):
        allowed = 'Developer ID Application: Publisher (' + signing.SIGNING_TEAM_ID + ')'
        foreign = 'Developer ID Application: Foreign (ZZZZZZZZZZ)'
        with patch.object(app_bundle, 'valid_signing_identities', return_value=[('allowed', allowed), ('foreign', foreign)]):
            with patch.dict(app_bundle.os.environ, {'LIDKEEP_SIGNING_IDENTITY': 'foreign'}):
                with self.assertRaises(SystemExit):
                    app_bundle.signing_identity('release')
            with patch.dict(app_bundle.os.environ, {'LIDKEEP_SIGNING_IDENTITY': ''}):
                self.assertEqual(app_bundle.signing_identity('release'), 'allowed')

    def test_development_signer_uses_the_certificate_team_instead_of_its_display_name(self):
        valid = [('eligible', 'Apple Development: Developer (INDIVIDUAL)'),
                 ('foreign', 'Apple Development: Other (' + signing.SIGNING_TEAM_ID + ')')]
        with patch.object(app_bundle, 'valid_signing_identities', return_value=valid), patch.object(
            app_bundle, 'development_certificates', return_value=['eligible']
        ), patch.dict(app_bundle.os.environ, {'LIDKEEP_SIGNING_IDENTITY': ''}):
            self.assertEqual(app_bundle.signing_identity('debug'), 'eligible')
            with self.assertRaises(SystemExit):
                app_bundle.signing_identity('release')
