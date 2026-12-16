"""The local build and release tools share one LidKeep bundle layout."""
import hashlib
from pathlib import Path
import plistlib
import re

PROJECT = Path(__file__).resolve().parents[1]
APP_ID = 'com.ysun.lidkeep'
SIGNING_TEAM_ID, = re.findall(
    r'^    public static let signingTeamID = "([A-Z0-9]{10})"$',
    (PROJECT / 'Sources/LidKeepCore/Configuration.swift').read_text(), re.M)
APP = PROJECT / 'dist/LidKeep.app'
INSTALLED_APP = Path('/Applications/LidKeep.app')
ARCHITECTURE = 'arm64'
MANAGED_KEY = 'LidKeepInstallerManagedServices'
DAEMON_EXECUTABLES = {'engine': 'LidKeepEngine', 'recovery': 'LidKeepRecovery'}
EXECUTABLES = ('LidKeep', *DAEMON_EXECUTABLES.values())
RESOURCE_BUNDLES = ('LidKeep_LidKeepFeature.bundle', 'KeyboardShortcuts_KeyboardShortcuts.bundle')
APP_ICON = 'marketing/icon-dieguang/LidKeep-Dieguang.icns'


def release_stem(info):
    return f"LidKeep-{info['CFBundleShortVersionString']}-{info['CFBundleVersion']}-{ARCHITECTURE}"


def daemon_files(project=PROJECT):
    """The PKG, the Swift executables and the update channel share the exact file bytes."""
    return {role: (project / 'Resources/LaunchDaemons' / f'{APP_ID}.{role}.plist').read_bytes()
            for role in DAEMON_EXECUTABLES}


def archive_update_channel():
    files = daemon_files()
    digests = b''.join(hashlib.sha256(files[role]).digest() for role in ('engine', 'recovery'))
    return 'managed-' + hashlib.sha256(digests).hexdigest()


def embedded_daemon(role, data):
    """Adapt the installed job to SMAppService only for a standalone development App."""
    identifier = f'{APP_ID}.{role}'
    program = f'Contents/MacOS/{DAEMON_EXECUTABLES[role]}'
    job = plistlib.loads(data)
    constraint = {'team-identifier': SIGNING_TEAM_ID, 'signing-identifier': identifier}
    if (job.get('Label') != identifier or job.get('Program') != str(INSTALLED_APP / program)
            or job.get('SpawnConstraint') != constraint or job.get('UserName') != 'root'
            or 'ProgramArguments' in job or 'BundleProgram' in job):
        raise ValueError(f'Unexpected daemon identity: {identifier}')
    del job['Program'], job['SpawnConstraint']
    job.update(BundleProgram=program, KeepAlive=True, RunAtLoad=True)
    return job


def sparkle_artifact(project):
    frameworks = list((project / '.build/artifacts').rglob('Sparkle.xcframework'))
    if len(frameworks) != 1 or not frameworks[0].is_dir():
        raise ValueError('Expected one resolved Sparkle artifact; run swift package resolve.')
    return frameworks[0].parent
