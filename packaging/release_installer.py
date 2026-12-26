#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Prepare the private installer PKG and the matching Sparkle archive."""
from contextlib import contextmanager
from datetime import datetime, timezone
from email.utils import format_datetime
import fcntl
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

import build_pkg
import generate_update_feed
import notarization
import publish_github_updates
import release_files
from release_candidate import (APP_OUTPUTS, INSTALLER_OUTPUTS, DELIVERY_KEYS, current_build,
                               release_manifest, release_record, verify_delivery)

from app_bundle import require_sources, valid_signing_identities, verify_executables
from bundle_layout import APP, APP_ID, DAEMON_EXECUTABLES, PROJECT, SIGNING_TEAM_ID, release_stem
from release_signing import verify_release_app
from sign_sparkle_framework import sign_sparkle_framework
from validation import file_sha256, quality_inputs, read_receipt


def run(*arguments):
    subprocess.run([str(value) for value in arguments], check=True)


def preflight():
    manifest, info, identity = current_build()
    requested = os.environ.get('LIDKEEP_SIGNING_IDENTITY', '').strip()
    matches = [name for fingerprint, name in valid_signing_identities()
               if name == identity and (not requested or requested in (name, fingerprint))]
    if len(matches) != 1:
        raise ValueError('钥匙串缺少当前 App 对应的唯一 Developer ID Application 签名身份。')
    print(f"LidKeep 分发预检通过：{manifest['version']}（{manifest['build']}）", flush=True)
    return manifest, info, identity, SIGNING_TEAM_ID


