# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Commit already signed outputs without regenerating them after interruption."""
import json
import os
from pathlib import Path
import tempfile

import notarization
from atomic_directory import install_directory
from bundle_layout import older_release, release_stem
from release_candidate import APP_OUTPUTS, INSTALLER_OUTPUTS, DELIVERY_KEYS, release_record
from validation import file_sha256, read_receipt, write_receipt


# A flat release directory is part of the maintainer's interface. The durable
# pending directory owns the exact bytes until the build record commits last.
def batch(record):
    keys = DELIVERY_KEYS.intersection(record)
    if keys and keys != DELIVERY_KEYS:
        raise ValueError('待提交的发行记录不完整。')
    return INSTALLER_OUTPUTS if keys else APP_OUTPUTS


def pending(target):
    return target.parent / ('.' + target.stem + '.pending')


def prune_previous(target):
    """Remove completed outputs only. Keep the record until the last unlink for retries."""
    for record in target.parent.glob('*.build.json'):
        stem = record.name.removesuffix('.build.json')
        if not older_release(stem, target.stem) or record.is_symlink():
            continue
        package = record.with_name(stem + '.pkg')
        if pending(package).exists():
            continue
        receipt = read_receipt(record)
        info = dict(CFBundleShortVersionString=receipt.get('version'), CFBundleVersion=receipt.get('build'))
        if not DELIVERY_KEYS.issubset(receipt) or release_stem(info) != stem:
            continue
        # The distributed PKG includes the stapled ticket, so its hash comes from notarization.
        outputs = {package.with_suffix(ext): receipt.get(key) for ext, key in (APP_OUTPUTS | INSTALLER_OUTPUTS).items()}
        if package.exists():
            ticket = package.with_suffix('.pkg.notary.json')
            if not ticket.is_file():
                continue
            approval = read_receipt(ticket)
            if approval.get('status') != 'Accepted' or approval.get('input_sha256') != receipt['pkg_input_sha256']:
                continue
            outputs[package] = approval.get('output_sha256')
        if any(path.is_symlink() or (path.exists() and file_sha256(path) != digest) for path, digest in outputs.items()):
            continue
        for path in outputs:
            for extra in ('', '.sha256'):
                path.with_name(path.name + extra).unlink(missing_ok=True)
        for extension in ('.app.zip.notary.json', '.pkg.notary.json'):
            package.with_suffix(extension).unlink(missing_ok=True)
        record.unlink()


def require_vacant(target, outputs):
    for suffix in outputs:
        for extra in ('', '.sha256', '.notary.json'):
            file = target.with_suffix(suffix + extra)
            if os.path.lexists(file):
                raise ValueError('已存在发行文件，未覆盖：' + file.name)


def commit(target, manifest, record, work):
    """Before this rename there are no new release files. After it, retry is deterministic."""
    stage = work / 'ready'
    stage.mkdir()
    for suffix, field in batch(record).items():
        staged = stage / target.with_suffix(suffix).name
        (work / staged.name).rename(staged)
        if staged.is_symlink() or not staged.is_file() or file_sha256(staged) != record[field]:
            raise ValueError('待提交文件与发行记录不符：' + staged.name)
        notarization.write_checksum(staged, record[field])
    write_receipt(stage / target.with_suffix('.build.json').name, record)
    install_directory(stage, pending(target))
    resume(target, manifest)


def resume(target, manifest):
    stage = pending(target)
    if not os.path.lexists(stage):
        return False
    if stage.is_symlink() or not stage.is_dir():
        raise ValueError('无法确认待提交发行目录。')
    record_path = target.with_suffix('.build.json')
    record = release_record(stage / target.name, manifest)
    outputs = batch(record)
    before = {k: v for k, v in record.items() if k not in DELIVERY_KEYS} if outputs == INSTALLER_OUTPUTS else None
    if record_path.is_symlink():
        raise ValueError('发行记录不能是符号链接。')
    current = release_record(target, manifest) if record_path.exists() else None
    if current != before and current != record:
        raise ValueError('发行记录在中断后有变化，已保留现场。')
    if before is not None:
        notarization.require_accepted(target.with_suffix('.app.zip'), record['app_archive_sha256'])

    # Verify the whole batch before exposing even one file. During replay only
    # our own hard links are admissible, including for the checksum files.
    links = []
    expected = {stage / record_path.name}
    for suffix, field in outputs.items():
        staged = stage / target.with_suffix(suffix).name
        checksum = staged.with_name(staged.name + '.sha256')
        if (staged.is_symlink() or checksum.is_symlink() or not staged.is_file() or not checksum.is_file()
                or file_sha256(staged) != record[field]
                or checksum.read_text() != f'{record[field]}  {staged.name}\n'):
            raise ValueError('待提交文件与发行记录不符：' + staged.name)
        if os.path.lexists(target.with_suffix(suffix + '.notary.json')):
            raise ValueError('已有对应公证记录，未替换发行文件。')
        for source in (checksum, staged):
            expected.add(source)
            dest = target.parent / source.name
            if not os.path.lexists(dest):
                links.append((source, dest))
            elif dest.is_symlink() or not source.samefile(dest):
                raise ValueError('已有不同的发行文件，未覆盖：' + dest.name)

    if set(stage.iterdir()) != expected:
        raise ValueError('待提交目录中存在未识别的文件。')
    for source, dest in links:
        os.link(source, dest)
    if current != record:
        notarization.atomic_write(record_path, json.dumps(record, ensure_ascii=False, indent=2) + '\n')
    # Retire atomically. An interruption during deletion cannot strand a
    # half-removed stage that a later retry would mistake for pending work.
    with tempfile.TemporaryDirectory(dir=target.parent, prefix='.committed-') as directory:
        stage.rename(Path(directory) / 'done')
    return True
