import AppKit
import CoreGraphics
import Foundation
import LocalAuthentication

enum PolicyMode: String, Codable {
    case prompt
    case allowAll = "allow_all"
    case allowlist
}

struct PolicyConfig: Codable {
    var mode: PolicyMode
    var authRequired: Bool
    var allowedBundleIds: [String]
    var deniedBundleIds: [String]

    enum CodingKeys: String, CodingKey {
        case mode
        case authRequired
        case allowedBundleIds
        case deniedBundleIds
    }

    init(mode: PolicyMode, authRequired: Bool = false, allowedBundleIds: [String], deniedBundleIds: [String]) {
        self.mode = mode
        self.authRequired = authRequired
        self.allowedBundleIds = allowedBundleIds
        self.deniedBundleIds = deniedBundleIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try c.decodeIfPresent(PolicyMode.self, forKey: .mode) ?? .prompt
        self.authRequired = try c.decodeIfPresent(Bool.self, forKey: .authRequired) ?? false
        self.allowedBundleIds = try c.decodeIfPresent([String].self, forKey: .allowedBundleIds) ?? []
        self.deniedBundleIds = try c.decodeIfPresent([String].self, forKey: .deniedBundleIds) ?? Self.defaultProtectedBundleIds
    }

    static let defaultProtectedBundleIds: [String] = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    static var `default`: PolicyConfig {
        PolicyConfig(
            mode: .prompt,
            authRequired: false,
            allowedBundleIds: [],
            deniedBundleIds: defaultProtectedBundleIds
        )
    }
}

final class PolicyEngine {
    static let shared = PolicyEngine()

    private let lock = NSLock()
    private var config: PolicyConfig
    private var lastLoadedMtime: Date = .distantPast
    private var envModeOverride: PolicyMode?
    private var sessionApproved: Set<String> = []
    private var sessionDenied: Set<String> = []

    var onPolicyChanged: (() -> Void)?

    private init() {
        OpenCUAPaths.ensureDirectories()
        if let envMode = ProcessInfo.processInfo.environment["OPEN_COMPUTER_USE_POLICY_MODE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = PolicyMode(rawValue: envMode) {
            self.envModeOverride = parsed
        }
        if let (loaded, mtime) = Self.readConfigFromDisk() {
            self.config = loaded
            self.lastLoadedMtime = mtime
        } else {
            self.config = .default
            self.saveUnlocked()
        }
        if let override = envModeOverride {
            self.config.mode = override
        }
    }

    private static func readConfigFromDisk() -> (PolicyConfig, Date)? {
        let url = OpenCUAPaths.policyPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              let data = try? Data(contentsOf: url),
              let loaded = try? JSONDecoder().decode(PolicyConfig.self, from: data) else {
            return nil
        }
        return (loaded, mtime)
    }

    private func reloadIfChangedUnlocked() {
        let url = OpenCUAPaths.policyPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              mtime > lastLoadedMtime else {
            return
        }
        if let data = try? Data(contentsOf: url),
           let loaded = try? JSONDecoder().decode(PolicyConfig.self, from: data) {
            self.config = loaded
            if let override = envModeOverride {
                self.config.mode = override
            }
            self.lastLoadedMtime = mtime
        }
    }

    var currentMode: PolicyMode {
        lock.lock()
        reloadIfChangedUnlocked()
        defer { lock.unlock() }
        return config.mode
    }

