import AppKit

/// Borderless full-screen overlay window that can become key — required so
/// keyboard events (e.g. Escape to cancel) reach the contentView.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Creates a borderless overlay covering `frame`, given in global screen
    /// coordinates (i.e. `NSScreen.frame`).
    ///
    /// Deliberately does NOT use `init(contentRect:…screen:)`: that initializer
    /// treats the rect as relative to the given screen's origin, so passing
    /// `screen.frame` doubled a secondary display's offset and put its overlay
    /// off-screen (0.2.11 bug).
    static func covering(frame: NSRect, backgroundAlpha: CGFloat) -> OverlayWindow {
        let window = OverlayWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.setFrame(frame, display: false)
        // Ownership stays with the session; close() must not over-release.
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(backgroundAlpha)
        window.level = .screenSaver
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.hasShadow = false
        window.animationBehavior = .none
        return window
    }
}

/// Lets the coordinator cancel whichever selection overlay is open without
/// knowing its concrete type.
@MainActor
protocol CancellableCaptureOverlay: AnyObject {
    var isActive: Bool { get }
    func cancel()
}

/// Shared lifecycle for the full-screen selection overlays (region selector,
/// window picker). Guarantees that every exit path — commit, Esc, right-click,
/// external cancel, display reconfiguration, idle timeout — orders out every
/// overlay window exactly once and calls the completion exactly once.
///
/// The overlay views hold the session strongly (cycle broken in `teardown`),
/// so a session can never be deallocated while its windows are still on
/// screen. In 0.2.11 the views held it weakly: when a second shortcut press
/// replaced the coordinator's reference, the first set of windows stayed on
/// screen at `.screenSaver` level with dead callbacks — no click or Esc could
/// close them.
/// Selection overlays cancel themselves after this long without input.
let captureOverlayDefaultIdleTimeout: TimeInterval = 120

@MainActor
class CaptureOverlaySession<Result>: CancellableCaptureOverlay {
    private(set) var windows: [OverlayWindow] = []
    private(set) var isActive = false
    private var completion: ((Result?) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private var idleTimer: Timer?
    private let idleTimeout: TimeInterval
    private let notificationCenter: NotificationCenter
    private let currentScreenFrames: () -> [NSRect]

    init(idleTimeout: TimeInterval = captureOverlayDefaultIdleTimeout,
         notificationCenter: NotificationCenter = .default,
         currentScreenFrames: @escaping () -> [NSRect] = { NSScreen.screens.map(\.frame) }) {
        self.idleTimeout = idleTimeout
        self.notificationCenter = notificationCenter
        self.currentScreenFrames = currentScreenFrames
    }

    /// Shows `windows` (already configured) and arms every cancel path.
    func begin(windows: [OverlayWindow], completion: @escaping (Result?) -> Void) {
        precondition(!isActive, "CaptureOverlaySession started twice")
        guard !windows.isEmpty else {
            completion(nil)
            return
        }
        self.completion = completion
        self.windows = windows
        isActive = true

        // A display being added/removed/rearranged/rescaled invalidates the
        // frames we covered; cancel instead of leaving a misplaced overlay.
        // The notification also fires for unrelated changes (Dock, menu bar
        // visibility), so compare the actual display frames first.
        let coveredFrames = windows.map(\.frame)
        observers.append(notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                let now = self.currentScreenFrames()
                guard Self.displayLayoutChanged(covered: coveredFrames, current: now) else { return }
                KlikLog("Klik: display layout changed during capture selection — cancelling")
                self.cancel()
            }
        })

        // Esc must work no matter which overlay window happens to be key.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isActive, event.keyCode == 53 else { return event }
            self.cancel()
            return nil
        }

        NSApp.activate(ignoringOtherApps: true)
        for window in windows {
            window.orderFrontRegardless()
        }
        let keyWindow = Self.window(under: NSEvent.mouseLocation, in: windows) ?? windows[0]
        keyWindow.makeKeyAndOrderFront(nil)
        if let content = keyWindow.contentView {
            keyWindow.makeFirstResponder(content)
        }
        noteActivity()
    }

    /// Restarts the idle watchdog. Views call this on any input.
    func noteActivity() {
        guard isActive, idleTimeout > 0 else { return }
        idleTimer?.invalidate()
        let timer = Timer(timeInterval: idleTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                KlikLog("Klik: capture overlay idle timeout — cancelling")
                self?.cancel()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    func cancel() {
        finish(with: nil)
    }

    func finish(with result: Result?) {
        guard isActive else { return }
        teardown()
        let cb = completion
        completion = nil
        cb?(result)
    }

    /// Subclass hook, called once after windows are removed.
    func didTearDown() {}

    private func teardown() {
        isActive = false
        idleTimer?.invalidate()
        idleTimer = nil
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
        for window in windows {
            window.orderOut(nil)
            // Break the view → session reference explicitly; AppKit may keep
            // the view alive a little longer than the window's contentView.
            (window.contentView as? CaptureOverlayContentView)?.detachCallbacks()
            window.contentView = nil
            window.close()
        }
        windows.removeAll()
        didTearDown()
    }

    nonisolated static func displayLayoutChanged(covered: [NSRect], current: [NSRect]) -> Bool {
        func key(_ r: NSRect) -> String { "\(r.origin.x),\(r.origin.y),\(r.width),\(r.height)" }
        return Set(covered.map(key)) != Set(current.map(key))
    }

    static func window(under point: NSPoint, in windows: [NSWindow]) -> NSWindow? {
        windows.first { NSMouseInRect(point, $0.frame, false) }
    }
}

/// Overlay content views hold strong callbacks into their session; teardown
/// clears them so the session is released once the overlay is gone.
@MainActor
protocol CaptureOverlayContentView: AnyObject {
    func detachCallbacks()
}

/// Makes the overlay under the cursor key so typing (Esc) follows the mouse
/// across displays, even without the local key monitor.
extension NSView {
    func makeOverlayWindowKeyIfNeeded() {
        guard let window, !window.isKeyWindow else { return }
        window.makeKey()
        window.makeFirstResponder(self)
    }
}
