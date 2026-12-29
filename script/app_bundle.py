#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Build and run the standalone LidKeep bundle."""
import argparse
from contextlib import ExitStack, contextmanager
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import ssl
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from atomic_directory import install_directory
from bundle_layout import (
    APP, APP_ICON, APP_ID, ARCHITECTURE, DAEMON_EXECUTABLES, EXECUTABLES, INSTALLED_APP, MANAGED_KEY,
    IS_COMMUNITY, LEGAL_FILES, PROJECT, RESOURCE_BUNDLES, SIGNING_TEAM_ID, daemon_files, embedded_daemon, sparkle_artifact,
)
from release_signing import verify_publisher, verify_release_app
from sign_sparkle_framework import sign_sparkle_framework, strip_sparkle_sdk
from source_notice import notices, verify_notices
from update_source import APPCAST_URL, validate_update_feed
from validation import BUILD_TOOLS, file_sha256, hashes, read_receipt

EXECUTABLE = APP / "Contents/MacOS/LidKeep"
LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib")


def command(args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs)


def owned_pids(executable=EXECUTABLE):
    result = command(["/bin/ps", "-axo", "pid="], capture_output=True, text=True)
    matches = []
    for pid in map(int, result.stdout.split()):
        buffer = ctypes.create_string_buffer(4096)
        if LIBPROC.proc_pidpath(pid, buffer, len(buffer)) <= 0 or os.fsdecode(buffer.value) != str(executable):
            continue
        if executable.name == 'LidKeep':
            # A status reader or installer command runs the same Mach-O as the GUI.
            args = subprocess.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'args='], capture_output=True, text=True)
            if args.returncode or args.stdout.strip() not in (str(executable), str(executable) + ' --background'):
                continue
        matches.append(pid)
    return matches


def stop(executable=EXECUTABLE):
    for pid in owned_pids(executable):
        os.kill(pid, signal.SIGTERM)
    deadline = time.monotonic() + 45
    while owned_pids(executable):
        if time.monotonic() > deadline:
            raise SystemExit("LidKeep did not confirm sleep restoration; the current bundle was preserved.")
        time.sleep(0.1)


def service_job(prefix, role):
    result = subprocess.run(["/bin/launchctl", "print", f"system/{prefix}.{role}"], capture_output=True, text=True)
    if result.returncode not in (0, 113):
        raise RuntimeError(f'Cannot determine whether {prefix}.{role} is registered.')
    return result


def sparkle_framework(project):
    root = sparkle_artifact(project) / 'Sparkle.xcframework'
    matches = list(root.glob('*/Sparkle.framework'))
    if len(matches) != 1:
        raise ValueError("Expected one macOS Sparkle.framework in the resolved binary artifact.")
    return matches[0]


def installed_job_matches(path, expected, owner):
    # Authorize and read the same open file. A broken link or a FIFO is not an absent job.
    def open_job(name, flags):
        return os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK)

    with open(path, 'rb', opener=open_job) as stream:
        info = os.fstat(stream.fileno())
        return (stat.S_ISREG(info.st_mode) and info.st_uid == owner and not info.st_mode & 0o022
                and info.st_size == len(expected) and stream.read(len(expected) + 1) == expected)


def installer_services():
    # Developer Run may reuse the PKG's exact pair, but cannot migrate root jobs.
    present = 0
    for role, data in daemon_files().items():
        path = Path('/Library/LaunchDaemons') / f'{APP_ID}.{role}.plist'
        try:
            if not installed_job_matches(path, data, owner=0):
                raise SystemExit('Unexpected service definition; the current installation was preserved.')
        except FileNotFoundError:
            continue
        except OSError as error:
            raise SystemExit(f'Cannot verify {path}: {error}') from error
        present += 1
    if not present:
        return None
    if present != len(DAEMON_EXECUTABLES):
        raise SystemExit('Incomplete LidKeep service installation; reinstall the PKG first.')
    return SIGNING_TEAM_ID


@contextmanager
def bundle_lock():
    """Keep the build, its manifest and its symbols together when dist changes."""
    descriptor = os.open(APP.parent, os.O_RDONLY)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        yield
    finally:
        os.close(descriptor)


