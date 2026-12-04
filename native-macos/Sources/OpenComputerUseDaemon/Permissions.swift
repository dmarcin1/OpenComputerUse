import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct PermissionSnapshot {
    let accessibility: Bool
    let screenRecording: Bool

    func toJSON() -> JSONValue {
        .object([
            "accessibility": .bool(accessibility),
            "screenRecording": .bool(screenRecording),
        ])
    }
}

enum Permissions {
    static func hasAccessibility(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func hasScreenRecording() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func snapshot() -> PermissionSnapshot {
        PermissionSnapshot(
            accessibility: hasAccessibility(prompt: false),
            screenRecording: hasScreenRecording()
        )
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
