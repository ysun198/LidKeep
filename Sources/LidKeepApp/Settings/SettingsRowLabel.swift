import SwiftUI

struct SettingsRowLabel: View {
    // Size every symbol column from the same system row, including multi-line notices.
    @Environment(\.defaultMinListRowHeight) private var rowHeight

    let systemImage: String
    let title: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: systemImage)
                .imageScale(.large)
                .foregroundStyle(.secondary)
                .frame(width: rowHeight)
                .accessibilityHidden(true)
            Text(title)
        }
        .frame(minHeight: rowHeight)
    }
}
