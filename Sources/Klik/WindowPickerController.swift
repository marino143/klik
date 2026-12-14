import AppKit
import ScreenCaptureKit

@MainActor
final class WindowPickerController: CaptureOverlaySession<SCWindow> {
    private let pickableWindows: [SCWindow]

    init(windows: [SCWindow],
         idleTimeout: TimeInterval = captureOverlayDefaultIdleTimeout,
         notificationCenter: NotificationCenter = .default,
         currentScreenFrames: @escaping () -> [NSRect] = { NSScreen.screens.map(\.frame) }) {
        self.pickableWindows = windows
        super.init(idleTimeout: idleTimeout, notificationCenter: notificationCenter,
                   currentScreenFrames: currentScreenFrames)
    }

    /// `screens` is injectable for tests; production uses every display.
    func start(screens: [NSScreen] = NSScreen.screens,
               completion: @escaping (SCWindow?) -> Void) {
        guard !pickableWindows.isEmpty else {
            completion(nil)
            return
        }
        var overlays: [OverlayWindow] = []
        for screen in screens {
            let window = OverlayWindow.covering(frame: screen.frame, backgroundAlpha: 0.15)
            let view = WindowPickerView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.screen = screen
            view.allWindows = pickableWindows
            // Strong captures on purpose; teardown() drops the views.
            view.onPick = { picked in self.finish(with: picked) }
            view.onCancel = { self.cancel() }
            view.onActivity = { self.noteActivity() }
            view.setAccessibilityLabel("Window picker. Click a window to capture it, Escape to cancel.")
            window.contentView = view
            window.makeFirstResponder(view)
            overlays.append(window)
        }
        begin(windows: overlays, completion: completion)
    }
}

private final class WindowPickerView: NSView, CaptureOverlayContentView {
    var screen: NSScreen?
    var allWindows: [SCWindow] = []
    var onPick: ((SCWindow) -> Void)?
    var onCancel: (() -> Void)?
    var onActivity: (() -> Void)?

    func detachCallbacks() {
        onPick = nil
        onCancel = nil
        onActivity = nil
    }

    private var hoveredWindow: SCWindow?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = trackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        makeOverlayWindowKeyIfNeeded()
        onActivity?()
    }

    override func mouseExited(with event: NSEvent) {
        hoveredWindow = nil
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func mouseMoved(with event: NSEvent) {
        makeOverlayWindowKeyIfNeeded()
        onActivity?()
        let p = convert(event.locationInWindow, from: nil)
        hoveredWindow = windowUnder(point: p)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let w = windowUnder(point: p) {
            onPick?(w)
        } else {
            onCancel?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    private func windowUnder(point viewPoint: NSPoint) -> SCWindow? {
        guard let screen, let primary = NSScreen.screens.first else { return nil }
        let globalPoint = NSPoint(
            x: screen.frame.origin.x + viewPoint.x,
            y: screen.frame.origin.y + viewPoint.y
        )
        let topLeftPoint = NSPoint(
            x: globalPoint.x,
            y: primary.frame.height - globalPoint.y
        )
        return allWindows
            .filter { $0.frame.contains(topLeftPoint) }
            .sorted { $0.windowLayer < $1.windowLayer }
            .first
    }

    private func windowFrameInView(_ window: SCWindow) -> NSRect? {
        guard let screen, let primary = NSScreen.screens.first else { return nil }
        let primaryHeight = primary.frame.height
        let topLeft = window.frame
        let globalY = primaryHeight - topLeft.origin.y - topLeft.height
        let viewX = topLeft.origin.x - screen.frame.origin.x
        let viewY = globalY - screen.frame.origin.y
        return NSRect(x: viewX, y: viewY, width: topLeft.width, height: topLeft.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let hovered = hoveredWindow,
              let rect = windowFrameInView(hovered) else { return }

        NSColor.white.withAlphaComponent(0.12).setFill()
        rect.fill()

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = .zero
        shadow.set()
        let border = NSBezierPath(rect: rect)
        NSColor.white.withAlphaComponent(0.95).setStroke()
        border.lineWidth = 2
        border.stroke()
        NSGraphicsContext.restoreGraphicsState()

        if let title = hovered.title ?? hovered.owningApplication?.applicationName {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let size = (title as NSString).size(withAttributes: attrs)
            let bg = NSRect(
                x: rect.midX - size.width/2 - 8,
                y: rect.midY - size.height/2 - 4,
                width: size.width + 16,
                height: size.height + 8
            )
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: bg, xRadius: 6, yRadius: 6).fill()
            (title as NSString).draw(at: NSPoint(x: bg.minX + 8, y: bg.minY + 4), withAttributes: attrs)
        }
    }
}