def install_bundle(stage, pending_manifest, project=None):
    with bundle_lock():
        if project is not None:
            require_sources(json.loads(pending_manifest.read_text()), project)
        for symbols in stage.parent.glob('*.dSYM'):
            destination = APP.parent / 'debug-symbols' / symbols.name
            destination.parent.mkdir(mode=0o700, exist_ok=True)
            if not destination.exists():
                symbols.rename(destination)
        replace_bundle(stage, pending_manifest)


def discard_development_backup(backup):
    try:
        owner = os.getuid()
        if backup.lstat().st_uid != owner or any(path.lstat().st_uid != owner for path in backup.rglob("*")):
            return False
        shutil.rmtree(backup)
    except OSError:
        return False
    return True


@contextmanager
def prepared_mirror(stage, managed):
    """Prepare both copies before stopping anything. Keep launchd's path on its own volume."""
    if not managed:
        yield None
        return
    directory = Path(tempfile.mkdtemp(prefix='.LidKeep-Run-', dir=INSTALLED_APP.parent))
    mirrored = directory / INSTALLED_APP.name
    try:
        command(['/usr/bin/ditto', stage, mirrored])
        verify_publisher(mirrored, APP_ID, deep=True)
        yield mirrored
    finally:
        # After a swap this is the original installation, possibly owned by root.
        if mirrored.exists() and not discard_development_backup(mirrored):
            trash = Path.home() / '.Trash'
            try:
                trash.mkdir(exist_ok=True)
                backup = trash / ('LidKeep-before-Run-' + uuid.uuid4().hex + '.app')
                install_directory(mirrored, backup)
                print('Previous App preserved in Trash: ' + str(backup), flush=True)
            except OSError:
                print('Could not remove previous App: ' + str(mirrored), file=sys.stderr)
        if not mirrored.exists():
            directory.rmdir()


def stop_previous_build(managed):
    if managed and not INSTALLED_APP.exists():
        raise SystemExit('Missing managed App; reinstall the PKG first.')
    if INSTALLED_APP.exists():
        installed_info = plistlib.loads((INSTALLED_APP / 'Contents/Info.plist').read_bytes())
        if installed_info.get('CFBundleIdentifier') != APP_ID or INSTALLED_APP.is_symlink():
            raise SystemExit('Unexpected installed App; refusing to stop its services.')
        verify_publisher(INSTALLED_APP, APP_ID, deep=True)
    if APP.exists():
        if APP.is_symlink() or plistlib.loads((APP / 'Contents/Info.plist').read_bytes())['CFBundleIdentifier'] != APP_ID:
            raise SystemExit('Unexpected existing App; refusing replacement.')
        if not managed:
            verify_publisher(APP, APP_ID, deep=True)
    stop()
    if INSTALLED_APP.exists():
        installed_executable = INSTALLED_APP / 'Contents/MacOS/LidKeep'
        stop(installed_executable)
        if managed:
            command([installed_executable, '--stop-services'], timeout=50)
            deadline = time.monotonic() + 35
            helpers = [INSTALLED_APP / 'Contents/MacOS' / name for name in DAEMON_EXECUTABLES.values()]
            while any(owned_pids(path) for path in helpers):
                if time.monotonic() > deadline:
                    raise SystemExit('A client still holds LidKeep services; the current App was preserved.')
                time.sleep(0.1)
    if APP.exists() and not managed:
        for role in DAEMON_EXECUTABLES:
            job = service_job(APP_ID, role)
            if job.returncode == 0 and ('parent bundle identifier = ' + APP_ID) not in job.stdout:
                raise SystemExit('Unexpected background-service owner.')
        command([EXECUTABLE, '--stop-services'], timeout=50)
        deadline = time.monotonic() + 10
        while any(service_job(APP_ID, role).returncode == 0 for role in DAEMON_EXECUTABLES):
            if time.monotonic() > deadline:
                raise SystemExit('Background services did not stop; the existing App was preserved.')
            time.sleep(0.1)


