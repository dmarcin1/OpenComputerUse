import Carbon
import CoreGraphics
import Foundation

final class SafetyMonitor {
    static let shared = SafetyMonitor()

    private let lock = NSLock()
    private var activeControlCount = 0
    private var currentAppDisplayName: String?
    private var stopFlag = false
    private var stopCode: OpenCUAErrorCode = .userStoppedSession
    private var lastActivityDate = Date.distantPast
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapStarted = false
    private var monitorPhysicalMouse = false

    var onStateChanged: ((_ controlling: Bool, _ appName: String?, _ stoppedBanner: String?) -> Void)?

    private init() {}

    func startEventTapIfPermitted() {
        lock.lock()
        if tapStarted {
            lock.unlock()
            return
        }
        lock.unlock()

        guard Permissions.hasAccessibility(prompt: false) else { return }

        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<SafetyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handleTapEvent(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: refcon
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        DispatchQueue.main.async {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }

        lock.lock()
        self.eventTap = tap
        self.runLoopSource = source
        self.tapStarted = true
        lock.unlock()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore our own synthetic events stamped with OCUA magic
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == OpenCUAProtocol.syntheticEventMagic {
            return
        }

        lock.lock()
        let isControlling = activeControlCount > 0 || Date().timeIntervalSince(lastActivityDate) < 3.0
        let watchMouse = monitorPhysicalMouse && activeControlCount > 0
        lock.unlock()

        guard isControlling else { return }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Int64(kVK_Escape) {
                triggerStop(code: .userStoppedSession, banner: "Stopped by Esc")
            }
        } else if type == .leftMouseDown && watchMouse {
            triggerStop(code: .userIntervened, banner: "Paused (manual click detected)")
        }
    }

    func beginControl(appName: String, clearPriorStop: Bool = false) throws {
        startEventTapIfPermitted()
        lock.lock()
        if clearPriorStop {
            stopFlag = false
        }
        if stopFlag {
            let code = stopCode
            stopFlag = false
            lock.unlock()
            throw ServiceError(code, code == .userIntervened
                ? "Action cancelled because the user intervened manually."
                : "Session stopped by user (Esc / Stop button).")
        }
        activeControlCount += 1
        currentAppDisplayName = appName
        lastActivityDate = Date()
        lock.unlock()
        onStateChanged?(true, appName, nil)
    }

    func endControl() {
        lock.lock()
        activeControlCount = max(0, activeControlCount - 1)
        lastActivityDate = Date()
        let stillActive = activeControlCount > 0
        let appName = currentAppDisplayName
        lock.unlock()
        onStateChanged?(stillActive, appName, nil)
    }

    func checkNotStopped() throws {
        lock.lock()
        let stopped = stopFlag
        let code = stopCode
        lock.unlock()
        if stopped {
            throw ServiceError(code, code == .userIntervened
                ? "Action cancelled because the user intervened manually."
                : "Session stopped by user (Esc / Stop button).")
        }
    }

    func triggerStop(code: OpenCUAErrorCode = .userStoppedSession, banner: String = "Stopped by user") {
        lock.lock()
        stopFlag = true
        stopCode = code
        lock.unlock()
        onStateChanged?(false, nil, banner)
    }

    func resetStop() {
        lock.lock()
        stopFlag = false
        lock.unlock()
    }

    func isCurrentlyControlling() -> (controlling: Bool, appName: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (activeControlCount > 0, currentAppDisplayName)
    }
}
