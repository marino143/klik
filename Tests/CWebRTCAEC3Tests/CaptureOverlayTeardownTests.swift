import XCTest
import AppKit
@testable import Klik

/// Regression tests for the 0.2.11 "stuck screenshot overlay" bug: selection
/// overlays must always leave the screen, on every exit path, and a second
/// shortcut press must cancel rather than orphan the first overlay.
final class CaptureOverlayTeardownTests: XCTestCase {

    // MARK: - Gate (pure state)

    func testGateSecondRequestCancelsInsteadOfStacking() {
        var gate = CaptureOverlayGate()
        let first = gate.requestStart()
        XCTAssertNotNil(first)
        XCTAssertTrue(gate.isBusy)
        XCTAssertNil(gate.requestStart(), "re-press must not start a second overlay")
        XCTAssertFalse(gate.isBusy, "re-press resets to idle (cancel)")
        XCTAssertFalse(gate.present(first!), "cancelled attempt must not present")
        let third = gate.requestStart()
        XCTAssertNotNil(third)
        XCTAssertNotEqual(first, third)
    }

    func testGateStaleFinishDoesNotEndNewerAttempt() {
        var gate = CaptureOverlayGate()
        let old = gate.requestStart()!
        XCTAssertTrue(gate.present(old))
        gate.cancel()
        let new = gate.requestStart()!
        XCTAssertTrue(gate.present(new))
        XCTAssertFalse(gate.finish(old))
        XCTAssertTrue(gate.isBusy)
        XCTAssertTrue(gate.finish(new))
        XCTAssertFalse(gate.isBusy)
    }

    func testGateFailureWhilePreparingReturnsToIdle() {
        var gate = CaptureOverlayGate()
        let token = gate.requestStart()!
        XCTAssertTrue(gate.finish(token)) // e.g. Screen Recording permission error
        XCTAssertFalse(gate.isBusy)
        XCTAssertNotNil(gate.requestStart())
    }

    func testDisplayLayoutChangeDetection() {
        let a = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let b = NSRect(x: 1512, y: 0, width: 1920, height: 1080)
        XCTAssertFalse(RegionSelectorController.displayLayoutChanged(covered: [a, b], current: [b, a]))
        XCTAssertTrue(RegionSelectorController.displayLayoutChanged(covered: [a, b], current: [a]))
        XCTAssertTrue(RegionSelectorController.displayLayoutChanged(
            covered: [a, b], current: [a, NSRect(x: -1920, y: 0, width: 1920, height: 1080)]))
    }

    // MARK: - Window geometry

    @MainActor
    func testOverlayWindowUsesGlobalFrameForSecondaryScreenOffsets() {
        _ = NSApplication.shared
        // A secondary display to the right of / above the primary. The 0.2.11
        // initializer (contentRect: screen.frame, screen: screen) offset this
        // by the screen origin a second time, pushing the overlay off-screen.
        let secondary = NSRect(x: 2560, y: 300, width: 1920, height: 1080)
        let window = OverlayWindow.covering(frame: secondary, backgroundAlpha: 0.25)
        XCTAssertEqual(window.frame, secondary)
        let left = NSRect(x: -1920, y: -200, width: 1920, height: 1080)
        XCTAssertEqual(OverlayWindow.covering(frame: left, backgroundAlpha: 0.25).frame, left)
    }

    @MainActor
    func testRegionOverlayCoversEachScreenExactly() throws {
        _ = NSApplication.shared
        let screens = NSScreen.screens
        try XCTSkipIf(screens.isEmpty, "no display")
        let selector = RegionSelectorController(idleTimeout: 0)
        selector.start(screens: screens) { _ in }
        defer { selector.cancel() }
        XCTAssertEqual(selector.windows.map(\.frame), screens.map(\.frame))
        XCTAssertTrue(selector.windows.allSatisfy(\.isVisible))
    }

    // MARK: - Teardown paths

    @MainActor
    private func startSelector(center: NotificationCenter = .default,
                               idleTimeout: TimeInterval = 0,
                               screenFrames: @escaping () -> [NSRect] = { NSScreen.screens.prefix(1).map(\.frame) },
                               results: @escaping (RegionSelection?) -> Void) throws -> (RegionSelectorController, [NSWindow]) {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let selector = RegionSelectorController(idleTimeout: idleTimeout, notificationCenter: center,
                                                currentScreenFrames: screenFrames)
        selector.start(screens: [screen], completion: results)
        XCTAssertTrue(selector.isActive)
        return (selector, selector.windows)
    }

