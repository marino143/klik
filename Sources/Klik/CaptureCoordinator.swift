import AppKit
import ScreenCaptureKit

@MainActor
final class CaptureCoordinator {
    private let manager = CaptureManager()
    private let recorder = VideoRecordingManager()
    /// At most one selection overlay; see CaptureOverlayGate.
    private var overlayGate = CaptureOverlayGate()
    private var activeOverlay: CancellableCaptureOverlay?
    private var recordingControlBar: RecordingControlBar?
    private var isStoppingRecording = false
    private var isStartingRecording = false

    init() {
        recorder.onAutomaticStop = { [weak self] in self?.stopVideoRecording(source: .automatic) }
        recorder.onUnexpectedStop = { [weak self] error in
            guard let self else { return }
            self.dismissControlBar()
            self.showError(error)
        }
    }

    func restoreInterruptedRecordings() {
        let urls = Storage.shared.recoverableRecordingURLs()
        guard !urls.isEmpty else { return }

        Task {
            var restored = 0
            for url in urls {
                let poster = await VideoPoster.firstFrame(of: url)
                guard let poster else { continue }
                let state = VideoMediaState(fileURL: url, poster: poster, isPendingSave: true)
                QuickAccessOverlayController.show(media: .video(state))
                restored += 1
            }
            if restored > 0 {
                NotificationToast.show(
                    message: "Recovered \(restored) interrupted recording\(restored == 1 ? "" : "s")",
                    duration: 5
                )
            }
        }
    }

    var isRecording: Bool { recorder.isRecording }

    /// True while a region selector / window picker is loading or on screen.
    var isCaptureOverlayActive: Bool { overlayGate.isBusy }

    /// Closes any open selection overlay (menu "Cancel Capture", re-press).
    func cancelCaptureOverlay() {
        overlayGate.cancel()
        let overlay = activeOverlay
        activeOverlay = nil
        overlay?.cancel()
    }

    /// Returns a token for a new overlay attempt, or nil when one was already
    /// open/preparing — that one is cancelled instead, so a second shortcut
    /// press closes the selector rather than stacking a second one on top.
    private func beginOverlayAttempt() -> UInt64? {
        if let token = overlayGate.requestStart() { return token }
        KlikLog("Klik: capture requested while a selection overlay is open — cancelling it")
        let overlay = activeOverlay
        activeOverlay = nil
        overlay?.cancel()
        return nil
    }

    private func presentOverlay(_ overlay: CancellableCaptureOverlay, token: UInt64) -> Bool {
        guard overlayGate.present(token) else { return false }
        activeOverlay = overlay
        return true
    }

    private func endOverlayAttempt(_ token: UInt64) {
        if overlayGate.finish(token) {
            activeOverlay = nil
        }
    }

    func captureFullScreen() {
        if overlayGate.isBusy {
            cancelCaptureOverlay()
            return
        }
        Task {
            do {
                let content = try await manager.shareableContent()
                guard let display = content.displays.first else {
                    showError(CaptureError.noDisplay)
                    return
                }
                let image = try await manager.captureFullDisplay(display)
                handleCapturedImage(image)
            } catch {
                showError(error)
            }
        }
    }

    func captureRegion() {
        guard let token = beginOverlayAttempt() else { return }
        Task {
            do {
                let content = try await manager.shareableContent()
                let selector = RegionSelectorController()
                guard self.presentOverlay(selector, token: token) else { return }
                selector.start { [weak self] selection in
                    guard let self else { return }
                    self.endOverlayAttempt(token)
                    guard let selection else { return }
                    let display = self.findDisplay(for: selection.screen, in: content) ?? content.displays.first
                    guard let display else {
                        self.showError(CaptureError.noDisplay)
                        return
                    }
                    Task {
                        do {
                            try await Task.sleep(nanoseconds: 150_000_000)
                            let image = try await self.manager.captureRegion(selection.rect, on: display)
                            // Like CleanShot: a region capture lands in the corner
                            // overlay, and the editor is one click away from there.
                            self.handleCapturedImage(image, forceOverlay: true)
                        } catch {
                            self.showError(error)
                        }
                    }
                }
            } catch {
                endOverlayAttempt(token)
                showError(error)
            }
        }
    }

