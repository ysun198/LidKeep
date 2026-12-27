#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Prepare a verified Sparkle feed and the matching versioned App archive."""
import base64
from pathlib import Path
import shutil
import subprocess
import tempfile
from urllib.parse import quote, unquote, urlsplit
import xml.etree.ElementTree as ET

from release_candidate import PROJECT, verified_update
from bundle_layout import sparkle_artifact
from update_source import ASSET_URL_PREFIX, FEED_FILE
from validation import file_sha256

SPARKLE_NS = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', SPARKLE_NS)


def sign_file(tool, path):
    signature = subprocess.check_output(
        [str(tool), '--account', 'ed25519', '--disable-signing-warning', '-p', str(path)], text=True).strip()
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError('更新签名格式无效。')
    return signature


def signing_tool(info):
    tools = sparkle_artifact(PROJECT) / 'bin'
    configured = subprocess.check_output(
        [str(tools / 'generate_keys'), '--account', 'ed25519', '-p'], text=True).strip()
    if configured != info['SUPublicEDKey']:
        raise ValueError('钥匙串的 Sparkle 公钥与当前 App 不一致。')
    return tools / 'sign_update'


def release_item(info, record, update, update_signature):
    item = ET.Element('item')
    ET.SubElement(item, 'title').text = 'LidKeep ' + info['CFBundleShortVersionString']
    ET.SubElement(item, 'pubDate').text = record['pub_date']
    ET.SubElement(item, '{' + SPARKLE_NS + '}version').text = info['CFBundleVersion']
    ET.SubElement(item, '{' + SPARKLE_NS + '}shortVersionString').text = info['CFBundleShortVersionString']
    ET.SubElement(item, '{' + SPARKLE_NS + '}minimumSystemVersion').text = info['LSMinimumSystemVersion']
    ET.SubElement(item, '{' + SPARKLE_NS + '}channel').text = record['archive_update_channel']
    ET.SubElement(item, 'enclosure', {
        'url': ASSET_URL_PREFIX + quote(update.name), 'length': str(update.stat().st_size),
        'type': 'application/zip', '{' + SPARKLE_NS + '}edSignature': update_signature,
    })
    return item


def signed_archives(tree):
    items = tree.findall('./channel/item')
    if not items:
        raise ValueError('更新清单没有版本条目。')
    archives = {}
    for item in items:
        enclosures = item.findall('enclosure')
        if len(enclosures) != 1:
            raise ValueError('每个更新条目须有一个签名 ZIP。')
        enclosure = enclosures[0]
        url = enclosure.get('url', '')
        name = unquote(urlsplit(url).path.rsplit('/', 1)[-1])
        signature = enclosure.get('{' + SPARKLE_NS + '}edSignature')
        if (not signature or not name.endswith('.zip') or name != Path(name).name
                or url != ASSET_URL_PREFIX + quote(name)):
            raise ValueError('更新 ZIP 的下载地址或签名不符。')
        if archives.setdefault(name, signature) != signature:
            raise ValueError('同名更新 ZIP 的签名不一致：' + name)
    return archives


def read_history(feed, tool, previous):
    if previous is None:
        tree = ET.ElementTree(ET.Element('rss', {'version': '2.0'}))
        ET.SubElement(ET.SubElement(tree.getroot(), 'channel'), 'title').text = 'LidKeep'
        return tree
    feed.write_bytes(previous)
    subprocess.run([str(tool), '--verify', str(feed)], check=True)
    tree = ET.parse(feed)
    signed_archives(tree)
    return tree


def same_release(first, second):
    def canonical(entry):
        return ET.canonicalize(ET.tostring(entry, encoding='unicode'), strip_text=True)
    return canonical(first) == canonical(second)


def check_release(tree, item):
    channel = tree.getroot().find('channel')
    if channel is None:
        raise ValueError('更新清单缺少 channel。')
    key = '{' + SPARKLE_NS + '}version'
    entries = channel.findall('item')
    builds = [int(entry.findtext(key)) for entry in entries]
    if builds != sorted(set(builds), reverse=True):
        raise ValueError('更新清单的构建号必须递减且唯一。')
    if entries and int(item.findtext(key)) <= builds[0]:
        if not same_release(entries[0], item):
            raise ValueError('更新清单已使用此构建号，请递增后重新发行。')
        if len(entries) == 1:
            return False  # Exact retry: keep the original signed bytes.
    return True


def set_release(tree, item):
    if not check_release(tree, item):
        return False
    channel = tree.getroot().find('channel')
    for old in channel.findall('item'):
        channel.remove(old)
    channel.insert(0, item)
    return True


def prepare_update(stage, *, reviewed=False):
    """Snapshot only this build's ZIP. Publication also requires its reviewed, signed feed."""
    info, record, update = verified_update()
    tool = signing_tool(info)
    # The only durable archive lives alongside the signed PKG. The uploader
    # takes a private snapshot so the published bytes cannot change mid-flight.
    archive = update
    if reviewed:
        local = PROJECT / 'dist/update-feed' / FEED_FILE
        if local.parent.is_symlink() or local.is_symlink() or not local.is_file():
            raise ValueError('请先生成本机签名更新清单。')
        candidate = read_history(stage / 'candidate.xml', tool, local.read_bytes())
        if len(candidate.findall('./channel/item')) != 1:
            raise ValueError('本机更新清单只能包含当前版本。')
        archive = stage / update.name
        shutil.copy2(update, archive)
    if file_sha256(archive) != record['update_archive_sha256']:
        raise ValueError('暂存的更新 ZIP 与公证记录不一致。')

    if reviewed:
        signature = signed_archives(candidate).get(archive.name)
        item = release_item(info, record, archive, signature)
        if not signature or not same_release(candidate.find('./channel/item'), item):
            raise ValueError('本机清单首项与当前发行记录不一致。')
    else:
        signature = sign_file(tool, archive)
        item = release_item(info, record, archive, signature)
    subprocess.run([str(tool), '--verify', str(archive), signature], check=True)
    return tool, archive, item, record['source_commit']


def write_feed(stage, tool, item, previous):
    feed = stage / FEED_FILE
    tree = read_history(feed, tool, previous)
    if set_release(tree, item):
        tree.write(feed, encoding='utf-8', xml_declaration=True)
        subprocess.run([str(tool), '--account', 'ed25519', str(feed)], check=True)
    subprocess.run([str(tool), '--verify', str(feed)], check=True)
    return feed


def publication_feed(stage, tool, item, previous):
    """Use the signed local feed verbatim. Never sign a different feed on upload."""
    remote = read_history(stage / 'remote.xml', tool, previous)
    return (stage / 'candidate.xml').read_bytes() if check_release(remote, item) else previous


def export_feed():
    output = PROJECT / 'dist/update-feed'
    if output.is_symlink():
        raise ValueError('更新清单目录不能是符号链接。')
    previous = output / FEED_FILE
    if previous.is_symlink():
        raise ValueError('更新清单不能是符号链接。')
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.update-feed-', dir=output) as directory:
        stage = Path(directory)
        tool, _, item, _ = prepare_update(stage)
        current = previous.read_bytes() if previous.is_file() else None
        write_feed(stage, tool, item, current).replace(previous)
    print('LIDKEEP_APPCAST_READY', previous)
