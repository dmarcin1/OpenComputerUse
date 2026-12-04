import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

struct ScreenshotCaptureResult {
    let filepath: String
    let width: Int
    let height: Int
    let logicalWidth: Double
    let logicalHeight: Double
    let scaleFactor: Double
    let originX: Double
    let originY: Double
    let mimeType: String

    func toJSON() -> JSONValue {
        .object([
            "filepath": .string(filepath),
            "url": .string(URL(fileURLWithPath: filepath).absoluteString),
            "width": .int(width),
            "height": .int(height),
            "logicalWidth": .double(logicalWidth),
            "logicalHeight": .double(logicalHeight),
            "scaleFactor": .double(scaleFactor),
            "originX": .double(originX),
            "originY": .double(originY),
            "mimeType": .string(mimeType),
        ])
    }
}

final class ScreenshotEngine {
    static let shared = ScreenshotEngine()

    private let sessionId: String
    private let sessionScreenshotsDir: URL

    private init() {
        OpenCUAPaths.ensureDirectories()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        self.sessionId = "\(formatter.string(from: Date()))-\(ProcessInfo.processInfo.processIdentifier)"
        self.sessionScreenshotsDir = OpenCUAPaths.sessionsDir
            .appendingPathComponent(sessionId, isDirectory: true)
            .appendingPathComponent("screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionScreenshotsDir, withIntermediateDirectories: true)
        pruneOldSessions()
    }

    func captureAppWindow(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        annotate: Bool = false,
        fullScreen: Bool = false,
        maxWidth: Int = 1440
    ) throws -> ScreenshotCaptureResult {
        guard Permissions.hasScreenRecording() else {
            throw ServiceError(
                .screenRecordingDenied,
                "macOS Screen Recording permission is required for screenshots. Open System Settings -> Privacy & Security -> Screen & System Audio Recording and enable Open Computer Use (or click 'Grant Screen Recording' in the Open Computer Use control window)."
            )
        }

        let semaphore = DispatchSemaphore(value: 0)
        var captured: (image: CGImage, frame: CGRect)?
        var captureError: Error?

        Task {
            do {
                let onScreenContent = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                let filter: SCContentFilter
                let targetFrame: CGRect

                if fullScreen {
                    guard let display = onScreenContent.displays.first else {
                        throw ServiceError(.actionFailed, "No active display found for full-screen capture.")
                    }
                    filter = SCContentFilter(display: display, excludingWindows: [])
                    targetFrame = display.frame
                } else {
                    func pickWindow(from windows: [SCWindow]) -> SCWindow? {
                        let candidates = windows.filter {
                            $0.owningApplication?.processID == app.pid
                            && $0.windowLayer == 0
                            && $0.frame.width >= 40
                            && $0.frame.height >= 40
                        }
                        if let pinnedWid = windowId, pinnedWid != 0 {
                            return candidates.first(where: { $0.windowID == pinnedWid })
                        }
                        if let cachedWid = AXTreeEngine.shared.cachedWindowID(bundleId: app.bundleId, windowId: windowId),
                           cachedWid != 0,
                           let exact = candidates.first(where: { $0.windowID == cachedWid }) {
                            return exact
                        }
                        if let cachedFrame = AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId, windowId: windowId),
                           let matched = candidates.min(by: {
                               frameDistance($0.frame, cachedFrame) < frameDistance($1.frame, cachedFrame)
                           }) {
                            return matched
                        }
                        return candidates.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
                    }

                    // Prefer on-screen windows first, then seamlessly fall back to off-space / background windows
                    var targetWindow = pickWindow(from: onScreenContent.windows)
                    if targetWindow == nil {
                        let allContent = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                        targetWindow = pickWindow(from: allContent.windows)
                    }

                    guard let win = targetWindow else {
                        if let pinnedWid = windowId, pinnedWid != 0 {
                            throw ServiceError(.staleElement, "[WINDOW_NOT_FOUND] Pinned window #\(pinnedWid) is not capturable in '\(app.displayName)'.")
                        }
                        throw ServiceError(.actionFailed, "No capturable window found for '\(app.displayName)'. Open a window in the app or pass fullScreen: true.")
                    }
                    filter = SCContentFilter(desktopIndependentWindow: win)
                    targetFrame = win.frame
                }

                let config = SCStreamConfiguration()
                let scale = min(2.0, max(1.0, Double(maxWidth) / max(1.0, targetFrame.width)))
                let pixelW = max(1, Int((targetFrame.width * scale).rounded()))
                let pixelH = max(1, Int((targetFrame.height * scale).rounded()))
                config.width = pixelW
                config.height = pixelH
                config.scalesToFit = true
                config.showsCursor = false

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                captured = (cgImage, targetFrame)
            } catch {
                captureError = error
            }
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            throw ServiceError(.actionFailed, "Timed out capturing screenshot for '\(app.displayName)'.")
        }
        if let err = captureError {
            if let svcErr = err as? ServiceError { throw svcErr }
            throw ServiceError(.actionFailed, "ScreenCaptureKit failed: \(err.localizedDescription)")
        }
        guard let result = captured else {
            throw ServiceError(.actionFailed, "Screenshot returned no image.")
        }

        var finalImage = result.image
        if annotate {
            let elements = AXTreeEngine.shared.cachedElements(bundleId: app.bundleId, windowId: windowId)
            if let annotated = drawAnnotations(on: finalImage, windowFrame: result.frame, elements: elements) {
                finalImage = annotated
            }
        }

        let safeBundle = app.bundleId.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let filename = "\(ts)-\(safeBundle).png"
        let fileURL = sessionScreenshotsDir.appendingPathComponent(filename)

        try writePNG(image: finalImage, to: fileURL)

        let actualScale = result.frame.width > 0 ? Double(finalImage.width) / result.frame.width : 1.0
        return ScreenshotCaptureResult(
            filepath: fileURL.path,
            width: finalImage.width,
            height: finalImage.height,
            logicalWidth: result.frame.width,
            logicalHeight: result.frame.height,
            scaleFactor: actualScale,
            originX: result.frame.origin.x,
            originY: result.frame.origin.y,
            mimeType: "image/png"
        )
    }

