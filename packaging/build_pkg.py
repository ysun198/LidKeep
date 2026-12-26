#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Build LidKeep's native installer: App, two system jobs, one installation transaction."""
import argparse
import hashlib
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from xml.sax.saxutils import escape

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'script'))
from bundle_layout import (
    APP, APP_ICON, APP_ID, ARCHITECTURE, EXECUTABLES, MANAGED_KEY, PROJECT, SIGNING_TEAM_ID,
    archive_update_channel, daemon_files,
)
from release_signing import publisher_requirement, verify_release_app
from validation import file_sha256, hashes, write_receipt


def run(*args):
    subprocess.run([str(arg) for arg in args], check=True)


def set_file_icon(package):
    digest = file_sha256(package)
    run('/usr/bin/swift', PROJECT / 'packaging/render_welcome.swift', '--package-icon', PROJECT / APP_ICON, package)
    if file_sha256(package) != digest:
        raise ValueError('安装包图标操作改变了已验证的文件内容。')


def prepare_app(app, identity, timestamp=False):
    """Only a staged distribution copy is changed; developer Run keeps its existing lifecycle."""
    path = app / 'Contents/Info.plist'
    info = plistlib.loads(path.read_bytes())
    if info['CFBundleIdentifier'] != APP_ID:
        raise ValueError('Unexpected App identity')
    embedded = app / 'Contents/Library/LaunchDaemons'
    if info.get(MANAGED_KEY) is True and not embedded.exists():
        return
    info[MANAGED_KEY] = True
    path.write_bytes(plistlib.dumps(info))
    if embedded.exists():
        shutil.rmtree(embedded)
    run('/usr/bin/codesign', '--force', '--sign', identity,
        '--timestamp' if timestamp else '--timestamp=none', '--options', 'runtime', app)
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)


def app_cdhash(app):
    """Bind postinstall to the signed arm64 payload, including same-version rebuilds."""
    result = subprocess.run(
        ['/usr/bin/codesign', '--display', '--verbose=4', '--arch', ARCHITECTURE, app],
        check=True, capture_output=True, text=True)
    hashes = re.findall(r'^CDHash=([0-9a-f]{40})$', result.stderr, re.M)
    if len(hashes) != 1:
        raise ValueError('无法确认待安装 App 的代码签名摘要。')
    return hashes[0]


def write_installer_scripts(destination, app):
    for role, data in daemon_files().items():
        (destination / f'{role}.plist').write_bytes(data)
    helper = destination / 'verify-jobs'
    shutil.copyfile(PROJECT / 'packaging/scripts/verify-jobs', helper)
    helper.chmod(0o755)
    for name in ('preinstall', 'postinstall'):
        source = (PROJECT / 'packaging/scripts' / name).read_text()
        # Allow a previously installed same-team development build to stop.
        # Only the new distribution may be started by the installer.
        requirement = publisher_requirement(APP_ID, distribution=name == 'postinstall')
        if name == 'postinstall':
            requirement += f' and cdhash H"{app_cdhash(app)}"'
        else:
            # Repair can wake only a Developer ID signed Recovery from an installed PKG.
            source = source.replace('@RECOVERY_REQUIREMENT@',
                                    publisher_requirement(APP_ID + '.recovery', distribution=True))
        target = destination / name
        target.write_text(source.replace('@LIDKEEP_REQUIREMENT@', requirement))
        target.chmod(0o755)


def packed_files(root):
    """Compare actual bytes, executable bits and symlink targets after pkgbuild."""
    return {p.relative_to(root).as_posix():
            ('link', str(p.readlink())) if p.is_symlink() else ('file', file_sha256(p), p.stat().st_mode & 0o111)
            for p in root.rglob('*') if p.is_symlink() or p.is_file()}


def payload_permissions(root, *, prepare=False):
    """A root-owned installation must be usable by the console user, independent of the builder's umask."""
    if root.is_symlink() or not root.is_dir():
        raise ValueError(f'Invalid payload directory: {root}')
    for path in (root, *root.rglob('*')):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            continue  # Sparkle links are checked by target, never followed for chmod.
        if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            raise ValueError(f'Unexpected payload entry: {path}')
        expected = 0o755 if stat.S_ISDIR(mode) or mode & 0o111 else 0o644
        if stat.S_IMODE(mode) != expected:
            if not prepare:
                raise ValueError(f'Unexpected payload permissions: {path} ({stat.S_IMODE(mode):04o})')
            path.chmod(expected)


def verify_payload(package, app):
    """Compare both unsigned and final signed packages to the canonical App and service definitions."""
    payload_permissions(app)
    payload = {'Applications/LidKeep.app/' + name: value for name, value in packed_files(app).items()}
    for role, data in daemon_files().items():
        payload[f'Library/LaunchDaemons/{APP_ID}.{role}.plist'] = ('file', hashlib.sha256(data).hexdigest(), 0)
    with tempfile.TemporaryDirectory(prefix='lidkeep-verify-') as directory:
        expanded = Path(directory) / 'expanded'
        run('/usr/sbin/pkgutil', '--expand-full', package, expanded)
        component = expanded / 'LidKeepApp.pkg'
        if list(expanded.glob('*.pkg')) != [component] or component.is_symlink() or not component.is_dir():
            raise ValueError('安装包必须仅包含 LidKeepApp.pkg。')
        payload_permissions(component / 'Payload')
        scripts = Path(directory) / 'scripts'
        scripts.mkdir()
        write_installer_scripts(scripts, app)
        for folder, expected in [('Payload', payload), ('Scripts', packed_files(scripts))]:
            actual = packed_files(component / folder)
            if expected != actual:
                changed = sorted(k for k in expected.keys() | actual.keys() if expected.get(k) != actual.get(k))
                raise ValueError(f'Unexpected installer {folder}: {changed}')
        verify_release_app(component / 'Payload/Applications/LidKeep.app')


