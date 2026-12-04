import Foundation

final class ActionSettler {
    static let shared = ActionSettler()

    private let lock = NSLock()
    private var lastActionByApp: [String: Date] = [:]

    private init() {}

    func recordAction(bundleId: String) {
        lock.lock()
        lastActionByApp[bundleId] = Date()
        lock.unlock()
    }

    /// Adaptively waits for the target app's UI to settle after a recent action.
    /// Fast native apps settle in ~200-350ms; busy/loading UIs wait up to maxWaitSeconds.
    func waitIfNeeded(app: ResolvedApp, minDelaySeconds: TimeInterval = 0.22, maxWaitSeconds: TimeInterval = 3.5) throws {
        lock.lock()
        let last = lastActionByApp[app.bundleId]
        lock.unlock()

        guard let lastAction = last else { return }
        let elapsed = Date().timeIntervalSince(lastAction)
        if elapsed > 3.0 { return }

        if elapsed < minDelaySeconds {
            try sleepCheckingStop(minDelaySeconds - elapsed)
        }

        // Poll lightweight AX fingerprint until 2 consecutive polls match and app is not busy
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        var prev = AXTreeEngine.shared.quickFingerprintAndBusy(pid: app.pid)
        var stableChecks = prev.isBusy ? 0 : 1

        while Date() < deadline {
            try SafetyMonitor.shared.checkNotStopped()
            if stableChecks >= 2 && !prev.isBusy {
                return
            }
            try sleepCheckingStop(0.14)
            let curr = AXTreeEngine.shared.quickFingerprintAndBusy(pid: app.pid)
            if !curr.isBusy && curr.fingerprint == prev.fingerprint {
                stableChecks += 1
            } else {
                stableChecks = 0
            }
            prev = curr
        }
    }

    private func sleepCheckingStop(_ duration: TimeInterval) throws {
        let step: TimeInterval = 0.05
        var remaining = duration
        while remaining > 0 {
            try SafetyMonitor.shared.checkNotStopped()
            let slice = min(step, remaining)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
    }
}
