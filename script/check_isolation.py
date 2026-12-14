#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Compile the permitted public API and verify individual access and actor errors."""
import pathlib
import platform
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
ACTOR = "'ServiceActor'-isolated"
HIDDEN = "is inaccessible due to 'internal' protection level"
NO_ENABLE = "has no member 'enableKeepAwake'"

# Only the actor-level fixtures below may import non-public interfaces. The
# concrete adapters must also reject a caller *already* on the service actor.
CASES = {
    "positive": (None, """
@ServiceActor func good(_ store: RootStore, _ engine: EngineController) throws {
    _ = store.ownershipWriteCount
    _ = try engine.pause(sessionID: nil, now: 100)
    PowerSnapshotCache().refresh()
    _ = SystemPower().readSleepDisabled()
}
func payload(_ lease: EngineLease, _ command: EngineCommand, _ snapshot: EngineSnapshot) {
    Task.detached { _ = (lease, command, snapshot) }
}
"""),
    "run_is_not_a_stop": ("has no member 'awake'", "func bad() { _ = KeepDecision.end(.awake) }"),
    "waiting_is_not_revoked": ("has no member 'battery'", 'func bad() { _ = SessionRevocation(generation: "A", reason: .battery) }'),
    "missing_target": ("missing argument for parameter 'target'", "func bad() { _ = EngineRequest(.pause, issuedAt: 10) }"),
    "store": (ACTOR, "func bad(_ store: RootStore) { _ = store.ownershipWriteCount }"),
    "engine": (ACTOR, "func bad(_ engine: EngineController) throws { _ = try engine.pause(sessionID: nil, now: 100) }"),
    "recovery": (ACTOR, 'func bad(_ recovery: RecoveryController) { recovery.revoke("generation", reason: .paused) }'),
    "snapshot": (ACTOR, "func bad(_ engine: EngineController) { _ = engine.activeLease }"),
    "power": (ACTOR, "func bad(_ power: KeepAwakeApplying) throws { try power.enableKeepAwake(beforeWrite: {}) }"),
    "restore_only": (NO_ENABLE, "@ServiceActor func bad(_ power: SleepRestoring) throws { try power.enableKeepAwake(beforeWrite: {}) }"),
    "app_read_only": (NO_ENABLE, "func bad(_ power: ApplicationPowerSource) throws { try power.enableKeepAwake(beforeWrite: {}) }"),
    "app_no_sleep": ("has no member 'requestLidSleepIfNeeded'", "func bad(_ power: ApplicationPowerSource) throws { try power.requestLidSleepIfNeeded() }"),
    "native_no_sleep": ("has no member 'requestLidSleepIfNeeded'", "func bad() throws { try SystemPower().requestLidSleepIfNeeded() }"),
    "native_prepare": (HIDDEN, "@ServiceActor func bad() throws { _ = try SystemPower().prepareLidSleep() }"),
    "native_writer": (HIDDEN, "@ServiceActor func bad() throws { try SystemPower().enableKeepAwake(beforeWrite: {}) }"),
    "cache_writer": (HIDDEN, "@ServiceActor func bad() throws { try PowerSnapshotCache().enableKeepAwake(beforeWrite: {}) }"),
    "native_restore": (HIDDEN, "@ServiceActor func bad() throws { try SystemPower().restoreSleep() }"),
    "release_marker": (HIDDEN, "@ServiceActor func bad(_ s: RootStore) throws { try s.releaseOwnership() }"),
    "claim_marker": (HIDDEN, "@ServiceActor func bad(_ s: RootStore, _ lease: EngineLease) throws { _ = try s.claim(lease) }"),
    "job_files": (HIDDEN, "func bad() { _ = ManagedServices.JobRemoval() }"),
    "launchctl": (HIDDEN, 'func bad() throws { _ = try ManagedServices.launchctlStatus(["print"]) }'),
    "commit_edit": (HIDDEN, "@ServiceActor func bad(_ s: RootStore) throws { try s.commitEdit(UUID()) }"),
}


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def check(products):
    sdk = output("xcrun", "--sdk", "macosx", "--show-sdk-path")
    # SwiftPM's native builder places compiled modules in Modules/. Swift
    # Build puts them alongside the products. Use only this build's directory.
    modules = products / "Modules"
    if not (modules / "LidKeepCore.swiftmodule").exists():
        modules = products
    command = [
        "xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors", "-typecheck",
        "-sdk", sdk, "-target", f"{platform.machine()}-apple-macos15.0",
        "-I", str(modules), "-F", str(products / "PackageFrameworks"),
    ]
    with tempfile.TemporaryDirectory(prefix="LidKeep-isolation-") as folder:
        for name, (error, source) in CASES.items():
            path = pathlib.Path(folder) / f"{name}.swift"
            access = "@testable " if name in {"power", "restore_only"} else ""
            path.write_text(f"import Foundation\nimport LidKeepCore\n{access}import LidKeepSystem\n" + source)
            result = subprocess.run(command + [str(path)], cwd=ROOT, text=True, capture_output=True)
            if error is None:
                if result.returncode:
                    raise SystemExit(result.stderr)
            elif result.returncode == 0 or error not in result.stderr:
                raise SystemExit(f"Isolation gate failed for {name}:\n{result.stderr}")
            print(f"PASS: {name}")


if __name__ == "__main__":
    check(pathlib.Path(output("xcrun", "swift", "build", "--show-bin-path")))