    private func frameDistance(_ a: CGRect, _ b: CGRect) -> Double {
        abs(a.origin.x - b.origin.x) + abs(a.origin.y - b.origin.y)
            + abs(a.width - b.width) + abs(a.height - b.height)
    }

    /// Optional Set-of-Mark overlay (thread-safe CoreGraphics + CoreText):
    /// draws crisp element bounding boxes and [index] tags matching AX element indices.
    private func drawAnnotations(on image: CGImage, windowFrame: CGRect, elements: [IndexedAXElement]) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, windowFrame.width > 0, windowFrame.height > 0 else { return nil }

        let scaleX = CGFloat(w) / windowFrame.width
        let scaleY = CGFloat(h) / windowFrame.height

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let fontSize = max(11, 10 * scaleX)
        let ctFont = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let whiteColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let boxStroke = CGColor(red: 0.12, green: 0.48, blue: 0.98, alpha: 0.88)
        let badgeFill = CGColor(red: 0.12, green: 0.48, blue: 0.98, alpha: 0.92)

        let interactive = elements.filter { $0.isInteractive && $0.frame.width >= 4 && $0.frame.height >= 4 }
        for node in interactive.prefix(160) {
            let relX = (node.frame.origin.x - windowFrame.origin.x) * scaleX
            let relYTop = (node.frame.origin.y - windowFrame.origin.y) * scaleY
            let bw = node.frame.width * scaleX
            let bh = node.frame.height * scaleY
            let cgY = CGFloat(h) - relYTop - bh

            if relX + bw < 0 || relX > CGFloat(w) || cgY + bh < 0 || cgY > CGFloat(h) {
                continue
            }

            let boxRect = CGRect(x: relX, y: cgY, width: bw, height: bh)
            ctx.setStrokeColor(boxStroke)
            ctx.setLineWidth(max(1.5, scaleX))
            ctx.stroke(boxRect)

            let badge = "\(node.index)"
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: ctFont,
                kCTForegroundColorAttributeName: whiteColor,
            ]
            let attrStr = CFAttributedStringCreate(nil, badge as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let textH = ascent + descent

            let padX: CGFloat = 4
            let padY: CGFloat = 2
            let badgeW = textW + padX * 2
            let badgeH = textH + padY * 2
            let badgeX = max(0, min(CGFloat(w) - badgeW, boxRect.minX))
            let badgeY = max(0, min(CGFloat(h) - badgeH, boxRect.maxY - badgeH))

            ctx.setFillColor(badgeFill)
            ctx.fill(CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH))

            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: badgeX + padX, y: badgeY + padY + descent)
            CTLineDraw(line, ctx)
        }

        return ctx.makeImage()
    }

    private func writePNG(image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ServiceError(.actionFailed, "Failed to create PNG image destination at \(url.path).")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ServiceError(.actionFailed, "Failed to write PNG screenshot to \(url.path).")
        }
    }

    private func pruneOldSessions() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: OpenCUAPaths.sessionsDir, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) else {
            return
        }
        let sorted = dirs.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return da > db
        }
        if sorted.count > 12 {
            for old in sorted.dropFirst(12) {
                try? fm.removeItem(at: old)
            }
        }
    }

    // MARK: - Native Apple Vision OCR

    struct OCRItem {
        let text: String
        let confidence: Double
        let x: Double
        let y: Double
        let w: Double
        let h: Double
        let cx: Double
        let cy: Double

        func toJSON() -> JSONValue {
            .object([
                "text": .string(text),
                "confidence": .double(confidence),
                "x": .double(x),
                "y": .double(y),
                "w": .double(w),
                "h": .double(h),
                "cx": .double(cx),
                "cy": .double(cy),
            ])
        }
    }

    /// Captures the app window via ScreenCaptureKit and runs local Apple Vision OCR,
    /// returning text boxes in window-relative logical coordinates matching app.click([cx, cy]).
    func ocrAppWindow(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        region: CGRect? = nil,
        languages: [String] = ["zh-Hans", "en-US", "zh-Hant"],
        fullScreen: Bool = false
    ) throws -> JSONValue {
        let shot = try captureAppWindow(app: app, windowId: windowId, annotate: false, fullScreen: fullScreen, maxWidth: 1800)
        return try runVisionOCR(
            imagePath: shot.filepath,
            logicalWidth: shot.logicalWidth,
            logicalHeight: shot.logicalHeight,
            originX: shot.originX,
            originY: shot.originY,
            region: region,
            languages: languages
        )
    }

    func ocrImageFile(
        imagePath: String,
        region: CGRect? = nil,
        languages: [String] = ["zh-Hans", "en-US", "zh-Hant"]
    ) throws -> JSONValue {
        let expanded = (imagePath as NSString).expandingTildeInPath
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: expanded) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ServiceError(.actionFailed, "Failed to load image for OCR: \(expanded)")
        }
        return try runVisionOCR(
            imagePath: expanded,
            logicalWidth: Double(cg.width),
            logicalHeight: Double(cg.height),
            originX: 0,
            originY: 0,
            region: region,
            languages: languages
        )
    }

    private func runVisionOCR(
        imagePath: String,
        logicalWidth: Double,
        logicalHeight: Double,
        originX: Double,
        originY: Double,
        region: CGRect?,
        languages: [String]
    ) throws -> JSONValue {
        let url = URL(fileURLWithPath: imagePath)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let fullImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ServiceError(.actionFailed, "Failed to read captured screenshot for OCR: \(imagePath)")
        }

        let pxW = Double(fullImage.width)
        let pxH = Double(fullImage.height)
        let scaleX = logicalWidth > 0 ? pxW / logicalWidth : 1.0
        let scaleY = logicalHeight > 0 ? pxH / logicalHeight : 1.0

        var cropLogicalX = 0.0
        var cropLogicalY = 0.0
        var cropLogicalW = logicalWidth
        var cropLogicalH = logicalHeight
        var targetImage = fullImage

        if let r = region {
            cropLogicalX = max(0, min(Double(r.origin.x), logicalWidth - 1))
            cropLogicalY = max(0, min(Double(r.origin.y), logicalHeight - 1))
            cropLogicalW = max(1, min(Double(r.size.width), logicalWidth - cropLogicalX))
            cropLogicalH = max(1, min(Double(r.size.height), logicalHeight - cropLogicalY))
            let pxRect = CGRect(
                x: (cropLogicalX * scaleX).rounded(),
                y: (cropLogicalY * scaleY).rounded(),
                width: max(1, (cropLogicalW * scaleX).rounded()),
                height: max(1, (cropLogicalH * scaleY).rounded())
            )
            if let cropped = fullImage.cropping(to: pxRect) {
                targetImage = cropped
            }
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages.isEmpty ? ["zh-Hans", "en-US", "zh-Hant"] : languages

        let handler = VNImageRequestHandler(cgImage: targetImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw ServiceError(.actionFailed, "Apple Vision OCR failed: \(error.localizedDescription)")
        }

        var items: [OCRItem] = []
        for obs in request.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let box = obs.boundingBox
            let x = cropLogicalX + Double(box.origin.x) * cropLogicalW
            let w = Double(box.size.width) * cropLogicalW
            let h = Double(box.size.height) * cropLogicalH
            let y = cropLogicalY + (1.0 - Double(box.origin.y) - Double(box.size.height)) * cropLogicalH
            items.append(OCRItem(
                text: cand.string,
                confidence: (Double(cand.confidence) * 1000).rounded() / 1000,
                x: (x * 10).rounded() / 10,
                y: (y * 10).rounded() / 10,
                w: (w * 10).rounded() / 10,
                h: (h * 10).rounded() / 10,
                cx: ((x + w / 2.0) * 10).rounded() / 10,
                cy: ((y + h / 2.0) * 10).rounded() / 10
            ))
        }

        items.sort { a, b in
            if abs(a.y - b.y) > 8 { return a.y < b.y }
            return a.x < b.x
        }

        return .object([
            "filepath": .string(imagePath),
            "logicalWidth": .double(logicalWidth),
            "logicalHeight": .double(logicalHeight),
            "originX": .double(originX),
            "originY": .double(originY),
            "count": .int(items.count),
            "items": .array(items.map { $0.toJSON() }),
        ])
    }
}