def replace_bundle(stage, pending_manifest):
    """Each public path always contains a complete App. Commit the manifest last."""
    managed = installer_services()
    info = plistlib.loads((stage / 'Contents/Info.plist').read_bytes())
    if bool(managed) != bool(info.get(MANAGED_KEY)):
        raise SystemExit('Service installation changed during the build; the previous App was preserved.')
    with prepared_mirror(stage, managed) as mirror, ExitStack() as rollback:
        stop_previous_build(managed)
        replacing = APP.exists()
        install_directory(stage, APP, replace=replacing)
        rollback.callback(install_directory, APP, stage, replace=replacing)
        if mirror:
            install_directory(mirror, INSTALLED_APP, replace=True)
            rollback.callback(install_directory, INSTALLED_APP, mirror, replace=True)
        pending_manifest.replace(APP.parent / 'current-build.json')
        rollback.pop_all()


def source_hashes(project=PROJECT):
    files = ('Package.swift', 'Package.resolved', *LEGAL_FILES, *BUILD_TOOLS)
    if not IS_COMMUNITY:
        icon = project / APP_ICON
        if not icon.is_file() or icon.resolve() != project.resolve() / APP_ICON:
            raise ValueError("Official artwork unavailable. Use script/build_community.py --team TEAM_ID "
                             "for an independent App or ./script/check.sh for tests.")
        files += (APP_ICON,)
    return {'source_sha256': hashes(project, ('Sources', 'Resources'), files)}


def binary_dependencies(project):
    # Read SwiftPM's semantic manifest. Source formatting must not alter the
    # build's dependency identity or break a regular-expression parser.
    manifest = json.loads(command(
        ["xcrun", "swift", "package", "--package-path", project, "dump-package"],
        capture_output=True, text=True).stdout)
    targets = [target for target in manifest["targets"]
               if target["type"] == "binary" and target["name"] == "Sparkle"]
    if len(targets) != 1:
        raise SystemExit("Expected exactly one pinned Sparkle binary target.")
    target = targets[0]
    match = re.fullmatch(
        r"https://github\.com/sparkle-project/Sparkle/releases/download/([^/]+)/Sparkle-for-Swift-Package-Manager\.zip",
        target.get("url", ""))
    checksum = target.get("checksum", "")
    if not match or not re.fullmatch(r"[0-9a-f]{64}", checksum):
        raise SystemExit("Unable to identify the pinned Sparkle binary artifact.")
    return {"Sparkle": {"version": match.group(1), "checksum": checksum}}


def valid_signing_identities():
    result = command(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"],
                     capture_output=True, text=True)
    return re.findall(r'([A-F0-9]{40})\s+"([^"]+)"', result.stdout)


