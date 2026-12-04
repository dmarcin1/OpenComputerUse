import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Structured action delivery verification status (inspired by Cua Driver's verify-and-escalate ladder).
enum ActionEffect: String {
    case confirmed
    case unverifiable
    case suspectedNoop = "suspected_noop"
}

/// Delivery ladder mode for desktop input actions.
enum DeliveryMode: String {
    case background
    case foregroundTransient = "foreground_transient"
    case foreground

    static func resolve(raw: String?, background: Bool) -> DeliveryMode {
        if let r = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !r.isEmpty {
            if let exact = DeliveryMode(rawValue: r) { return exact }
            if r == "bg" { return .background }
            if r == "fg" { return .foreground }
            if r == "transient" || r == "fg_transient" { return .foregroundTransient }
        }
        return background ? .background : .foregroundTransient
    }

    var isBackground: Bool { self == .background }
}

struct ActionOutcome {
    let deliveryMode: String
    let effect: ActionEffect
    let detail: String?

    func toJSON(app: String, action: String) -> JSONValue {
        .object([
            "ok": .bool(true),
            "app": .string(app),
            "action": .string(action),
            "deliveryMode": .string(deliveryMode),
            "effect": .string(effect.rawValue),
            "detail": detail.map { .string($0) } ?? .null,
        ])
    }
}

final class InputEngine {
    static let shared = InputEngine()

    private let axActionQueue = DispatchQueue(label: "dev.opencomputeruse.ax-action", qos: .userInitiated, attributes: .concurrent)
    private let eventNumberLock = NSLock()
    private var nextMouseEventNumber = 1000

    private static let axPressableRoles: Set<String> = [
        "button", "checkbox", "radio", "menuitem", "tab", "disclosure",
        "link", "popup", "menubutton", "switch", "toggle",
    ]

    // AppKit internal CGEvent windowNumber field (field 51), alongside official public fields 91 & 92
    private static let fieldNSEventWindowNumber = CGEventField(rawValue: 51)

    private init() {}

    private func takeEventNumber() -> Int {
        eventNumberLock.lock()
        defer { eventNumberLock.unlock() }
        nextMouseEventNumber += 1
        return nextMouseEventNumber
    }

    // MARK: - Window Activation (Foreground Fallback Only)

    func activateApp(_ app: ResolvedApp, windowId: CGWindowID? = nil, activateAllWindows: Bool = false) {
        let targetWin: AXUIElement? = {
            if let wid = windowId, wid != 0 {
                return AXTreeEngine.shared.findLiveWindow(app: app, windowId: wid)
            }
            return nil
        }()

        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid {
            if activateAllWindows {
                app.runningApp.activate(options: [.activateAllWindows])
                FocusActivator.bringToFront(app.runningApp, targetWindow: targetWin, waitUpTo: 0.45)
            } else {
                FocusActivator.bringToFront(app.runningApp, targetWindow: targetWin, waitUpTo: 0.45)
            }
            Thread.sleep(forTimeInterval: 0.03)
        } else if let win = targetWin {
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    // MARK: - Target Resolution (Out-of-process PID + Window ID + Frame)

    private struct BackgroundTarget {
        let pid: pid_t
        let windowID: CGWindowID?
        let windowFrame: CGRect?
        let axWindow: AXUIElement?
    }

    private func liveWindowBounds(windowID: CGWindowID) -> CGRect? {
        guard windowID != 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first,
              let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
              rect.width >= 20, rect.height >= 20 else {
            return nil
        }
        return rect
    }

    private func resolveBackgroundTarget(app: ResolvedApp, element: AXUIElement? = nil, windowId: CGWindowID? = nil) throws -> BackgroundTarget {
        let effectivePid = element.flatMap { AXWindowLookup.pid(for: $0) } ?? app.pid
        if let pinnedWid = windowId, pinnedWid != 0 {
            guard let liveWin = AXTreeEngine.shared.findLiveWindow(app: app, windowId: pinnedWid) else {
                throw ServiceError(
                    .staleElement,
                    "[WINDOW_NOT_FOUND] Pinned window #\(pinnedWid) no longer exists in '\(app.displayName)'. Refusing to act on another window."
                )
            }
            let liveFrame = AXTreeEngine.shared.frameAttr(liveWin)
                ?? liveWindowBounds(windowID: pinnedWid)
                ?? AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId, windowId: pinnedWid)
            return BackgroundTarget(pid: effectivePid, windowID: pinnedWid, windowFrame: liveFrame, axWindow: liveWin)
        }
        let cachedFrame = AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId)
        let cachedAxWin = AXTreeEngine.shared.cachedPrimaryWindow(bundleId: app.bundleId)
        let wid = element.flatMap { AXWindowLookup.windowID(for: $0) }
            ?? AXTreeEngine.shared.cachedWindowID(bundleId: app.bundleId)
            ?? AXWindowLookup.fallbackWindowID(pid: effectivePid, frame: cachedFrame)
        let resolvedFrame = cachedFrame ?? wid.flatMap { liveWindowBounds(windowID: $0) }
        return BackgroundTarget(pid: effectivePid, windowID: wid, windowFrame: resolvedFrame, axWindow: cachedAxWin)
    }

    /// Unified execution wrapper providing:
    /// 1. Focus protection (`FocusRestoreGuard` in background, `TransientForegroundGuard` in transient foreground)
    /// 2. Immediate transient foreground restoration BEFORE verification sleep (minimizing visual flash)
    /// 3. Hybrid AX + zero-copy Live PiP pixel verification returning `confirmed` / `unverifiable` / `suspected_noop`
    /// 4. Action settler timestamp recording
    private func runGuardedAction(
        app: ResolvedApp,
        bgTarget: BackgroundTarget,
        element: AXUIElement? = nil,
        mode: DeliveryMode,
        verifyChanges: Bool = true,
        settleBeforeVerifySec: TimeInterval = 0.055,
        customVerifier: (() -> ActionEffect?)? = nil,
        body: () throws -> String
    ) throws -> ActionOutcome {
        let focusGuard = FocusRestoreGuard(
            targetPid: bgTarget.pid,
            targetWindowID: bgTarget.windowID,
            enabled: mode == .background
        )
        let transientGuard = TransientForegroundGuard(
            targetPid: bgTarget.pid,
            targetWindowID: bgTarget.windowID,
            enabled: mode == .foregroundTransient
        )
        defer {
            focusGuard.restoreIfStolen()
            transientGuard.restoreAfterAction()
        }

        let beforeElSig: String? = verifyChanges ? element.map { AXTreeEngine.shared.elementStateSignature($0) } : nil
        let beforeAX = verifyChanges
            ? AXTreeEngine.shared.quickFingerprintAndBusy(pid: bgTarget.pid, windowId: bgTarget.windowID)
            : (fingerprint: 0, isBusy: false, nodeCount: 0)
        let beforeVisual: [UInt32]? = verifyChanges
            ? LivePIPController.shared.captureVisualGrid(windowId: bgTarget.windowID)
            : nil

        let actualDelivery = try body()
        ActionSettler.shared.recordAction(bundleId: app.bundleId)

        // Restore user app & cursor immediately after transient action so verification sleeps happen
        // invisibly in the background (AX & ScreenCaptureKit work cleanly without foreground focus).
        if mode == .foregroundTransient {
            transientGuard.restoreAfterAction(settleSec: 0.025)
        }

        guard verifyChanges else {
            return ActionOutcome(deliveryMode: actualDelivery, effect: .unverifiable, detail: nil)
        }

        if settleBeforeVerifySec > 0 {
            Thread.sleep(forTimeInterval: settleBeforeVerifySec)
        }

        if let custom = customVerifier, let customEffect = custom() {
            let hint: String? = (customEffect == .suspectedNoop && mode.isBackground)
                ? "Target value did not visibly update in background mode; verify with getAXState()/ocr() before escalating."
                : nil
            return ActionOutcome(deliveryMode: actualDelivery, effect: customEffect, detail: hint)
        }

        if let el = element, let prevSig = beforeElSig {
            let afterSig = AXTreeEngine.shared.elementStateSignature(el)
            if afterSig != prevSig {
                return ActionOutcome(deliveryMode: actualDelivery, effect: .confirmed, detail: nil)
            }
        }

        let afterAX = AXTreeEngine.shared.quickFingerprintAndBusy(pid: bgTarget.pid, windowId: bgTarget.windowID)
        if beforeAX.fingerprint != 0 && afterAX.fingerprint != beforeAX.fingerprint {
            return ActionOutcome(deliveryMode: actualDelivery, effect: .confirmed, detail: nil)
        }

        // Zero-copy Live PiP visual diff verifies scrolls/clicks on Qt, Canvas, Electron, and PDF apps
        // whose AX trees expose only window chrome (e.g. WeChat 4.x).
        var hasVisualSignal = false
        if let bv = beforeVisual {
            // SCStream runs at 15fps (~67ms); give one brief frame interval if needed for scroll repaint
            var av = LivePIPController.shared.captureVisualGrid(windowId: bgTarget.windowID)
            if !LivePIPController.visualGridChanged(bv, av) {
                Thread.sleep(forTimeInterval: 0.065)
                av = LivePIPController.shared.captureVisualGrid(windowId: bgTarget.windowID)
            }
            if av != nil {
                hasVisualSignal = true
                if LivePIPController.visualGridChanged(bv, av) {
                    return ActionOutcome(deliveryMode: actualDelivery, effect: .confirmed, detail: nil)
                }
            }
        }

        if actualDelivery == "ax_element" {
            // AXPress succeeded at API level; some buttons trigger async or out-of-window effects
            return ActionOutcome(deliveryMode: actualDelivery, effect: .unverifiable, detail: nil)
        }

        // Sparse-AX windows (<= 10 AX nodes, e.g. Qt/Canvas/games) without an active visual stream
        // cannot be verified via AX alone — report `unverifiable` instead of falsely baiting foreground escalation.
        let isSparseAX = max(beforeAX.nodeCount, afterAX.nodeCount) <= 10
        if (beforeAX.fingerprint == 0 && afterAX.fingerprint == 0 && !hasVisualSignal) || (isSparseAX && !hasVisualSignal) {
            return ActionOutcome(
                deliveryMode: actualDelivery,
                effect: .unverifiable,
                detail: "Target window exposes sparse AX nodes; check via ocr() or getScreenshot() if visual confirmation is needed (stay in background mode)."
            )
        }

        let detail = mode.isBackground
            ? "No observable AX or pixel change after background delivery; verify target coordinates or use cua.getTab() for browsers (avoid calling foreground_transient inside loops)."
            : "No observable AX or pixel change after foreground delivery; verify target coordinates or element state."
        return ActionOutcome(deliveryMode: actualDelivery, effect: .suspectedNoop, detail: detail)
    }

    /// Performs AXPress on a background worker with timeout so synchronous modal dialogs never wedge the daemon.
    private func performAXPressWithTimeout(_ element: AXUIElement, timeoutSeconds: TimeInterval = 1.2) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var succeeded = false
        axActionQueue.async {
            AXUIElementSetMessagingTimeout(element, Float(timeoutSeconds))
            let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
            succeeded = (err == .success)
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            // Action likely triggered a modal sheet synchronously (i.e. it succeeded and opened UI)
            return true
        }
        return succeeded
    }

    // MARK: - Click (AX-First -> postToPid Background -> Transient Foreground Escalation)

    func click(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        elementIndex: Int?,
        elementToken: String? = nil,
        x: Double?,
        y: Double?,
        coordinateSpace: String = "window",
        mouseButton: String = "left",
        clickCount: Int = 1,
        modifierKey: String? = nil,
        durationMs: Double? = nil,
        useAXPress: Bool? = nil,
        deliveryMode: DeliveryMode = .background,
        confirmDangerous: Bool = false,
        headless: Bool = false
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        let button = try parseMouseButton(mouseButton)
        let modFlags = try parseModifierFlags(modifierKey)
        let background = deliveryMode.isBackground

        if elementIndex != nil || elementToken != nil {
            let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
            try PolicyEngine.shared.checkDangerousAction(
                appName: app.displayName,
                bundleId: app.bundleId,
                elementLabel: node.label,
                elementRole: node.role,
                confirmDangerous: confirmDangerous,
                headless: headless
            )
            let bgTarget = try resolveBackgroundTarget(app: app, element: node.element, windowId: windowId)

            return try runGuardedAction(app: app, bgTarget: bgTarget, element: node.element, mode: deliveryMode) {
                let isSimpleLeftClick = (button == .left && clickCount == 1 && modFlags.isEmpty && durationMs == nil)
                let shouldTryAXPress: Bool = {
                    if let explicit = useAXPress { return explicit && isSimpleLeftClick }
                    return background && isSimpleLeftClick
                        && node.actions.contains("AXPress")
                        && Self.axPressableRoles.contains(node.role)
                }()

                if shouldTryAXPress {
                    let hasVisibleFrame = node.frame.width > 0 && node.frame.height > 0
                    let midPt = CGPoint(x: node.frame.midX, y: node.frame.midY)
                    if hasVisibleFrame {
                        HUDOverlayController.shared.prepareClickGlide(cgPoint: midPt)
                    }
                    if performAXPressWithTimeout(node.element) {
                        if hasVisibleFrame {
                            HUDOverlayController.shared.triggerClickPulse(cgPoint: midPt)
                        }
                        return "ax_element"
                    }
                }

                if !background {
                    activateApp(app, windowId: windowId)
                }
                _ = AXUIElementPerformAction(node.element, "AXScrollToVisible" as CFString)
                let liveFrame = AXTreeEngine.shared.frameAttr(node.element) ?? node.frame
                if liveFrame.width <= 0 || liveFrame.height <= 0 {
                    if performAXPressWithTimeout(node.element) {
                        return "ax_element"
                    }
                    throw ServiceError(.staleElement, "Element [\(node.index)] has no visible frame. Call getAXState() to refresh.")
                }

                let pt = CGPoint(x: liveFrame.midX, y: liveFrame.midY)
                if background {
                    SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                        pid: bgTarget.pid,
                        windowID: bgTarget.windowID,
                        axWindow: bgTarget.axWindow
                    )
                    try performBackgroundMouseClick(
                        target: bgTarget,
                        screenPoint: pt,
                        button: button,
                        clickCount: clickCount,
                        modifiers: modFlags,
                        durationMs: durationMs
                    )
                    return "background_event"
                } else {
                    try performForegroundMouseClick(
                        at: pt,
                        button: button,
                        clickCount: clickCount,
                        modifiers: modFlags,
                        durationMs: durationMs
                    )
                    return deliveryMode.rawValue
                }
            }
        }

        guard let cx = x, let cy = y else {
            throw ServiceError(.invalidParams, "click requires elementIndex, elementToken, or [x, y] coordinates.")
        }

        let bgTarget = try resolveBackgroundTarget(app: app, windowId: windowId)
        let screenPoint = resolvePoint(app: app, x: cx, y: cy, coordinateSpace: coordinateSpace, windowId: windowId, frameOverride: bgTarget.windowFrame)

        return try runGuardedAction(app: app, bgTarget: bgTarget, mode: deliveryMode) {
            if background {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
                try performBackgroundMouseClick(
                    target: bgTarget,
                    screenPoint: screenPoint,
                    button: button,
                    clickCount: clickCount,
                    modifiers: modFlags,
                    durationMs: durationMs,
                    cursorAssist: isSparseAXWindow(app: app, bgTarget: bgTarget)
                )
                return "background_event"
            } else {
                activateApp(app, windowId: windowId)
                try performForegroundMouseClick(
                    at: screenPoint,
                    button: button,
                    clickCount: clickCount,
                    modifiers: modFlags,
                    durationMs: durationMs
                )
                return deliveryMode.rawValue
            }
        }
    }

    // MARK: - Hover (Background Mouse Move Without Clicking — Triggers Hover Menus & Tooltips)

    func hover(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        elementIndex: Int?,
        elementToken: String? = nil,
        x: Double?,
        y: Double?,
        coordinateSpace: String = "window",
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        var elementRef: AXUIElement?
        let screenPoint: CGPoint
        if elementIndex != nil || elementToken != nil {
            let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
            elementRef = node.element
            let liveFrame = AXTreeEngine.shared.frameAttr(node.element) ?? node.frame
            guard liveFrame.width > 0 && liveFrame.height > 0 else {
                throw ServiceError(.staleElement, "Element [\(node.index)] has no visible frame to hover. Call getAXState() to refresh.")
            }
            screenPoint = CGPoint(x: liveFrame.midX, y: liveFrame.midY)
        } else if let cx = x, let cy = y {
            let tmpTarget = try resolveBackgroundTarget(app: app, windowId: windowId)
            screenPoint = resolvePoint(app: app, x: cx, y: cy, coordinateSpace: coordinateSpace, windowId: windowId, frameOverride: tmpTarget.windowFrame)
        } else {
            throw ServiceError(.invalidParams, "hover requires elementIndex, elementToken, or [x, y] coordinates.")
        }

        let bgTarget = try resolveBackgroundTarget(app: app, element: elementRef, windowId: windowId)
        return try runGuardedAction(app: app, bgTarget: bgTarget, element: elementRef, mode: deliveryMode, verifyChanges: false) {
            HUDOverlayController.shared.moveVirtualCursor(cgPoint: screenPoint)
            if deliveryMode.isBackground {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
                let evNum = takeEventNumber()
                postBackgroundMouseEvent(target: bgTarget, type: .mouseMoved, screenPoint: screenPoint, button: .left, clickState: 0, eventNumber: evNum)
                Thread.sleep(forTimeInterval: 0.04)
                postBackgroundMouseEvent(target: bgTarget, type: .mouseMoved, screenPoint: CGPoint(x: screenPoint.x + 1, y: screenPoint.y), button: .left, clickState: 0, eventNumber: evNum)
                return "background_event"
            } else {
                activateApp(app, windowId: windowId)
                postForegroundMouseEvent(type: .mouseMoved, point: screenPoint, button: .left, clickState: 0)
                Thread.sleep(forTimeInterval: 0.04)
                return deliveryMode.rawValue
            }
        }
    }

    // MARK: - Drag

    func drag(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        coordinateSpace: String = "window",
        durationMs: Double = 320,
        steps: Int = 18,
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        let bgTarget = try resolveBackgroundTarget(app: app, windowId: windowId)
        let start = resolvePoint(app: app, x: fromX, y: fromY, coordinateSpace: coordinateSpace, windowId: windowId, frameOverride: bgTarget.windowFrame)
        let end = resolvePoint(app: app, x: toX, y: toY, coordinateSpace: coordinateSpace, windowId: windowId, frameOverride: bgTarget.windowFrame)
        let totalSteps = max(4, min(60, steps))
        let stepDelay = max(0.006, (durationMs / 1000.0) / Double(totalSteps))

        return try runGuardedAction(app: app, bgTarget: bgTarget, mode: deliveryMode) {
            if deliveryMode.isBackground {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
                HUDOverlayController.shared.showDragStart(cgPoint: start)
                let evNum = takeEventNumber()
                postBackgroundMouseEvent(target: bgTarget, type: .mouseMoved, screenPoint: start, button: .left, clickState: 0, eventNumber: evNum)
                Thread.sleep(forTimeInterval: 0.025)
                postBackgroundMouseEvent(target: bgTarget, type: .leftMouseDown, screenPoint: start, button: .left, clickState: 1, eventNumber: evNum)
                Thread.sleep(forTimeInterval: 0.035)

                for i in 1...totalSteps {
                    try SafetyMonitor.shared.checkNotStopped()
                    let t = Double(i) / Double(totalSteps)
                    let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                    HUDOverlayController.shared.showDragMove(cgPoint: pt)
                    postBackgroundMouseEvent(target: bgTarget, type: .leftMouseDragged, screenPoint: pt, button: .left, clickState: 1, eventNumber: evNum)
                    Thread.sleep(forTimeInterval: stepDelay)
                }

                Thread.sleep(forTimeInterval: 0.025)
                postBackgroundMouseEvent(target: bgTarget, type: .leftMouseUp, screenPoint: end, button: .left, clickState: 1, eventNumber: evNum)
                HUDOverlayController.shared.showDragEnd(cgPoint: end)
                return "background_event"
            } else {
                activateApp(app, windowId: windowId)
                HUDOverlayController.shared.showDragStart(cgPoint: start)
                postForegroundMouseEvent(type: .mouseMoved, point: start, button: .left, clickState: 0)
                Thread.sleep(forTimeInterval: 0.03)
                postForegroundMouseEvent(type: .leftMouseDown, point: start, button: .left, clickState: 1)
                Thread.sleep(forTimeInterval: 0.04)

                for i in 1...totalSteps {
                    try SafetyMonitor.shared.checkNotStopped()
                    let t = Double(i) / Double(totalSteps)
                    let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                    HUDOverlayController.shared.showDragMove(cgPoint: pt)
                    postForegroundMouseEvent(type: .leftMouseDragged, point: pt, button: .left, clickState: 1)
                    Thread.sleep(forTimeInterval: stepDelay)
                }

                Thread.sleep(forTimeInterval: 0.03)
                postForegroundMouseEvent(type: .leftMouseUp, point: end, button: .left, clickState: 1)
                HUDOverlayController.shared.showDragEnd(cgPoint: end)
                return deliveryMode.rawValue
            }
        }
    }

    // MARK: - Scroll

    func scroll(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        elementIndex: Int?,
        elementToken: String? = nil,
        x: Double?,
        y: Double?,
        coordinateSpace: String = "window",
        direction: String,
        pages: Double = 1.0,
        pixels: Double? = nil,
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        var elementRef: AXUIElement?
        let targetPoint: CGPoint
        var referenceSpan: Double = 520

        if elementIndex != nil || elementToken != nil {
            let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
            elementRef = node.element
            let frame = AXTreeEngine.shared.frameAttr(node.element) ?? node.frame
            guard frame.width > 0 && frame.height > 0 else {
                throw ServiceError(.staleElement, "Element [\(node.index)] has no visible frame for scrolling. Call getAXState().")
            }
            targetPoint = CGPoint(x: frame.midX, y: frame.midY)
            referenceSpan = max(240, min(900, Double(frame.height) * 0.8))
        } else if let cx = x, let cy = y {
            let wf = AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId, windowId: windowId)
            targetPoint = resolvePoint(app: app, x: cx, y: cy, coordinateSpace: coordinateSpace, windowId: windowId, frameOverride: wf)
            if let wf = wf {
                referenceSpan = max(300, min(900, Double(wf.height) * 0.75))
            }
        } else if let wf = AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId, windowId: windowId) {
            targetPoint = CGPoint(x: wf.midX, y: wf.midY)
            referenceSpan = max(300, min(900, Double(wf.height) * 0.75))
        } else {
            throw ServiceError(.invalidParams, "scroll requires elementIndex, elementToken, [x, y], or a previously inspected window.")
        }

        let bgTarget = try resolveBackgroundTarget(app: app, element: elementRef, windowId: windowId)
        let totalPixels = pixels ?? max(60, referenceSpan * max(0.1, pages))
        let chunks = max(3, min(20, Int((totalPixels / 65.0).rounded())))
        let deltaPerChunk = Int32((totalPixels / Double(chunks)).rounded())

        let dir = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dy: Int32
        let dx: Int32
        switch dir {
        case "down", "d": dy = -deltaPerChunk; dx = 0
        case "up", "u": dy = deltaPerChunk; dx = 0
        case "right", "r": dy = 0; dx = -deltaPerChunk
        case "left", "l": dy = 0; dx = deltaPerChunk
        default:
            throw ServiceError(.invalidParams, "Invalid scroll direction '\(direction)'. Expected up, down, left, right.")
        }

        return try runGuardedAction(app: app, bgTarget: bgTarget, element: elementRef, mode: deliveryMode) {
            HUDOverlayController.shared.showScrollIndicator(cgPoint: targetPoint)
            if deliveryMode.isBackground {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
                let evNum = takeEventNumber()
                let cursorAssist = isSparseAXWindow(app: app, bgTarget: bgTarget)
                let interChunkDelay: TimeInterval = cursorAssist ? 0.004 : 0.016

                try withBackgroundCursorAssist(enabled: cursorAssist, targetPoint: targetPoint, settleMs: 12) {
                    // Pre-send window-targeted mouseMoved so Qt/Electron/WebKit hover-routed scrollers bind to the exact pane
                    postBackgroundMouseEvent(
                        target: bgTarget,
                        type: .mouseMoved,
                        screenPoint: targetPoint,
                        button: .left,
                        clickState: 0,
                        eventNumber: evNum
                    )
                    Thread.sleep(forTimeInterval: cursorAssist ? 0.004 : 0.012)

                    // Send a proper continuous trackpad scroll lifecycle (CGScrollPhase: 1=began -> 2=changed -> 4=ended)
                    // built from NSEvent.mouseEvent so macOS preserves exact `locationInWindow` across `postToPid(pid)`
                    // (raw CGEvent(scrollWheelEvent2Source:) drops coordinates to (-1, height+1) on background windows!).
                    postBackgroundScrollEvent(target: bgTarget, screenPoint: targetPoint, dyPx: 0, dxPx: 0, phase: 1, eventNumber: evNum)
                    Thread.sleep(forTimeInterval: cursorAssist ? 0.004 : 0.012)

                    for _ in 0..<chunks {
                        try SafetyMonitor.shared.checkNotStopped()
                        postBackgroundScrollEvent(
                            target: bgTarget,
                            screenPoint: targetPoint,
                            dyPx: Int64(dy),
                            dxPx: Int64(dx),
                            phase: 2,
                            eventNumber: evNum
                        )
                        Thread.sleep(forTimeInterval: interChunkDelay)
                    }

                    postBackgroundScrollEvent(target: bgTarget, screenPoint: targetPoint, dyPx: 0, dxPx: 0, phase: 4, eventNumber: evNum)
                }
                return "background_event"
            } else {
                activateApp(app, windowId: windowId)
                postForegroundMouseEvent(type: .mouseMoved, point: targetPoint, button: .left, clickState: 0)
                Thread.sleep(forTimeInterval: 0.03)
                let source = makeEventSource()
                for _ in 0..<chunks {
                    try SafetyMonitor.shared.checkNotStopped()
                    if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                        ev.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
                        ev.post(tap: .cghidEventTap)
                    }
                    Thread.sleep(forTimeInterval: 0.016)
                }
                return deliveryMode.rawValue
            }
        }
    }

    // MARK: - Set Value (Pure AX Semantic — 0 Focus Steal + Read-Back Verification)

    func setValue(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        elementIndex: Int?,
        elementToken: String? = nil,
        value: String,
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()
        let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
        let bgTarget = try resolveBackgroundTarget(app: app, element: node.element, windowId: windowId)

        return try runGuardedAction(
            app: app,
            bgTarget: bgTarget,
            element: node.element,
            mode: deliveryMode,
            customVerifier: {
                var ref: CFTypeRef?
                if AXUIElementCopyAttributeValue(node.element, kAXValueAttribute as CFString, &ref) == .success,
                   let current = ref as? String {
                    return current == value ? .confirmed : .suspectedNoop
                }
                return nil
            }
        ) {
            if !deliveryMode.isBackground {
                activateApp(app, windowId: windowId)
            }
            if node.frame.width > 0 && node.frame.height > 0 {
                HUDOverlayController.shared.moveVirtualCursor(cgPoint: CGPoint(x: node.frame.midX, y: node.frame.midY))
            }
            _ = AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let err = AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, value as CFTypeRef)
            if err != .success {
                throw ServiceError(
                    .actionFailed,
                    "AX setValue failed on element [\(node.index)] (\(node.role), AXError=\(err.rawValue)). Try clicking it and using paste() or typeText()."
                )
            }
            return "ax_element"
        }
    }

    // MARK: - Select Text (Pure AX Semantic — 0 Focus Steal)

    func selectText(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        elementIndex: Int?,
        elementToken: String? = nil,
        text: String,
        prefix: String? = nil,
        suffix: String? = nil,
        selectionType: String = "text",
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()
        let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
        let bgTarget = try resolveBackgroundTarget(app: app, element: node.element, windowId: windowId)

        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node.element, kAXValueAttribute as CFString, &valueRef) == .success,
              let fullText = valueRef as? String else {
            throw ServiceError(.actionFailed, "Element [\(node.index)] does not expose readable text for selectText.")
        }

        let needle = (prefix ?? "") + text + (suffix ?? "")
        let nsFull = fullText as NSString
        let needleRange = nsFull.range(of: needle)
        guard needleRange.location != NSNotFound else {
            throw ServiceError(.actionFailed, "Could not find '\(needle)' inside element [\(node.index)].")
        }

        let prefixLen = ((prefix ?? "") as NSString).length
        let textLen = (text as NSString).length
        let matchStart = needleRange.location + prefixLen

        var targetRange: CFRange
        switch selectionType {
        case "text":
            targetRange = CFRange(location: matchStart, length: textLen)
        case "cursor_before":
            targetRange = CFRange(location: matchStart, length: 0)
        case "cursor_after":
            targetRange = CFRange(location: matchStart + textLen, length: 0)
        default:
            throw ServiceError(.invalidParams, "Invalid selectionType '\(selectionType)'. Expected text, cursor_before, or cursor_after.")
        }

        return try runGuardedAction(
            app: app,
            bgTarget: bgTarget,
            element: node.element,
            mode: deliveryMode,
            customVerifier: {
                var selRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(node.element, kAXSelectedTextRangeAttribute as CFString, &selRef) == .success,
                   let v = selRef, CFGetTypeID(v) == AXValueGetTypeID() {
                    var live = CFRange(location: 0, length: 0)
                    if AXValueGetValue(v as! AXValue, .cfRange, &live),
                       live.location == targetRange.location && live.length == targetRange.length {
                        return .confirmed
                    }
                }
                return nil
            }
        ) {
            if !deliveryMode.isBackground {
                activateApp(app, windowId: windowId)
            }
            if node.frame.width > 0 && node.frame.height > 0 {
                HUDOverlayController.shared.moveVirtualCursor(cgPoint: CGPoint(x: node.frame.midX, y: node.frame.midY))
            }
            _ = AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard let axRange = AXValueCreate(.cfRange, &targetRange) else {
                throw ServiceError(.actionFailed, "Failed to construct CFRange AXValue.")
            }
            let err = AXUIElementSetAttributeValue(node.element, kAXSelectedTextRangeAttribute as CFString, axRange)
            if err != .success {
                throw ServiceError(.actionFailed, "Failed to set selected text range on element [\(node.index)] (AXError=\(err.rawValue)).")
            }
            return "ax_element"
        }
    }

    // MARK: - Perform Secondary Action (Pure AX Semantic — 0 Focus Steal)

    func performSecondaryAction(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        elementIndex: Int?,
        elementToken: String? = nil,
        action: String,
        deliveryMode: DeliveryMode = .background,
        confirmDangerous: Bool = false,
        headless: Bool = false
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()
        let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
        try PolicyEngine.shared.checkDangerousAction(
            appName: app.displayName,
            bundleId: app.bundleId,
            elementLabel: node.label,
            elementRole: node.role,
            confirmDangerous: confirmDangerous,
            headless: headless
        )
        let bgTarget = try resolveBackgroundTarget(app: app, element: node.element, windowId: windowId)

        var namesRef: CFArray?
        let available = (AXUIElementCopyActionNames(node.element, &namesRef) == .success)
            ? ((namesRef as? [String]) ?? [])
            : node.actions

        guard let targetAction = resolveActionName(query: action, available: available) else {
            throw ServiceError(
                .actionFailed,
                "Action '\(action)' is not exposed by element [\(node.index)]. Available actions: [\(available.joined(separator: ", "))]."
            )
        }

        return try runGuardedAction(app: app, bgTarget: bgTarget, element: node.element, mode: deliveryMode) {
            if !deliveryMode.isBackground {
                activateApp(app, windowId: windowId)
            }
            let err = AXUIElementPerformAction(node.element, targetAction as CFString)
            if err != .success {
                throw ServiceError(.actionFailed, "AX action '\(targetAction)' failed on element [\(node.index)] (AXError=\(err.rawValue)).")
            }
            return "ax_element"
        }
    }

    private func resolveActionName(query: String, available: [String]) -> String? {
        if available.contains(query) { return query }
        let normalizedQuery = query.lowercased().replacingOccurrences(of: " ", with: "")
        for candidate in available {
            let norm = candidate.lowercased()
            let stripped = norm.hasPrefix("ax") ? String(norm.dropFirst(2)) : norm
            if norm == normalizedQuery || stripped == normalizedQuery {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Paste (AX SelectedText Clipboard-Free Fast Path + Clipboard-Preserving postToPid Cmd+V)

    func paste(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        text: String,
        format: String = "text",
        restoreClipboard: Bool = true,
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        let fmt = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard fmt == "text" || fmt == "md" || fmt == "html" else {
            throw ServiceError(.invalidParams, "paste format must be 'text', 'md', or 'html'.")
        }

        let bgTarget = try resolveBackgroundTarget(app: app, windowId: windowId)
        let background = deliveryMode.isBackground

        return try runGuardedAction(app: app, bgTarget: bgTarget, mode: deliveryMode) {
            if background && fmt == "text" {
                let axApp = AXUIElementCreateApplication(app.pid)
                var focusedRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                   let focused = focusedRef,
                   CFGetTypeID(focused) == AXUIElementGetTypeID() {
                    let el = focused as! AXUIElement
                    var settable = DarwinBoolean(false)
                    if AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success,
                       settable.boolValue,
                       AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success {
                        return "ax_element"
                    }
                }
            }

            if background {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
            } else {
                activateApp(app, windowId: windowId)
            }

            var savedItems: [[(NSPasteboard.PasteboardType, Data)]] = []
            let writeBlock = {
                let pb = NSPasteboard.general
                if restoreClipboard, let items = pb.pasteboardItems {
                    for item in items {
                        var pairs: [(NSPasteboard.PasteboardType, Data)] = []
                        for type in item.types {
                            if let data = item.data(forType: type) {
                                pairs.append((type, data))
                            }
                        }
                        if !pairs.isEmpty { savedItems.append(pairs) }
                    }
                }

                pb.clearContents()
                let newItem = NSPasteboardItem()
                switch fmt {
                case "text":
                    newItem.setString(text, forType: .string)
                case "html":
                    let wrapped = Self.wrapHTMLDocument(text)
                    if let htmlData = wrapped.data(using: .utf8) {
                        newItem.setData(htmlData, forType: .html)
                    }
                    newItem.setString(Self.stripHTMLTags(text), forType: .string)
                case "md":
                    let htmlBody = Self.markdownToHTML(text)
                    let wrapped = Self.wrapHTMLDocument(htmlBody)
                    if let htmlData = wrapped.data(using: .utf8) {
                        newItem.setData(htmlData, forType: .html)
                    }
                    newItem.setString(text, forType: .string)
                default:
                    newItem.setString(text, forType: .string)
                }
                pb.writeObjects([newItem])
            }

            if Thread.isMainThread {
                writeBlock()
            } else {
                DispatchQueue.main.sync(execute: writeBlock)
            }

            Thread.sleep(forTimeInterval: 0.04)
            try postKeyCombo(
                keyCode: CGKeyCode(kVK_ANSI_V),
                flags: .maskCommand,
                durationMs: nil,
                targetPid: background ? bgTarget.pid : nil
            )
            Thread.sleep(forTimeInterval: 0.16)

            if restoreClipboard {
                let restoreBlock = {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    if !savedItems.isEmpty {
                        let objs: [NSPasteboardItem] = savedItems.map { pairs in
                            let item = NSPasteboardItem()
                            for (t, d) in pairs {
                                item.setData(d, forType: t)
                            }
                            return item
                        }
                        pb.writeObjects(objs)
                    }
                }
                if Thread.isMainThread {
                    restoreBlock()
                } else {
                    DispatchQueue.main.sync(execute: restoreBlock)
                }
            }

            return background ? "background_event" : deliveryMode.rawValue
        }
    }

    // MARK: - Type Text (Unicode CGEvent via postToPid in background mode)

    func typeText(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        text: String,
        elementIndex: Int? = nil,
        elementToken: String? = nil,
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        var elementRef: AXUIElement?
        if elementIndex != nil || elementToken != nil {
            let node = try lookupElement(bundleId: app.bundleId, index: elementIndex, token: elementToken, windowId: windowId)
            elementRef = node.element
            _ = AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            _ = try click(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                x: nil,
                y: nil,
                useAXPress: false,
                deliveryMode: deliveryMode
            )
            Thread.sleep(forTimeInterval: 0.05)
        }

        let bgTarget = try resolveBackgroundTarget(app: app, element: elementRef, windowId: windowId)
        let background = deliveryMode.isBackground

        return try runGuardedAction(app: app, bgTarget: bgTarget, element: elementRef, mode: deliveryMode) {
            if background {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
            } else {
                activateApp(app, windowId: windowId)
            }

            let targetPid: pid_t? = background ? bgTarget.pid : nil
            let source = makeEventSource()
            for scalar in text {
                try SafetyMonitor.shared.checkNotStopped()
                if scalar == "\n" || scalar == "\r" {
                    try postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [], durationMs: nil, targetPid: targetPid)
                    Thread.sleep(forTimeInterval: 0.015)
                    continue
                }
                if scalar == "\t" {
                    try postKeyCombo(keyCode: CGKeyCode(kVK_Tab), flags: [], durationMs: nil, targetPid: targetPid)
                    Thread.sleep(forTimeInterval: 0.015)
                    continue
                }

                let utf16 = Array(String(scalar).utf16)
                if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                    down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                    up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                    down.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
                    up.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
                    if let pid = targetPid {
                        down.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
                        up.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
                        down.postToPid(pid)
                        up.postToPid(pid)
                    } else {
                        down.post(tap: .cghidEventTap)
                        up.post(tap: .cghidEventTap)
                    }
                }
                Thread.sleep(forTimeInterval: 0.008)
            }

            return background ? "background_event" : deliveryMode.rawValue
        }
    }

    // MARK: - Press Key (xdotool + macOS syntax, postToPid in background mode)

    func pressKey(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        key: String,
        durationMs: Double? = nil,
        deliveryMode: DeliveryMode = .background
    ) throws -> ActionOutcome {
        try requireAccessibility()
        try SafetyMonitor.shared.checkNotStopped()

        let parts = key.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else {
            throw ServiceError(.invalidParams, "pressKey requires a non-empty key string.")
        }

        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            flags.formUnion(try parseSingleModifier(mod))
        }

        let mainKey = parts.last!
        guard let (code, needsShift) = lookupKeyCode(mainKey) else {
            if mainKey.count == 1 && flags.isEmpty {
                return try typeText(app: app, windowId: windowId, text: mainKey, deliveryMode: deliveryMode)
            }
            throw ServiceError(.invalidParams, "Unknown key name '\(mainKey)' in '\(key)'.")
        }
        if needsShift { flags.insert(.maskShift) }

        let bgTarget = try resolveBackgroundTarget(app: app, windowId: windowId)
        let background = deliveryMode.isBackground
        let finalFlags = flags

        return try runGuardedAction(app: app, bgTarget: bgTarget, mode: deliveryMode) {
            if background {
                SyntheticAppFocusEnforcer.shared.ensureSyntheticallyActive(
                    pid: bgTarget.pid,
                    windowID: bgTarget.windowID,
                    axWindow: bgTarget.axWindow
                )
            } else {
                activateApp(app, windowId: windowId)
            }
            try postKeyCombo(
                keyCode: code,
                flags: finalFlags,
                durationMs: durationMs,
                targetPid: background ? bgTarget.pid : nil
            )
            return background ? "background_event" : deliveryMode.rawValue
        }
    }

    // MARK: - Background & Foreground Mouse/Key Primitives

    private func requireAccessibility() throws {
        guard Permissions.hasAccessibility(prompt: false) else {
            throw ServiceError(.accessibilityDenied, "macOS Accessibility permission is required for UI input. Enable Open Computer Use in System Settings -> Privacy & Security -> Accessibility.")
        }
    }

    private func lookupElement(
        bundleId: String,
        index: Int?,
        token: String? = nil,
        windowId: CGWindowID? = nil
    ) throws -> IndexedAXElement {
        if let tok = token?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty {
            return try AXTreeEngine.shared.cachedElement(bundleId: bundleId, token: tok, windowId: windowId)
        }
        guard let idx = index else {
            throw ServiceError(.invalidParams, "Action requires elementIndex or elementToken.")
        }
        guard let node = AXTreeEngine.shared.cachedElement(bundleId: bundleId, index: idx, windowId: windowId) else {
            let scope = windowId.map { " (window #\($0))" } ?? ""
            throw ServiceError(.staleElement, "Unknown elementIndex \(idx) for '\(bundleId)'\(scope). Call getAXState() first to obtain fresh element indices.")
        }
        return node
    }

    private func resolvePoint(
        app: ResolvedApp,
        x: Double,
        y: Double,
        coordinateSpace: String,
        windowId: CGWindowID? = nil,
        frameOverride: CGRect? = nil
    ) -> CGPoint {
        if coordinateSpace == "screen" {
            return CGPoint(x: x, y: y)
        }
        if let wf = frameOverride ?? AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId, windowId: windowId) {
            return CGPoint(x: wf.origin.x + x, y: wf.origin.y + y)
        }
        return CGPoint(x: x, y: y)
    }

    private func makeEventSource() -> CGEventSource? {
        CGEventSource(stateID: .hidSystemState)
    }

    private func stampBackgroundMetadata(_ ev: CGEvent, target: BackgroundTarget, includeWindowNumberField: Bool = false) {
        ev.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
        ev.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target.pid))
        if let wid = target.windowID {
            ev.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(wid))
            ev.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(wid))
            if includeWindowNumberField, let f51 = Self.fieldNSEventWindowNumber {
                ev.setIntegerValueField(f51, value: Int64(wid))
            }
        }
    }

    private func postBackgroundMouseEvent(
        target: BackgroundTarget,
        type: CGEventType,
        screenPoint: CGPoint,
        button: CGMouseButton,
        clickState: Int64,
        eventNumber: Int,
        flags: CGEventFlags = []
    ) {
        // Construct window-targeted mouse event via NSEvent when windowNumber is available so AppKit
        // routes the click to the exact background window coordinates WITHOUT touching the hardware cursor.
        // IMPORTANT: Do NOT overwrite cgEv.location with screenPoint — AppKit decodes window-local
        // locationInWindow directly from NSEvent.mouseEvent's encoded cgEvent coordinates!
        var event: CGEvent?
        var usedNSEvent = false
        if let wid = target.windowID,
           let nsType = nsEventType(for: type),
           let wf = target.windowFrame {
            // Cross-process NSEvent.mouseEvent Y-coordinate formula (verified empirically on macOS):
            // Because `wid` belongs to another process (`[NSApp windowWithWindowNumber:wid] == nil`),
            // AppKit encodes `cgEv.y = primaryH - passedY`. When the target process decodes the event,
            // it computes `locInWin.y = wf.height - cgEv.y`. Solving `wf.height - (primaryH - passedY)
            // == wf.height - localTopDownY` yields `passedY = primaryH - localTopDownY` (0.000px error!).
            let primaryH = CGDisplayBounds(CGMainDisplayID()).height
            let localX = screenPoint.x - wf.origin.x
            let localTopDownY = screenPoint.y - wf.origin.y
            let crossProcessY = primaryH - localTopDownY
            let nsFlags = nsModifierFlags(for: flags)
            let pressure: Float = (type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .leftMouseDragged) ? 1.0 : 0.0
            if let nsEv = NSEvent.mouseEvent(
                with: nsType,
                location: NSPoint(x: localX, y: crossProcessY),
                modifierFlags: nsFlags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: Int(wid),
                context: nil,
                eventNumber: eventNumber,
                clickCount: Int(clickState),
                pressure: pressure
            ), let cgEv = nsEv.cgEvent {
                event = cgEv
                usedNSEvent = true
            }
        }

        if event == nil {
            let source = makeEventSource()
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: screenPoint, mouseButton: button)
        }

        guard let ev = event else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.setIntegerValueField(.mouseEventNumber, value: Int64(eventNumber))
        if !flags.isEmpty {
            ev.flags = flags
        }
        stampBackgroundMetadata(ev, target: target, includeWindowNumberField: !usedNSEvent)
        ev.postToPid(target.pid)
    }

    private func postBackgroundScrollEvent(
        target: BackgroundTarget,
        screenPoint: CGPoint,
        dyPx: Int64,
        dxPx: Int64,
        phase: Int64,
        eventNumber: Int
    ) {
        var event: CGEvent?
        var usedNSEvent = false

        // Construct base CGEvent via NSEvent.mouseEvent so macOS embeds valid window-local coordinates
        // into the CGS event buffer (raw CGEvent(scrollWheelEvent2Source:) drops coordinates to (-1, height+1)
        // across postToPid, breaking scroll hit-testing on background AppKit/Qt/Electron windows).
        if let wid = target.windowID, let wf = target.windowFrame {
            let primaryH = CGDisplayBounds(CGMainDisplayID()).height
            let localX = screenPoint.x - wf.origin.x
            let localTopDownY = screenPoint.y - wf.origin.y
            let crossProcessY = primaryH - localTopDownY
            if let nsEv = NSEvent.mouseEvent(
                with: .mouseMoved,
                location: NSPoint(x: localX, y: crossProcessY),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: Int(wid),
                context: nil,
                eventNumber: eventNumber,
                clickCount: 0,
                pressure: 0
            ), let cgEv = nsEv.cgEvent {
                cgEv.type = .scrollWheel
                cgEv.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cgEv.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: dyPx)
                cgEv.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: dxPx)
                cgEv.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dyPx) / 10.0)
                cgEv.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dxPx) / 10.0)
                let lineY: Int64 = dyPx == 0 ? 0 : (dyPx > 0 ? max(1, dyPx / 10) : min(-1, dyPx / 10))
                let lineX: Int64 = dxPx == 0 ? 0 : (dxPx > 0 ? max(1, dxPx / 10) : min(-1, dxPx / 10))
                cgEv.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: lineY)
                cgEv.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lineX)
                cgEv.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                event = cgEv
                usedNSEvent = true
            }
        }

        if event == nil {
            let source = makeEventSource()
            if let raw = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(clamping: dyPx),
                wheel2: Int32(clamping: dxPx),
                wheel3: 0
            ) {
                raw.location = screenPoint
                raw.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                event = raw
            }
        }

        guard let ev = event else { return }
        stampBackgroundMetadata(ev, target: target, includeWindowNumberField: !usedNSEvent)
        ev.postToPid(target.pid)
    }

    /// Returns true if the target window exposes a sparse/opaque AX tree (<= 10 nodes,
    /// e.g. Qt 6 / WeChat / ANGLE / SDL / Games) where Cocoa mouse/wheel handlers often read
    /// `[NSEvent mouseLocation]` instead of `[NSEvent locationInWindow]`.
    private func isSparseAXWindow(app: ResolvedApp, bgTarget: BackgroundTarget) -> Bool {
        let cached = AXTreeEngine.shared.cachedElements(bundleId: app.bundleId, windowId: bgTarget.windowID)
        if cached.count > 10 { return false }
        if !cached.isEmpty { return true }
        return AXTreeEngine.shared.quickFingerprintAndBusy(pid: bgTarget.pid, windowId: bgTarget.windowID).nodeCount <= 10
    }

    /// Zero-focus-steal micro cursor-coordinate assist for background `postToPid` events on
    /// sparse-AX / Qt / ANGLE frameworks. Never activates the target app, never raises its window,
    /// and never posts to `.cghidEventTap`.
    private func withBackgroundCursorAssist(
        enabled: Bool,
        targetPoint: CGPoint,
        settleMs: Double = 12,
        body: () throws -> Void
    ) rethrows {
        guard enabled, let saved = CGEvent(source: nil)?.location else {
            try body()
            return
        }
        if hypot(saved.x - targetPoint.x, saved.y - targetPoint.y) <= 8 {
            try body()
            return
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        CGWarpMouseCursorPosition(targetPoint)
        defer {
            if settleMs > 0 {
                Thread.sleep(forTimeInterval: settleMs / 1000.0)
            }
            CGWarpMouseCursorPosition(saved)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        try body()
    }

    private func performBackgroundMouseClick(
        target: BackgroundTarget,
        screenPoint: CGPoint,
        button: CGMouseButton,
        clickCount: Int,
        modifiers: CGEventFlags,
        durationMs: Double?,
        cursorAssist: Bool = false
    ) throws {
        let downType: CGEventType
        let upType: CGEventType
        switch button {
        case .left: downType = .leftMouseDown; upType = .leftMouseUp
        case .right: downType = .rightMouseDown; upType = .rightMouseUp
        default: downType = .otherMouseDown; upType = .otherMouseUp
        }

        let evNum = takeEventNumber()
        HUDOverlayController.shared.prepareClickGlide(cgPoint: screenPoint)
        HUDOverlayController.shared.triggerClickPulse(cgPoint: screenPoint)

        try withBackgroundCursorAssist(enabled: cursorAssist, targetPoint: screenPoint, settleMs: 12) {
            postBackgroundMouseEvent(target: target, type: .mouseMoved, screenPoint: screenPoint, button: button, clickState: 0, eventNumber: evNum, flags: modifiers)
            Thread.sleep(forTimeInterval: cursorAssist ? 0.005 : 0.015)

            let count = max(1, min(3, clickCount))
            for i in 1...count {
                try SafetyMonitor.shared.checkNotStopped()
                postBackgroundMouseEvent(target: target, type: downType, screenPoint: screenPoint, button: button, clickState: Int64(i), eventNumber: evNum, flags: modifiers)
                if let hold = durationMs, hold > 0 {
                    Thread.sleep(forTimeInterval: min(10.0, hold / 1000.0))
                } else {
                    Thread.sleep(forTimeInterval: cursorAssist ? 0.015 : 0.025)
                }
                postBackgroundMouseEvent(target: target, type: upType, screenPoint: screenPoint, button: button, clickState: Int64(i), eventNumber: evNum, flags: modifiers)
                if i < count {
                    Thread.sleep(forTimeInterval: 0.04)
                }
            }
        }
    }

    private func postForegroundMouseEvent(
        type: CGEventType,
        point: CGPoint,
        button: CGMouseButton,
        clickState: Int64,
        flags: CGEventFlags = []
    ) {
        let source = makeEventSource()
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
        if !flags.isEmpty {
            ev.flags = flags
        }
        ev.post(tap: .cghidEventTap)
    }

    private func performForegroundMouseClick(
        at point: CGPoint,
        button: CGMouseButton,
        clickCount: Int,
        modifiers: CGEventFlags,
        durationMs: Double?
    ) throws {
        let downType: CGEventType
        let upType: CGEventType
        switch button {
        case .left: downType = .leftMouseDown; upType = .leftMouseUp
        case .right: downType = .rightMouseDown; upType = .rightMouseUp
        default: downType = .otherMouseDown; upType = .otherMouseUp
        }

        HUDOverlayController.shared.prepareClickGlide(cgPoint: point)
        postForegroundMouseEvent(type: .mouseMoved, point: point, button: button, clickState: 0, flags: modifiers)
        Thread.sleep(forTimeInterval: 0.02)
        HUDOverlayController.shared.triggerClickPulse(cgPoint: point)

        let count = max(1, min(3, clickCount))
        for i in 1...count {
            try SafetyMonitor.shared.checkNotStopped()
            postForegroundMouseEvent(type: downType, point: point, button: button, clickState: Int64(i), flags: modifiers)
            if let hold = durationMs, hold > 0 {
                Thread.sleep(forTimeInterval: min(10.0, hold / 1000.0))
            } else {
                Thread.sleep(forTimeInterval: 0.025)
            }
            postForegroundMouseEvent(type: upType, point: point, button: button, clickState: Int64(i), flags: modifiers)
            if i < count {
                Thread.sleep(forTimeInterval: 0.04)
            }
        }
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags, durationMs: Double?, targetPid: pid_t?) throws {
        let source = makeEventSource()
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw ServiceError(.actionFailed, "Failed to construct CGEvent for keyCode \(keyCode).")
        }
        if !flags.isEmpty {
            down.flags = flags
            up.flags = flags
        }
        down.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
        up.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)

        if let pid = targetPid {
            down.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
            up.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
            down.postToPid(pid)
            if let hold = durationMs, hold > 0 {
                Thread.sleep(forTimeInterval: min(10.0, hold / 1000.0))
            } else {
                Thread.sleep(forTimeInterval: 0.02)
            }
            up.postToPid(pid)
        } else {
            down.post(tap: .cghidEventTap)
            if let hold = durationMs, hold > 0 {
                Thread.sleep(forTimeInterval: min(10.0, hold / 1000.0))
            } else {
                Thread.sleep(forTimeInterval: 0.02)
            }
            up.post(tap: .cghidEventTap)
        }
    }

    private func nsEventType(for cgType: CGEventType) -> NSEvent.EventType? {
        switch cgType {
        case .leftMouseDown: return .leftMouseDown
        case .leftMouseUp: return .leftMouseUp
        case .leftMouseDragged: return .leftMouseDragged
        case .rightMouseDown: return .rightMouseDown
        case .rightMouseUp: return .rightMouseUp
        case .otherMouseDown: return .otherMouseDown
        case .otherMouseUp: return .otherMouseUp
        case .mouseMoved: return .mouseMoved
        default: return nil
        }
    }

    private func nsModifierFlags(for cgFlags: CGEventFlags) -> NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if cgFlags.contains(.maskCommand) { f.insert(.command) }
        if cgFlags.contains(.maskControl) { f.insert(.control) }
        if cgFlags.contains(.maskAlternate) { f.insert(.option) }
        if cgFlags.contains(.maskShift) { f.insert(.shift) }
        return f
    }

    private func parseMouseButton(_ s: String) throws -> CGMouseButton {
        switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "left", "l", "0": return .left
        case "right", "r", "1": return .right
        case "middle", "m", "2": return .center
        default:
            throw ServiceError(.invalidParams, "Invalid mouseButton '\(s)'. Expected left, right, or middle.")
        }
    }

    private func parseModifierFlags(_ raw: String?) throws -> CGEventFlags {
        guard let raw = raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var flags: CGEventFlags = []
        for token in raw.split(separator: "+") {
            flags.formUnion(try parseSingleModifier(String(token).trimmingCharacters(in: .whitespaces)))
        }
        return flags
    }

    private func parseSingleModifier(_ token: String) throws -> CGEventFlags {
        switch token.lowercased() {
        case "cmd", "command", "super", "super_l", "super_r", "meta", "meta_l", "meta_r":
            return .maskCommand
        case "ctrl", "control", "control_l", "control_r":
            return .maskControl
        case "alt", "option", "opt", "alt_l", "alt_r":
            return .maskAlternate
        case "shift", "shift_l", "shift_r":
            return .maskShift
        case "fn":
            return .maskSecondaryFn
        default:
            throw ServiceError(.invalidParams, "Unknown modifier key '\(token)'.")
        }
    }

    private func lookupKeyCode(_ name: String) -> (CGKeyCode, Bool)? {
        if name.count == 1, let ch = name.first {
            if ch.isUppercase, let (code, _) = Self.charKeyMap[ch.lowercased().first!] {
                return (code, true)
            }
            if let mapped = Self.charKeyMap[ch] {
                return mapped
            }
        }
        return Self.namedKeyMap[name.lowercased()]
    }

    private static let charKeyMap: [Character: (CGKeyCode, Bool)] = [
        "a": (CGKeyCode(kVK_ANSI_A), false), "b": (CGKeyCode(kVK_ANSI_B), false),
        "c": (CGKeyCode(kVK_ANSI_C), false), "d": (CGKeyCode(kVK_ANSI_D), false),
        "e": (CGKeyCode(kVK_ANSI_E), false), "f": (CGKeyCode(kVK_ANSI_F), false),
        "g": (CGKeyCode(kVK_ANSI_G), false), "h": (CGKeyCode(kVK_ANSI_H), false),
        "i": (CGKeyCode(kVK_ANSI_I), false), "j": (CGKeyCode(kVK_ANSI_J), false),
        "k": (CGKeyCode(kVK_ANSI_K), false), "l": (CGKeyCode(kVK_ANSI_L), false),
        "m": (CGKeyCode(kVK_ANSI_M), false), "n": (CGKeyCode(kVK_ANSI_N), false),
        "o": (CGKeyCode(kVK_ANSI_O), false), "p": (CGKeyCode(kVK_ANSI_P), false),
        "q": (CGKeyCode(kVK_ANSI_Q), false), "r": (CGKeyCode(kVK_ANSI_R), false),
        "s": (CGKeyCode(kVK_ANSI_S), false), "t": (CGKeyCode(kVK_ANSI_T), false),
        "u": (CGKeyCode(kVK_ANSI_U), false), "v": (CGKeyCode(kVK_ANSI_V), false),
        "w": (CGKeyCode(kVK_ANSI_W), false), "x": (CGKeyCode(kVK_ANSI_X), false),
        "y": (CGKeyCode(kVK_ANSI_Y), false), "z": (CGKeyCode(kVK_ANSI_Z), false),
        "0": (CGKeyCode(kVK_ANSI_0), false), "1": (CGKeyCode(kVK_ANSI_1), false),
        "2": (CGKeyCode(kVK_ANSI_2), false), "3": (CGKeyCode(kVK_ANSI_3), false),
        "4": (CGKeyCode(kVK_ANSI_4), false), "5": (CGKeyCode(kVK_ANSI_5), false),
        "6": (CGKeyCode(kVK_ANSI_6), false), "7": (CGKeyCode(kVK_ANSI_7), false),
        "8": (CGKeyCode(kVK_ANSI_8), false), "9": (CGKeyCode(kVK_ANSI_9), false),
        " ": (CGKeyCode(kVK_Space), false),
        "-": (CGKeyCode(kVK_ANSI_Minus), false), "_": (CGKeyCode(kVK_ANSI_Minus), true),
        "=": (CGKeyCode(kVK_ANSI_Equal), false), "+": (CGKeyCode(kVK_ANSI_Equal), true),
        "[": (CGKeyCode(kVK_ANSI_LeftBracket), false), "{": (CGKeyCode(kVK_ANSI_LeftBracket), true),
        "]": (CGKeyCode(kVK_ANSI_RightBracket), false), "}": (CGKeyCode(kVK_ANSI_RightBracket), true),
        "\\": (CGKeyCode(kVK_ANSI_Backslash), false), "|": (CGKeyCode(kVK_ANSI_Backslash), true),
        ";": (CGKeyCode(kVK_ANSI_Semicolon), false), ":": (CGKeyCode(kVK_ANSI_Semicolon), true),
        "'": (CGKeyCode(kVK_ANSI_Quote), false), "\"": (CGKeyCode(kVK_ANSI_Quote), true),
        ",": (CGKeyCode(kVK_ANSI_Comma), false), "<": (CGKeyCode(kVK_ANSI_Comma), true),
        ".": (CGKeyCode(kVK_ANSI_Period), false), ">": (CGKeyCode(kVK_ANSI_Period), true),
        "/": (CGKeyCode(kVK_ANSI_Slash), false), "?": (CGKeyCode(kVK_ANSI_Slash), true),
        "`": (CGKeyCode(kVK_ANSI_Grave), false), "~": (CGKeyCode(kVK_ANSI_Grave), true),
        "!": (CGKeyCode(kVK_ANSI_1), true), "@": (CGKeyCode(kVK_ANSI_2), true),
        "#": (CGKeyCode(kVK_ANSI_3), true), "$": (CGKeyCode(kVK_ANSI_4), true),
        "%": (CGKeyCode(kVK_ANSI_5), true), "^": (CGKeyCode(kVK_ANSI_6), true),
        "&": (CGKeyCode(kVK_ANSI_7), true), "*": (CGKeyCode(kVK_ANSI_8), true),
        "(": (CGKeyCode(kVK_ANSI_9), true), ")": (CGKeyCode(kVK_ANSI_0), true),
    ]

    private static let namedKeyMap: [String: (CGKeyCode, Bool)] = [
        "return": (CGKeyCode(kVK_Return), false),
        "enter": (CGKeyCode(kVK_Return), false),
        "tab": (CGKeyCode(kVK_Tab), false),
        "space": (CGKeyCode(kVK_Space), false),
        "backspace": (CGKeyCode(kVK_Delete), false),
        "delete": (CGKeyCode(kVK_ForwardDelete), false),
        "forwarddelete": (CGKeyCode(kVK_ForwardDelete), false),
        "escape": (CGKeyCode(kVK_Escape), false),
        "esc": (CGKeyCode(kVK_Escape), false),
        "up": (CGKeyCode(kVK_UpArrow), false),
        "down": (CGKeyCode(kVK_DownArrow), false),
        "left": (CGKeyCode(kVK_LeftArrow), false),
        "right": (CGKeyCode(kVK_RightArrow), false),
        "home": (CGKeyCode(kVK_Home), false),
        "end": (CGKeyCode(kVK_End), false),
        "page_up": (CGKeyCode(kVK_PageUp), false),
        "pageup": (CGKeyCode(kVK_PageUp), false),
        "page_down": (CGKeyCode(kVK_PageDown), false),
        "pagedown": (CGKeyCode(kVK_PageDown), false),
        "f1": (CGKeyCode(kVK_F1), false), "f2": (CGKeyCode(kVK_F2), false),
        "f3": (CGKeyCode(kVK_F3), false), "f4": (CGKeyCode(kVK_F4), false),
        "f5": (CGKeyCode(kVK_F5), false), "f6": (CGKeyCode(kVK_F6), false),
        "f7": (CGKeyCode(kVK_F7), false), "f8": (CGKeyCode(kVK_F8), false),
        "f9": (CGKeyCode(kVK_F9), false), "f10": (CGKeyCode(kVK_F10), false),
        "f11": (CGKeyCode(kVK_F11), false), "f12": (CGKeyCode(kVK_F12), false),
        "kp_0": (CGKeyCode(kVK_ANSI_Keypad0), false), "kp_1": (CGKeyCode(kVK_ANSI_Keypad1), false),
        "kp_2": (CGKeyCode(kVK_ANSI_Keypad2), false), "kp_3": (CGKeyCode(kVK_ANSI_Keypad3), false),
        "kp_4": (CGKeyCode(kVK_ANSI_Keypad4), false), "kp_5": (CGKeyCode(kVK_ANSI_Keypad5), false),
        "kp_6": (CGKeyCode(kVK_ANSI_Keypad6), false), "kp_7": (CGKeyCode(kVK_ANSI_Keypad7), false),
        "kp_8": (CGKeyCode(kVK_ANSI_Keypad8), false), "kp_9": (CGKeyCode(kVK_ANSI_Keypad9), false),
        "kp_enter": (CGKeyCode(kVK_ANSI_KeypadEnter), false),
        "kp_add": (CGKeyCode(kVK_ANSI_KeypadPlus), false),
        "kp_subtract": (CGKeyCode(kVK_ANSI_KeypadMinus), false),
        "kp_multiply": (CGKeyCode(kVK_ANSI_KeypadMultiply), false),
        "kp_divide": (CGKeyCode(kVK_ANSI_KeypadDivide), false),
        "kp_decimal": (CGKeyCode(kVK_ANSI_KeypadDecimal), false),
        "minus": (CGKeyCode(kVK_ANSI_Minus), false),
        "plus": (CGKeyCode(kVK_ANSI_Equal), true),
        "equal": (CGKeyCode(kVK_ANSI_Equal), false),
        "slash": (CGKeyCode(kVK_ANSI_Slash), false),
        "period": (CGKeyCode(kVK_ANSI_Period), false),
        "comma": (CGKeyCode(kVK_ANSI_Comma), false),
        "semicolon": (CGKeyCode(kVK_ANSI_Semicolon), false),
        "grave": (CGKeyCode(kVK_ANSI_Grave), false),
    ]

    // MARK: - Lightweight Markdown -> HTML Helpers for Rich Paste

    private static func wrapHTMLDocument(_ body: String) -> String {
        if body.lowercased().contains("<html") { return body }
        return "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body>\(body)</body></html>"
    }

    private static func stripHTMLTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    private static func markdownToHTML(_ md: String) -> String {
        let lines = md.components(separatedBy: .newlines)
        var out: [String] = []
        var inUL = false
        var inOL = false

        func closeLists() {
            if inUL { out.append("</ul>"); inUL = false }
            if inOL { out.append("</ol>"); inOL = false }
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                closeLists()
                continue
            }
            if trimmed.hasPrefix("### ") {
                closeLists()
                out.append("<h3>\(inlineMarkdown(String(trimmed.dropFirst(4))))</h3>")
            } else if trimmed.hasPrefix("## ") {
                closeLists()
                out.append("<h2>\(inlineMarkdown(String(trimmed.dropFirst(3))))</h2>")
            } else if trimmed.hasPrefix("# ") {
                closeLists()
                out.append("<h1>\(inlineMarkdown(String(trimmed.dropFirst(2))))</h1>")
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if inOL { out.append("</ol>"); inOL = false }
                if !inUL { out.append("<ul>"); inUL = true }
                out.append("<li>\(inlineMarkdown(String(trimmed.dropFirst(2))))</li>")
            } else if let range = trimmed.range(of: "^[0-9]+\\.\\s+", options: .regularExpression) {
                if inUL { out.append("</ul>"); inUL = false }
                if !inOL { out.append("<ol>"); inOL = true }
                out.append("<li>\(inlineMarkdown(String(trimmed[range.upperBound...])))</li>")
            } else if trimmed.hasPrefix("> ") {
                closeLists()
                out.append("<blockquote>\(inlineMarkdown(String(trimmed.dropFirst(2))))</blockquote>")
            } else {
                closeLists()
                out.append("<p>\(inlineMarkdown(trimmed))</p>")
            }
        }
        closeLists()
        return out.joined(separator: "\n")
    }

    private static func inlineMarkdown(_ text: String) -> String {
        var s = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        s = s.replacingOccurrences(of: "\\*\\*(.+?)\\*\\*", with: "<strong>$1</strong>", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\*(.+?)\\*", with: "<em>$1</em>", options: .regularExpression)
        s = s.replacingOccurrences(of: "`([^`]+)`", with: "<code>$1</code>", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\[([^\\]]+)\\]\\(([^\\)]+)\\)", with: "<a href=\"$2\">$1</a>", options: .regularExpression)
        return s
    }
}