    /// Action-level safety gate (inspired by Gemini Computer Use `safety_decision: require_confirmation`).
    /// Blocks irreversible financial or destructive clicks unless caller explicitly passes `confirmDangerous: true`
    /// after obtaining user confirmation (bypassed in `allow_all` or `--headless` automation modes).
    func checkDangerousAction(
        appName: String,
        bundleId: String,
        elementLabel: String,
        elementRole: String,
        confirmDangerous: Bool,
        headless: Bool
    ) throws {
        guard !confirmDangerous, !headless else { return }
        lock.lock()
        reloadIfChangedUnlocked()
        let mode = config.mode
        lock.unlock()
        guard mode != .allowAll else { return }

        let trimmed = elementLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lower = trimmed.lowercased()

        let dangerousTerms = [
            "立即支付", "确认支付", "确认付款", "立即付款", "确认转账", "提交订单并支付",
            "永久删除", "彻底删除", "抹掉所有内容", "抹掉此", "格式化磁盘",
            "pay now", "confirm payment", "complete purchase", "confirm purchase",
            "transfer funds", "wire transfer", "delete permanently", "permanently delete",
            "erase all content", "erase disk", "factory reset",
        ]
        if let matched = dangerousTerms.first(where: { lower.contains($0) }) {
            throw ServiceError(
                .policyDenied,
                "[CONFIRMATION_REQUIRED] High-risk control \"\(trimmed)\" (\(elementRole)) in '\(appName)' (\(bundleId)) matched safety rule '\(matched)'. Ask the user for explicit confirmation, then retry with { confirmDangerous: true }."
            )
        }
    }

    func setMode(_ mode: PolicyMode) {
        lock.lock()
        reloadIfChangedUnlocked()
        config.mode = mode
        saveUnlocked()
        lock.unlock()
        onPolicyChanged?()
    }

    func clearSessionApprovals() {
        lock.lock()
        sessionApproved.removeAll()
        sessionDenied.removeAll()
        lock.unlock()
        onPolicyChanged?()
    }

    func snapshotJSON() -> JSONValue {
        lock.lock()
        reloadIfChangedUnlocked()
        defer { lock.unlock() }
        return .object([
            "mode": .string(config.mode.rawValue),
            "authRequired": .bool(config.authRequired),
            "allowedBundleIds": .array(config.allowedBundleIds.map { .string($0) }),
            "deniedBundleIds": .array(config.deniedBundleIds.map { .string($0) }),
            "sessionApprovedBundleIds": .array(sessionApproved.sorted().map { .string($0) }),
            "policyPath": .string(OpenCUAPaths.policyPath.path),
        ])
    }

    func updateFromJSON(_ obj: [String: JSONValue]) throws {
        lock.lock()
        reloadIfChangedUnlocked()
        let needsAuth = config.authRequired || (obj["requireAuth"]?.boolValue == true)
        lock.unlock()

        if needsAuth {
            let reason = obj["authReason"]?.stringValue ?? "Modify Open Computer Use app allowlist policy"
            let auth = Self.authenticateDeviceOwner(reason: reason)
            guard auth.ok else {
                throw ServiceError(.policyDenied, "[AUTH_REQUIRED] Touch ID / owner authentication failed: \(auth.error ?? "cancelled")")
            }
        }

        lock.lock()
        reloadIfChangedUnlocked()
        if let m = obj["mode"]?.stringValue, let parsed = PolicyMode(rawValue: m) {
            config.mode = parsed
        }
        if let authReq = obj["authRequired"]?.boolValue {
            config.authRequired = authReq
        }
        if let allowed = obj["allowedBundleIds"]?.arrayValue {
            config.allowedBundleIds = allowed.compactMap { $0.stringValue }
        }
        if let denied = obj["deniedBundleIds"]?.arrayValue {
            config.deniedBundleIds = denied.compactMap { $0.stringValue }
        }
        saveUnlocked()
        lock.unlock()
        onPolicyChanged?()
    }

