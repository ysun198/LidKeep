#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Resume App ZIP and installer notarizations and recover interrupted stapling."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from uuid import UUID
from validation import file_sha256


def atomic_write(path, text):
    if path.is_symlink():
        raise ValueError(f"拒绝覆盖符号链接：{path}")
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                         prefix=".notary-", delete=False) as output:
            temporary = Path(output.name)
            output.write(text)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        descriptor = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def write_checksum(package, checksum):
    atomic_write(package.with_name(package.name + ".sha256"), f"{checksum}  {package.name}\n")


def run_command(arguments):
    return subprocess.check_output([str(value) for value in arguments], text=True)


def accept_submission(archive, profile, current, receipt, run):
    receipt_path = archive.with_name(archive.name + ".notary.json")
    if not profile and (receipt is None or receipt.get("status") != "Accepted"):
        raise ValueError("请设置 LIDKEEP_NOTARY_PROFILE；已有 Accepted 回执可继续装订。")
    if receipt is None:
        result = json.loads(run(["/usr/bin/xcrun", "notarytool", "submit", archive,
                                 "--keychain-profile", profile, "--output-format", "json"]))
        UUID(result["id"])
        receipt = {"id": result["id"], "input_sha256": current, "status": "In Progress"}
        atomic_write(receipt_path, json.dumps(receipt, indent=2) + "\n")
    if receipt.get("status") != "Accepted":
        print(f"正在等待 Apple 公证：{receipt['id']}；中断后可用同一命令继续。", flush=True)
        result = json.loads(run(["/usr/bin/xcrun", "notarytool", "wait", receipt["id"],
                                 "--keychain-profile", profile, "--output-format", "json"]))
        if result.get("id") != receipt["id"]:
            raise ValueError("Apple 返回的公证提交 ID 不符。")
        receipt["status"] = result.get("status")
        atomic_write(receipt_path, json.dumps(receipt, indent=2) + "\n")
        if receipt["status"] != "Accepted":
            raise ValueError(f"公证未通过：{receipt['id']} · {receipt['status']}")
    if file_sha256(archive) != current:
        raise ValueError("等待公证期间文件已变化；拒绝继续。")
    return receipt


def verified_artifact(path, expected_input, *, resume=False):
    """A checksum is recoverable metadata. Only the build record establishes the input."""
    checksum = path.with_name(path.name + ".sha256")
    receipt_path = path.with_name(path.name + ".notary.json")
    if any(p.is_symlink() for p in (path, checksum, receipt_path)):
        raise ValueError("公证文件、校验文件和回执必须是普通文件。")
    current = file_sha256(path)
    receipt = None
    output = None
    if receipt_path.exists():
        if receipt_path.stat().st_size > 16_384:
            raise ValueError("公证回执大小异常。")
        receipt = json.loads(receipt_path.read_text())
        UUID(receipt["id"])
        if receipt["input_sha256"] != expected_input:
            raise ValueError("公证回执与发行记录不符。")
        if path.suffix == ".pkg" and receipt.get("status") == "Accepted":
            output = receipt.get("output_sha256")
    if current not in (expected_input, output):
        raise ValueError("公证文件与发行记录不符。")
    fields = checksum.read_text().split()
    if not fields or fields[0] != current:
        # A crash can separate replacement of the accepted PKG and its checksum.
        if not resume or output != current or not fields or fields[0] != expected_input:
            raise ValueError("公证文件与校验文件不符。")
        write_checksum(path, current)
    return current, receipt


def require_accepted(path, expected_input):
    _, receipt = verified_artifact(path, expected_input)
    if not receipt or receipt.get("status") != "Accepted":
        raise ValueError("当前发行文件尚未通过公证。")


def notarize_app_archive(archive, profile, expected_input, run=run_command):
    current, receipt = verified_artifact(archive, expected_input)
    # The caller staples the extracted App, never the submitted ZIP.
    accept_submission(archive, profile, current, receipt, run)


def notarize(package, profile, expected_input, run=run_command):
    current, receipt = verified_artifact(package, expected_input, resume=True)
    receipt_path = package.with_name(package.name + ".notary.json")
    receipt = accept_submission(package, profile, current, receipt, run)
    try:
        run(["/usr/bin/xcrun", "stapler", "validate", package])
        return
    except subprocess.CalledProcessError:
        pass

    with tempfile.TemporaryDirectory(prefix=".notary-", dir=package.parent) as directory:
        staged = Path(directory) / package.name
        shutil.copy2(package, staged)
        run(["/usr/bin/xcrun", "stapler", "staple", staged])
        run(["/usr/bin/xcrun", "stapler", "validate", staged])
        output_digest = file_sha256(staged)
        if file_sha256(package) != current:
            raise ValueError("装订期间原安装包已变化，拒绝替换。")
        receipt["output_sha256"] = output_digest
        atomic_write(receipt_path, json.dumps(receipt, indent=2) + "\n")
        os.replace(staged, package)
        write_checksum(package, output_digest)
