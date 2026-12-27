#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""从同一次构建发布 GitHub 安装包和 App 自动更新。"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'packaging'))
import publish_github_updates as updates
import release_installer as installer
from app_bundle import binary_dependencies
from release_files import older_release, prune_debug_symbols
from bundle_layout import ARCHITECTURE, PROJECT, release_stem
from export_source import source_commit, source_files
from source_notice import SOURCE_REPOSITORY, release_asset_base, release_tag, source_url
from sync_release_links import updated_documents
from validation import file_sha256, require_runtime

API = 'repos/' + SOURCE_REPOSITORY
VERSION = r'(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}'


def git(*args):
    return subprocess.check_output(['git', '-c', 'push.followTags=false', *args], cwd=PROJECT, text=True).strip()


def check_origin():
    for kind in ((), ('--push',)):
        url = git('remote', 'get-url', *kind, '--all', 'origin').removesuffix('.git')
        if url not in ('https://github.com/' + SOURCE_REPOSITORY, 'git@github.com:' + SOURCE_REPOSITORY):
            raise ValueError('请核对 origin，发行只能推送到 ' + SOURCE_REPOSITORY)


def plan(version):
    if not re.fullmatch(VERSION, version):
        raise ValueError('版本号格式应为 0.34.0。')
    check_origin()
    head = source_commit(PROJECT, source_files(PROJECT))
    refs = {name: sha for sha, name in (line.split() for line in
            git('ls-remote', 'origin', 'refs/heads/main', 'refs/tags/installer-*').splitlines())}
    base = refs.get('refs/heads/main')
    if not base or git('merge-base', base, head) != base or git('rev-list', '--max-parents=0', base + '..' + head):
        raise ValueError('请先同步公开的 main，发行不能带入独立的本地历史。')
    path = PROJECT / 'Resources/Info.plist'
    info = plistlib.loads(path.read_bytes())
    old = info['CFBundleShortVersionString']
    if tuple(map(int, version.split('.'))) < tuple(map(int, old.split('.'))):
        raise ValueError('发行版本不能倒退。')
    changes = {}
    if version != old:
        info.update(CFBundleShortVersionString=version, CFBundleVersion=str(int(info['CFBundleVersion']) + 1))
        changes[path] = plistlib.dumps(info, sort_keys=False)
        changes.update({p: s.encode() for p, s in updated_documents(PROJECT, info=info).items()})
    elif updated_documents(PROJECT):
        raise ValueError('当前版本的下载链接未同步。')
    stem = release_stem(info)
    tag = release_tag(stem)
    for name, sha in refs.items():
        match = re.fullmatch(r'refs/tags/installer-(.+)-(\d+)', name)
        if not match:
            continue
        if name == 'refs/tags/' + tag and not changes and refs.get(name + '^{}', sha) == head:
            if not (PROJECT / 'dist/releases' / (stem + '.build.json')).is_file():
                raise ValueError('发行标签已存在，请在保留原构建记录的发行机上继续。')
            continue
        if match[1] == version or int(match[2]) >= int(info['CFBundleVersion']):
            raise ValueError('版本或构建号已发布，拒绝复用。')
    if git('tag', '--list', tag) and (changes or git('rev-parse', f'refs/tags/{tag}^{{}}') != head):
        raise ValueError('已有同名本地标签，未覆盖。')
    return info, changes


def commit_version(info, changes):
    if changes:
        previous = {path: path.read_bytes() for path in changes}
        head = git('rev-parse', 'HEAD')
        try:
            for path, data in changes.items():
                path.write_bytes(data)
            title = f"Release LidKeep {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"
            git('commit', '--only', '-m', title, '--', *[str(p.relative_to(PROJECT)) for p in changes])
        except BaseException:
            if git('rev-parse', 'HEAD') == head:
                for path, data in changes.items():
                    if path.read_bytes() == data:
                        path.write_bytes(previous[path])
            raise
    return source_commit(PROJECT, source_files(PROJECT))


def build(package):
    # Reuse the normal packaging transaction and notary receipts on retries.
    if not package.with_suffix('.build.json').exists() and not installer.release_files.pending(package).exists():
        installer.run(PROJECT / 'script/check.sh')
        try:
            require_runtime(PROJECT)
        except (ValueError, FileNotFoundError):
            installer.run(sys.executable, '-B', PROJECT / 'script/validate_runtime.py', '--release')
        installer.package()
    installer.notarize(package)
    installer.generate_update_feed.export_feed()


# SwiftPM records source revisions in Package.resolved. Its binary targets
# only expose a version and checksum, so pin Sparkle's source alongside them.
SPARKLE_REVISIONS = {'2.10.1': 'ab7d71291238df6e0492143b120c9b696a35f603'}


def dependency_links(project):
    links = []
    for pin in json.loads((project / 'Package.resolved').read_text())['pins']:
        url = pin['location'].removesuffix('.git')
        state = pin['state']
        if not url.startswith('https://github.com/') or not re.fullmatch('[0-9a-f]{40}', state['revision']):
            raise ValueError('请核对 SwiftPM 依赖的源码地址和提交。')
        name = url.rsplit('/', 1)[-1]
        links.append(f"[{name} {state.get('version', state['revision'][:7])}]({url}/tree/{state['revision']})")
    version = binary_dependencies(project)['Sparkle']['version']
    if version not in SPARKLE_REVISIONS:
        raise ValueError('请为当前 Sparkle 版本指定对应的源码提交。')
    links.append(f'[Sparkle {version}](https://github.com/sparkle-project/Sparkle/tree/{SPARKLE_REVISIONS[version]})')
    return links


