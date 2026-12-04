import AppKit
import CoreGraphics
import Foundation

struct ResolvedApp {
    let bundleId: String
    let displayName: String
    let bundlePath: String?
    let pid: pid_t
    let runningApp: NSRunningApplication
}

struct WindowSummary {
    let id: Int
    let title: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let isOnScreen: Bool

    func toJSON() -> JSONValue {
        .object([
            "id": .int(id),
            "title": .string(title),
            "x": .double(x),
            "y": .double(y),
            "width": .double(width),
            "height": .double(height),
            "isOnScreen": .bool(isOnScreen),
        ])
    }
}

enum AppResolver {
    static func listApps(includeInstalled: Bool = true) -> [JSONValue] {
        let windowsByPid = collectWindowsByPid()
        let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var seenBundleIds = Set<String>()
        var results: [JSONValue] = []

        // 1. Running GUI applications first
        let runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }

        for app in runningApps {
            let bundleId = app.bundleIdentifier ?? "pid:\(app.processIdentifier)"
            seenBundleIds.insert(bundleId)
            let displayName = app.localizedName ?? bundleId
            let wins = windowsByPid[app.processIdentifier] ?? []
            results.append(.object([
                "id": .string(bundleId),
                "displayName": .string(displayName),
                "path": app.bundleURL.map { .string($0.path) } ?? .null,
                "isRunning": .bool(true),
                "isFrontmost": .bool(app.processIdentifier == frontmostPid),
                "pid": .int(Int(app.processIdentifier)),
                "windows": .array(wins.map { $0.toJSON() }),
            ]))
        }

        // 2. Installed apps in standard application directories
        if includeInstalled {
            let appDirs = [
                "/Applications",
                "/System/Applications",
                "/System/Applications/Utilities",
                (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
            ]
            let fm = FileManager.default
            var installed: [(bundleId: String, name: String, path: String)] = []

            for dir in appDirs {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for entry in entries where entry.hasSuffix(".app") {
                    let fullPath = (dir as NSString).appendingPathComponent(entry)
                    guard let bundle = Bundle(path: fullPath),
                          let bid = bundle.bundleIdentifier,
                          !seenBundleIds.contains(bid) else { continue }
                    seenBundleIds.insert(bid)
                    let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                        ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                        ?? (entry as NSString).deletingPathExtension
                    installed.append((bid, name, fullPath))
                }
            }

            for item in installed.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                results.append(.object([
                    "id": .string(item.bundleId),
                    "displayName": .string(item.name),
                    "path": .string(item.path),
                    "isRunning": .bool(false),
                    "isFrontmost": .bool(false),
                    "windows": .array([]),
                ]))
            }
        }

