import XCTest
import AppKit
import AVFoundation
import Darwin
@testable import Klik

/// Opt-in, synthetic-only workload. Never enumerates/captures desktop or audio.
/// Footprint is diagnostic, not a flaky machine-dependent pass/fail threshold.
final class RepeatedUseMemoryTests: XCTestCase {
    private func enabled() throws {
        guard ProcessInfo.processInfo.environment["KLIK_SYNTHETIC_MEMORY_TEST"] == "1" else {
            throw XCTSkip("Opt-in repeated synthetic workload")
        }
    }

    private func sample(_ phase: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        print("MEMORY phase=\(phase) footprintMiB=\(String(format: "%.2f", Double(info.phys_footprint) / 1048576)) pid=\(getpid())")
        fflush(stdout)
    }

    @MainActor
    func testRepeatedImageLifecycle() async throws {
        try enabled()
        _ = NSApplication.shared
        sample("image-baseline")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("klik-memory-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("synthetic.png")
        for cycle in 1...60 {
            weak var canvasRef: AnnotationCanvasView?
            weak var imageRef: NSImage?
            weak var editorRef: EditorWindowController?
            var overlayRefs: [WeakOverlay] = []
            try autoreleasepool {
                let context = try XCTUnwrap(CGContext(data: nil, width: 3840, height: 2160, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 3840, height: 2160))
                let cg = try XCTUnwrap(context.makeImage())
                let image = NSImage(cgImage: cg, size: NSSize(width: 3840, height: 2160))
                imageRef = image
                let thumb = NSImage.thumbnail(of: cg, maxPixelSize: 480)
                for _ in 0..<4 { QuickAccessOverlayController.show(media: .image(thumb, fileURL: url)) }
                // Real registry insertion and actual window close, unlike the old init-only tests.
                EditorWindowController.show(image: image)
                let editor = try XCTUnwrap(NSApp.windows.compactMap { $0.windowController as? EditorWindowController }.last)
                editorRef = editor
                canvasRef = editor.canvasView
                if cycle % 2 == 0 {
                    let rendered = try XCTUnwrap(editor.canvasView.renderedImage())
                    let saved = try XCTUnwrap(Storage.shared.saveImage(rendered, to: directory))
                    try FileManager.default.removeItem(at: saved)
                }
                overlayRefs = NSApp.windows.compactMap { $0.windowController as? QuickAccessOverlayController }.map(WeakOverlay.init)
                for window in NSApp.windows where window.windowController is EditorWindowController || window.windowController is QuickAccessOverlayController {
                    if cycle % 2 == 0, let overlay = window.windowController as? QuickAccessOverlayController {
                        overlay.dismissOverlay()
                    } else {
                        window.close()
                    }
                }
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertNil(editorRef)
            XCTAssertNil(canvasRef)
            XCTAssertNil(imageRef)
            XCTAssertTrue(overlayRefs.allSatisfy { $0.value == nil })
            if cycle == 1 || cycle % 5 == 0 { sample("image-\(cycle)-closed-liveEditors=\(editorRef == nil ? 0 : 1)") }
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        sample("image-cleanup-idle")
        if ProcessInfo.processInfo.environment["KLIK_MEMORY_NATIVE_PAUSE"] == "1" {
            try await Task.sleep(nanoseconds: 20_000_000_000)
        }
    }

    func testRepeatedAudioAndPosterLifecycle() async throws {
        try enabled()
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { throw XCTSkip("ffmpeg required") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("klik-memory-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("synthetic.mp4")
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: ffmpeg)
        generator.arguments = ["-loglevel", "error", "-f", "lavfi", "-i", "color=c=blue:s=640x360:r=10:d=20", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=20", "-map", "0:v", "-map", "1:a", "-map", "1:a", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", input.path]
        try generator.run()
        generator.waitUntilExit()
        XCTAssertEqual(generator.terminationStatus, 0)
        sample("audio-baseline")
        for cycle in 1...20 {
            let output = directory.appendingPathComponent("output-\(cycle).mp4")
            if cycle % 3 == 0 {
                try await AudioMixer.mixAudioTracks(inputURL: input, outputURL: output)
            } else {
                try await EchoCancellingMixer.process(inputURL: input, outputURL: output, echoCancellationEnabled: cycle % 2 == 0)
            }
            try await posterCycle(output)
            let asset = AVURLAsset(url: output)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            let video = try await asset.loadTracks(withMediaType: .video)
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(audio.count, 1)
            XCTAssertEqual(video.count, 1)
            XCTAssertEqual(duration, 20, accuracy: 0.15)
            try FileManager.default.removeItem(at: output)
            try await Task.sleep(nanoseconds: 100_000_000)
            if cycle == 1 || cycle % 5 == 0 { sample("audio-\(cycle)") }
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        sample("audio-cleanup-idle")
        if ProcessInfo.processInfo.environment["KLIK_MEMORY_NATIVE_PAUSE"] == "1" {
            try await Task.sleep(nanoseconds: 20_000_000_000)
        }
    }

    private final class WeakOverlay {
        weak var value: QuickAccessOverlayController?
        init(_ value: QuickAccessOverlayController) { self.value = value }
    }

    @MainActor
    private func posterCycle(_ url: URL) async throws {
        _ = NSApplication.shared
        let generated = await VideoPoster.firstFrame(of: url)
        let poster = try XCTUnwrap(generated)
        XCTAssertLessThanOrEqual(max(poster.size.width, poster.size.height), 640)
        let state = VideoMediaState(fileURL: url, poster: poster, isPendingSave: false)
        QuickAccessOverlayController.show(media: .video(state))
        for window in NSApp.windows where window.windowController is QuickAccessOverlayController { window.close() }
    }
}