    func authorize(bundleId: String, displayName: String, headless: Bool) throws {
        lock.lock()
        reloadIfChangedUnlocked()
        let denied = Self.matchesAnyPattern(bundleId, patterns: config.deniedBundleIds)
        let permanentlyAllowed = Self.matchesAnyPattern(bundleId, patterns: config.allowedBundleIds)
        let approvedForSession = sessionApproved.contains(bundleId)
        let deniedForSession = sessionDenied.contains(bundleId)
        let mode = config.mode
        lock.unlock()

        if denied {
            throw ServiceError(
                .policyDenied,
                "[APPROVAL_REQUIRED] Open Computer Use is blocked from controlling protected app '\(displayName)' (\(bundleId)). Run: open-computer-use allow undeny \"\(bundleId)\""
            )
        }
        if permanentlyAllowed || approvedForSession {
            return
        }
        if deniedForSession {
            throw ServiceError(
                .policyDenied,
                "[APPROVAL_REQUIRED] Access to '\(displayName)' (\(bundleId)) was denied for this session."
            )
        }

        switch mode {
        case .allowAll:
            return
        case .allowlist:
            throw ServiceError(
                .policyDenied,
                "[APPROVAL_REQUIRED] App '\(displayName)' (\(bundleId)) is not in allowlist. Ask the user or run: open-computer-use allow add \"\(bundleId)\""
            )
        case .prompt:
            if headless {
                throw ServiceError(
                    .policyDenied,
                    "[APPROVAL_REQUIRED] App '\(displayName)' (\(bundleId)) requires approval (headless mode). Run: open-computer-use allow add \"\(bundleId)\" or set mode to allow_all."
                )
            }
            let decision = promptUserOnMainThread(displayName: displayName, bundleId: bundleId)
            lock.lock()
            switch decision {
            case .allowAlways:
                if !config.allowedBundleIds.contains(bundleId) {
                    config.allowedBundleIds.append(bundleId)
                    saveUnlocked()
                }
                sessionApproved.insert(bundleId)
            case .allowSession:
                sessionApproved.insert(bundleId)
            case .deny:
                sessionDenied.insert(bundleId)
            }
            lock.unlock()
            onPolicyChanged?()

            if decision == .deny {
                throw ServiceError(
                    .policyDenied,
                    "[APPROVAL_REQUIRED] User denied Open Computer Use access to '\(displayName)' (\(bundleId))."
                )
            }
        }
    }

    // MARK: - Wildcard Pattern Matcher

    static func matchesAnyPattern(_ value: String, patterns: [String]) -> Bool {
        let lowerVal = value.lowercased()
        for rawPattern in patterns {
            let pat = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if pat.isEmpty { continue }
            if pat == "*" || pat == lowerVal { return true }
            if wildcardMatch(pattern: pat, text: lowerVal) { return true }
        }
        return false
    }

    private static func wildcardMatch(pattern: String, text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    // MARK: - Touch ID / Device Owner Authentication (LocalAuthentication)

    static func isTouchIdAvailable() -> Bool {
        let context = LAContext()
        var err: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err)
    }

    static func authenticateDeviceOwner(reason: String) -> (ok: Bool, unavailable: Bool, error: String?) {
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            let onConsole = (session[kCGSessionOnConsoleKey as String] as? Bool) == true
                || (session["kCGSSessionOnConsoleKey"] as? Int) == 1
            if !onConsole {
                return (false, true, "No active macOS graphical console session")
            }
        }

        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            return (false, true, authError?.localizedDescription ?? "Owner authentication unavailable")
        }

        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var errMsg: String?

        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, err in
            ok = success
            errMsg = err?.localizedDescription
            sem.signal()
        }
        sem.wait()
        return (ok, false, errMsg)
    }

    private enum PromptDecision {
        case allowSession
        case allowAlways
        case deny
    }

    private func promptUserOnMainThread(displayName: String, bundleId: String) -> PromptDecision {
        var decision: PromptDecision = .deny
        let work = {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Allow Open Computer Use to control “\(displayName)”?"
            alert.informativeText = "Bundle ID: \(bundleId)\n\nThe AI agent will be able to read UI elements, take screenshots/OCR of this app's window, and perform mouse/keyboard actions. Press Esc at any time to stop."
            alert.addButton(withTitle: "Allow for Session")
            alert.addButton(withTitle: "Always Allow")
            alert.addButton(withTitle: "Deny")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                decision = .allowSession
            case .alertSecondButtonReturn:
                decision = .allowAlways
            default:
                decision = .deny
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
        return decision
    }

    private func saveUnlocked() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: OpenCUAPaths.policyPath, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: OpenCUAPaths.policyPath.path)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: OpenCUAPaths.policyPath.path),
               let mtime = attrs[.modificationDate] as? Date {
                self.lastLoadedMtime = mtime
            }
        }
    }
}
