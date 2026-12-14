# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Prepare Sparkle's embedded runtime copy and sign its nested code."""
from pathlib import Path
import shutil
import subprocess


def current_version(framework):
    versions = (framework / "Versions").resolve(strict=True)
    version = (versions / "Current").resolve(strict=True)
    if version.parent != versions:
        raise ValueError("Sparkle's current version must be inside its framework.")
    return version


def sparkle_sdk_entries(framework):
    for directory in (framework, current_version(framework)):
        for name in ("Headers", "PrivateHeaders", "Modules"):
            path = directory / name
            if path.is_symlink() or path.exists():
                yield path


def strip_sparkle_sdk(framework):
    for path in sparkle_sdk_entries(framework):
        if path.is_symlink():
            path.unlink()
        else:
            shutil.rmtree(path)


def sparkle_signing_targets(framework):
    framework = Path(framework)
    version = current_version(framework)
    return (
        (version / "XPCServices/Installer.xpc", "org.sparkle-project.InstallerLauncher"),
        (version / "XPCServices/Downloader.xpc", "org.sparkle-project.DownloaderService"),
        (version / "Autoupdate", "Autoupdate"),
        (version / "Updater.app", "org.sparkle-project.Sparkle.Updater"),
        (framework, "org.sparkle-project.Sparkle"),
    )


def sign_sparkle_framework(framework, identity, timestamp):
    timestamp_flag = "--timestamp" if timestamp else "--timestamp=none"
    for path, identifier in sparkle_signing_targets(framework):
        if not path.exists():
            raise SystemExit("Sparkle framework is missing a required signed component: " + str(path))
        command = [
            "/usr/bin/codesign", "--force", "--sign", identity, timestamp_flag, "--options", "runtime",
        ]
        if identifier == "org.sparkle-project.DownloaderService":
            command.append("--preserve-metadata=entitlements")
        subprocess.run([*command, str(path)], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(framework)], check=True)
