import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct IndexedAXElement {
    let index: Int
    let element: AXUIElement
    let role: String
    let label: String
    let frame: CGRect
    let actions: [String]
    let isSettable: Bool
    let isInteractive: Bool
}

struct AppWindowSummary {
    let windowId: CGWindowID
    let title: String
    let frame: CGRect
    let isMain: Bool
    let isFocused: Bool
    let isMinimized: Bool
    let isOnScreen: Bool
    let subrole: String

    func toJSON() -> JSONValue {
        .object([
            "windowId": .int(Int(windowId)),
            "title": .string(title),
            "bounds": .object([
                "x": .double(frame.origin.x),
                "y": .double(frame.origin.y),
                "width": .double(frame.width),
                "height": .double(frame.height),
            ]),
            "isMain": .bool(isMain),
            "isFocused": .bool(isFocused),
            "isMinimized": .bool(isMinimized),
            "isOnScreen": .bool(isOnScreen),
            "subrole": .string(subrole),
        ])
    }
}

struct AXCaptureResult {
    let bundleId: String
    let displayName: String
    let snapshotId: String
    let windowId: CGWindowID?
    let windowCount: Int
    let windowTitle: String
    let windowFrame: CGRect
    let fullText: String
    let outputText: String
    let isDiff: Bool
    let nodeCount: Int
    let truncated: Bool
    let observedUrl: String?
    let elements: [Int: IndexedAXElement]
    let fingerprint: Int
}

final class AXTreeEngine {
    static let shared = AXTreeEngine()

    private let lock = NSLock()
    private var elementCacheByKey: [String: [Int: IndexedAXElement]] = [:]
    private var snapshotGenByKey: [String: Int] = [:]
    private var windowFrameByKey: [String: CGRect] = [:]
    private var windowIDByKey: [String: CGWindowID] = [:]
    private var primaryWindowByKey: [String: AXUIElement] = [:]
    private var previousLinesByKey: [String: [String]] = [:]
    private var previousWindowTitleByKey: [String: String] = [:]

    private init() {}

    private func cacheKey(bundleId: String, windowId: CGWindowID?) -> String {
        if let wid = windowId, wid != 0 {
            return "\(bundleId)#\(wid)"
        }
        return bundleId
    }

    func reset(bundleId: String? = nil, windowId: CGWindowID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let bid = bundleId {
            if let wid = windowId, wid != 0 {
                let k = "\(bid)#\(wid)"
                elementCacheByKey.removeValue(forKey: k)
                snapshotGenByKey.removeValue(forKey: k)
                windowFrameByKey.removeValue(forKey: k)
                windowIDByKey.removeValue(forKey: k)
                primaryWindowByKey.removeValue(forKey: k)
                previousLinesByKey.removeValue(forKey: k)
                previousWindowTitleByKey.removeValue(forKey: k)
            } else {
                let prefix = "\(bid)#"
                let keysToDrop = elementCacheByKey.keys.filter { $0 == bid || $0.hasPrefix(prefix) }
                for k in keysToDrop {
                    elementCacheByKey.removeValue(forKey: k)
                    snapshotGenByKey.removeValue(forKey: k)
                    windowFrameByKey.removeValue(forKey: k)
                    windowIDByKey.removeValue(forKey: k)
                    primaryWindowByKey.removeValue(forKey: k)
                    previousLinesByKey.removeValue(forKey: k)
                    previousWindowTitleByKey.removeValue(forKey: k)
                }
            }
        } else {
            elementCacheByKey.removeAll()
            snapshotGenByKey.removeAll()
            windowFrameByKey.removeAll()
            windowIDByKey.removeAll()
            primaryWindowByKey.removeAll()
            previousLinesByKey.removeAll()
            previousWindowTitleByKey.removeAll()
            SyntheticAppFocusEnforcer.shared.reset()
        }
    }

    func cachedElement(bundleId: String, index: Int, windowId: CGWindowID? = nil) -> IndexedAXElement? {
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(bundleId: bundleId, windowId: windowId)
        return elementCacheByKey[key]?[index]
    }

