#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Publish only the signed feed and versioned App ZIP to the update repository."""

import base64
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote
import xml.etree.ElementTree as ET

from generate_update_feed import prepare_update, signed_archives, publication_feed
from bundle_layout import PROJECT, release_stem
from release_files import older_release
from export_source import source_commit, source_files, verify_github_archive
from source_notice import SOURCE_REPOSITORY, release_tag, source_url
from update_source import APPCAST_URL, ASSET_TAG, ASSET_URL_PREFIX, FEED_FILE, REPOSITORY
from validation import file_sha256

API = f'repos/{REPOSITORY}'


def gh(*arguments, data=None, missing_ok=False):
    result = subprocess.run(
        ['gh', *arguments], input=data, text=True, capture_output=True, timeout=90,
    )
    if result.returncode:
        if missing_ok and 'HTTP 404' in result.stderr:
            return None
        raise ValueError(result.stderr.strip() or result.stdout.strip())
    return result.stdout


def remote_feed():
    response = gh('api', f'{API}/contents/{FEED_FILE}?ref=main', missing_ok=True)
    if response is None:
        return None, None
    file = json.loads(response)
    if file.get('encoding') != 'base64' or not file.get('sha'):
        raise ValueError('GitHub 返回的更新清单不完整。')
    return file['sha'], base64.b64decode(''.join(file['content'].split()), validate=True)


def download(url, destination):
    received = subprocess.run([
        '/usr/bin/curl', '-q', '--proto', '=https', '--fail', '--location', '--silent', '--show-error',
        '--connect-timeout', '8', '--max-time', '30', '--header', 'Cache-Control: no-cache',
        '--output', str(destination), url,
    ], capture_output=True)
    return received.returncode == 0


def wait_for_download(url, expected_sha, seconds=330):
    deadline = time.monotonic() + seconds
    with tempfile.TemporaryDirectory(prefix='lidkeep-download-sample-') as directory:
        response = Path(directory) / 'download'
        while time.monotonic() < deadline:
            if download(url, response) and file_sha256(response) == expected_sha:
                return
            time.sleep(3)
    raise ValueError(f'无法确认 GitHub 返回已验证的文件：{url}')


def release_id():
    release_api = f'{API}/releases/tags/{ASSET_TAG}'
    response = gh('api', release_api, missing_ok=True)
    if response is None:
        gh('release', 'create', ASSET_TAG, '--repo', REPOSITORY, '--target', 'main',
           '--prerelease', '--title', 'LidKeep updates', '--notes', 'Signed LidKeep App update archives.')
        response = gh('api', release_api)
    release = json.loads(response)
    if release['draft']:
        raise ValueError('LidKeep 更新资产 Release 当前为草稿。')
    return int(release['id'])


def release_assets(identifier):
    pages = json.loads(gh('api', f'{API}/releases/{identifier}/assets', '--paginate', '--slurp'))
    return {asset['name']: asset for page in pages for asset in page if asset['state'] == 'uploaded'}


def ensure_asset(api, identifier, path, expected, asset, content_type):
    """An interrupted upload can be reused only when its bytes match."""
    if asset is None:
        upload = f'https://uploads.github.com/{api}/releases/{identifier}/assets?name={quote(path.name)}'
        asset = json.loads(gh('api', '--hostname', 'github.com', '--method', 'POST', upload,
                              '--header', 'Content-Type: ' + content_type, '--input', str(path)))
    if (asset['name'] != path.name or asset['state'] != 'uploaded'
            or asset.get('digest') != f'sha256:{expected}'):
        raise ValueError('同名 GitHub 附件与本次构建不一致：' + path.name)


def publish_archive(archive, referenced):
    if referenced != {archive.name}:
        raise ValueError('更新清单只能引用当前 ZIP。')
    identifier = release_id()
    assets = release_assets(identifier)
    expected = file_sha256(archive)
    ensure_asset(API, identifier, archive, expected, assets.get(archive.name), 'application/zip')
    wait_for_download(ASSET_URL_PREFIX + quote(archive.name), expected)
    return [asset for name, asset in assets.items()
            if name.endswith('.zip') and older_release(name[:-4], archive.stem)]


def commit_feed(contents, sha):
    payload = dict(message='Update signed LidKeep appcast', branch='main',
                   content=base64.b64encode(contents).decode('ascii'))
    if sha is not None:
        payload['sha'] = sha
    gh('api', '--method', 'PUT', f'{API}/contents/{FEED_FILE}', '--input', '-', data=json.dumps(payload))


def require_published_source(stage, archive, expected_commit, verified=None):
    # A standalone upload must pass the same source checks as a full release.
    files = list(source_files(PROJECT))
    info = plistlib.loads(next(data for name, data, _ in files if name == 'Resources/Info.plist'))
    if release_stem(info) != archive.stem or source_commit(PROJECT, files) != expected_commit:
        raise ValueError('源码版本或提交与已验收的更新包不一致。')
    tag = release_tag(archive.stem)
    remote = gh('api', f'repos/{SOURCE_REPOSITORY}/commits/refs/tags/{tag}', '--jq', '.sha')
    if remote.strip() != expected_commit:
        raise ValueError('GitHub 源码标签与安装包的发行提交不一致。')
    # Recheck mutable refs, but fetch the immutable tree only once per invocation.
    identity = (archive.stem, expected_commit)
    if verified == identity:
        return identity
    source = stage / (tag + '.zip')
    if not download(source_url(archive.stem), source):
        raise ValueError('无法下载 GitHub 自动生成的源码包。')
    verify_github_archive(source, files)
    return identity


def cleanup(label, operation, *args):
    """A housekeeping error cannot undo a confirmed public release."""
    try:
        operation(*args)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print('LIDKEEP_CLEANUP_PENDING', label, str(error), file=sys.stderr)
        return False
    return True


def prune_updates(obsolete):
    for asset in obsolete:
        gh('api', f"{API}/releases/assets/{asset['id']}", '--method', 'DELETE')
        print('Removed old update:', asset['name'])


def publish_feed(stage, tool, archive, item):
    repo = json.loads(gh('api', API))
    if repo['visibility'] != 'public' or repo['default_branch'] != 'main':
        raise ValueError('LidKeep 的更新仓库需要提供公开的 main 更新清单。')
    sha, previous = remote_feed()
    contents = publication_feed(stage, tool, item, previous)
    obsolete = publish_archive(archive, set(signed_archives(ET.fromstring(contents))))
    if contents != previous:
        commit_feed(contents, sha)
    wait_for_download(APPCAST_URL, hashlib.sha256(contents).hexdigest())
    # A retry inventories the assets again, even if the feed was already committed.
    if obsolete and remote_feed()[1] != contents:
        raise ValueError('线上更新清单已变化，保留旧 ZIP。')
    print('LIDKEEP_UPDATE_PUBLISHED', APPCAST_URL, flush=True)
    return cleanup('旧更新包', prune_updates, obsolete)


def main(*, verified_source=None):
    with tempfile.TemporaryDirectory(prefix='lidkeep-update-publish-') as directory:
        stage = Path(directory)
        tool, archive, item, commit = prepare_update(stage, reviewed=True)
        require_published_source(stage, archive, commit, verified_source)
        return publish_feed(stage, tool, archive, item)