    private func findDisplay(for screen: NSScreen?, in content: SCShareableContent) -> SCDisplay? {
        guard let screen else { return nil }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return nil
        }
        return content.displays.first(where: { $0.displayID == displayID })
    }

    func captureWindow() {
        guard let token = beginOverlayAttempt() else { return }
        Task {
            do {
                let content = try await manager.shareableContent()
                let pickable = content.windows.filter { window in
                    window.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier
                        && window.frame.width > 50
                        && window.frame.height > 50
                        && window.isOnScreen
                }
                let picker = WindowPickerController(windows: pickable)
                guard self.presentOverlay(picker, token: token) else { return }
                picker.start { [weak self] window in
                    guard let self else { return }
                    self.endOverlayAttempt(token)
                    guard let window else { return }
                    Task {
                        do {
                            try await Task.sleep(nanoseconds: 100_000_000)
                            let image = try await self.manager.captureWindow(window)
                            self.handleCapturedImage(image)
                        } catch {
                            self.showError(error)
                        }
                    }
                }
            } catch {
                endOverlayAttempt(token)
                showError(error)
            }
        }
    }

    func toggleVideoRecording() {
        guard !isStoppingRecording else {
            recorder.stopDiagnostics.event(.coordinatorRejected, source: .menuOrShortcut, flag: true)
            return
        }
        if recorder.isRecording {
            stopVideoRecording(source: .menuOrShortcut)
        } else {
            startFullScreenVideoRecording()
        }
    }

    func toggleRegionVideoRecording() {
        guard !isStoppingRecording else {
            recorder.stopDiagnostics.event(.coordinatorRejected, source: .regionMenu, flag: true)
            return
        }
        if recorder.isRecording {
            stopVideoRecording(source: .regionMenu)
        } else {
            startRegionVideoRecording()
        }
    }

    private func startFullScreenVideoRecording() {
        if overlayGate.isBusy {
            cancelCaptureOverlay()
            return
        }
        guard !isStartingRecording else { return }
        isStartingRecording = true
        Task {
            defer { isStartingRecording = false }
            await ensureMicrophonePermissionOrWarn()
            do {
                let content = try await manager.shareableContent()
                let preferredDisplay = findDisplay(for: NSScreen.main, in: content) ?? content.displays.first
                guard let display = preferredDisplay else {
                    showError(CaptureError.noDisplay)
                    return
                }
                guard let screen = matchingScreen(for: display) else {
                    showError(CaptureError.noDisplay)
                    return
                }
                let region = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
                _ = try await self.recorder.startRecording(
                    region: region,
                    on: display,
                    screen: screen,
                    prepareControls: { self.prepareControlBar() }
                )
                self.presentControlBar()
            } catch {
                if !recorder.isRecording { dismissControlBar() }
                showError(error)
            }
        }
    }

    private func ensureMicrophonePermissionOrWarn() async {
        let priorStatus = MicrophoneAccess.currentStatus
        let granted = await MicrophoneAccess.request()
        guard !granted else { return }
        if priorStatus == .denied || priorStatus == .restricted {
            showMicrophoneDeniedAlert()
        } else {
            NotificationToast.show(message: "Microphone access not granted — recording without voice", duration: 3)
        }
    }

    private func showMicrophoneDeniedAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone access denied"
        alert.informativeText = "Klik needs microphone access to record your voice. The recording will continue with system audio only. To enable it, open System Settings → Privacy & Security → Microphone and turn on Klik."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Continue Without Mic")
        if alert.runModal() == .alertFirstButtonReturn {
            MicrophoneAccess.openPrivacySettings()
        }
    }

    private func startRegionVideoRecording() {
        guard !isStartingRecording else { return }
        guard let token = beginOverlayAttempt() else { return }
        Task {
            await ensureMicrophonePermissionOrWarn()
            do {
                let content = try await manager.shareableContent()
                let selector = RegionSelectorController()
                guard self.presentOverlay(selector, token: token) else { return }
                selector.start { [weak self] selection in
                    guard let self else { return }
                    self.endOverlayAttempt(token)
                    guard let selection else { return }
                    let display = self.findDisplay(for: selection.screen, in: content) ?? content.displays.first
                    guard let display else {
                        self.showError(CaptureError.noDisplay)
                        return
                    }
                    guard !self.isStartingRecording else { return }
                    self.isStartingRecording = true
                    Task {
                        defer { self.isStartingRecording = false }
                        do {
                            try await Task.sleep(nanoseconds: 200_000_000)
                            _ = try await self.recorder.startRecording(
                                region: selection.rect,
                                on: display,
                                screen: selection.screen,
                                prepareControls: { self.prepareControlBar() }
                            )
                            self.presentControlBar()
                        } catch {
                            if !self.recorder.isRecording { self.dismissControlBar() }
                            self.showError(error)
                        }
                    }
                }
            } catch {
                endOverlayAttempt(token)
                showError(error)
            }
        }
    }

    private func matchingScreen(for display: SCDisplay) -> NSScreen? {
        return NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == display.displayID
        } ?? NSScreen.main
    }

    private func stopVideoRecording(source: RecordingStopDiagnostics.Source) {
        let trace = recorder.stopDiagnostics
        trace.event(.coordinatorRequest, source: source, flag: recorder.isRecording)
        KlikLog("Klik: stop requested active=\(recorder.isRecording) alreadyStopping=\(isStoppingRecording)")
        guard recorder.isRecording, !isStoppingRecording else {
            trace.event(.coordinatorRejected, source: source, flag: isStoppingRecording)
            return
        }
        trace.event(.coordinatorAccepted, source: source)
        isStoppingRecording = true
        recordingControlBar?.showStopping()
        Task {
            defer { isStoppingRecording = false }
            do {
                let url = try await recorder.stopRecording()
                dismissControlBar()
                await handleRecordedVideo(at: url)
            } catch {
                dismissControlBar()
                showError(error)
            }
        }
    }

    private func prepareControlBar() {
        let trace = recorder.stopDiagnostics
        let bar = RecordingControlBar(diagnostics: trace)
        bar.remainingTime = { [weak self] in self?.recorder.automaticStopRemaining }
        bar.onStop = { [weak self] in
            trace.event(.callback, source: .bar, flag: self != nil)
            self?.stopVideoRecording(source: .bar)
        }
        bar.onMicrophoneChange = { [weak self] enabled in
            self?.recorder.setMicrophoneEnabled(enabled)
        }
        bar.onAudioModeChange = { [weak self] mode in
            self?.recorder.setAudioMode(mode)
        }
        self.recordingControlBar = bar
        // init creates a WindowServer window (defer:false); no UI is shown yet.
        _ = bar.window?.windowNumber
    }

    private func presentControlBar() {
        recordingControlBar?.present(startedAt: recorder.startedAt ?? Date())
    }

    private func dismissControlBar() {
        recordingControlBar?.dismissBar()
        recordingControlBar = nil
    }

    private func handleRecordedVideo(at url: URL) async {
        let micGranted = MicrophoneAccess.isGranted
        let micSamples = recorder.microphoneSampleCount
        KlikLog("Klik: recording finished — micGranted=\(micGranted) micSampleCount=\(micSamples)")
        if micGranted && micSamples == 0 {
            NotificationToast.show(message: "Warning: no microphone audio was captured", duration: 4)
        }

        // If both system audio and mic produced samples (two audio tracks),
        // automatically mix them into one track in-place so downstream tools
        // (HandBrake, Slack uploads, browsers, etc.) get a single-track MP4
        // and don't drop the microphone audio.
        if micSamples > 0 {
            await autoMixAudioTracks(inPlaceAt: url, audioMode: recorder.audioMode)
        }

        let poster = await VideoPoster.firstFrame(of: url) ?? NSImage(systemSymbolName: "video.fill", accessibilityDescription: nil) ?? NSImage()
        let state = VideoMediaState(fileURL: url, poster: poster, isPendingSave: true)
        QuickAccessOverlayController.show(media: .video(state))
    }

    private func autoMixAudioTracks(inPlaceAt url: URL, audioMode: RecordingAudioMode) async {
        let mixedURL = url.deletingPathExtension().appendingPathExtension("mixed.mp4")
        let echoCancellationEnabled = audioMode == .speakers
        ProcessingHUD.shared.show(message: echoCancellationEnabled ? "Removing echo + mixing audio…" : "Mixing audio…")
        defer { ProcessingHUD.shared.hide() }

        // First try echo cancellation + mix. If anything goes wrong, fall back
        // to the plain track sum so the user still gets a single-track file.
        do {
            try await EchoCancellingMixer.process(
                inputURL: url,
                outputURL: mixedURL,
                echoCancellationEnabled: echoCancellationEnabled
            )
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: mixedURL, to: url)
            KlikLog("Klik: aligned + mixed audio (AEC3=\(echoCancellationEnabled)) into single track at \(url.path)")
            return
        } catch {
            try? FileManager.default.removeItem(at: mixedURL)
            KlikLog("Klik: echo-cancel mix failed (\(error)); falling back to plain mix")
        }

        ProcessingHUD.shared.update(message: "Mixing audio…")
        do {
            try await AudioMixer.mixAudioTracks(inputURL: url, outputURL: mixedURL)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: mixedURL, to: url)
            KlikLog("Klik: plain-mixed audio into single track at \(url.path)")
        } catch {
            try? FileManager.default.removeItem(at: mixedURL)
            KlikLog("Klik: plain mix also failed, keeping original two-track audio — \(error)")
        }
    }

    private func handleCapturedImage(_ image: CGImage, forceOverlay: Bool = false) {
        // One PNG encode serves both the file and the clipboard, and the
        // full-size capture only becomes an NSImage when the editor needs it —
        // so nothing big outlives this call. The overlay gets a ~1 MB
        // thumbnail and re-reads the file when asked.
        guard let png = Storage.pngData(image) else {
            showError(CaptureError.captureFailed(NSError(
                domain: "Klik.Storage",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The screenshot could not be encoded."]
            )))
            return
        }

        if Storage.shared.copyToClipboardOnCapture {
            Storage.shared.copyToClipboard(png: png)
        }

        guard Storage.shared.autoSaveOnCapture || forceOverlay else {
            EditorWindowController.show(image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
            return
        }

        guard let fileURL = Storage.shared.savePNG(png) else {
            showError(CaptureError.captureFailed(NSError(
                domain: "Klik.Storage",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The screenshot could not be saved."]
            )))
            return
        }

        // 640 px is ~2.6× the overlay's 240 pt width — crisp on Retina.
        let thumb = NSImage.thumbnail(of: image, maxPixelSize: 640)
        QuickAccessOverlayController.show(media: .image(thumb, fileURL: fileURL))
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Klik"
        alert.informativeText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if case CaptureError.noPermission = error {
            alert.addButton(withTitle: "Open Settings")
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
        } else {
            alert.runModal()
        }
    }
}