def release_notes(package, notes):
    links = dependency_links(PROJECT)
    url = release_asset_base(package.stem)
    return '\n\n'.join(filter(None, [
        f'**[下载 LidKeep / Download macOS installer]({url}.pkg)** · [SHA-256]({url}.pkg.sha256)',
        notes.replace('\r\n', '\n').strip(), f'[源码 / Source code]({source_url(package.stem)})',
        '依赖源码 / Dependencies · ' + ' · '.join(links),
    ]))


def installer_releases():
    pages = json.loads(updates.gh('api', API + '/releases', '--paginate', '--slurp'))
    return [release for page in pages for release in page]


def obsolete_installers(releases, current):
    for release in releases:
        tag = release['tag_name']
        if not tag.startswith('installer-') or release['draft'] or release['prerelease'] or release.get('immutable'):
            continue
        stem = f"LidKeep-{tag.removeprefix('installer-')}-{ARCHITECTURE}"
        attachments = {asset['name'] for asset in release['assets']}
        if older_release(stem, current) and attachments == {stem + '.pkg', stem + '.pkg.sha256'}:
            yield release


def prune_installers(package):
    obsolete = list(obsolete_installers(installer_releases(), package.stem))
    if obsolete:
        latest = json.loads(updates.gh('api', API + '/releases/latest'))
        if latest['tag_name'] != release_tag(package.stem):
            raise ValueError('GitHub 最新版本已变化，保留旧安装包。')
    for release in obsolete:
        # Deleting a GitHub release leaves its source tag intact.
        updates.gh('api', f"{API}/releases/{release['id']}", '--method', 'DELETE')
        print('Removed old installer:', release['tag_name'])


def publish_installer(package, commit, body):
    tag = release_tag(package.stem)
    checksum = package.with_suffix('.pkg.sha256')
    digest = file_sha256(package)
    if checksum.read_text().strip() != f'{digest}  {package.name}':
        raise ValueError('安装包与校验文件不匹配。')
    ref = 'refs/tags/' + tag
    if not git('tag', '--list', tag):
        git('tag', '--no-sign', tag, commit)
    if git('rev-parse', ref + '^{}') != commit:
        raise ValueError('标签与发行提交不一致。')
    git('push', '-q', 'origin', ref)
    with tempfile.TemporaryDirectory() as temp:
        verified_source = updates.require_published_source(Path(temp), package, commit)

    # The list endpoint includes drafts, so a retry never creates a second one.
    releases = API + '/releases'
    existing = [r for r in installer_releases() if r['tag_name'] == tag]
    if existing:
        release, = existing
        if release['prerelease'] or (release['body'] or '').replace('\r\n', '\n').strip() != body.strip():
            raise ValueError('已有同名 Release，请核对原发布说明后重试。')
    else:
        version, number = tag.removeprefix('installer-').split('-')
        data = dict(tag_name=tag, target_commitish=commit, draft=True,
                    name=f'LidKeep {version} ({number}) · macOS', body=body)
        release = json.loads(updates.gh('api', releases, '--method', 'POST', '--input', '-', data=json.dumps(data)))
    assets = {a['name']: a for a in release['assets']}
    for path, sha, mime in [(package, digest, 'application/octet-stream'), (checksum, file_sha256(checksum), 'text/plain')]:
        if path.name not in assets and not release['draft']:
            raise ValueError('已发布的 Release 缺少附件，未改动。')
        updates.ensure_asset(API, release['id'], path, sha, assets.get(path.name), mime)
    if release['draft']:
        updates.gh('api', f"{releases}/{release['id']}", '--method', 'PATCH', '--input', '-',
                   data=json.dumps({'draft': False, 'make_latest': 'true'}))
    url = release_asset_base(package.stem) + '.pkg'
    updates.wait_for_download(url, digest)
    updates.wait_for_download(url + '.sha256', file_sha256(checksum))
    return verified_source


def release(version, notes, *, dry_run=False):
    info, changes = plan(version)
    stem = release_stem(info)
    package = PROJECT / 'dist/releases' / (stem + '.pkg')
    body = release_notes(package, notes)
    print(release_tag(stem), '\n' + body, flush=True)
    if dry_run:
        return
    os.environ.setdefault('LIDKEEP_NOTARY_PROFILE', 'LidKeep-Notary')
    commit = commit_version(info, changes)
    build(package)
    check_origin()
    record = installer.read_receipt(package.with_suffix('.build.json'))
    if record.get('source_commit') != commit or source_commit(PROJECT, source_files(PROJECT)) != commit:
        raise ValueError('安装包与当前源码提交不一致。')
    verified_source = publish_installer(package, commit, body)
    # Keep the previous download link on main until both new files are public.
    git('push', '-q', 'origin', commit + ':refs/heads/main')
    if git('ls-remote', 'origin', 'refs/heads/main').split()[0] != commit:
        raise ValueError('远端 main 与发行提交不一致。')
    clean = updates.main(verified_source=verified_source)
    print('LIDKEEP_RELEASE_PUBLISHED', release_tag(stem), flush=True)
    clean &= updates.cleanup('旧安装发行页', prune_installers, package)
    clean &= updates.cleanup('旧发行文件', installer.release_files.prune_previous, package)
    clean &= updates.cleanup('旧调试符号', prune_debug_symbols, record)
    if not clean:
        print('新版已上线，清理未完成。用相同版本号和说明重试即可。', file=sys.stderr)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('version', help='新版本号，例如 0.34.0')
    parser.add_argument('notes', nargs='?', default='', help='本次更新说明')
    parser.add_argument('--dry-run', action='store_true', help='只读预览，不构建、提交或发布')
    args = parser.parse_args()
    try:
        if args.dry_run:
            release(args.version, args.notes, dry_run=True)
        else:
            with installer.release_lock():
                release(args.version, args.notes)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        raise SystemExit(str(error)) from error
