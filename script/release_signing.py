# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Verify the publisher and runtime restrictions on the actual code being shipped."""
import plistlib
import re
import subprocess

from bundle_layout import APP_ID, ARCHITECTURE, DAEMON_EXECUTABLES, EXECUTABLES, SIGNING_TEAM_ID
from source_notice import verify_notices
from sign_sparkle_framework import sparkle_sdk_entries, sparkle_signing_targets

CS_RUNTIME = 0x10000


def publisher_requirement(identifier, *, distribution=False):
    requirement = (f'anchor apple generic and identifier "{identifier}"'
                   f' and certificate leaf[subject.OU] = "{SIGNING_TEAM_ID}"')
    if distribution:
        # The Developer ID Application requirement emitted by codesign. See Apple TN3127.
        requirement += (' and certificate 1[field.1.2.840.113635.100.6.2.6]'
                        ' and certificate leaf[field.1.2.840.113635.100.6.1.13]')
    return requirement


def verify_publisher(path, identifier, *, distribution=False, deep=False):
    subprocess.run(
        ['/usr/bin/codesign', '--verify', '--strict', '--all-architectures',
         *(['--deep'] if deep else []), '-R=' + publisher_requirement(identifier, distribution=distribution), path],
        check=True)


def require_release_runtime(path, architectures):
    signer = None
    for architecture in architectures:
        result = subprocess.run(
            ['/usr/bin/codesign', '--display', '--verbose=4', '--arch', architecture, '--xml', '--entitlements', '-', path],
            capture_output=True, check=True)
        details = result.stderr.decode()
        flags = re.search(r'^CodeDirectory .* flags=0x([0-9a-f]+)', details, re.M)
        if not flags or not int(flags[1], 16) & CS_RUNTIME:
            raise ValueError(f'Missing Hardened Runtime: {path.name} ({architecture})')
        entitlements = plistlib.loads(result.stdout) if result.stdout else {}
        if entitlements != {}:
            raise ValueError(f'Unexpected release entitlements: {path.name} ({architecture})')
        authority = re.search(r'^Authority=(Developer ID Application: .+)$', details, re.M)
        if not authority:
            raise ValueError(f'Missing Developer ID Application signer: {path.name} ({architecture})')
        signer = authority[1]
    return signer


def require_deployment_targets(app, expected_count):
    """Every executable loaded on arm64 must work at the advertised deployment target."""
    def version(text):
        if not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', text):
            raise ValueError('Invalid minimum OS version')
        parts = tuple(map(int, text.split('.')))
        return parts + (0,) * (3 - len(parts))

    contents = app / 'Contents'
    minimum = plistlib.loads((contents / 'Info.plist').read_bytes())['LSMinimumSystemVersion']
    files = sorted(p for p in contents.rglob('*') if not p.is_symlink() and p.is_file() and p.stat().st_mode & 0o111)
    if len(files) != expected_count:
        raise ValueError('Unexpected set of runtime executables')
    commands = subprocess.check_output(['xcrun', 'otool', '-arch', ARCHITECTURE, '-l', *files], text=True)
    targets = re.findall(r'^\s*platform\s+(\S+)\s+minos\s+(\S+)', commands, re.M)
    if len(targets) != len(files):
        raise ValueError('Incomplete Mach-O deployment targets')
    for binary, (platform, target) in zip(files, targets):
        if platform not in ('1', 'MACOS') or version(target) > version(minimum):
            raise ValueError(f'Incompatible with macOS {minimum}: {binary.name} targets {platform}/{target}')


def verify_release_app(app):
    framework = app / 'Contents/Frameworks/Sparkle.framework'
    sdk_entry = next(sparkle_sdk_entries(framework), None)
    if sdk_entry is not None:
        raise ValueError(f'Sparkle SDK material found in embedded framework: {sdk_entry.name}')
    verify_publisher(app, APP_ID, distribution=True, deep=True)
    verify_notices(app, plistlib.loads((app / 'Contents/Info.plist').read_bytes()), official=True)
    signer = require_release_runtime(app, (ARCHITECTURE,))
    binaries = app / 'Contents/MacOS'
    for role, name in DAEMON_EXECUTABLES.items():
        verify_publisher(binaries / name, f'{APP_ID}.{role}', distribution=True)
        require_release_runtime(binaries / name, (ARCHITECTURE,))
    for name in EXECUTABLES:
        symbols = subprocess.check_output(['xcrun', 'nm', '-pa', binaries / name], text=True)
        if re.search(r'^[0-9a-f]+\s+-\s+\S+\s+\S+\s+(?:OSO|SO|FUN)\s', symbols, re.M):
            raise ValueError(f'Release binary contains debug symbols: {name}')
    embedded = sparkle_signing_targets(framework)
    for path, identifier in embedded:
        verify_publisher(path, identifier, distribution=True)
        require_release_runtime(path, (ARCHITECTURE, 'x86_64'))
    require_deployment_targets(app, len(EXECUTABLES) + len(embedded))
    return signer
