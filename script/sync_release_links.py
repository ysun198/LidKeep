# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Refresh only the four installer links and their labels from Resources/Info.plist."""
import plistlib
import re

from bundle_layout import PROJECT, release_stem
from source_notice import release_asset_base


def updated_documents(root=PROJECT, *, info=None):
    if info is None:
        info = plistlib.loads((root / 'Resources/Info.plist').read_bytes())
    version, build = info['CFBundleShortVersionString'], info['CFBundleVersion']
    url = release_asset_base(release_stem(info)) + '.pkg'
    links = {
        'README.md': f'<a href="{url}"><strong>下载 {version}</strong></a>',
        'README.en.md': f'<a href="{url}"><strong>Download {version}</strong></a>',
        'docs/GUIDE.md': f'[下载 {version}（{build}）安装包]({url})',
        'docs/GUIDE.en.md': f'[Download {version} ({build})]({url})',
    }
    changes = {}
    for name, link in links.items():
        path = root / name
        text = path.read_text()
        pattern = (r'<a href="[^"]+/LidKeep-[^"]+\.pkg"><strong>[^<]+</strong></a>'
                   if name.startswith('README') else r'\[[^\]\n]+\]\(https://[^)\s]+/LidKeep-[^)\s]+\.pkg\)')
        result, count = re.subn(pattern, lambda _: link, text)
        if count != 1:
            raise ValueError(f'Expected one LidKeep installer link in {name}, found {count}')
        if text != result:
            changes[path] = result
    return changes


if __name__ == '__main__':
    for path, text in updated_documents().items():
        path.write_text(text)
        print(path.relative_to(PROJECT))
