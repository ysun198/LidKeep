// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

private enum SettingsPage: Hashable, CaseIterable, Identifiable {
    case general, automaticStop, about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "通用"
        case .automaticStop: "自动停止"
        case .about: "关于"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .automaticStop: "timer"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var presentation: SettingsWindowPresentation

    @FocusState private var focus: SettingsFocus?
    @State private var page: SettingsPage? = .general

    private var windowBackground: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            sidebar
            Divider()
                .frame(maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .top)
            detail
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(windowBackground)
        .ignoresSafeArea(.container, edges: .top)
        .onReceive(presentation.$focusRequest, perform: routeFocus)
    }

    private var sidebar: some View {
        List(SettingsPage.allCases, selection: $page) { item in
            Label(item.title, systemImage: item.symbol)
                .labelStyle(.titleAndIcon)
                .tag(item)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .focused($focus, equals: .navigation)
        .frame(width: SettingsWindowMetrics.sidebarWidth)
        .frame(maxHeight: .infinity)
        .padding(.top, SettingsWindowMetrics.sidebarTopInset)
        .background(windowBackground)
    }

    private var detail: some View {
        Form {
            if state.phase != .ready {
                Section { setupRow }
            }

            switch page ?? .general {
            case .automaticStop:
                AutomaticStopSettings(state: state, focus: $focus)
            case .general:
                GeneralSettingsView(state: state, shortcuts: .shared)
                    .disabled(state.phase == .reopen)
            case .about:
                AboutSettingsView(state: state, updater: .shared)
            }

            if state.phase == .ready, let message = state.message {
                Section {
                    SettingsRowLabel(systemImage: "info.circle", title: message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, SettingsWindowMetrics.detailTopInset, for: .scrollContent)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(windowBackground)
    }

    private var setupRow: some View {
        HStack(spacing: 12) {
            SettingsRowLabel(systemImage: "exclamationmark.triangle", title: setupDetail)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if state.phase == .connecting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在准备合盖运行")
            } else if state.phase == .approval {
                Button("打开系统设置", action: state.openApproval)
            } else if state.phase == .unregistered {
                Button("重试", action: state.prepare)
                    .disabled(state.isBusy)
            }
        }
        .foregroundStyle(.secondary)
    }

    private var setupDetail: String {
        switch state.phase {
        case .unregistered: "暂时不可用，请稍后重试"
        case .approval: "请允许 LidKeep 在后台运行"
        case .connecting, .reopen: state.statusTitle
        case .ready: ""
        }
    }

    private func routeFocus(_ target: SettingsFocus?) {
        guard let target else { return }
        switch target {
        case .countdownMinutes, .battery:
            page = .automaticStop
        case .navigation:
            break
        }
        focus = target
    }
}
