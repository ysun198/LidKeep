# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Build an independently signed debug App without installing, launching or updating it."""
import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from atomic_directory import install_directory
from bundle_layout import (APP, DAEMON_EXECUTABLES, IDENTITY_FILE, MANAGED_KEY, OFFICIAL_APP_ID,
                           PROJECT, daemon_files, embedded_daemon)
from export_source import source_files

BUNDLE_NAME = 'LidKeep Community.app'


def set_community_identity(configuration, values):
    # Change only the four literal declarations in the disposable build copy.
    for key, value in values.items():
        declaration = f'    public static let {key} = '
        configuration, count = re.subn(
            rf'^{declaration}"[^"\n]+"$', f'{declaration}"{value}"', configuration, flags=re.M)
        if count != 1:
            raise ValueError(f'Expected one Swift identity declaration for {key}.')
    return configuration


def prepare(root, team):
    if not re.fullmatch('[A-Z0-9]{10}', team):
        raise ValueError('Use a ten-character Apple development team ID.')
    app_id = 'org.lidkeep.community.' + team.lower()
    installed = '/Applications/' + BUNDLE_NAME
    for name, data, executable in source_files(PROJECT):
        target = root / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        target.chmod(0o755 if executable else 0o644)

    configuration = root / IDENTITY_FILE
    configuration.write_text(set_community_identity(configuration.read_text(), {
        'appID': app_id,
        'signingTeamID': team,
        'installedAppPath': installed,
        'stateDirectory': '/Library/Application Support/' + app_id,
    }))
    path = root / 'Resources/Info.plist'
    info = plistlib.loads(path.read_bytes())
    info = {k: v for k, v in info.items() if not k.startswith('SU') and k not in ('CFBundleIconFile', MANAGED_KEY)}
    info.update(CFBundleIdentifier=app_id, CFBundleName='LidKeep Community', CFBundleDisplayName='LidKeep 社区版')
    path.write_bytes(plistlib.dumps(info))

    # SwiftPM embeds these two files by filename. Change their contents in the
    # copy before compiling so launchd, XPC and the compiled jobs agree.
    for role, data in daemon_files(root).items():
        embedded_daemon(role, data)
        job = plistlib.loads(data)
        identifier = app_id + '.' + role
        services = {identifier: True}
        if role == 'recovery':
            services[identifier + '.application'] = True
        job.update(Label=identifier, AssociatedBundleIdentifiers=[app_id], MachServices=services,
                   Program=installed + '/Contents/MacOS/' + DAEMON_EXECUTABLES[role],
                   SpawnConstraint={'team-identifier': team, 'signing-identifier': identifier})
        path = root / 'Resources/LaunchDaemons' / f'{OFFICIAL_APP_ID}.{role}.plist'
        path.write_bytes(plistlib.dumps(job))


def build(team):
    output = APP.parent / BUNDLE_NAME
    if os.path.lexists(output):
        raise FileExistsError(f'Move the previous build before continuing: {output}')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.community-', dir=output.parent) as folder:
        root = Path(folder) / 'LidKeep'
        prepare(root, team)
        subprocess.run([sys.executable, '-B', 'script/app_bundle.py', 'debug', '--build'], cwd=root, check=True)
        install_directory(root / APP.relative_to(PROJECT), output)
    print('LIDKEEP_COMMUNITY_BUILD_OK', output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--team', required=True, help='your Apple development team ID')
    try:
        build(parser.parse_args().team)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from error