    /// Resolves a generation-tagged element token (e.g. `"s3:21"`) and rejects stale snapshots
    /// immediately so shifted indices can never click the wrong control.
    func cachedElement(bundleId: String, token: String, windowId: CGWindowID? = nil) throws -> IndexedAXElement {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2,
              parts[0].lowercased().hasPrefix("s"),
              let reqGen = Int(parts[0].dropFirst()),
              let idx = Int(parts[1]) else {
            throw ServiceError(.invalidParams, "Invalid elementToken '\(token)'. Expected format 's<gen>:<index>' (e.g. 's3:21').")
        }

        lock.lock()
        let key = cacheKey(bundleId: bundleId, windowId: windowId)
        let currentGen = snapshotGenByKey[key] ?? 0
        let node = elementCacheByKey[key]?[idx]
        lock.unlock()

        if currentGen == 0 {
            throw ServiceError(.staleElement, "[STALE_ELEMENT_TOKEN] No AX snapshot cached for '\(bundleId)'. Call getAXState() first.")
        }
        if reqGen != currentGen {
            throw ServiceError(
                .staleElement,
                "[STALE_ELEMENT_TOKEN] Element token '\(token)' is from snapshot s\(reqGen), but current snapshot is s\(currentGen). Re-read getAXState() to avoid clicking a shifted control."
            )
        }
        guard let matched = node else {
            throw ServiceError(.staleElement, "Element token '\(token)' not found in snapshot s\(currentGen).")
        }
        return matched
    }

    func cachedElements(bundleId: String, windowId: CGWindowID? = nil) -> [IndexedAXElement] {
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(bundleId: bundleId, windowId: windowId)
        guard let map = elementCacheByKey[key] else { return [] }
        return map.values.sorted { $0.index < $1.index }
    }

