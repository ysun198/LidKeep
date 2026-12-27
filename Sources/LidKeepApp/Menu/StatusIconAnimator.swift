import AppKit

/// Native vector pages preserve the Figma artwork, template tint and Retina drawing.
/// Only state changes animate; an unchanged snapshot does no drawing or scheduling.
@MainActor
final class StatusIconAnimator {
    private static let imageSize = NSSize(width: 24, height: 18)
    private static let artwork: (frames: [NSImage], fallback: Bool) = {
        guard let url = Bundle.module.url(forResource: "StatusIcon", withExtension: "pdf"),
            let document = CGPDFDocument(url as CFURL), document.numberOfPages > 0
        else {
            let fallback =
                NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil) ?? NSImage(size: imageSize)
            fallback.isTemplate = true
            return ([fallback], true)
        }
        let frames = (1...document.numberOfPages).map { index in
            let image = NSImage(size: imageSize, flipped: false) { bounds in
                guard let context = NSGraphicsContext.current?.cgContext,
                    let page = document.page(at: index)
                else { return false }
                context.saveGState()
                context.concatenate(
                    page.getDrawingTransform(.mediaBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
                context.drawPDFPage(page)
                context.restoreGState()
                return true
            }
            image.isTemplate = true
            return image
        }
        return (frames, false)
    }()
    static var usesFallback: Bool { artwork.fallback }
    private let render: (NSImage) -> Void
    private let refreshRate: () -> Int
    private var position: CGFloat = 0
    private var origin: CGFloat = 0
    private var destination: CGFloat?
    private var displayedFrame: Int?

    private lazy var animation = IconProgressAnimation { [weak self] value in
        // NSAnimation.nonblocking ticks on the main run loop. The adapter
        // passes a scalar, never its mutable native superclass, into MainActor.
        MainActor.assumeIsolated { self?.advance(value) }
    }

    init(render: @escaping (NSImage) -> Void, refreshRate: @escaping () -> Int) {
        self.render = render
        self.refreshRate = refreshRate
    }

    private func advance(_ progress: Float) {
        position = origin + ((destination ?? origin) - origin) * CGFloat(progress)
        showFrame()
    }

    func update(keepingAwake: Bool) {
        let next: CGFloat = keepingAwake ? 1 : 0
        guard next != destination else { return }
        let previous = position
        let firstImage = destination == nil
        animation.stop()
        origin = previous
        destination = next
        if firstImage || next == previous || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            position = next
            showFrame()
        } else {
            animation.duration = 0.5 * Double(abs(next - previous))
            let refreshRate = refreshRate()
            animation.frameRate = Float(refreshRate > 0 ? refreshRate : 60)
            animation.currentProgress = 0
            animation.start()
        }
    }

    func redisplay() {
        if let displayedFrame { render(Self.artwork.frames[displayedFrame]) }
    }

    private func showFrame() {
        let index = Int((position * CGFloat(Self.artwork.frames.count - 1)).rounded())
        guard index != displayedFrame else { return }
        displayedFrame = index
        redisplay()
    }
}

/// A narrow native driver. All state and rendering belong to the main-actor
/// owner; NSAnimation's legacy mutable API does not escape this adapter.
private final class IconProgressAnimation: NSAnimation {
    private let receive: @Sendable (Float) -> Void

    init(receive: @escaping @Sendable (Float) -> Void) {
        self.receive = receive
        // The exported poses already contain the cosine ease-in/out profile.
        super.init(duration: 0.5, animationCurve: .linear)
        animationBlockingMode = .nonblocking
    }

    required init?(coder: NSCoder) { nil }
    override var runLoopModesForAnimating: [RunLoop.Mode]? { [.common] }
    override var currentProgress: NSAnimation.Progress {
        get { super.currentProgress }
        set {
            MainActor.preconditionIsolated()
            super.currentProgress = newValue
            receive(currentValue)
        }
    }
}