def build(output, source=APP, timestamp=False):
    identity = verify_release_app(source)
    team = SIGNING_TEAM_ID
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.lidkeep-pkg-', dir=output.parent) as directory:
        work = Path(directory)
        root = work / 'root'
        app = root / 'Applications/LidKeep.app'
        app.parent.mkdir(parents=True)
        run('/usr/bin/ditto', source, app)
        prepare_app(app, identity, timestamp)
        verify_release_app(app)
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        version, build_number = info['CFBundleShortVersionString'], info['CFBundleVersion']
        daemons = root / 'Library/LaunchDaemons'
        daemons.mkdir(parents=True)
        for role, data in daemon_files().items():
            path = daemons / f'{APP_ID}.{role}.plist'
            path.write_bytes(data)
        payload_permissions(root, prepare=True)
        components = work / 'Components.plist'
        run('/usr/bin/pkgbuild', '--analyze', '--root', root, components)
        settings = plistlib.loads(components.read_bytes())
        for bundle in settings:
            bundle['BundleIsRelocatable'] = False
            bundle['BundleHasStrictIdentifier'] = True
            bundle['BundleOverwriteAction'] = 'upgrade'
        components.write_bytes(plistlib.dumps(settings))
        scripts = work / 'Scripts'
        scripts.mkdir()
        write_installer_scripts(scripts, app)
        package = work / 'LidKeepApp.pkg'
        run('/usr/bin/pkgbuild', '--root', root, '--component-plist', components,
            '--scripts', scripts, '--identifier', APP_ID + '.pkg',
            '--version', f'{version}.{build_number}', '--install-location', '/',
            '--ownership', 'recommended', package)
        templates = PROJECT / 'packaging/resources'
        resources = work / 'Resources'
        resources.mkdir()
        icon = Path(info['CFBundleIconFile'])
        if not icon.suffix:
            icon = icon.with_suffix('.icns')
        run('/usr/bin/swift', PROJECT / 'packaging/render_welcome.swift', templates / 'Welcome.html',
            app / 'Contents/Resources' / icon, resources / 'Welcome.rtfd')
        shutil.copyfile(templates / 'Conclusion.html', resources / 'Conclusion.html')
        distribution = work / 'Distribution.xml'
        distribution.write_text(f'''<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>LidKeep</title>
    <welcome file="Welcome.rtfd" uti="com.apple.flat-rtfd"/>
    <conclusion file="Conclusion.html" mime-type="text/html"/>
    <options customize="never" require-scripts="true" hostArchitectures="{ARCHITECTURE}"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check script="checkStartupVolume()">
        <allowed-os-versions><os-version min="{escape(info['LSMinimumSystemVersion'])}"/></allowed-os-versions>
    </volume-check>
    <script><![CDATA[
        function checkStartupVolume() {{
            if (my.target.mountpoint === "/") {{
                return true;
            }}
            my.result.type = "Fatal";
            my.result.message = "LidKeep 只能安装到当前启动盘。";
            return false;
        }}
    ]]></script>
    <choices-outline><line choice="app"/></choices-outline>
    <choice id="app" visible="false"><pkg-ref id="{APP_ID}.pkg"/></choice>
    <pkg-ref id="{APP_ID}.pkg" version="{escape(version)}.{escape(build_number)}">
        <must-close><app id="{APP_ID}"/></must-close>
        LidKeepApp.pkg
    </pkg-ref>
</installer-gui-script>''', encoding='utf-8')
        staged = work / 'LidKeep.pkg'
        run('/usr/bin/productbuild', '--distribution', distribution, '--resources', resources,
            '--package-path', work, staged)
        verify_payload(staged, app)
        record = {
            'version': version, 'build': build_number, 'team': team, 'installer_managed': True,
            'archive_update_channel': archive_update_channel(),
            'pkg_sha256': file_sha256(staged),
            'binary_sha256': {name: file_sha256(app / 'Contents/MacOS' / name)
                              for name in EXECUTABLES},
            'inputs': hashes(PROJECT, ('packaging', 'Resources/LaunchDaemons'),
                             ('script/bundle_layout.py', 'script/release_signing.py',
                              'script/sign_sparkle_framework.py', 'script/validation.py')),
        }
        staged.replace(output)
        return record


def local_output(output):
    output = output.absolute()
    if output.suffix != '.pkg' or output.is_symlink() or output.with_suffix('.build.json').is_symlink():
        raise ValueError('本地安装包须使用普通的 .pkg 路径。')
    for name in ('releases', 'update-feed'):
        if (PROJECT / 'dist' / name).resolve() in output.resolve().parents:
            raise ValueError('本地测试包不能写入发行目录。')
    return output


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, default=PROJECT / 'dist/LidKeep.pkg')
    parser.add_argument('--app', type=Path, default=APP)
    parser.add_argument('--timestamp', action='store_true')
    args = parser.parse_args()
    output = local_output(args.output)
    record = build(output, args.app.absolute(), args.timestamp)
    set_file_icon(output)
    write_receipt(output.with_suffix('.build.json'), record)
    print(f'LIDKEEP_LOCAL_PKG {output}')
    print('Installer signing and notarization have not been performed.')
