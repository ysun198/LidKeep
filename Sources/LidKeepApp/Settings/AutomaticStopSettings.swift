// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore
import SwiftUI

/// The controls own only uncommitted input. A fresh service observation or
/// failed command can never make an old draft a preference for another session.
@MainActor
struct AutomaticStopEdits {
    private struct Draft<Value> {
        let origin: AppState.Interaction
        var value: Value

        @MainActor func current(in state: AppState) -> Value? {
            state.accepts(origin) ? value : nil
        }
    }

    private var minutes: Draft<String>?
    private var drag: Draft<Int>?

    func countdown(in state: AppState) -> String {
        minutes?.current(in: state) ?? String(state.options.countdownMinutes)
    }

    mutating func type(_ text: String, from origin: AppState.Interaction) {
        minutes = Draft(origin: origin, value: text)
    }

    mutating func cancelCountdown() { minutes = nil }

    mutating func commitCountdown(to state: AppState) {
        let text = minutes?.current(in: state)
        minutes = nil
        guard let text, let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            KeepPolicy.validTimedMinutes(value), value != state.options.countdownMinutes
        else { return }
        state.configureCountdown(minutes: value, enabled: true)
    }

    func percent(in state: AppState) -> Int {
        drag?.current(in: state) ?? state.options.batteryStopPercent
    }

    mutating func beginDrag(from origin: AppState.Interaction, percent: Int) {
        drag = Draft(origin: origin, value: percent)
    }

    mutating func changePercent(_ percent: Int, from origin: AppState.Interaction, in state: AppState) {
        if drag != nil {
            drag?.value = percent
        } else if state.accepts(origin) {
            // Keyboard and accessibility adjustments have no drag to finish.
            state.selectBatteryStopPercent(percent)
        }
    }

    mutating func finishDrag(in state: AppState) {
        let percent = drag?.current(in: state)
        drag = nil
        if let percent { state.selectBatteryStopPercent(percent) }
    }
}

struct AutomaticStopSettings: View {
    private static let batteryBounds = KeepPolicy.batteryStopPercentRange

    @ObservedObject var state: AppState
    let focus: FocusState<SettingsFocus?>.Binding
    @State private var edits = AutomaticStopEdits()

    private var previewPercent: Int { edits.percent(in: state) }
    private var batteryPercentRange: ClosedRange<Double> {
        Double(Self.batteryBounds.lowerBound)...Double(Self.batteryBounds.upperBound)
    }
    var body: some View {
        let origin = state.interaction
        let text = Binding(
            get: { edits.countdown(in: state) },
            set: { if let origin { edits.type($0, from: origin) } })
        Group {
            Section {
                LabeledContent {
                    Toggle(
                        isOn: Binding(
                            get: { state.options.countdownEnabled },
                            set: { if state.accepts(origin) { state.setCountdownEnabled($0) } }
                        )
                    ) {
                        EmptyView()
                    }
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("启用倒计时")
                    .accessibilityIdentifier("countdownEnabled")
                } label: {
                    SettingsRowLabel(systemImage: "timer", title: "倒计时")
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        CountdownMinutesField(text: text, focus: focus)
                            .onSubmit { edits.commitCountdown(to: state) }
                            .onExitCommand { edits.cancelCountdown() }
                            .accessibilityHint("输入 1 至 1440 分钟。合盖运行时修改会重新计时。")
                        Text("分钟").foregroundStyle(.secondary)
                    }
                } label: {
                    SettingsRowLabel(systemImage: "hourglass", title: "持续时长")
                }
            }

            Section {
                Picker(
                    selection: Binding(
                        get: { state.options.battery },
                        set: { if state.accepts(origin) { state.selectBattery($0) } }
                    )
                ) {
                    ForEach(BatteryBehavior.allCases, id: \.self) { choice in
                        Text(choice.title).tag(choice)
                    }
                } label: {
                    SettingsRowLabel(systemImage: "battery.100percent", title: "使用电池时")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("batteryBehaviorPicker")

                if state.options.allowsBattery {
                    HStack(spacing: 12) {
                        SettingsRowLabel(systemImage: "battery.50percent", title: "停止电量")
                        Spacer(minLength: 12)
                        batterySlider
                        Text("\(previewPercent)%")
                            .monospacedDigit()
                            .frame(minWidth: 36, alignment: .trailing)
                            .accessibilityHidden(true)
                    }
                }
            } footer: {
                if state.options.allowsBattery {
                    Text("使用电池时，电量降至设定值就会停止合盖运行。")
                } else {
                    Text("拔掉电源后，Mac 可以正常休眠。")
                }
            }
        }
        .disabled(origin == nil)
        .onChange(of: focus.wrappedValue) { old, new in
            if old == .countdownMinutes, new != .countdownMinutes { edits.commitCountdown(to: state) }
        }
        .onDisappear {
            edits.commitCountdown(to: state)
            edits.finishDrag(in: state)
        }
    }

    private var batterySlider: some View {
        let origin = state.interaction
        let value = Binding(
            get: { Double(previewPercent) },
            set: { value in
                guard let origin else { return }
                let range = Self.batteryBounds
                let percent = min(range.upperBound, max(range.lowerBound, Int(value.rounded())))
                edits.changePercent(percent, from: origin, in: state)
            })
        let updateBatteryEditing: (Bool) -> Void = { editing in
            if editing {
                if let origin { edits.beginDrag(from: origin, percent: state.options.batteryStopPercent) }
            } else {
                edits.finishDrag(in: state)
            }
        }
        let range = batteryPercentRange
        let minimum = batteryEndpointLabel(
            symbol: "battery.25percent", accessibilityLabel: "最低停止电量", help: "最低 \(Self.batteryBounds.lowerBound)%")
        let maximum = batteryEndpointLabel(
            symbol: "battery.100percent", accessibilityLabel: "最高停止电量", help: "最高 \(Self.batteryBounds.upperBound)%")
        let percent = "\(previewPercent)%"
        return Group {
            if #available(macOS 26.0, *) {
                Slider(
                    value: value, in: range,
                    label: { EmptyView() },
                    minimumValueLabel: { minimum }, maximumValueLabel: { maximum },
                    ticks: {
                        SliderTick(range.lowerBound)
                        SliderTick(40.0)
                        SliderTick(60.0)
                        SliderTick(80.0)
                        SliderTick(range.upperBound)
                    }, onEditingChanged: updateBatteryEditing)
            } else {
                Slider(
                    value: value, in: range,
                    label: { EmptyView() },
                    minimumValueLabel: { minimum }, maximumValueLabel: { maximum },
                    onEditingChanged: updateBatteryEditing)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 260)
        .focused(focus, equals: .battery)
        .help(percent)
        .accessibilityLabel("停止电量阈值")
        .accessibilityValue(percent)
        .accessibilityHint("范围 \(Self.batteryBounds.lowerBound)%–\(Self.batteryBounds.upperBound)%。拖动滑块或使用方向键微调。")
        .accessibilityIdentifier("batteryStopSlider")
    }

    private func batteryEndpointLabel(symbol: String, accessibilityLabel: String, help: String) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(.secondary)
            .accessibilityLabel(accessibilityLabel)
            .help(help)
    }
}