def package():
    inputs = quality_inputs(PROJECT)
    manifest, info, identity, team = preflight()
    stem = release_stem(info)
    releases = PROJECT / 'dist/releases'
    releases.mkdir(parents=True, exist_ok=True)
    archive = releases / (stem + '.app.zip')
    target = releases / (stem + '.pkg')
    if release_files.resume(target, manifest):
        print('LIDKEEP_APP_ARCHIVE_READY', archive)
        return
    release_files.require_vacant(target, {**APP_OUTPUTS, **INSTALLER_OUTPUTS})
    if os.path.lexists(target.with_suffix('.build.json')):
        raise ValueError('发行记录已存在，请保留原文件并使用新的构建号。')
    with tempfile.TemporaryDirectory(prefix='.lidkeep-release-', dir=releases) as directory:
        work = Path(directory)
        app = work / 'LidKeep.app'
        run('/usr/bin/ditto', APP, app)
        run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
        verify_executables(app, manifest)
        if plistlib.loads((app / 'Contents/Info.plist').read_bytes()) != info:
            raise ValueError('暂存 App 与已核验的元数据不符。')
        build_pkg.prepare_app(app, identity, timestamp=True)
        sign_sparkle_framework(app / 'Contents/Frameworks/Sparkle.framework', identity, timestamp=True)
        for role, name in DAEMON_EXECUTABLES.items():
            run('/usr/bin/codesign', '--force', '--timestamp', '--options', 'runtime', '--sign', identity,
                '--identifier', APP_ID + '.' + role, app / 'Contents/MacOS' / name)
        run('/usr/bin/codesign', '--force', '--timestamp', '--options', 'runtime', '--sign', identity, app)
        build_pkg.payload_permissions(app, prepare=True)
        verify_release_app(app)
        prepared_archive = work / archive.name
        run('/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, prepared_archive)
        require_sources(manifest)
        current = release_manifest(read_receipt(APP.parent / 'current-build.json'))
        if quality_inputs(PROJECT) != inputs or current != manifest:
            raise ValueError('打包期间发行输入已变化。')
        checksum = file_sha256(prepared_archive)
        record = dict(manifest, quality_inputs=inputs, installer_managed=True, team=team,
                      archive_update_channel=build_pkg.archive_update_channel(),
                      pub_date=format_datetime(datetime.now(timezone.utc)), app_archive_sha256=checksum)
        release_files.commit(target, manifest, record, work)
    print('LIDKEEP_APP_ARCHIVE_READY', archive)


def installer_identity(team):
    identities = subprocess.check_output(['/usr/bin/security', 'find-identity', '-v'], text=True)
    names = re.findall(r'"(Developer ID Installer: [^"\n]+)"', identities)
    matches = [name for name in names if name.endswith('(' + team + ')')]
    if len(matches) != 1:
        raise ValueError('缺少同团队唯一的 Developer ID Installer 签名身份，未上传任何公证文件。')
    return matches[0]


def notarize(target):
    manifest, info, _, _ = preflight()
    target = target.absolute()
    releases = PROJECT / 'dist/releases'
    if target.parent.resolve() != releases.resolve() or target.name != release_stem(info) + '.pkg':
        raise ValueError('仅接受 dist/releases 中当前验收构建的 LidKeep PKG。')
    update = target.with_suffix('.zip')
    if target.is_symlink() or update.is_symlink():
        raise ValueError('发行文件不能是符号链接。')
    release_files.resume(target, manifest)
    record = release_record(target, manifest)
    # Validate both signing identities before the first possible upload.
    identity = installer_identity(record['team'])
    profile = os.environ.get('LIDKEEP_NOTARY_PROFILE', '')
    archive = target.with_suffix('.app.zip')
    if not target.exists():
        if DELIVERY_KEYS.intersection(record):
            raise ValueError('当前发行的安装包已丢失，请按原摘要恢复，未重新签名。')
        release_files.require_vacant(target, INSTALLER_OUTPUTS)
        notarization.notarize_app_archive(archive, profile, record['app_archive_sha256'])
        with tempfile.TemporaryDirectory(prefix='.lidkeep-release-', dir=releases) as directory:
            work = Path(directory)
            run('/usr/bin/ditto', '-x', '-k', archive, work)
            app = work / 'LidKeep.app'
            run('/usr/bin/xcrun', 'stapler', 'staple', app)
            build_pkg.payload_permissions(app, prepare=True)
            run('/usr/bin/xcrun', 'stapler', 'validate', app)
            run('/usr/bin/syspolicy_check', 'distribution', app)
            staged_update = work / update.name
            run('/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, staged_update)
            unsigned = work / 'unsigned.pkg'
            contents = build_pkg.build(unsigned, app, timestamp=True)
            signed = work / target.name
            run('/usr/bin/productsign', '--sign', identity, '--timestamp', unsigned, signed)
            record['pkg_input_sha256'] = file_sha256(signed)
            record['update_archive_sha256'] = file_sha256(staged_update)
            record['installed_binary_sha256'] = contents['binary_sha256']
            release_files.commit(target, manifest, record, work)
    verify_delivery(target, record, info)
    notarization.notarize(target, profile, record['pkg_input_sha256'])
    build_pkg.set_file_icon(target)
    run('/usr/sbin/pkgutil', '--check-signature', target)
    run('/usr/sbin/spctl', '--assess', '--type', 'install', '--verbose=2', target)
    print('LIDKEEP_PKG_NOTARIZED', target)
    print('LIDKEEP_UPDATE_ARCHIVE_READY', update)


@contextmanager
def release_lock():
    releases = PROJECT / 'dist/releases'
    releases.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(releases, os.O_RDONLY)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError('另一个 LidKeep 发行操作正在运行。') from error
        yield
    finally:
        os.close(descriptor)


def main(arguments):
    if not arguments or arguments == ['preflight']:
        preflight()
        return
    action, *operands = arguments
    operand_counts = {'package': 0, 'notarize': 1, 'appcast': 0, 'publish': 0}
    if len(operands) != operand_counts.get(action):
        raise SystemExit('用法：package_distribution.sh [preflight|package|notarize <LidKeep.pkg>|appcast|publish]')
    with release_lock():
        if action == 'package':
            package()
        elif action == 'notarize':
            notarize(Path(operands[0]))
            generate_update_feed.export_feed()
        elif action == 'appcast':
            generate_update_feed.export_feed()
        else:
            publish_github_updates.main()


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (ValueError, OSError) as error:
        raise SystemExit(str(error)) from error
