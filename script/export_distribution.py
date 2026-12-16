# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Export the corresponding source, including pinned dependency sources, without publishing."""
import argparse
import io
import json
from pathlib import Path, PurePosixPath
import plistlib
import subprocess
import tarfile
import tempfile

from app_bundle import binary_dependencies
from bundle_layout import PROJECT, release_stem
from export_source import source_commit, source_files, write_archive
from source_notice import SOURCE_REPOSITORY
from validation import read_receipt

# The SwiftPM Sparkle target pins a binary. Bind it to the upstream source commit too.
SPARKLE = ('2.10.1', 'ab7d71291238df6e0492143b120c9b696a35f603',
           '4c2e48a3e50ebcc2c88a58a4c7264a1a99c3c31857ce754357afb9cdb323022a')
SOURCE_EPOCH = 1767225600  # Fixed ZIP timestamps, independent of local checkout dates.


def dependencies(root):
    pin, = json.loads((root / 'Package.resolved').read_text())['pins']
    if (pin['identity'] != 'keyboardshortcuts'
            or pin['location'] != 'https://github.com/sindresorhus/KeyboardShortcuts'):
        raise ValueError('Review the pinned source package before distribution.')
    version, revision, checksum = SPARKLE
    if binary_dependencies(root) != {'Sparkle': {'version': version, 'checksum': checksum}}:
        raise ValueError('Review the Sparkle source revision for this binary.')
    return {
        'KeyboardShortcuts': (pin['location'], pin['state']['version'], pin['state']['revision']),
        'Sparkle': ('https://github.com/sparkle-project/Sparkle', version, revision),
    }


def upstream_files(repo, name, revision):
    head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, text=True).strip()
    if head != revision:
        raise ValueError('Upstream tag does not match the pinned revision for ' + name)
    # Exclude upstream test disk images, signed fixture apps and unrelated examples.
    paths = (['.', ':(exclude)Tests/Resources'] if name == 'Sparkle'
             else ['Package.swift', 'Sources', 'Tests', 'license', 'readme.md'])
    data = subprocess.check_output(['git', 'archive', '--format=tar', head, '--', *paths], cwd=repo)
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:') as archive:
        for member in archive:
            if member.isdir():
                continue
            path = PurePosixPath(member.name)
            if not member.isfile() or path.is_absolute() or '..' in path.parts:
                raise ValueError('Unexpected dependency entry: ' + member.name)
            yield member.name, archive.extractfile(member).read(), bool(member.mode & 0o111)


def release_revision(root, stem, files):
    record = read_receipt(root / 'dist/releases' / (stem + '.build.json'))
    if not record.get('source_commit') or record['source_commit'] != source_commit(root, files):
        raise ValueError('当前源码与安装包的发行提交不一致。')
    return record['source_commit']


def export(directory, root=PROJECT):
    files = list(source_files(root))
    contents = {name: data for name, data, _ in files}
    stem = release_stem(plistlib.loads(contents['Resources/Info.plist']))
    commit = release_revision(root, stem, files)
    provenance = [f'LidKeep\nhttps://github.com/{SOURCE_REPOSITORY}/tree/{commit}\n']
    with tempfile.TemporaryDirectory(prefix='lidkeep-upstream-') as temp:
        for name, (url, version, revision) in dependencies(root).items():
            repo = Path(temp) / name
            subprocess.run(['git', 'clone', '--quiet', '--no-checkout', '--depth=1',
                            '--branch', version, url + '.git', str(repo)], check=True)
            sources = list(upstream_files(repo, name, revision))
            license_text, = [data for path, data, _ in sources if path.lower() == 'license']
            notices = contents['Resources/ThirdPartyNotices.txt']
            if license_text.strip() not in notices or f'{name} {version}\n'.encode() not in notices:
                raise ValueError('Review license and version notices for ' + name)
            provenance.append(f'{name} {version}\n{url}/tree/{revision}\n')
            files.extend((f'Dependencies/{name}/{path}', data, mode) for path, data, mode in sources)
    files.append(('Dependencies/SOURCES.txt', '\n'.join(provenance).encode(), False))
    if list(source_files(root)) != files[:len(contents)]:
        raise ValueError('Project changed while preparing corresponding source.')
    destination = directory / (stem + '.source.zip')
    return destination, write_archive(destination, sorted(files), SOURCE_EPOCH), commit


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, help='an existing local directory, no files overwritten')
    try:
        path, digest, commit = export(parser.parse_args().directory)
        print(digest, path, commit)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from error
