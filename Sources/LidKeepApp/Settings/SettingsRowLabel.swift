import SwiftUI

struct SettingsRowLabel: View {
    static let iconColumnWidth: CGFloat = 20
    static let labelSpacing: CGFloat = 12

    let systemImage: String
    let title: String

    var body: some View {
        HStack(alignment: .center, spacing: Self.labelSpacing) {
            Image(systemName: systemImage)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: Self.iconColumnWidth, height: Self.iconColumnWidth)
                .accessibilityHidden(true)

            Text(title)
        }
        .padding(.vertical, 1)
    }
}
