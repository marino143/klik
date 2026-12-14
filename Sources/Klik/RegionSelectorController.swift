import AppKit

struct RegionSelection {
    let rect: CGRect
    let screen: NSScreen
}

@MainActor
final class RegionSelectorController: CaptureOverlaySession<RegionSelection> {
    private var pushedCursor = false

    /// `screens` is injectable for tests; production uses every display.
    func start(screens: [NSScreen] = NSScreen.screens,
               completion: @escaping (RegionSelection?) -> Void) {
        var overlays: [OverlayWindow] = []
        for screen in screens {
            let window = OverlayWindow.covering(frame: screen.frame, backgroundAlpha: 0.25)
            let view = RegionSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.screenFrame = screen.frame
            // Strong captures on purpose: the session must outlive its windows.
            // teardown() drops the views, which breaks the cycle.
            view.onCommit = { rect in
                self.commit(RegionSelection(rect: rect, screen: screen))
            }
            view.onCancel = { self.cancel() }
            view.onActivity = { self.noteActivity() }
            view.setAccessibilityLabel("Screenshot region selector. Drag to select, Escape to cancel.")
            window.contentView = view
            window.makeFirstResponder(view)
            overlays.append(window)
        }
        begin(windows: overlays, completion: completion)
        if isActive {
            NSCursor.crosshair.push()
            pushedCursor = true
        }
    }

    private func commit(_ selection: RegionSelection) {
        if selection.rect.width > 4, selection.rect.height > 4 {
            finish(with: selection)
        } else {
            cancel()
        }
    }

    override func didTearDown() {
        if pushedCursor {
            NSCursor.pop()
            pushedCursor = false
        }
    }
}

private final class RegionSelectionView: NSView, CaptureOverlayContentView {
    var screenFrame: NSRect = .zero
    var onCommit: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    var onActivity: (() -> Void)?

    func detachCallbacks() {
        onCommit = nil
        onCancel = nil
        onActivity = nil
    }

    private var startPoint: NSPoint?
    private var currentRect: NSRect?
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

    override func mouseMoved(with event: NSEvent) {
        makeOverlayWindowKeyIfNeeded()
        onActivity?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        makeOverlayWindowKeyIfNeeded()
        onActivity?()
        startPoint = convert(event.locationInWindow, from: nil)
        currentRect = NSRect(origin: startPoint!, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = startPoint else { return }
        onActivity?()
        let p = convert(event.locationInWindow, from: nil)
        currentRect = NSRect(
            x: min(start.x, p.x),
            y: min(start.y, p.y),
            width: abs(p.x - start.x),
            height: abs(p.y - start.y)
        )
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let rect = currentRect, rect.width > 2, rect.height > 2 else {
            onCancel?()
            return
        }
        let displayRelative = CGRect(
            x: rect.origin.x,
            y: screenFrame.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        onCommit?(displayRelative)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let rect = currentRect else { return }

        NSColor.clear.setFill()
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

        let label = "\(Int(rect.width)) × \(Int(rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.black.withAlphaComponent(0.6)
        ]
        let size = (label as NSString).size(withAttributes: attrs)
        let labelOrigin = NSPoint(x: rect.maxX - size.width - 6, y: rect.minY - size.height - 6)
        (label as NSString).draw(at: labelOrigin, withAttributes: attrs)
    }
}
