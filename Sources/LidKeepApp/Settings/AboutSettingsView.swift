// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import LidKeepCore
import SwiftUI

struct AboutSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var updater: LidKeepUpdater

    @State private var copiedDiagnostics = false
    @State private var copyFeedbackID = UUID()

    private var versionText: String {
        guard let build = Configuration.buildNumber else {
            return Configuration.version
        }
        return "\(Configuration.version) (\(build))"
    }

    var body: some View {
        Group {
            Section {
                LabeledContent {
                    Text(versionText)
                        .foregroundStyle(.secondary)
                } label: {
                    SettingsRowLabel(systemImage: "number", title: "版本")
                }

                if let resources = Bundle.main.resourceURL {
                    LabeledContent {
                        Button("GPL-3.0-only") {
                            let files = ["SOURCE.txt", "LICENSE", "NOTICE", "BRANDING.md", "ThirdPartyNotices.txt"]
                            NSWorkspace.shared.activateFileViewerSelecting(
                                files.map { resources.appendingPathComponent($0) })
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("在访达中查看许可、第三方声明与对应源码地址")
                        .accessibilityIdentifier("licenseAndSourceButton")
                    } label: {
                        SettingsRowLabel(systemImage: "doc.text", title: "许可与源码")
                    }
                }

                if state.phase != .reopen && updater.isConfigured {
                    LabeledContent {
                        HStack(spacing: 8) {
                            if let update = updater.readyUpdate?.display {
                                Text("\(update.version) 已就绪")
                                    .foregroundStyle(.secondary)
                                Button("重启") { updater.restart(update) }
                                    .disabled(!state.isIdleForUpdate)
                            } else {
                                if let status = updater.checkStatus { Text(status).foregroundStyle(.secondary) }
                                Button("检查更新") { updater.checkForUpdates() }
                                    .disabled(updater.isChecking)
                                    .accessibilityIdentifier("checkForUpdatesButton")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityElement(children: .contain)
                    } label: {
                        SettingsRowLabel(systemImage: "arrow.triangle.2.circlepath", title: "软件更新")
                    }
                }
            } header: {
                VStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 56, height: 56)
                        .accessibilityHidden(true)
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "LidKeep")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .padding(.bottom, 12)
                .textCase(nil)
            }

            Section {
                Link(destination: URL(string: "https://xhslink.cn/o/2IOLMkPkzYK")!) {
                    HStack {
                        SettingsRowLabel(systemImage: "at", title: "关注 @ysun")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .help("在浏览器中打开 @ysun 的小红书")
                .accessibilityIdentifier("authorProfileLink")
            }

            Section {
                LabeledContent {
                    Button(copiedDiagnostics ? "已复制" : "复制", action: copyDiagnostics)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("复制当前状态与最近停止原因，便于反馈问题；不会自动发送。")
                        .accessibilityIdentifier("copyDiagnosticsButton")
                        .task(id: copyFeedbackID) {
                            guard copiedDiagnostics else { return }
                            try? await Task.sleep(for: .seconds(2))
                            if !Task.isCancelled { copiedDiagnostics = false }
                        }
                } label: {
                    SettingsRowLabel(systemImage: "doc.on.doc", title: "诊断信息")
                }
            }
        }
    }

    private func copyDiagnostics() {
        guard state.copyDiagnostics() else { return }
        copiedDiagnostics = true
        copyFeedbackID = UUID()
    }
}