    func cachedWindowFrame(bundleId: String, windowId: CGWindowID? = nil) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(bundleId: bundleId, windowId: windowId)
        return windowFrameByKey[key]
    }

    func cachedWindowID(bundleId: String, windowId: CGWindowID? = nil) -> CGWindowID? {
        if let wid = windowId, wid != 0 { return wid }
        lock.lock()
        defer { lock.unlock() }
        return windowIDByKey[bundleId]
    }

    func cachedPrimaryWindow(bundleId: String, windowId: CGWindowID? = nil) -> AXUIElement? {
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(bundleId: bundleId, windowId: windowId)
        return primaryWindowByKey[key]
    }

    private func resolveWindowID(_ win: AXUIElement, pid: pid_t) -> CGWindowID? {
        if let wid = AXWindowLookup.windowID(for: win), wid != 0 {
            return wid
        }
        if let frame = frameAttr(win), frame.width >= 40, frame.height >= 45 {
            return AXWindowLookup.fallbackWindowID(pid: pid, frame: frame)
        }
        return nil
    }

    /// Enumerates all windows belonging to `app` with stable `CGWindowID` identifiers
    /// so multi-window apps (e.g. Normal + Incognito Chrome, multiple VS Code / Finder windows)
    /// can be pinned without cross-window drift.
    func listWindows(app: ResolvedApp) throws -> [AppWindowSummary] {
        guard Permissions.hasAccessibility(prompt: false) else {
            throw ServiceError(.accessibilityDenied, "macOS Accessibility permission is required to enumerate app windows.")
        }

        let axApp = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(axApp, 1.5)
        let focusedWin = elementAttr(axApp, kAXFocusedWindowAttribute)
        let focusedWid = focusedWin.flatMap { resolveWindowID($0, pid: app.pid) }
        let mainWin = elementAttr(axApp, kAXMainWindowAttribute)
        let mainWid = mainWin.flatMap { resolveWindowID($0, pid: app.pid) }

        let onScreenWids = onScreenWindowIDSet(pid: app.pid)
        let axWindows = childrenAttr(axApp, attribute: kAXWindowsAttribute)

        var summaries: [AppWindowSummary] = []
        var seenWids = Set<CGWindowID>()

        for win in axWindows {
            let frame = frameAttr(win) ?? .zero
            let subrole = stringAttr(win, kAXSubroleAttribute) ?? "AXStandardWindow"
            if frame.width < 40 || frame.height < 45 { continue }

            let wid = resolveWindowID(win, pid: app.pid) ?? 0
            if wid != 0 {
                if seenWids.contains(wid) { continue }
                seenWids.insert(wid)
            }

            let title = stringAttr(win, kAXTitleAttribute) ?? ""
            let isMin = boolAttr(win, kAXMinimizedAttribute) ?? false
            let isMain = (wid != 0 && wid == mainWid) || (boolAttr(win, kAXMainAttribute) ?? false)
            let isFocused = (wid != 0 && wid == focusedWid)
            let isOnScreen = (wid != 0) ? onScreenWids.contains(wid) : !isMin

            summaries.append(AppWindowSummary(
                windowId: wid,
                title: title,
                frame: frame,
                isMain: isMain,
                isFocused: isFocused,
                isMinimized: isMin,
                isOnScreen: isOnScreen,
                subrole: subrole
            ))
        }

        return summaries
    }

    /// Resolves a live `AXUIElement` strictly matching `windowId` (never falling back to another window).
    func findLiveWindow(app: ResolvedApp, windowId: CGWindowID) -> AXUIElement? {
        guard windowId != 0 else { return nil }
        let axApp = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        let axWindows = childrenAttr(axApp, attribute: kAXWindowsAttribute)
        for win in axWindows {
            if resolveWindowID(win, pid: app.pid) == windowId {
                return win
            }
        }
        return nil
    }

    func capture(
        app: ResolvedApp,
        windowId: CGWindowID? = nil,
        windowTitle windowTitleFilter: String? = nil,
        disableDiff: Bool,
        maxNodes: Int = 900
    ) throws -> AXCaptureResult {
        guard Permissions.hasAccessibility(prompt: false) else {
            throw ServiceError(.accessibilityDenied, "macOS Accessibility permission is required. Open System Settings -> Privacy & Security -> Accessibility and enable Open Computer Use (or click 'Grant Accessibility' in the Open Computer Use control window).")
        }

        let axApp = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(axApp, 1.5)

        // Enable enhanced accessibility for Chromium / Electron apps so web & UI nodes appear
        let enhancedAttr = "AXEnhancedUserInterface" as CFString
        _ = AXUIElementSetAttributeValue(axApp, enhancedAttr, kCFBooleanTrue)

        let allWindows = childrenAttr(axApp, attribute: kAXWindowsAttribute)
        let visibleStandardCount = allWindows.filter { w in
            guard let f = frameAttr(w), f.width >= 40, f.height >= 45 else { return false }
            return !(boolAttr(w, kAXMinimizedAttribute) ?? false)
        }.count

        // Determine target window: hard-pinned by windowId / windowTitle if specified, otherwise primary
        let primaryWindow: AXUIElement?
        if let pinnedWid = windowId, pinnedWid != 0 {
            guard let matched = allWindows.first(where: { resolveWindowID($0, pid: app.pid) == pinnedWid }) else {
                throw ServiceError(
                    .staleElement,
                    "[WINDOW_NOT_FOUND] Pinned window #\(pinnedWid) no longer exists in '\(app.displayName)'. Refusing to fall back to another window — call listWindows() to re-bind."
                )
            }
            primaryWindow = matched
        } else if let titleFilter = windowTitleFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !titleFilter.isEmpty {
            let lower = titleFilter.lowercased()
            let matched = allWindows.first(where: {
                (stringAttr($0, kAXTitleAttribute) ?? "").lowercased().contains(lower)
            })
            guard let win = matched else {
                let titles = allWindows.compactMap { stringAttr($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
                throw ServiceError(
                    .staleElement,
                    "[WINDOW_NOT_FOUND] No window matching title '\(titleFilter)' in '\(app.displayName)'. Open windows: \(titles.joined(separator: " | "))"
                )
            }
            primaryWindow = win
        } else {
            primaryWindow = resolvePrimaryWindow(axApp: axApp)
        }

        let windowTitle = primaryWindow.flatMap { stringAttr($0, kAXTitleAttribute) } ?? ""
        let windowFrame = primaryWindow.flatMap { frameAttr($0) }
            ?? fallbackWindowFrame(pid: app.pid)
            ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let resolvedWindowID: CGWindowID? = (windowId != nil && windowId != 0)
            ? windowId
            : (primaryWindow.flatMap { AXWindowLookup.windowID(for: $0) }
                ?? AXWindowLookup.fallbackWindowID(pid: app.pid, frame: windowFrame))

        let primaryKey = cacheKey(bundleId: app.bundleId, windowId: windowId ?? resolvedWindowID)
        let isExplicitlyPinned = (windowId != nil && windowId != 0)

        lock.lock()
        let nextGen = (snapshotGenByKey[primaryKey] ?? 0) + 1
        snapshotGenByKey[primaryKey] = nextGen
        if !isExplicitlyPinned && primaryKey != app.bundleId {
            snapshotGenByKey[app.bundleId] = nextGen
        }
        lock.unlock()

        let snapshotId = "s\(nextGen)"
        var lines: [String] = []
        let widTag = resolvedWindowID.map { " #\($0)" } ?? ""
        let header = "# App: \(app.displayName) (\(app.bundleId)) | Window\(widTag) [\(snapshotId)]: \"\(escapeInline(windowTitle))\" (\(Int(windowFrame.width))x\(Int(windowFrame.height)) @ \(Int(windowFrame.origin.x)),\(Int(windowFrame.origin.y)))"
        lines.append(header)

        var elements: [Int: IndexedAXElement] = [:]
        var nextIndex = 1
        var visited = Set<UInt>()
        var truncated = false
        var observedUrl: String? = nil
        let focusedHash: UInt? = elementAttr(axApp, kAXFocusedUIElementAttribute).map { CFHash($0) }

        if let win = primaryWindow {
            traverse(
                element: win,
                depth: 0,
                maxDepth: 35,
                maxNodes: maxNodes,
                focusedHash: focusedHash,
                lines: &lines,
                elements: &elements,
                nextIndex: &nextIndex,
                visited: &visited,
                truncated: &truncated,
                observedUrl: &observedUrl
            )
        } else {
            traverse(
                element: axApp,
                depth: 0,
                maxDepth: 15,
                maxNodes: maxNodes,
                focusedHash: focusedHash,
                lines: &lines,
                elements: &elements,
                nextIndex: &nextIndex,
                visited: &visited,
                truncated: &truncated,
                observedUrl: &observedUrl
            )
        }

        // Insert # URL and multi-window safety note right below the header for instant visibility
        var metaLines: [String] = []
        if let url = observedUrl, !url.isEmpty {
            metaLines.append("# URL: \(url)")
        }
        if windowId == nil && (windowTitleFilter == nil || windowTitleFilter!.isEmpty) && visibleStandardCount > 1 {
            metaLines.append("# Note: \(visibleStandardCount) windows open in \(app.displayName) — use app.listWindows() + app.window(windowId) to pin one safely (or cua.listTabs() / cua.getTab({ url }) for zero-conflict background browser tabs).")
        }
        if !metaLines.isEmpty {
            lines.insert(contentsOf: metaLines, at: 1)
        }

        // Also capture any currently open application menu / popover if visibly open
        if let menuBar = elementAttr(axApp, kAXMenuBarAttribute) {
            if let openMenu = findOpenMenu(in: menuBar) {
                lines.append("# Open Menu")
                traverse(
                    element: openMenu,
                    depth: 0,
                    maxDepth: 12,
                    maxNodes: maxNodes + 150,
                    focusedHash: focusedHash,
                    lines: &lines,
                    elements: &elements,
                    nextIndex: &nextIndex,
                    visited: &visited,
                    truncated: &truncated,
                    observedUrl: &observedUrl
                )
            }
        }

        if truncated {
            lines.append("... (truncated at \(maxNodes) elements; scroll or narrow focus to inspect more)")
        }

        let fullText = lines.joined(separator: "\n")
        let fingerprint = fullText.hashValue

        var outputText = fullText
        var isDiff = false

        lock.lock()
        let diffLookupKey = isExplicitlyPinned ? primaryKey : app.bundleId
        let prevLines = previousLinesByKey[diffLookupKey]
        let prevTitle = previousWindowTitleByKey[diffLookupKey]

        // Always update the window-specific cache entry
        elementCacheByKey[primaryKey] = elements
        windowFrameByKey[primaryKey] = windowFrame
        if let wid = resolvedWindowID {
            windowIDByKey[primaryKey] = wid
        }
        if let win = primaryWindow {
            primaryWindowByKey[primaryKey] = win
        }
        previousLinesByKey[primaryKey] = lines
        previousWindowTitleByKey[primaryKey] = windowTitle

        // Update default bundleId entry only for unpinned calls so pinned handles never collide with default
        if !isExplicitlyPinned && primaryKey != app.bundleId {
            elementCacheByKey[app.bundleId] = elements
            windowFrameByKey[app.bundleId] = windowFrame
            if let wid = resolvedWindowID {
                windowIDByKey[app.bundleId] = wid
            }
            if let win = primaryWindow {
                primaryWindowByKey[app.bundleId] = win
            }
            previousLinesByKey[app.bundleId] = lines
            previousWindowTitleByKey[app.bundleId] = windowTitle
        }
        lock.unlock()

        if !disableDiff, let prev = prevLines, prevTitle == windowTitle {
            if let diffText = computeCompactDiff(previous: prev, current: lines, header: header) {
                outputText = diffText
                isDiff = true
            }
        }

        return AXCaptureResult(
            bundleId: app.bundleId,
            displayName: app.displayName,
            snapshotId: snapshotId,
            windowId: resolvedWindowID,
            windowCount: visibleStandardCount,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            fullText: fullText,
            outputText: outputText,
            isDiff: isDiff,
            nodeCount: elements.count,
            truncated: truncated,
            observedUrl: observedUrl,
            elements: elements,
            fingerprint: fingerprint
        )
    }

    /// Lightweight signature of a single AX element's live state (for action outcome verification).
    func elementStateSignature(_ element: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(element, 0.35)
        let role = stringAttr(element, kAXRoleAttribute) ?? ""
        let title = stringAttr(element, kAXTitleAttribute) ?? ""
        let val = valuePreview(element, role: role) ?? ""
        let sel = boolAttr(element, kAXSelectedAttribute).map { $0 ? "1" : "0" } ?? "-"
        let foc = boolAttr(element, kAXFocusedAttribute).map { $0 ? "1" : "0" } ?? "-"
        let en = boolAttr(element, kAXEnabledAttribute).map { $0 ? "1" : "0" } ?? "-"
        let f = frameAttr(element).map { "\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.width))x\(Int($0.height))" } ?? "-"
        return "\(role)|\(title)|\(val)|\(sel)|\(foc)|\(en)|\(f)"
    }

    private func onScreenWindowIDSet(pid: pid_t) -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var set = Set<CGWindowID>()
        for info in list {
            if let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner == pid,
               let num = info[kCGWindowNumber as String] as? UInt32 {
                set.insert(num)
            }
        }
        return set
    }

    func quickFingerprintAndBusy(pid: pid_t, windowId: CGWindowID? = nil) -> (fingerprint: Int, isBusy: Bool, nodeCount: Int) {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.4)
        var isBusy = false
        if let busy = boolAttr(axApp, "AXBusy") {
            isBusy = busy
        }
        let targetWin: AXUIElement?
        if let wid = windowId, wid != 0 {
            let all = childrenAttr(axApp, attribute: kAXWindowsAttribute)
            targetWin = all.first(where: { resolveWindowID($0, pid: pid) == wid })
        } else {
            targetWin = resolvePrimaryWindow(axApp: axApp)
        }
        guard let win = targetWin else {
            return (0, isBusy, 0)
        }
        var hasher = Hasher()
        hasher.combine(stringAttr(win, kAXTitleAttribute) ?? "")
        if let focused = elementAttr(axApp, kAXFocusedUIElementAttribute) {
            hasher.combine(stringAttr(focused, kAXRoleAttribute) ?? "")
            hasher.combine(valuePreview(focused, role: stringAttr(focused, kAXRoleAttribute) ?? "") ?? "")
        }
        var count = 0
        quickHashTraverse(win, depth: 0, count: &count, hasher: &hasher, isBusy: &isBusy)
        return (hasher.finalize(), isBusy, count)
    }

    private func quickHashTraverse(_ el: AXUIElement, depth: Int, count: inout Int, hasher: inout Hasher, isBusy: inout Bool) {
        if depth > 8 || count > 140 { return }
        count += 1
        let role = stringAttr(el, kAXRoleAttribute) ?? ""
        if role == "AXBusyIndicator" || role == "AXProgressIndicator" {
            isBusy = true
        }
        hasher.combine(role)
        if let title = stringAttr(el, kAXTitleAttribute), !title.isEmpty {
            hasher.combine(title)
        }
        if let val = valuePreview(el, role: role), !val.isEmpty {
            hasher.combine(val)
        }
        for child in childrenAttr(el).prefix(25) {
            quickHashTraverse(child, depth: depth + 1, count: &count, hasher: &hasher, isBusy: &isBusy)
        }
    }

    // MARK: - Window Resolution

    private func resolvePrimaryWindow(axApp: AXUIElement) -> AXUIElement? {
        if let focused = elementAttr(axApp, kAXFocusedWindowAttribute) {
            return focused
        }
        if let main = elementAttr(axApp, kAXMainWindowAttribute) {
            return main
        }
        let windows = childrenAttr(axApp, attribute: kAXWindowsAttribute)
        if let standard = windows.first(where: {
            let subrole = stringAttr($0, kAXSubroleAttribute)
            let minimized = boolAttr($0, kAXMinimizedAttribute) ?? false
            return !minimized && (subrole == "AXStandardWindow" || subrole == "AXDialog" || subrole == nil)
        }) {
            return standard
        }
        return windows.first
    }

    private func findOpenMenu(in menuBar: AXUIElement) -> AXUIElement? {
        for item in childrenAttr(menuBar) {
            guard boolAttr(item, kAXSelectedAttribute) == true else { continue }
            for child in childrenAttr(item) {
                if stringAttr(child, kAXRoleAttribute) == "AXMenu" {
                    if let frame = frameAttr(child), frame.width > 1 && frame.height > 1 {
                        return child
                    }
                }
            }
        }
        return nil
    }

    private func fallbackWindowFrame(pid: pid_t) -> CGRect? {
        let map = AppResolver.collectWindowsByPid()
        guard let first = map[pid]?.first else { return nil }
        return CGRect(x: first.x, y: first.y, width: first.width, height: first.height)
    }

    // MARK: - Recursive Tree Traversal & Noise Pruning

    private func traverse(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxNodes: Int,
        focusedHash: UInt?,
        lines: inout [String],
        elements: inout [Int: IndexedAXElement],
        nextIndex: inout Int,
        visited: inout Set<UInt>,
        truncated: inout Bool,
        observedUrl: inout String?
    ) {
        if depth > maxDepth { return }
        if elements.count >= maxNodes {
            truncated = true
            return
        }

        let hashKey = CFHash(element)
        if visited.contains(hashKey) { return }
        visited.insert(hashKey)

        let rawRole = stringAttr(element, kAXRoleAttribute) ?? ""
        let subrole = stringAttr(element, kAXSubroleAttribute) ?? ""
        let role = friendlyRole(rawRole: rawRole, subrole: subrole)

        // Capture URL from browser web area / document
        if observedUrl == nil && (rawRole == "AXWebArea" || rawRole == "AXWindow") {
            if let urlStr = urlAttr(element), urlStr.hasPrefix("http") {
                observedUrl = urlStr
            }
        }

        let title = stringAttr(element, kAXTitleAttribute) ?? ""
        let desc = stringAttr(element, kAXDescriptionAttribute) ?? ""
        let placeholder = stringAttr(element, kAXPlaceholderValueAttribute) ?? ""
        let help = stringAttr(element, kAXHelpAttribute) ?? ""
        let rawId = stringAttr(element, kAXIdentifierAttribute) ?? ""
        let identifier = sanitizeIdentifier(rawId)
        let val = valuePreview(element, role: rawRole) ?? ""
        let frame = frameAttr(element) ?? .zero

        // Skip empty menu separators
        if rawRole == "AXMenuItem" && title.isEmpty && desc.isEmpty && val.isEmpty {
            return
        }

        // Combine best label without duplication
        let label = bestLabel(title: title, desc: desc, placeholder: placeholder, help: help)
        let actions = actionNames(element)
        let isSettable = isAttributeSettable(element, kAXValueAttribute)
        let isFocused = (focusedHash != nil && hashKey == focusedHash)
        let states = collectStates(element: element, rawRole: rawRole, isSettable: isSettable, isFocused: isFocused)
        let secondaryActions = filterSecondaryActions(actions)

        let interactive = isInteractiveRole(rawRole) || isSettable || !secondaryActions.isEmpty
        let hasContent = !label.isEmpty || !val.isEmpty || !states.isEmpty || !identifier.isEmpty

        // Prune invisible zero-size leaf nodes (except menu items which may not report frames until hovered)
        let children = collectElementChildren(element)
        if children.isEmpty && frame.width <= 0 && frame.height <= 0 && rawRole != "AXMenuItem" && !hasContent {
            return
        }

        // Collapse pure structural containers (AXGroup / AXGenericElement / AXLayoutArea / AXSplitGroup)
        // when they have no label, no value, no meaningful state, and aren't interactive
        let isPureContainer = Self.collapsibleRoles.contains(rawRole) && !hasContent && !interactive
        if isPureContainer {
            for child in children {
                traverse(
                    element: child,
                    depth: depth,
                    maxDepth: maxDepth,
                    maxNodes: maxNodes,
                    focusedHash: focusedHash,
                    lines: &lines,
                    elements: &elements,
                    nextIndex: &nextIndex,
                    visited: &visited,
                    truncated: &truncated,
                    observedUrl: &observedUrl
                )
                if truncated { return }
            }
            return
        }

        // Assign index if interactive or has readable content
        let shouldIndex = interactive || hasContent || rawRole == "AXWindow" || rawRole == "AXScrollArea" || rawRole == "AXWebArea"
        if shouldIndex {
            let idx = nextIndex
            nextIndex += 1

            let node = IndexedAXElement(
                index: idx,
                element: element,
                role: role,
                label: label,
                frame: frame,
                actions: actions,
                isSettable: isSettable,
                isInteractive: interactive
            )
            elements[idx] = node

            let indent = String(repeating: "  ", count: min(depth, 16))
            var line = "\(indent)[\(idx)] \(role)"
            if !label.isEmpty {
                line += " \"\(escapeInline(label))\""
            }
            if !identifier.isEmpty && identifier != label {
                line += " id=\"\(escapeInline(identifier))\""
            }
            if !val.isEmpty && val != label {
                line += " value=\"\(escapeInline(val))\""
            }
            if !states.isEmpty {
                line += " [\(states.joined(separator: ", "))]"
            }
            if !secondaryActions.isEmpty {
                line += " actions=[\(secondaryActions.joined(separator: ", "))]"
            }
            lines.append(line)
        }

        let nextDepth = shouldIndex ? depth + 1 : depth
        for child in children {
            traverse(
                element: child,
                depth: nextDepth,
                maxDepth: maxDepth,
                maxNodes: maxNodes,
                focusedHash: focusedHash,
                lines: &lines,
                elements: &elements,
                nextIndex: &nextIndex,
                visited: &visited,
                truncated: &truncated,
                observedUrl: &observedUrl
            )
            if truncated { return }
        }
    }

    // MARK: - Compact Structural Diff (Token Saver)

    private func computeCompactDiff(previous: [String], current: [String], header: String) -> String? {
        if previous == current {
            return "\(header)\n(no UI changes since last snapshot)"
        }

        // Normalize element indices for semantic comparison while emitting fresh current lines
        let prevStripped = previous.map(stripIndexPrefix)
        let currStripped = current.map(stripIndexPrefix)

        let diff = currStripped.difference(from: prevStripped)
        var removedIndices = Set<Int>()
        var insertedIndices = Set<Int>()

        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removedIndices.insert(offset)
            case .insert(let offset, _, _):
                insertedIndices.insert(offset)
            }
        }

        let changedCount = removedIndices.count + insertedIndices.count
        if changedCount == 0 {
            // Only element indices renumbered, text structure identical
            return "\(header)\n(no UI changes since last snapshot)"
        }

        // Fall back to full snapshot if diff is too large (>60% of full tree)
        if changedCount > max(20, Int(Double(current.count) * 0.6)) {
            return nil
        }

        var out: [String] = []
        out.append("\(header)")
        out.append("# Diff vs previous snapshot (use disableDiffing: true for full tree)")

        if !removedIndices.isEmpty {
            let sortedRem = removedIndices.sorted().prefix(80)
            for idx in sortedRem where idx > 0 && idx < previous.count {
                out.append("- \(previous[idx])")
            }
        }
        if !insertedIndices.isEmpty {
            let sortedIns = insertedIndices.sorted().prefix(120)
            for idx in sortedIns where idx > 0 && idx < current.count {
                out.append("+ \(current[idx])")
            }
        }

        return out.joined(separator: "\n")
    }

    private func stripIndexPrefix(_ line: String) -> String {
        guard let open = line.firstIndex(of: "["),
              let close = line.firstIndex(of: "]"),
              open < close else {
            return line
        }
        let prefix = line[..<open]
        let rest = line[line.index(after: close)...]
        return "\(prefix)[]\(rest)"
    }

    // MARK: - AX Attribute Helpers

    private static let collapsibleRoles: Set<String> = [
        "AXGroup", "AXGenericElement", "AXSplitGroup", "AXLayoutArea",
        "AXLayoutItem", "AXGrowArea", "AXUnknown", "AXSection",
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXSecureTextField", "AXTextArea", "AXComboBox",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
        "AXLink", "AXSlider", "AXIncrementor", "AXTab", "AXDisclosureTriangle",
        "AXSegmentedControl", "AXColorWell", "AXDateField", "AXSearchField",
        "AXSwitch", "AXToggle", "AXCell", "AXRow", "AXOutlineRow",
    ]

    private func isInteractiveRole(_ role: String) -> Bool {
        Self.interactiveRoles.contains(role)
    }

    private func friendlyRole(rawRole: String, subrole: String) -> String {
        if rawRole == "AXTextField" && subrole == "AXSearchField" { return "searchfield" }
        if rawRole == "AXTextField" && subrole == "AXSecureTextField" { return "password" }
        if rawRole == "AXCheckBox" && subrole == "AXSwitch" { return "switch" }
        switch rawRole {
        case "AXWindow": return "window"
        case "AXSheet": return "sheet"
        case "AXDialog": return "dialog"
        case "AXPopover": return "popover"
        case "AXToolbar": return "toolbar"
        case "AXButton": return "button"
        case "AXTextField": return "textfield"
        case "AXSecureTextField": return "password"
        case "AXTextArea": return "textarea"
        case "AXComboBox": return "combobox"
        case "AXStaticText": return "text"
        case "AXLink": return "link"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton": return "popup"
        case "AXMenuButton": return "menubutton"
        case "AXMenu": return "menu"
        case "AXMenuItem": return "menuitem"
        case "AXTabGroup": return "tabgroup"
        case "AXTab": return "tab"
        case "AXSlider": return "slider"
        case "AXScrollArea": return "scrollarea"
        case "AXWebArea": return "webarea"
        case "AXImage": return "image"
        case "AXTable": return "table"
        case "AXOutline": return "outline"
        case "AXList": return "list"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXHeading": return "heading"
        case "AXDisclosureTriangle": return "disclosure"
        default:
            if rawRole.hasPrefix("AX") {
                return String(rawRole.dropFirst(2)).lowercased()
            }
            return rawRole.isEmpty ? "element" : rawRole.lowercased()
        }
    }

    private func bestLabel(title: String, desc: String, placeholder: String, help: String) -> String {
        var parts: [String] = []
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = placeholder.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = help.trimmingCharacters(in: .whitespacesAndNewlines)

        if !t.isEmpty { parts.append(t) }
        if !d.isEmpty && d != t { parts.append(d) }
        if parts.isEmpty && !p.isEmpty { parts.append(p) }
        if parts.isEmpty && !h.isEmpty { parts.append(h) }
        return truncateString(parts.joined(separator: " / "), limit: 160)
    }

    private func valuePreview(_ el: AXUIElement, role: String) -> String? {
        if role == "AXSecureTextField" {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success,
               let str = ref as? String, !str.isEmpty {
                return "••••"
            }
            return nil
        }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success,
              let val = ref else { return nil }
        if let str = val as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : truncateString(trimmed, limit: 200)
        }
        if let num = val as? NSNumber {
            if role == "AXCheckBox" || role == "AXRadioButton" {
                return nil // Represented cleanly in states
            }
            return num.stringValue
        }
        return nil
    }

    private func collectStates(element: AXUIElement, rawRole: String, isSettable: Bool, isFocused: Bool) -> [String] {
        var states: [String] = []
        if isFocused { states.append("focused") }
        if boolAttr(element, kAXSelectedAttribute) == true { states.append("selected") }
        if boolAttr(element, kAXExpandedAttribute) == true { states.append("expanded") }
        if let enabled = boolAttr(element, kAXEnabledAttribute), !enabled { states.append("disabled") }

        if rawRole == "AXCheckBox" || rawRole == "AXRadioButton" {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
               let num = ref as? NSNumber {
                if num.intValue == 1 { states.append("checked") }
                else if num.intValue == 2 { states.append("mixed") }
                else { states.append("unchecked") }
            }
        }
        if isSettable && (rawRole == "AXTextField" || rawRole == "AXTextArea" || rawRole == "AXComboBox" || rawRole == "AXSecureTextField") {
            states.append("settable")
        }
        return states
    }

    private func filterSecondaryActions(_ actions: [String]) -> [String] {
        let ignored: Set<String> = [
            "AXPress", "AXShowAlternateUI", "AXShowDefaultUI",
            "AXScrollToVisible", "AXRaise",
        ]
        return actions.filter { !ignored.contains($0) && !$0.hasPrefix("Name:") }
    }

    private func collectElementChildren(_ el: AXUIElement) -> [AXUIElement] {
        var combined = childrenAttr(el)
        // Include attached sheets/popovers if not already in AXChildren
        for extraAttr in [kAXVisibleChildrenAttribute, "AXSheets"] {
            if extraAttr == kAXVisibleChildrenAttribute && !combined.isEmpty { continue }
            let extra = childrenAttr(el, attribute: extraAttr)
            if !extra.isEmpty {
                let existing = Set(combined.map { CFHash($0) })
                for item in extra where !existing.contains(CFHash(item)) {
                    combined.append(item)
                }
            }
        }
        return combined
    }

    private func childrenAttr(_ el: AXUIElement, attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private func elementAttr(_ el: AXUIElement, _ attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) == .success,
              let val = ref,
              CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
    }

    func stringAttr(_ el: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func urlAttr(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        for attr in ["AXURL", kAXDocumentAttribute] {
            if AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success {
                if let url = ref as? URL { return url.absoluteString }
                if let str = ref as? String { return str }
            }
        }
        return nil
    }

    private func boolAttr(_ el: AXUIElement, _ attribute: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) == .success else { return nil }
        if let b = ref as? Bool { return b }
        if let n = ref as? NSNumber { return n.boolValue }
        return nil
    }

    func frameAttr(_ el: AXUIElement) -> CGRect? {
        // Prefer AXFrame when exposed directly
        var frameRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXFrame" as CFString, &frameRef) == .success,
           let val = frameRef,
           CFGetTypeID(val) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(val as! AXValue, .cgRect, &rect) {
                return rect
            }
        }

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef,
              CFGetTypeID(pVal) == AXValueGetTypeID(),
              CFGetTypeID(sVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private func actionNames(_ el: AXUIElement) -> [String] {
        var ref: CFArray?
        guard AXUIElementCopyActionNames(el, &ref) == .success,
              let arr = ref as? [String] else {
            return []
        }
        return arr
    }

    private func isAttributeSettable(_ el: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(el, attribute as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    private func sanitizeIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 80 { return "" }
        // Skip noisy auto-generated Apple private _NS:123 or pure UUID identifiers
        if trimmed.hasPrefix("_NS:") { return "" }
        if trimmed.range(of: "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$", options: .regularExpression) != nil {
            return ""
        }
        return trimmed
    }

    private func truncateString(_ s: String, limit: Int) -> String {
        if s.count <= limit { return s }
        return String(s.prefix(limit)) + "…"
    }

    private func escapeInline(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\\n")
         .replacingOccurrences(of: "\n", with: "\\n")
         .replacingOccurrences(of: "\t", with: " ")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
