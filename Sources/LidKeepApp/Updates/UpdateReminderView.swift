// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

enum UpdateReminderLayout {
    static let spacingUnit: CGFloat = 4
    static let contentInset = 5 * spacingUnit
    static let iconSpacing = 3 * spacingUnit
    static let copySpacing = spacingUnit
    static let actionSpacing = contentInset

    static let iconSize: CGFloat = 38
    static let iconArtworkSize = iconSize / 0.8

    static let actionHeight: CGFloat = 28
    static let actionWidth = (2.25 * actionHeight / spacingUnit).rounded(.up) * spacingUnit

    static let closeHitSize = 7 * spacingUnit
    static let cornerRadius = contentInset
    static let closeEdgeInset = cornerRadius - closeHitSize / 2
    static let closeDiskSize = closeHitSize - 2 * spacingUnit
    static let trailing = closeEdgeInset + closeHitSize

    static let focusStroke: CGFloat = 2
    static let closeFocusDiameter = closeDiskSize + focusStroke
    static let shadowInset: CGFloat = 40
    static let screenBottomInset: CGFloat = 48
}

private enum UpdateReminderPalette {
    static let text = Color(white: 236 / 255)
    static let activeIcon = Color(white: 245 / 255)
    static let icon = Color(white: 154 / 255)
    static let focus = Color(red: 101 / 255, green: 138 / 255, blue: 1)
    static let emphasizedControl = Color(.sRGB, red: 55 / 255, green: 55 / 255, blue: 58 / 255)
}

struct UpdateReminderView: View {
    let card: LidKeepUpdater.ReadyUpdate.Display
    let input: UpdateReminderInput
    let onOpen: () -> Void
    let onDismiss: () -> Void

    @Environment(\.pixelLength) private var pixelLength
    @FocusState private var focusedControl: Control?
    @State private var hoveredControl: Control?

    private typealias Layout = UpdateReminderLayout
    private enum Control { case open, dismiss }
    private static let iconArtwork = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        let surface = RoundedRectangle(cornerRadius: Layout.cornerRadius, style: .circular)
        VStack(spacing: Layout.actionSpacing) {
            HStack(spacing: Layout.iconSpacing) {
                finderIcon
                updateCopy
            }
            .padding(.leading, Layout.contentInset)
            .padding(.trailing, Layout.trailing)
            actionButton
        }
        .padding(.vertical, Layout.contentInset)
        .overlay(alignment: .topTrailing) {
            dismissButton.padding(Layout.closeEdgeInset)
        }
        .background(Color(.sRGB, red: 30 / 255, green: 30 / 255, blue: 33 / 255), in: surface)
        .overlay { surface.strokeBorder(.white.opacity(0.09), lineWidth: pixelLength) }
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 8)
        .padding(Layout.shadowInset)
    }

    private var updateCopy: some View {
        VStack(alignment: .leading, spacing: Layout.copySpacing) {
            Text("更新已就绪")
                .fontWeight(.medium)
                .fixedSize()
            Text("LidKeep \(card.version)")
                .font(.system(size: 13))
                .foregroundStyle(Color(.sRGB, red: 195 / 255, green: 195 / 255, blue: 199 / 255))
                .fixedSize()
        }
        .font(.system(size: 14))
        .foregroundStyle(UpdateReminderPalette.text)
    }

    private var finderIcon: some View {
        ZStack {
            if let artwork = Self.iconArtwork {
                Image(nsImage: artwork)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    // The packaged image has 10% transparent padding on each edge.
                    .frame(width: Layout.iconArtworkSize, height: Layout.iconArtworkSize)
                    .shadow(color: .black.opacity(0.52), radius: 3, x: 0, y: 2)
            }
        }
        .frame(width: Layout.iconSize, height: Layout.iconSize)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private var actionButton: some View {
        interactive(.open, action: onOpen) {
            Button("重启", action: onOpen)
                .buttonStyle(
                    UpdateReminderActionStyle(
                        pixelLength: pixelLength, isHovered: hoveredControl == .open, isFocused: isFocused(.open)))
        }
        .accessibilityIdentifier("RestartLidKeepUpdate")
    }

    private var dismissButton: some View {
        interactive(.dismiss, action: onDismiss) {
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(
                UpdateReminderCloseStyle(isHovered: hoveredControl == .dismiss, isFocused: isFocused(.dismiss)))
        }
        .help("稍后重启")
        .accessibilityLabel("稍后重启")
        .accessibilityIdentifier("DismissLidKeepUpdateReminder")
    }

    private func isFocused(_ control: Control) -> Bool {
        input.showsKeyboardFocus && focusedControl == control
    }

    private func interactive<ButtonView: View>(
        _ control: Control, action: @escaping () -> Void, @ViewBuilder button: () -> ButtonView
    ) -> some View {
        button()
            .allowsWindowActivationEvents()
            .background {
                ReminderHoverArea { inside in
                    if inside { hoveredControl = control } else if hoveredControl == control { hoveredControl = nil }
                }
            }
            .focusable()
            .focused($focusedControl, equals: control)
            .onKeyPress(.space, phases: .down) { _ in
                action()
                return .handled
            }
            .focusEffectDisabled()
    }
}

