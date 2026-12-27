import KeyboardShortcuts
import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var shortcuts: GlobalShortcutController

    // A switch expresses an explicit choice for the session that was on screen.
    var runBinding: Binding<Bool> {
        let origin = state.interaction
        return Binding(
            get: { state.enabled },
            set: { if state.accepts(origin) { state.setEnabled($0, inlineFeedback: true) } })
    }

    var body: some View {
        Section {
            Toggle(isOn: runBinding) {
                SettingsRowLabel(systemImage: "laptopcomputer", title: "合盖运行")
            }
            .toggleStyle(.switch)
            .disabled(!state.canAcceptCommands)
            .accessibilityIdentifier("keepRunning")
            .help(state.statusTitle)
            .accessibilityHint(state.menuStatusDetail ?? "")

            Toggle(isOn: Binding(get: { state.lockOnClose }, set: state.setLockOnClose)) {
                SettingsRowLabel(systemImage: "lock", title: "合盖时锁屏")
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("lockOnClose")
            if let warning = state.lidLockWarning {
                SettingsRowLabel(systemImage: "exclamationmark.triangle", title: warning)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            LabeledContent {
                KeyboardShortcuts.Recorder(for: .toggleKeepRunning) { _ in
                    shortcuts.shortcutChanged()
                }
                .shortcutValidation(GlobalShortcutController.validate)
                .keyboardShortcutsConflictPolicy(.init(systemShortcut: .block))
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("开启或关闭合盖运行的全局快捷键")
                .accessibilityIdentifier("toggleGlobalShortcutRecorder")
            } label: {
                SettingsRowLabel(systemImage: "keyboard", title: "合盖运行快捷键")
            }

            if let issue = shortcuts.registrationIssue {
                HStack {
                    SettingsRowLabel(systemImage: "exclamationmark.triangle", title: issue)
                    Spacer()
                    Button("重试", action: shortcuts.retryRegistration)
                        .controlSize(.small)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }

        Section {
            Toggle(
                isOn: Binding(
                    get: { state.loginEnabled },
                    set: state.setLoginEnabled
                )
            ) {
                SettingsRowLabel(systemImage: "power", title: "登录时启动 LidKeep")
            }
            .toggleStyle(.switch)
            .disabled(state.isBusy)
        }
    }
}