    @MainActor
    func testEscapeKeyClosesOverlayAndCompletesOnce() throws {
        var calls: [RegionSelection?] = []
        let (selector, windows) = try startSelector { calls.append($0) }
        let window = try XCTUnwrap(windows.first)
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.contentView?.keyDown(with: esc)
        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(calls.first!)
        XCTAssertFalse(selector.isActive)
        XCTAssertTrue(windows.allSatisfy { !$0.isVisible })
        selector.cancel()
        XCTAssertEqual(calls.count, 1, "completion must fire exactly once")
    }

    @MainActor
    func testRightClickCancels() throws {
        var calls = 0
        let (selector, windows) = try startSelector { _ in calls += 1 }
        let window = try XCTUnwrap(windows.first)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        window.contentView?.rightMouseDown(with: event)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(selector.isActive)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testUnrelatedScreenNotificationDoesNotCancel() throws {
        let center = NotificationCenter()
        var calls = 0
        let (selector, _) = try startSelector(center: center) { _ in calls += 1 }
        defer { selector.cancel() }
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(calls, 0, "same display layout (e.g. Dock change) must not cancel")
        XCTAssertTrue(selector.isActive)
    }

    @MainActor
    func testScreenConfigurationChangeCancels() throws {
        let center = NotificationCenter()
        var calls = 0
        var frames = NSScreen.screens.prefix(1).map(\.frame)
        let (selector, windows) = try startSelector(center: center, screenFrames: { frames }) { _ in calls += 1 }
        frames.append(NSRect(x: frames[0].maxX, y: 0, width: 1920, height: 1080)) // monitor plugged in
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(selector.isActive)
        XCTAssertTrue(windows.allSatisfy { !$0.isVisible })
    }

    @MainActor
    func testIdleWatchdogCancels() throws {
        var calls = 0
        let (selector, windows) = try startSelector(idleTimeout: 0.05) { _ in calls += 1 }
        let done = expectation(description: "idle cancel")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(selector.isActive)
        XCTAssertTrue(windows.allSatisfy { !$0.isVisible })
    }

    /// The exact 0.2.11 failure: the owner drops its only reference while the
    /// overlay is up. The session must stay alive (views own it) so Esc /
    /// click still work, instead of leaving dead windows on screen.
    @MainActor
    func testOverlayKeepsWorkingAfterOwnerDropsReference() throws {
        var calls = 0
        weak var weakSelector: RegionSelectorController?
        var windows: [NSWindow] = []
        do {
            let (selector, w) = try startSelector { _ in calls += 1 }
            weakSelector = selector
            windows = w
        }
        XCTAssertNotNil(weakSelector, "session must outlive its owner while on screen")
        let window = try XCTUnwrap(windows.first)
        // Click without drag = cancel.
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 10, y: 10), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0))
        window.contentView?.mouseUp(with: up)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(window.contentView, "teardown breaks the view → session cycle")
        // Let autoreleased references drain, then the session must be gone.
        let drained = expectation(description: "drain")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
        XCTAssertNil(weakSelector, "no leak after teardown")
    }

    @MainActor
    func testCommitDeliversDisplayRelativeRect() throws {
        var result: RegionSelection?
        let (_, windows) = try startSelector { result = $0 }
        let window = try XCTUnwrap(windows.first)
        let view = try XCTUnwrap(window.contentView)
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, NSPoint(x: 10, y: 20)))
        view.mouseDragged(with: try mouse(.leftMouseDragged, NSPoint(x: 110, y: 70)))
        view.mouseUp(with: try mouse(.leftMouseUp, NSPoint(x: 110, y: 70)))
        let selection = try XCTUnwrap(result)
        XCTAssertEqual(selection.rect.width, 100)
        XCTAssertEqual(selection.rect.height, 50)
        XCTAssertEqual(selection.rect.origin.y, window.frame.height - 70)
        XCTAssertFalse(window.isVisible)
    }
}
