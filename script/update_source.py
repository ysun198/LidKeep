# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""The update-only distribution endpoint and the App's signing policy."""

import base64
from urllib.parse import urlsplit

REPOSITORY = 'ysun198/lidkeep-update-feed'
FEED_FILE = 'appcast.xml'
APPCAST_URL = f'https://raw.githubusercontent.com/{REPOSITORY}/main/{FEED_FILE}'
ASSET_TAG = 'lidkeep-update-assets'
ASSET_URL_PREFIX = f'https://github.com/{REPOSITORY}/releases/download/{ASSET_TAG}/'


def validate_update_feed(info, expected):
    url = info.get('SUFeedURL')
    if url != expected:
        raise ValueError('App 的更新地址与构建清单不一致。')
    if url is None:
        return None
    if not isinstance(url, str) or any(character.isspace() for character in url):
        raise ValueError('更新源必须是有效的 HTTPS appcast.xml 地址。')
    parsed = urlsplit(url)
    if (parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None
            or parsed.password is not None or parsed.query or parsed.fragment
            or not parsed.path.endswith('/appcast.xml')):
        raise ValueError('更新源必须使用 HTTPS appcast.xml 地址，且不含凭据、查询参数或片段。')
    key = info.get('SUPublicEDKey')
    if (not isinstance(key, str) or len(base64.b64decode(key, validate=True)) != 32
            or info.get('SURequireSignedFeed') is not True):
        raise ValueError('更新源需要 Sparkle 校验公钥和签名清单。')
    if info.get('SUVerifyUpdateBeforeExtraction') is not True:
        raise ValueError('Sparkle 必须在解包前验签。')
    # A channel identifies the compatible launchd definitions. Never trust
    # channel metadata after a prolonged signing failure.
    expiration = info.get('SUSignedFeedFailureExpirationInterval')
    if type(expiration) is not int or expiration != 0:
        raise ValueError('更新清单验签失败时必须停止更新。')
    return url
