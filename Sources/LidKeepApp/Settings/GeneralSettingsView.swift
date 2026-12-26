import KeyboardShortcuts
import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var shortcuts: GlobalShortcutController

    var body: some View {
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
                .frame(width: 160)
                .accessibilityLabel("开启或关闭合盖运行的全局快捷键")
                .accessibilityIdentifier("toggleGlobalShortcutRecorder")
            } label: {
                SettingsRowLabel(systemImage: "keyboard", title: "开启／关闭快捷键")
            }

            if let issue = shortcuts.registrationIssue {
                HStack(alignment: .center, spacing: 12) {
                    SettingsRowLabel(systemImage: "exclamationmark.triangle", title: issue)
                    Spacer(minLength: 12)
                    Button("重试", action: shortcuts.retryRegistration)
                        .controlSize(.small)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}
