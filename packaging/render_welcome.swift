// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit

private func renderWelcome(template: URL, icon: URL, output: URL) throws {
    let text = try NSMutableAttributedString(
        url: template,
        options: [.documentType: NSAttributedString.DocumentType.html],
        documentAttributes: nil
    )
    guard text.length > 0, let titleFont = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else {
        throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: template.path])
    }
    // Let the Installer's native text view supply the foreground color for its appearance.
    text.removeAttribute(.foregroundColor, range: NSRange(location: 0, length: text.length))
    let titleStyle = text.attributes(at: 0, effectiveRange: nil)

    // The icon has transparent padding, so its canvas is larger than the title's line.
    let lineHeight = NSLayoutManager().defaultLineHeight(for: titleFont)
    let iconPoints = Int(ceil(lineHeight * 1.25))
    let pixelsPerPoint = 3
    let pixels = String(iconPoints * pixelsPerPoint)
    let dpi = String(72 * pixelsPerPoint)
    let raster = output.deletingLastPathComponent().appendingPathComponent("WelcomeIcon.png")
    defer { try? FileManager.default.removeItem(at: raster) }

    // Installer uses the attachment's intrinsic point size when it reads the RTFD.
    let converter = Process()
    converter.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    converter.arguments = [
        "-s", "format", "png", "-z", pixels, pixels, "-s", "dpiWidth", dpi, "-s", "dpiHeight", dpi,
        icon.path, "--out", raster.path,
    ]
    converter.standardOutput = FileHandle.nullDevice
    try converter.run()
    converter.waitUntilExit()
    guard converter.terminationStatus == 0, let image = NSImage(contentsOf: raster) else {
        throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: icon.path])
    }

    let iconFile = try FileWrapper(url: raster)
    let attachment = NSTextAttachment(fileWrapper: iconFile)
    attachment.attachmentCell = NSTextAttachmentCell(imageCell: image)
    let leading = NSMutableAttributedString(attachment: attachment)
    let attachmentRange = NSRange(location: 0, length: leading.length)
    leading.addAttributes(titleStyle, range: attachmentRange)
    let titleCenter = (titleFont.ascender + titleFont.descender) / 2
    leading.addAttribute(.baselineOffset, value: titleCenter - image.size.height / 2, range: attachmentRange)
    leading.append(NSAttributedString(string: "\u{2002}", attributes: titleStyle))
    text.insert(leading, at: 0)

    let document = try text.data(
        from: NSRange(location: 0, length: text.length),
        documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
    )
    try document.write(to: output, options: .atomic)
}

private func setPackageIcon(icon: URL, package: URL) throws {
    guard let image = NSImage(contentsOf: icon),
        NSWorkspace.shared.setIcon(image, forFile: package.path, options: [])
    else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: package.path])
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 3 else {
    FileHandle.standardError.write(
        Data(
            """
            Usage: render_welcome.swift Welcome.html AppIcon.icns Welcome.rtfd
                   render_welcome.swift --package-icon AppIcon.icns LidKeep.pkg

            """.utf8))
    exit(2)
}
do {
    let files = arguments.map { URL(fileURLWithPath: $0) }
    if arguments[0] == "--package-icon" {
        try setPackageIcon(icon: files[1], package: files[2])
    } else {
        try renderWelcome(template: files[0], icon: files[1], output: files[2])
    }
} catch {
    FileHandle.standardError.write(Data("Could not prepare installer artwork. \(error)\n".utf8))
    exit(1)
}