        return results
    }

    static func resolveAndLaunch(appQuery: String, activate: Bool = false) throws -> ResolvedApp {
        let trimmed = appQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ServiceError(.invalidParams, "app must be a non-empty app name, bundle ID, or path.")
        }

        // 1. Check already-running applications first (exact bundleId, exact path, exact/case-insensitive name)
        if let running = findRunningApp(matching: trimmed) {
            return makeResolved(from: running)
        }

        // 2. Locate application bundle URL on disk
        guard let appURL = findInstalledAppURL(matching: trimmed) else {
            throw ServiceError(.appNotFound, "Could not find macOS app matching '\(trimmed)'. Call listApps() to see available apps and bundle IDs.")
        }

        // 3. Launch application cleanly
        let semaphore = DispatchSemaphore(value: 0)
        var launchedApp: NSRunningApplication?
        var launchError: Error?

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        config.hides = false

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
            launchedApp = app
            launchError = error
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            throw ServiceError(.actionFailed, "Timed out launching app '\(trimmed)' at \(appURL.path).")
        }
        if let err = launchError {
            throw ServiceError(.actionFailed, "Failed to launch app '\(trimmed)': \(err.localizedDescription)")
        }
        guard let app = launchedApp else {
            throw ServiceError(.actionFailed, "App '\(trimmed)' launched without returning a running process.")
        }

        // Wait briefly for app to finish launching & create initial window
        let deadline = Date().addingTimeInterval(4.0)
        while !app.isFinishedLaunching && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.08)
        }
        Thread.sleep(forTimeInterval: 0.25)

        return makeResolved(from: app)
    }

    private static func makeResolved(from app: NSRunningApplication) -> ResolvedApp {
        let bundleId = app.bundleIdentifier ?? "pid:\(app.processIdentifier)"
        let name = app.localizedName
            ?? app.bundleURL?.deletingPathExtension().lastPathComponent
            ?? bundleId
        return ResolvedApp(
            bundleId: bundleId,
            displayName: name,
            bundlePath: app.bundleURL?.path,
            pid: app.processIdentifier,
            runningApp: app
        )
    }

    private static func findRunningApp(matching query: String) -> NSRunningApplication? {
        let lower = query.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }

        // Exact pid:<pid> handle (for non-bundled GUI binaries)
        if lower.hasPrefix("pid:"), let targetPid = pid_t(lower.dropFirst(4)) {
            if let byPid = apps.first(where: { $0.processIdentifier == targetPid }) {
                return byPid
            }
        }
        // Exact bundle identifier
        if let exact = apps.first(where: { $0.bundleIdentifier?.lowercased() == lower }) {
            return exact
        }
        // Exact bundle path
        if query.hasPrefix("/") || query.hasSuffix(".app") {
            let norm = (query as NSString).expandingTildeInPath
            if let byPath = apps.first(where: { $0.bundleURL?.path == norm }) {
                return byPath
            }
        }
        // Exact localized name or bundle filename
        if let byName = apps.first(where: {
            $0.localizedName?.lowercased() == lower
            || $0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == lower
        }) {
            return byName
        }
        // Fuzzy substring match on regular GUI apps (e.g. "Chrome" -> "Google Chrome")
        let regular = apps.filter { $0.activationPolicy == .regular }
        if let fuzzy = regular.first(where: {
            ($0.localizedName?.lowercased().contains(lower) ?? false)
            || ($0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased().contains(lower) ?? false)
        }) {
            return fuzzy
        }
        return nil
    }

    private static func findInstalledAppURL(matching query: String) -> URL? {
        let fm = FileManager.default

        // 1. Direct path
        let expanded = (query as NSString).expandingTildeInPath
        if fm.fileExists(atPath: expanded) && expanded.hasSuffix(".app") {
            return URL(fileURLWithPath: expanded)
        }

        // 2. Bundle identifier lookup via LaunchServices
        if query.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return url
        }

        // 3. Scan standard directories
        let appDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]
        let lower = query.lowercased().replacingOccurrences(of: ".app", with: "")
        var partialMatch: URL?

        for dir in appDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let fullPath = (dir as NSString).appendingPathComponent(entry)
                let baseName = (entry as NSString).deletingPathExtension.lowercased()
                let bundle = Bundle(path: fullPath)
                let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?.lowercased()
                let cfName = (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)?.lowercased()
                let bundleId = bundle?.bundleIdentifier?.lowercased()

                if baseName == lower || displayName == lower || cfName == lower || bundleId == lower {
                    return URL(fileURLWithPath: fullPath)
                }
                if partialMatch == nil,
                   (baseName.contains(lower) || (displayName?.contains(lower) ?? false) || (cfName?.contains(lower) ?? false)) {
                    partialMatch = URL(fileURLWithPath: fullPath)
                }
            }
        }
        return partialMatch
    }

    static func collectWindowsByPid() -> [pid_t: [WindowSummary]] {
        var result: [pid_t: [WindowSummary]] = [:]
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return result
        }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let wid = info[kCGWindowNumber as String] as? Int,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any] else {
                continue
            }
            let x = (boundsDict["X"] as? Double) ?? 0
            let y = (boundsDict["Y"] as? Double) ?? 0
            let w = (boundsDict["Width"] as? Double) ?? 0
            let h = (boundsDict["Height"] as? Double) ?? 0
            if w < 10 || h < 10 { continue }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            let summary = WindowSummary(id: wid, title: title, x: x, y: y, width: w, height: h, isOnScreen: true)
            result[pid, default: []].append(summary)
        }
        return result
    }
}
