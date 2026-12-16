# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""One source location for the signed App, corresponding source and update checks."""
from bundle_layout import ARCHITECTURE, LEGAL_FILES, PROJECT, release_stem

SOURCE_REPOSITORY = 'ysun198/LidKeep'


def release_tag(stem):
    version_build = stem.removeprefix('LidKeep-').removesuffix(f'-{ARCHITECTURE}')
    return f'installer-{version_build}'


def release_asset_base(stem):
    return f'https://github.com/{SOURCE_REPOSITORY}/releases/download/{release_tag(stem)}/{stem}'


def source_url(stem):
    return f'https://github.com/{SOURCE_REPOSITORY}/archive/refs/tags/{release_tag(stem)}.zip'


def notices(info, project=PROJECT, *, official):
    result = {name: (project / name).read_bytes() for name in LEGAL_FILES}
    result['ThirdPartyNotices.txt'] = (project / 'Resources/ThirdPartyNotices.txt').read_bytes()
    stem = release_stem(info)
    location = (source_url(stem) if official else
                'Local development build. Keep the matching project sources and build settings.\n'
                'If you redistribute this build, provide its complete corresponding source.')
    result['SOURCE.txt'] = (
        f'{stem}\nGNU GPL version 3 only (GPL-3.0-only)\n\n'
        f'Corresponding source / 对应源码\n{location}\n\n'
        'See LICENSE, NOTICE, BRANDING.md and ThirdPartyNotices.txt in this directory.\n'
    ).encode()
    return result


def verify_notices(app, info, project=PROJECT, *, official):
    for name, data in notices(info, project, official=official).items():
        path = app / 'Contents/Resources' / name
        if path.is_symlink() or path.read_bytes() != data:
            raise ValueError('Unexpected licensing or source information: ' + name)
