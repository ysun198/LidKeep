#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Create a local, reproducible LidKeep source archive without traversing Git history."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import stat
import tempfile
import time
import zipfile

from bundle_layout import PROJECT
from validation import quality_files

MANIFEST = 'script/source-files.txt'
DOCUMENTS = {'.gitignore', '.gitattributes', '.github/ISSUE_TEMPLATE/bug_report.md',
             '.github/PULL_REQUEST_TEMPLATE.md', 'README.md', 'README.en.md', 'CONTRIBUTING.md', 'SECURITY.md',
             'docs/ACCEPTANCE.md', 'docs/ARCHITECTURE.md',
             'docs/DISTRIBUTION.md', 'docs/GUIDE.en.md', 'docs/GUIDE.md',
             'docs/MAINTENANCE.md', 'docs/references/UPDATE_REMINDERS.md'}
# Detect common accidental inclusions. The manifest and review of its contents
# remain authoritative. No file content is sent to a scanning service.
PRIVATE = re.compile(rb'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|\bgh[pousr]_[A-Za-z0-9]{30,}'
                     rb'|\bgithub_pat_[A-Za-z0-9_]{30,}|/U[s]ers/[^/\s]+/|[?&]xsec_token=|xox[baprs]-[A-Za-z0-9-]{20,}')


def regular_file(root, name):
    path = root / name
    if path.resolve(strict=True) != path or not path.is_relative_to(root):
        raise ValueError('Refusing linked or non-local input: ' + name)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError('Expected one regular source file: ' + name)
    return path


def source_files(root):
    root = root.resolve(strict=True)
    names = regular_file(root, MANIFEST).read_text().splitlines()
    expected = {path.relative_to(root).as_posix() for path in quality_files(root)} | DOCUMENTS
    if names != sorted(expected):
        raise ValueError('Review source manifest against project inputs: ' + ', '.join(sorted(expected ^ set(names))))
    for name in names:
        path = regular_file(root, name)
        data = path.read_bytes()
        if PRIVATE.search(data):
            raise ValueError('Review potentially private content: ' + name)
        yield name, data, bool(path.stat().st_mode & 0o111)


def export(destination, root=PROJECT):
    # Link only a finished file into place. Never replace an earlier export.
    files = list(source_files(root))
    # A default ZipInfo date of 1980 is eligible for immediate system temp
    # cleanup, and fools incremental builders. Use a single source timestamp.
    epoch = os.environ.get('SOURCE_DATE_EPOCH')
    timestamp = int(epoch) if epoch is not None else max((root / name).stat().st_mtime for name, _, _ in files)
    return write_archive(destination, files, timestamp)


def write_archive(destination, files, timestamp):
    date = time.gmtime(timestamp)[:6]
    if not 1980 <= date[0] <= 2107:
        raise ValueError('Source timestamp is outside the ZIP date range')
    with tempfile.TemporaryDirectory(prefix='.lidkeep-source-', dir=destination.parent) as directory:
        stage = Path(directory) / 'source.zip'
        with zipfile.ZipFile(stage, 'x') as archive:
            for name, data, executable in files:
                entry = zipfile.ZipInfo('LidKeep/' + name, date_time=date)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
                archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
        digest = hashlib.sha256(stage.read_bytes()).hexdigest()
        os.link(stage, destination)
    return digest


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path, help='a new local ZIP file')
    args = parser.parse_args()
    try:
        print(export(args.archive), args.archive)
    except (ValueError, OSError, OverflowError) as error:
        raise SystemExit(str(error)) from error
