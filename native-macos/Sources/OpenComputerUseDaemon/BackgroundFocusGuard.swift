import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt

// MARK: - Window ID Resolution (_AXUIElementGetWindow with CGWindowList fallback)

private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

enum AXWindowLookup {
    private static let axGetWindow: AXUIElementGetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axGetWindow else { return nil }
        var wid: CGWindowID = 0
        if fn(element, &wid) == .success && wid != 0 {
            return wid
        }
        return nil
    }

    static func pid(for element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success && pid > 0 {
            return pid
        }
        return nil
    }

    static func fallbackWindowID(pid: pid_t, frame: CGRect?) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var bestWid: CGWindowID?
        var bestScore = Double.greatestFiniteMagnitude

        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let num = info[kCGWindowNumber as String] as? UInt32,
                  let b = info[kCGWindowBounds as String] as? [String: Any] else {
                continue
            }
            let x = (b["X"] as? Double) ?? 0
            let y = (b["Y"] as? Double) ?? 0
            let w = (b["Width"] as? Double) ?? 0
            let h = (b["Height"] as? Double) ?? 0
            // Skip tiny helpers and system menu bar strips (e.g. 1512x33 @ 0,0)
            if w < 40 || h < 45 { continue }

            if let target = frame {
                let dist = abs(x - target.origin.x) + abs(y - target.origin.y) + abs(w - target.width) + abs(h - target.height)
                if dist < bestScore {
                    bestScore = dist
                    bestWid = num
                }
            } else {
                return num
            }
        }
        return bestWid
    }
}

// MARK: - Reliable Focus Restoration Helper (macOS 14+/27 Accessory-Daemon Safe)

enum FocusActivator {
    /// Reliably activates `app` from an `.accessory` background daemon using the official
    /// Accessibility `kAXFrontmostAttribute` alongside `NSRunningApplication.activate(options:)`,
    /// avoiding cooperative-activation drops on macOS 14+.
    static func bringToFront(_ app: NSRunningApplication, targetWindow: AXUIElement? = nil, waitUpTo: TimeInterval = 0) {
        guard !app.isTerminated else { return }
        let targetPid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(targetPid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        app.activate(options: [])
        if let win = targetWindow {
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        if waitUpTo > 0 {
            let deadline = Date().addingTimeInterval(waitUpTo)
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != targetPid && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }
}

// MARK: - Focus Restore Guard (Instant Notification-Driven Anti-Focus-Steal + Same-PID Window Guard)

final class FocusRestoreGuard {
    private let targetPid: pid_t
    private let targetWindowID: CGWindowID?
    private let previousFrontApp: NSRunningApplication?
    private let previousSameAppWindow: AXUIElement?
    private let previousSameAppWindowID: CGWindowID?
    private let enabled: Bool
    private var activationObserver: NSObjectProtocol?

    init(targetPid: pid_t, targetWindowID: CGWindowID? = nil, enabled: Bool) {
        self.targetPid = targetPid
        self.targetWindowID = targetWindowID
        self.enabled = enabled
        if enabled, let front = NSWorkspace.shared.frontmostApplication {
            if front.processIdentifier != targetPid {
                self.previousFrontApp = front
                self.previousSameAppWindow = nil
                self.previousSameAppWindowID = nil
                let prevApp = front
                self.activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification,
                    object: nil,
                    queue: .main
                ) { note in
                    guard !prevApp.isTerminated,
                          let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          activated.processIdentifier == targetPid else {
                        return
                    }
                    FocusActivator.bringToFront(prevApp)
                }
            } else {
                // User is currently working in the SAME app (e.g. Chrome Normal window while AI operates
                // Chrome Incognito window): snapshot the user's focused window so we can restore it if shifted.
                self.previousFrontApp = nil
                let axApp = AXUIElementCreateApplication(targetPid)
                var focusedRef: CFTypeRef?
                var userWin: AXUIElement? = nil
                if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
                   let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                    userWin = (ref as! AXUIElement)
                } else if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &focusedRef) == .success,
                          let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                    userWin = (ref as! AXUIElement)
                }
                let userWid = userWin.flatMap { AXWindowLookup.windowID(for: $0) }
                if let uw = userWin, let uwid = userWid, let twid = targetWindowID, twid != 0, uwid != twid {
                    self.previousSameAppWindow = uw
                    self.previousSameAppWindowID = uwid
                } else {
                    self.previousSameAppWindow = nil
                    self.previousSameAppWindowID = nil
                }
            }
        } else {
            self.previousFrontApp = nil
            self.previousSameAppWindow = nil
            self.previousSameAppWindowID = nil
        }
    }

    func restoreIfStolen() {
        let obs = activationObserver
        activationObserver = nil

        guard enabled else {
            if let obs = obs {
                NSWorkspace.shared.notificationCenter.removeObserver(obs)
            }
            return
        }

        // Case A: Restore different foreground app if targetPid stole OS focus
        if let prev = previousFrontApp, !prev.isTerminated {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPid {
                FocusActivator.bringToFront(prev)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [targetPid] in
                if let obs = obs {
                    NSWorkspace.shared.notificationCenter.removeObserver(obs)
                }
                if !prev.isTerminated && NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPid {
                    FocusActivator.bringToFront(prev)
                }
            }
            return
        }

        if let obs = obs {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }

        // Case B: Restore user's active window inside the SAME app if intra-app focus shifted
        if let userWin = previousSameAppWindow, let userWid = previousSameAppWindowID {
            let checkAndRestore = { [targetPid] in
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPid else { return }
                let axApp = AXUIElementCreateApplication(targetPid)
                var curRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &curRef) == .success,
                   let ref = curRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                    let curWid = AXWindowLookup.windowID(for: ref as! AXUIElement)
                    if curWid != userWid {
                        _ = AXUIElementSetAttributeValue(userWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                        _ = AXUIElementPerformAction(userWin, kAXRaiseAction as CFString)
                    }
                }
            }
            checkAndRestore()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                checkAndRestore()
            }
        }
    }

    deinit {
        if let obs = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }
}