private struct UpdateReminderActionStyle: ButtonStyle {
    let pixelLength: CGFloat
    let isHovered: Bool
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color =
            if configuration.isPressed {
                UpdateReminderPalette.emphasizedControl
            } else if isHovered {
                Color(.sRGB, red: 77 / 255, green: 77 / 255, blue: 81 / 255)
            } else {
                Color(.sRGB, red: 66 / 255, green: 66 / 255, blue: 69 / 255)
            }
        return configuration.label
            .font(.system(size: 13))
            .foregroundStyle(UpdateReminderPalette.text)
            .padding(.horizontal, 12)
            .frame(minWidth: UpdateReminderLayout.actionWidth, minHeight: UpdateReminderLayout.actionHeight)
            .background(fill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    isFocused ? UpdateReminderPalette.focus : .white.opacity(0.10),
                    lineWidth: isFocused ? UpdateReminderLayout.focusStroke : pixelLength)
            }
            .contentShape(Rectangle())
    }
}

private struct UpdateReminderCloseStyle: ButtonStyle {
    let isHovered: Bool
    let isFocused: Bool
    private typealias Layout = UpdateReminderLayout

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color =
            if configuration.isPressed {
                Color(.sRGB, red: 47 / 255, green: 47 / 255, blue: 50 / 255)
            } else if isHovered || isFocused {
                UpdateReminderPalette.emphasizedControl
            } else {
                .clear
            }
        return configuration.label
            .foregroundStyle(
                isHovered || isFocused || configuration.isPressed
                    ? UpdateReminderPalette.activeIcon : UpdateReminderPalette.icon
            )
            .frame(width: Layout.closeDiskSize, height: Layout.closeDiskSize)
            .background(fill, in: Circle())
            .overlay {
                if isFocused {
                    Circle().strokeBorder(UpdateReminderPalette.focus, lineWidth: Layout.focusStroke)
                        .frame(width: Layout.closeFocusDiameter, height: Layout.closeFocusDiameter)
                }
            }
            .frame(width: Layout.closeHitSize, height: Layout.closeHitSize)
            .contentShape(Rectangle())
    }
}

/// The nonactivating reminder tracks the pointer while another app has focus.
private struct ReminderHoverArea: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> HoverView {
        let view = HoverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: HoverView, context: Context) { view.onChange = onChange }

    final class HoverView: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var hoverArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(
                rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
            addTrackingArea(area)
            hoverArea = area
        }

        override func mouseEntered(with event: NSEvent) { onChange(true) }
        override func mouseExited(with event: NSEvent) { onChange(false) }
    }
}
