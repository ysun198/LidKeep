// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore

public enum ServiceRemovalConfirmation {
    /// Losing a shutdown reply conveys no authority over the lid. The
    /// activation owner and its watchdog alone can complete that duty.
    @discardableResult
    public static func requireRestored(
        _ power: ApplicationPowerSource,
        acknowledgement: EngineSnapshot? = nil
    ) throws -> PowerSample {
        let unconfirmed = ServiceError("系统还未确认恢复，暂不移除保护服务。")
        guard acknowledgement?.isIdle != false else { throw unconfirmed }
        let sample = power.sample()
        guard let disabled = power.readSleepDisabled(), sample.sleepDisabled == disabled else { throw unconfirmed }
        if !disabled { return sample }

        // Only an explicit idle reply can identify another controller's
        // setting. LidKeep must not require turning that controller off.
        guard let acknowledgement, acknowledgement.reason == .end(.externalSetting),
            acknowledgement.lastError == nil, acknowledgement.power.sleepDisabled == true
        else { throw unconfirmed }
        return sample
    }
}
