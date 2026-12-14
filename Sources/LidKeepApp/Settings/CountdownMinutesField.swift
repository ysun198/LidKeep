// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct CountdownMinutesField: View {
    @Binding var text: String
    let focus: FocusState<SettingsFocus?>.Binding

    var body: some View {
        TextField("", text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.body.monospacedDigit())
            .multilineTextAlignment(.trailing)
            .frame(width: 52)
            .focused(focus, equals: .countdownMinutes)
            .accessibilityLabel("倒计时持续分钟")
            .accessibilityIdentifier("countdownMinutes")
            .background {
                OutsideClickFocusMonitor {
                    if focus.wrappedValue == .countdownMinutes {
                        focus.wrappedValue = nil
                    }
                }
            }
    }
}