def development_certificates(team):
    # Apple Development display names can end in an individual ID. The OU
    # identifies the team, just as it does in the runtime code requirement.
    certificates = command(['/usr/bin/security', 'find-certificate', '-a', '-c', 'Apple Development:', '-p'],
                           text=True, capture_output=True).stdout
    for pem in re.findall(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', certificates, re.S):
        subject = command(['/usr/bin/openssl', 'x509', '-noout', '-subject', '-nameopt', 'sep_multiline'],
                          input=pem, text=True, capture_output=True).stdout
        if re.findall(r'^\s*OU=([A-Z0-9]{10})$', subject, re.M) == [team]:
            # security find-identity uses the SHA-1 fingerprint as its selector.
            yield hashlib.sha1(ssl.PEM_cert_to_DER_cert(pem)).hexdigest().upper()


def signing_identity(configuration):
    developer = "Apple Development:"
    distribution = "Developer ID Application:"
    valid = valid_signing_identities()
    development = set()
    if configuration == "debug" and any(name.startswith(developer) for _, name in valid):
        development = set(development_certificates(SIGNING_TEAM_ID))
    identities = [(digest, name) for digest, name in valid
                  if (name.startswith(distribution) and name.endswith(f"({SIGNING_TEAM_ID})"))
                  or (name.startswith(developer) and digest in development)]
    requested = os.environ.get("LIDKEEP_SIGNING_IDENTITY", "").strip()
    if requested:
        selected = [(digest, name) for digest, name in identities if requested in {digest, name}]
        if len(selected) != 1:
            raise SystemExit("LIDKEEP_SIGNING_IDENTITY must identify an eligible certificate from the configured team.")
    else:
        selected = identities
        if configuration == "debug":
            selected = [(digest, name) for digest, name in identities if name.startswith(developer)] or identities
        if len(selected) != 1:
            if not selected:
                raise SystemExit("No eligible signing identity from the configured team is available.")
            raise SystemExit("Multiple matching signing identities are available; set LIDKEEP_SIGNING_IDENTITY.")
    return selected[0][0]


def require_sources(expected, project=PROJECT):
    if source_hashes(project) != {"source_sha256": expected["source_sha256"]}:
        raise SystemExit("Build inputs changed; refusing to bind this App to different sources.")


def verified_build():
    verify_publisher(APP, APP_ID, deep=True)
    manifest = read_receipt(APP.parent / 'current-build.json')
    require_sources(manifest)
    info = plistlib.loads((APP / 'Contents/Info.plist').read_bytes())
    if (info['CFBundleIdentifier'], info['CFBundleShortVersionString'], info['CFBundleVersion']) != (
            APP_ID, manifest['version'], manifest['build']):
        raise ValueError('App metadata does not match its build manifest.')
    if manifest['bundle_identifier'] != APP_ID:
        raise ValueError('Build manifest does not identify LidKeep.')
    verify_executables(APP, manifest)
    return manifest, info


def verify_executables(app, manifest):
    expected = manifest['binary_sha256']
    if set(expected) != set(EXECUTABLES):
        raise ValueError('The build manifest must identify all three executables.')
    for name, digest in expected.items():
        if file_sha256(app / 'Contents/MacOS' / name) != digest:
            raise ValueError('Build executable changed: ' + name)


def runtime_executable(manifest=None):
    if manifest is None:
        manifest = read_receipt(APP.parent / 'current-build.json')
    return (INSTALLED_APP if manifest['installer_managed'] else APP) / 'Contents/MacOS/LidKeep'


def launch(*, background):
    manifest = read_receipt(APP.parent / 'current-build.json')
    executable = runtime_executable(manifest)
    app = executable.parents[2]
    verify_publisher(app, APP_ID, deep=True)
    verify_executables(app, manifest)
    result = command([executable, '--launch-background' if background else '--launch'],
                     capture_output=True, text=True, timeout=35)
    pid = int(result.stdout.strip())
    if pid <= 1 or owned_pids(executable) != [pid]:
        raise RuntimeError('Launch did not yield the expected single GUI process.')
    return pid


def matches_running_build(snapshot, manifest):
    return (snapshot.get('version') == manifest['version'] and snapshot.get('buildNumber') == manifest['build']
            and snapshot.get('recoveryHealthy') is True)


def copy_resource_bundles(products, resources):
    for name in RESOURCE_BUNDLES:
        shutil.copytree(products / name, resources / name)


def macho_uuid(path):
    output = command(['xcrun', 'dwarfdump', '--uuid', path], capture_output=True, text=True).stdout
    identifiers = re.findall(rf'^UUID: ([0-9A-F-]+) \({ARCHITECTURE}\)', output, re.M)
    if len(identifiers) != 1:
        raise ValueError(f'Cannot determine Mach-O UUID: {path.name}')
    return identifiers[0]


def symbol_name(name, identifier):
    return f'{name}-{identifier}.dSYM'


def prepare_release_binary(binary, work):
    identifier = macho_uuid(binary)
    symbols = work / symbol_name(binary.name, identifier)
    command(['xcrun', 'dsymutil', binary, '-o', symbols])
    command(['xcrun', 'strip', '-u', '-r', binary])
    if macho_uuid(symbols) != identifier or macho_uuid(binary) != identifier:
        raise ValueError(f'Release symbols do not match {binary.name}')


def build(configuration, project=PROJECT, *, check_bundle=False):
    if IS_COMMUNITY and (configuration != "debug" or check_bundle or project != PROJECT):
        raise ValueError("Community builds support only the isolated Debug configuration.")
    inputs = source_hashes(project)
    managed_team = None if check_bundle or IS_COMMUNITY else installer_services()
    architectures = ["--arch", ARCHITECTURE]
    sdk = command(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    sdk_version = command(["xcrun", "--sdk", "macosx", "--show-sdk-version"], capture_output=True, text=True).stdout.strip()
    # Swift's Clang link job uses --sysroot, which can leave the Darwin SDK
    # version equal to the deployment target when XCBuild clears SDKROOT.
    # Give Clang its native SDK option so AppKit sees the SDK we built against.
    sdk_flags = ["--sdk", sdk, "-Xswiftc", "-Xclang-linker", "-Xswiftc", "-isysroot",
                 "-Xswiftc", "-Xclang-linker", "-Xswiftc", sdk]
    for product in EXECUTABLES:
        command(["xcrun", "swift", "build", "--package-path", project, "-c", configuration,
                 *architectures, *sdk_flags, "--product", product])
    result = command(["xcrun", "swift", "build", "--package-path", project, "-c", configuration,
                      *architectures, "--show-bin-path"], capture_output=True, text=True)
    products = Path(result.stdout.strip())
    identity = signing_identity(configuration)
    if not check_bundle:
        APP.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".lidkeep-build-", dir=None if check_bundle else APP.parent) as temporary:
        work = Path(temporary)
        signing_flags = []
        if configuration == "debug":
            entitlements = work / "debug-entitlements.plist"
            entitlements.write_bytes(plistlib.dumps({"com.apple.security.get-task-allow": True}))
            signing_flags = ["--entitlements", entitlements]
        stage = work / "LidKeep.app"
        binaries = stage / "Contents/MacOS"
        resources = stage / "Contents/Resources"
        frameworks = stage / "Contents/Frameworks"
        daemons = stage / "Contents/Library/LaunchDaemons"
        for directory in (binaries, resources, frameworks, *([] if managed_team else [daemons])):
            directory.mkdir(parents=True)
        copy_resource_bundles(products, resources)
        info = plistlib.loads((project / "Resources/Info.plist").read_bytes())
        if info["CFBundleIdentifier"] != APP_ID:
            raise SystemExit("Unexpected standalone bundle identity.")
        if IS_COMMUNITY and (any(k.startswith("SU") for k in info)
                             or MANAGED_KEY in info or "CFBundleIconFile" in info):
            raise ValueError("Unexpected release settings in a community App.")
        official = configuration == "release"
        for name, data in notices(info, project, official=official).items():
            (resources / name).write_bytes(data)
        if managed_team:
            info[MANAGED_KEY] = True
        feed_url = APPCAST_URL if configuration == "release" else None
        if feed_url:
            info["SUFeedURL"] = feed_url
        else:
            info.pop("SUFeedURL", None)
        validate_update_feed(info, feed_url)
        (stage / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        framework = sparkle_framework(project)
        command(["/usr/bin/codesign", "--verify", "--deep", "--strict", framework])
        embedded_framework = frameworks / "Sparkle.framework"
        command(["/usr/bin/ditto", framework, embedded_framework])
        strip_sparkle_sdk(embedded_framework)
        sign_sparkle_framework(embedded_framework, identity, timestamp=False)
        for name in EXECUTABLES:
            shutil.copy2(products / name, binaries / name)
            slices = command(["xcrun", "lipo", "-archs", binaries / name], capture_output=True, text=True).stdout.split()
            if set(slices) != {ARCHITECTURE}:
                raise SystemExit("Incomplete architecture support: " + name)
            if configuration == "release":
                prepare_release_binary(binaries / name, work)
        for role, data in daemon_files(project).items():
            name = DAEMON_EXECUTABLES[role]
            identifier = APP_ID + "." + role
            job = embedded_daemon(role, data)
            if not managed_team:
                (daemons / f"{identifier}.plist").write_bytes(plistlib.dumps(job))
            command(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none", "--options", "runtime",
                     "--identifier", identifier, *signing_flags, binaries / name])
        if not IS_COMMUNITY:
            icon = resources / info["CFBundleIconFile"]
            shutil.copy2(project / APP_ICON, icon)
            icon.chmod(0o644)
        command(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none", "--options", "runtime", *signing_flags, stage])
        if official:
            verify_release_app(stage)
        else:
            verify_publisher(stage, APP_ID, deep=True)
            verify_notices(stage, info, project, official=False)
        if IS_COMMUNITY:
            require_sources(inputs, project)
            stage.rename(APP)
            return
        manifest = {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
                    "bundle_identifier": APP_ID, "bundle": "dist/LidKeep.app", "configuration": configuration,
                    "update_feed_url": info.get("SUFeedURL"),
                    "architectures": [ARCHITECTURE], "minimum_macos": info["LSMinimumSystemVersion"],
                    "sdk_version": sdk_version, "notarized": False, "installer_managed": bool(managed_team),
                    "swift_version": command(["xcrun", "swift", "--version"], capture_output=True, text=True).stdout.strip(),
                    "binary_sha256": {name: file_sha256(binaries / name)
                                      for name in EXECUTABLES}, **inputs,
                    "dependencies": json.loads((project / "Package.resolved").read_text())["pins"],
                    "binary_dependencies": binary_dependencies(project)}
        if check_bundle:
            verify_executables(stage, manifest)
            if configuration == "release":
                command([sys.executable, "-B", project / "packaging/build_pkg.py",
                         "--app", stage, "--output", work / "LidKeep.pkg"])
            require_sources(manifest, project)
            print("LIDKEEP_BUNDLE_CHECK_OK", configuration, flush=True)
            return
        pending_manifest = work / "current-build.json"
        pending_manifest.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
        install_bundle(stage, pending_manifest, project)
    print("LIDKEEP_BUILD_OK " + str(APP), flush=True)


def arguments(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", nargs="?", default="release", choices=["debug", "release"])
    parser.add_argument("--debug-source", type=Path, help="build an isolated Debug fixture for runtime validation")
    action = parser.add_mutually_exclusive_group()
    for flag in ("build", "verify", "stop", "debug"):
        action.add_argument("--" + flag, action="store_true")
    action.add_argument("--check-bundle", action="store_true",
                        help="verify a temporary signed App and (for Release) PKG without installing or launching")
    args = parser.parse_args(argv)
    if args.debug_source and (args.mode != "debug" or args.stop or args.verify or args.debug):
        parser.error("--debug-source requires a Debug build")
    return args


def main():
    args = arguments()
    if IS_COMMUNITY and not (args.mode == "debug" and args.build and not args.check_bundle and not args.debug_source):
        raise SystemExit("Use script/build_community.py for the community App.")
    if args.check_bundle:
        build(args.mode, args.debug_source or PROJECT, check_bundle=True)
        return
    if args.stop:
        stop(runtime_executable())
        return
    if args.verify:
        manifest, _ = verified_build()
        executable = runtime_executable(manifest)
        verify_executables(executable.parents[2], manifest)
        pids = owned_pids(executable)
        if len(pids) != 1:
            raise SystemExit("Expected one exact standalone App process.")
        status = command([executable, "--status"], timeout=10, capture_output=True, text=True).stdout
        try:
            snapshot = json.loads(status)
        except ValueError:
            raise SystemExit("Background services are not ready: " + status.strip())
        if not matches_running_build(snapshot, manifest) or owned_pids(executable) != pids:
            raise SystemExit("Background version or recovery readiness does not match this App.")
        print("LIDKEEP_RUNNING " + str(pids), flush=True)
        print(status, end="")
        return
    build("debug" if args.debug or args.mode == "debug" else "release", args.debug_source or PROJECT)
    if args.build:
        return
    pid = launch(background=False)
    print("LIDKEEP_RUNNING " + str([pid]), flush=True)
    if args.debug:
        os.execvp("xcrun", ["xcrun", "lldb", "--attach-pid", str(pid)])


if __name__ == "__main__":
    main()
