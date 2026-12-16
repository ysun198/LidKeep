# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""One identity for the tested build, its signed derivatives and every release operation."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

import build_pkg

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'script'))
import notarization
from app_bundle import verified_build
from bundle_layout import APP, EXECUTABLES, MANAGED_KEY, PROJECT, SIGNING_TEAM_ID, release_stem
from export_source import source_commit, source_files
from release_signing import verify_release_app
from update_source import APPCAST_URL, validate_update_feed
from validation import file_sha256, quality_inputs, read_receipt, require_distribution

APP_OUTPUTS = {'.app.zip': 'app_archive_sha256'}
INSTALLER_OUTPUTS = {'.zip': 'update_archive_sha256', '.pkg': 'pkg_input_sha256'}
DELIVERY_KEYS = {*INSTALLER_OUTPUTS.values(), 'installed_binary_sha256'}


def release_manifest(manifest):
    return dict(manifest, source_commit=source_commit(PROJECT, source_files(PROJECT)))


def current_build():
    manifest, info = verified_build()
    identity = verify_release_app(APP)
    if validate_update_feed(info, manifest.get('update_feed_url')) != APPCAST_URL:
        raise ValueError('发行版未绑定 LidKeep 更新地址。')
    require_distribution(PROJECT, manifest)
    return release_manifest(manifest), info, identity


def release_record(package, manifest):
    path = package.with_suffix('.build.json')
    if path.is_symlink():
        raise ValueError('发行记录不能是符号链接。')
    record = read_receipt(path)
    # The installer flag changes during preparation. Keep the original executable
    # hashes alongside the hashes produced by timestamping and re-signing.
    expected = dict(manifest, installer_managed=True, team=SIGNING_TEAM_ID,
                    archive_update_channel=build_pkg.archive_update_channel(),
                    quality_inputs=quality_inputs(PROJECT))
    if (not isinstance(record, dict) or not record.get('app_archive_sha256')
            or any(record.get(key) != value for key, value in expected.items())):
        raise ValueError('发行文件与当前验收构建不一致，请使用新的构建号重新准备发行。')
    return record


def verified_update():
    manifest, info, _ = current_build()
    package = PROJECT / 'dist/releases' / (release_stem(info) + '.pkg')
    record = release_record(package, manifest)
    update = verify_delivery(package, record, info, accepted=True)
    subprocess.run(['/usr/bin/xcrun', 'stapler', 'validate', str(package)], check=True)
    return info, record, update


def verify_delivery(package, record, info, *, accepted=False):
    if not DELIVERY_KEYS.issubset(record):
        raise ValueError('安装包与更新包尚未完成准备，请继续当前构建的公证步骤。')
    update = package.with_suffix('.zip')
    notarization.require_accepted(package.with_suffix('.app.zip'), record['app_archive_sha256'])
    notarization.verified_artifact(update, record['update_archive_sha256'])
    if accepted:
        notarization.require_accepted(package, record['pkg_input_sha256'])
    else:
        notarization.verified_artifact(package, record['pkg_input_sha256'], resume=True)
    subprocess.run(['/usr/sbin/pkgutil', '--check-signature', str(package)], check=True)
    validate_update_archive(update, record, info)
    return update


def validate_update_archive(update, record, info):
    with tempfile.TemporaryDirectory(prefix='lidkeep-update-verify-') as directory:
        subprocess.run(['/usr/bin/ditto', '-x', '-k', str(update), directory], check=True)
        app = Path(directory) / 'LidKeep.app'
        verify_release_app(app)
        subprocess.run(['/usr/bin/xcrun', 'stapler', 'validate', str(app)], check=True)
        released = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        validate_update_feed(released, info['SUFeedURL'])
        keys = ('CFBundleIdentifier', 'CFBundleVersion', 'CFBundleShortVersionString',
                'LSMinimumSystemVersion', 'SUFeedURL', 'SUPublicEDKey')
        binaries = {name: file_sha256(app / 'Contents/MacOS' / name) for name in EXECUTABLES}
        if (not released.get(MANAGED_KEY) or SIGNING_TEAM_ID != record['team']
                or any(released[key] != info[key] for key in keys) or binaries != record['installed_binary_sha256']):
            raise ValueError('更新 ZIP 的 App 与当前构建及首次安装包不一致。')
        build_pkg.verify_payload(update.with_suffix('.pkg'), app)
