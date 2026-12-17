import AppKit
import GanchoAppCore
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One in-memory region snapshot, never a recording or temporary image file.
struct ScreenTextCapture: Sendable {
    #if DEBUG
        // Selection-only UI tests must never request or perform real capture.
        nonisolated static var isSelectionOnlyTest: Bool {
            let args = CommandLine.arguments
            return args.contains("-screen-ocr-selector-for-ui-test")
                && args.contains("-use-temp-durable-store")
                && args.contains("-ui-test-paste-sink")
        }

        nonisolated static var hasSensitiveResultFixture: Bool {
            let args = CommandLine.arguments
            return args.contains("-screen-ocr-sensitive-result-for-ui-test")
                && args.contains("-use-temp-durable-store")
                && args.contains("-ui-test-paste-sink")
        }
    #endif
    @concurrent func image(in rect: CGRect) async throws -> Data {
        try Task.checkCancellation()
        #if DEBUG
            if Self.isSelectionOnlyTest { throw CancellationError() }
        #endif
        let image = try await captureCGImage(in: rect)
        try Task.checkCancellation()
        let data = NSMutableData()
        guard
            let output = CGImageDestinationCreateWithData(
                data, UTType.png.identifier as CFString, 1, nil)
        else {
            throw ScreenTextCaptureError.failed
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw ScreenTextCaptureError.failed }
        return data as Data
    }

    @concurrent private func captureCGImage(in rect: CGRect) async throws -> CGImage {
        if #available(macOS 15.2, *) {
            return try await SCScreenshotManager.captureImage(in: rect)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true)
        guard
            let match = content.displays.compactMap({ display in
                ScreenTextRegion.displayLocalCapture(
                    for: rect, displayFrame: display.frame,
                    scale: Self.backingScale(for: display)
                ).map { (display: display, region: $0) }
            }).max(by: {
                $0.region.sourceRect.width * $0.region.sourceRect.height
                    < $1.region.sourceRect.width * $1.region.sourceRect.height
            })
        else { throw ScreenTextCaptureError.failed }
        let filter = SCContentFilter(display: match.display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = match.region.sourceRect
        config.width = match.region.pixelWidth
        config.height = match.region.pixelHeight
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: config)
    }

    nonisolated private static func backingScale(for display: SCDisplay) -> CGFloat {
        guard display.width > 0, let mode = CGDisplayCopyDisplayMode(display.displayID) else {
            return 1
        }
        return max(1, CGFloat(mode.pixelWidth) / CGFloat(display.width))
    }
}

enum ScreenTextCaptureError: Error { case failed }