// MARK: - Transient Foreground Guard (Flash-Raise Target, Act, & Reliably Restore User App + Cursor)

final class TransientForegroundGuard {
    private static let cacheLock = NSLock()
    private static var lastTransientTargetPid: pid_t = 0
    private static var lastTransientUserApp: NSRunningApplication?
    private static var lastTransientUserWindow: AXUIElement?
    private static var lastTransientMouseLocation: CGPoint?
    private static var lastTransientAt: Date = .distantPast

    private let targetPid: pid_t
    private let previousFrontApp: NSRunningApplication?
    private let previousFrontAppWindow: AXUIElement?
    private let previousSameAppWindow: AXUIElement?
    private let previousMouseLocation: CGPoint?
    private let enabled: Bool
    private var didRestore = false

    init(targetPid: pid_t, targetWindowID: CGWindowID? = nil, enabled: Bool) {
        self.targetPid = targetPid
        self.enabled = enabled
        guard enabled else {
            self.previousFrontApp = nil
            self.previousFrontAppWindow = nil
            self.previousSameAppWindow = nil
            self.previousMouseLocation = nil
            return
        }

        let currentMouse = CGEvent(source: nil)?.location
        if let front = NSWorkspace.shared.frontmostApplication {
            if front.processIdentifier != targetPid {
                let axPrev = AXUIElementCreateApplication(front.processIdentifier)
                var prevWinRef: CFTypeRef?
                var prevWin: AXUIElement? = nil
                if AXUIElementCopyAttributeValue(axPrev, kAXFocusedWindowAttribute as CFString, &prevWinRef) == .success,
                   let ref = prevWinRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                    prevWin = (ref as! AXUIElement)
                }
                self.previousFrontApp = front
                self.previousFrontAppWindow = prevWin
                self.previousSameAppWindow = nil
                self.previousMouseLocation = currentMouse

                Self.cacheLock.lock()
                Self.lastTransientTargetPid = targetPid
                Self.lastTransientUserApp = front
                Self.lastTransientUserWindow = prevWin
                Self.lastTransientMouseLocation = currentMouse
                Self.lastTransientAt = Date()
                Self.cacheLock.unlock()
            } else {
                // If back-to-back foreground_transient calls fired before macOS finished restoring
                // the user's app, preserve the original user app & cursor instead of leaving targetPid stuck!
                Self.cacheLock.lock()
                let recentSameTarget = (Self.lastTransientTargetPid == targetPid
                    && Date().timeIntervalSince(Self.lastTransientAt) < 2.5
                    && Self.lastTransientUserApp != nil
                    && !(Self.lastTransientUserApp!.isTerminated))
                let cachedApp = recentSameTarget ? Self.lastTransientUserApp : nil
                let cachedWin = recentSameTarget ? Self.lastTransientUserWindow : nil
                let cachedMouse = recentSameTarget ? Self.lastTransientMouseLocation : nil
                Self.cacheLock.unlock()

                if let prevApp = cachedApp {
                    self.previousFrontApp = prevApp
                    self.previousFrontAppWindow = cachedWin
                    self.previousSameAppWindow = nil
                    self.previousMouseLocation = cachedMouse ?? currentMouse
                } else {
                    self.previousFrontApp = nil
                    self.previousFrontAppWindow = nil
                    self.previousMouseLocation = currentMouse
                    let axApp = AXUIElementCreateApplication(targetPid)
                    var focusedRef: CFTypeRef?
                    var userWin: AXUIElement? = nil
                    if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
                       let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                        userWin = (ref as! AXUIElement)
                    }
                    let uwid = userWin.flatMap { AXWindowLookup.windowID(for: $0) }
                    if let uw = userWin, let twid = targetWindowID, twid != 0, uwid != twid {
                        self.previousSameAppWindow = uw
                    } else {
                        self.previousSameAppWindow = nil
                    }
                }
            }
        } else {
            self.previousFrontApp = nil
            self.previousFrontAppWindow = nil
            self.previousSameAppWindow = nil
            self.previousMouseLocation = currentMouse
        }
    }

    func restoreAfterAction(settleSec: TimeInterval = 0.025) {
        guard enabled, !didRestore else { return }
        didRestore = true

        if settleSec > 0 {
            Thread.sleep(forTimeInterval: settleSec)
        }
        if let pt = previousMouseLocation {
            CGWarpMouseCursorPosition(pt)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        if let prev = previousFrontApp, !prev.isTerminated {
            FocusActivator.bringToFront(prev, targetWindow: previousFrontAppWindow, waitUpTo: 0.16)
            Self.cacheLock.lock()
            Self.lastTransientAt = Date()
            Self.cacheLock.unlock()
        } else if let userWin = previousSameAppWindow {
            _ = AXUIElementSetAttributeValue(userWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(userWin, kAXRaiseAction as CFString)
        }
    }
}

// MARK: - Power Assertion Guard (Prevents Display Sleep During Active AI Control)

final class PowerAssertionGuard {
    static let shared = PowerAssertionGuard()

    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = 0
    private var isHeld = false

    private init() {}

    func setActive(_ active: Bool) {
        lock.lock()
        defer { lock.unlock() }

        if active {
            guard !isHeld else { return }
            var id: IOPMAssertionID = 0
            let res = IOPMAssertionCreateWithName(
                kIOPMAssertionTypeNoDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Open Computer Use active background automation" as CFString,
                &id
            )
            if res == kIOReturnSuccess {
                assertionID = id
                isHeld = true
            }
        } else {
            guard isHeld else { return }
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isHeld = false
        }
    }
}

// MARK: - Synthetic App Focus Enforcer (Makes Background App Believe It Is Active Without Stealing Real OS Focus)

final class SyntheticAppFocusEnforcer {
    static let shared = SyntheticAppFocusEnforcer()

    private let lock = NSLock()
    private var lastInjectedAtByPid: [pid_t: Date] = [:]

    private init() {}

    /// Sends a targeted AppKit applicationActivated event solely to `pid` via `postToPid`,
    /// convincing background AppKit/Electron apps to accept background clicks/keystrokes
    /// without changing macOS's actual frontmost application.
    func ensureSyntheticallyActive(pid: pid_t, windowID: CGWindowID?, axWindow: AXUIElement? = nil) {
        // If already truly frontmost, no synthetic activation needed
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            return
        }

        // Mark the target window as main within the background app (does NOT bring app to front)
        if let win = axWindow {
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
        }

        lock.lock()
        let last = lastInjectedAtByPid[pid]
        let now = Date()
        if let prev = last, now.timeIntervalSince(prev) < 0.8 {
            lock.unlock()
            return
        }
        lastInjectedAtByPid[pid] = now
        lock.unlock()

        let wid = Int(windowID ?? 0)
        // NSEvent.EventSubtype.applicationActivated (rawValue 1)
        if let nsEvent = NSEvent.otherEvent(
            with: .appKitDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: wid,
            context: nil,
            subtype: NSEvent.EventSubtype.applicationActivated.rawValue,
            data1: 0,
            data2: 0
        ), let cg = nsEvent.cgEvent {
            cg.setIntegerValueField(.eventSourceUserData, value: OpenCUAProtocol.syntheticEventMagic)
            cg.postToPid(pid)
        }
        Thread.sleep(forTimeInterval: 0.015)
    }

    func reset(pid: pid_t? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let p = pid {
            lastInjectedAtByPid.removeValue(forKey: p)
        } else {
            lastInjectedAtByPid.removeAll()
        }
    }
}
