import CoreGraphics
import Foundation

final class ServiceHandler {
    private let headless: Bool

    init(headless: Bool) {
        self.headless = headless
    }

    func handle(_ req: RPCRequest) -> RPCResponse {
        do {
            let result = try dispatch(method: req.method, params: req.params?.objectValue ?? [:])
            return .success(id: req.id, result: result)
        } catch let err as ServiceError {
            return .failure(id: req.id, code: err.code.rawValue, message: err.message)
        } catch {
            return .failure(id: req.id, code: OpenCUAErrorCode.internalError.rawValue, message: error.localizedDescription)
        }
    }

    private func dispatch(method: String, params: [String: JSONValue]) throws -> JSONValue {
        switch method {
        case "ping":
            let state = SafetyMonitor.shared.isCurrentlyControlling()
            return .object([
                "serverApiVersion": .string(OpenCUAProtocol.apiVersion),
                "version": .string("0.2.0"),
                "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
                "binaryPath": .string(CommandLine.arguments[0]),
                "permissions": Permissions.snapshot().toJSON(),
                "touchIdAvailable": .bool(PolicyEngine.isTouchIdAvailable()),
                "policyMode": .string(PolicyEngine.shared.currentMode.rawValue),
                "controlling": .bool(state.controlling),
                "currentApp": state.appName.map { .string($0) } ?? .null,
                "socketPath": .string(OpenCUAPaths.socketPath),
            ])

        case "getPermissions":
            return Permissions.snapshot().toJSON()

        case "requestPermissions":
            let promptAX = params["accessibility"]?.boolValue ?? true
            let promptSR = params["screenRecording"]?.boolValue ?? true
            let ax = Permissions.hasAccessibility(prompt: promptAX)
            let sr = promptSR ? Permissions.requestScreenRecording() : Permissions.hasScreenRecording()
            return .object([
                "accessibility": .bool(ax),
                "screenRecording": .bool(sr),
            ])

        case "authenticate":
            let reason = params["reason"]?.stringValue ?? "Authorize Open Computer Use action"
            let auth = PolicyEngine.authenticateDeviceOwner(reason: reason)
            return .object([
                "ok": .bool(auth.ok),
                "unavailable": .bool(auth.unavailable),
                "error": auth.error.map { .string($0) } ?? .null,
            ])

        case "getPolicy":
            return PolicyEngine.shared.snapshotJSON()

        case "setPolicy":
            try PolicyEngine.shared.updateFromJSON(params)
            return PolicyEngine.shared.snapshotJSON()

        case "stopSession":
            SafetyMonitor.shared.triggerStop(code: .userStoppedSession, banner: "Stopped via API")
            return .object(["stopped": .bool(true)])

        case "resetState":
            SafetyMonitor.shared.resetStop()
            let resetWid: CGWindowID? = params["windowId"]?.intValue.flatMap { $0 > 0 ? CGWindowID($0) : nil }
            AXTreeEngine.shared.reset(bundleId: params["app"]?.stringValue, windowId: resetWid)
            return .object(["reset": .bool(true)])

        case "authorizeApp":
            guard let appQuery = params["app"]?.stringValue else {
                throw ServiceError(.invalidParams, "authorizeApp requires 'app' string.")
            }
            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: false)
            try PolicyEngine.shared.authorize(bundleId: resolved.bundleId, displayName: resolved.displayName, headless: headless)
            return .object([
                "ok": .bool(true),
                "id": .string(resolved.bundleId),
                "displayName": .string(resolved.displayName),
                "pid": .int(Int(resolved.pid)),
            ])

        case "listWindows":
            guard let appQuery = params["app"]?.stringValue else {
                throw ServiceError(.invalidParams, "listWindows requires 'app' string.")
            }
            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: false)
            try PolicyEngine.shared.authorize(bundleId: resolved.bundleId, displayName: resolved.displayName, headless: headless)
            let windows = try AXTreeEngine.shared.listWindows(app: resolved)
            return .object([
                "app": .string(resolved.bundleId),
                "displayName": .string(resolved.displayName),
                "count": .int(windows.count),
                "windows": .array(windows.map { $0.toJSON() }),
            ])

        case "listApps":
            let includeInstalled = params["includeInstalled"]?.boolValue ?? true
            return .array(AppResolver.listApps(includeInstalled: includeInstalled))

        case "launchApp":
            guard let appQuery = params["app"]?.stringValue else {
                throw ServiceError(.invalidParams, "launchApp requires 'app' string.")
            }
            let activate = params["activate"]?.boolValue ?? false
            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: activate)
            return .object([
                "id": .string(resolved.bundleId),
                "displayName": .string(resolved.displayName),
                "path": resolved.bundlePath.map { .string($0) } ?? .null,
                "pid": .int(Int(resolved.pid)),
            ])

        case "getAppState":
            guard let appQuery = params["app"]?.stringValue else {
                throw ServiceError(.invalidParams, "getAppState requires 'app' string.")
            }
            let windowId: CGWindowID? = params["windowId"]?.intValue.flatMap { $0 > 0 ? CGWindowID($0) : nil }
            let windowTitleFilter = params["windowTitle"]?.stringValue
            let disableDiff = params["disableDiff"]?.boolValue ?? false
            let includeScreenshot = params["includeScreenshot"]?.boolValue ?? false
            let annotate = params["annotate"]?.boolValue ?? false
            let maxNodes = params["maxNodes"]?.intValue ?? 900
            let noWait = params["noWait"]?.boolValue ?? false

            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: false)
            try PolicyEngine.shared.authorize(bundleId: resolved.bundleId, displayName: resolved.displayName, headless: headless)

            try SafetyMonitor.shared.beginControl(appName: resolved.displayName)
            defer { SafetyMonitor.shared.endControl() }

            if !noWait {
                try ActionSettler.shared.waitIfNeeded(app: resolved)
            }

            let ax = try AXTreeEngine.shared.capture(
                app: resolved,
                windowId: windowId,
                windowTitle: windowTitleFilter,
                disableDiff: disableDiff,
                maxNodes: maxNodes
            )
            HUDOverlayController.shared.attachLivePIP(app: resolved, windowId: ax.windowId ?? windowId)
            var screenshotVal: JSONValue = .null
            if includeScreenshot {
                let shot = try ScreenshotEngine.shared.captureAppWindow(app: resolved, windowId: ax.windowId ?? windowId, annotate: annotate)
                screenshotVal = shot.toJSON()
            }

            let widJson: JSONValue = ax.windowId.map { .int(Int($0)) } ?? .null
            let urlJson: JSONValue = ax.observedUrl.map { .string($0) } ?? .null
            let boundsJson: JSONValue = .object([
                "x": .double(ax.windowFrame.origin.x),
                "y": .double(ax.windowFrame.origin.y),
                "width": .double(ax.windowFrame.width),
                "height": .double(ax.windowFrame.height),
            ])
            return .object([
                "app": .string(ax.bundleId),
                "displayName": .string(ax.displayName),
                "snapshotId": .string(ax.snapshotId),
                "windowId": widJson,
                "windowCount": .int(ax.windowCount),
                "windowTitle": .string(ax.windowTitle),
                "windowBounds": boundsJson,
                "text": .string(ax.outputText),
                "isDiff": .bool(ax.isDiff),
                "nodeCount": .int(ax.nodeCount),
                "truncated": .bool(ax.truncated),
                "observedUrl": urlJson,
                "screenshot": screenshotVal,
            ])

        case "getScreenshot":
            guard let appQuery = params["app"]?.stringValue else {
                throw ServiceError(.invalidParams, "getScreenshot requires 'app' string.")
            }
            let windowId: CGWindowID? = params["windowId"]?.intValue.flatMap { $0 > 0 ? CGWindowID($0) : nil }
            let annotate = params["annotate"]?.boolValue ?? false
            let fullScreen = params["fullScreen"]?.boolValue ?? false
            let maxWidth = params["maxWidth"]?.intValue ?? 1440
            let noWait = params["noWait"]?.boolValue ?? false

            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: false)
            try PolicyEngine.shared.authorize(bundleId: resolved.bundleId, displayName: resolved.displayName, headless: headless)

            try SafetyMonitor.shared.beginControl(appName: resolved.displayName)
            defer { SafetyMonitor.shared.endControl() }
            HUDOverlayController.shared.attachLivePIP(app: resolved, windowId: windowId)

            if !noWait {
                try ActionSettler.shared.waitIfNeeded(app: resolved)
            }
            // Refresh cached AX elements if annotating and cache is empty
            if annotate && AXTreeEngine.shared.cachedElements(bundleId: resolved.bundleId, windowId: windowId).isEmpty {
                _ = try? AXTreeEngine.shared.capture(app: resolved, windowId: windowId, disableDiff: true)
            }

            let shot = try ScreenshotEngine.shared.captureAppWindow(
                app: resolved,
                windowId: windowId,
                annotate: annotate,
                fullScreen: fullScreen,
                maxWidth: maxWidth
            )
            return shot.toJSON()

        case "ocr":
            let languages = params["languages"]?.arrayValue?.compactMap { $0.stringValue }
                ?? ["zh-Hans", "en-US", "zh-Hant"]
            let region: CGRect?
            if let reg = params["region"]?.arrayValue, reg.count == 4,
               let rx = reg[0].doubleValue, let ry = reg[1].doubleValue,
               let rw = reg[2].doubleValue, let rh = reg[3].doubleValue {
                region = CGRect(x: rx, y: ry, width: rw, height: rh)
            } else {
                region = nil
            }

            if let imagePath = params["imagePath"]?.stringValue, !imagePath.isEmpty {
                return try ScreenshotEngine.shared.ocrImageFile(imagePath: imagePath, region: region, languages: languages)
            }

            guard let appQuery = params["app"]?.stringValue else {
                throw ServiceError(.invalidParams, "ocr requires either 'app' or 'imagePath'.")
            }
            let windowId: CGWindowID? = params["windowId"]?.intValue.flatMap { $0 > 0 ? CGWindowID($0) : nil }
            let fullScreen = params["fullScreen"]?.boolValue ?? false
            let noWait = params["noWait"]?.boolValue ?? false

            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: false)
            try PolicyEngine.shared.authorize(bundleId: resolved.bundleId, displayName: resolved.displayName, headless: headless)

            try SafetyMonitor.shared.beginControl(appName: resolved.displayName)
            defer { SafetyMonitor.shared.endControl() }
            HUDOverlayController.shared.attachLivePIP(app: resolved, windowId: windowId)

            if !noWait {
                try ActionSettler.shared.waitIfNeeded(app: resolved)
            }
            return try ScreenshotEngine.shared.ocrAppWindow(
                app: resolved,
                windowId: windowId,
                region: region,
                languages: languages,
                fullScreen: fullScreen
            )

        case "performAction":
            guard let appQuery = params["app"]?.stringValue,
                  let actionObj = params["action"]?.objectValue,
                  let actionType = actionObj["type"]?.stringValue else {
                throw ServiceError(.invalidParams, "performAction requires 'app' and 'action: { type, ... }'.")
            }
            let windowId: CGWindowID? = (actionObj["windowId"]?.intValue ?? params["windowId"]?.intValue).flatMap { $0 > 0 ? CGWindowID($0) : nil }

            let resolved = try AppResolver.resolveAndLaunch(appQuery: appQuery, activate: false)
            try PolicyEngine.shared.authorize(bundleId: resolved.bundleId, displayName: resolved.displayName, headless: headless)

            try SafetyMonitor.shared.beginControl(appName: resolved.displayName)
            defer { SafetyMonitor.shared.endControl() }
            HUDOverlayController.shared.attachLivePIP(app: resolved, windowId: windowId)

            let outcome = try executeAction(app: resolved, windowId: windowId, type: actionType, action: actionObj)
            return outcome.toJSON(app: resolved.bundleId, action: actionType)

        default:
            throw ServiceError(.methodNotFound, "Unknown RPC method '\(method)'.")
        }
    }

    private func executeAction(app: ResolvedApp, windowId: CGWindowID?, type: String, action: [String: JSONValue]) throws -> ActionOutcome {
        let background = action["background"]?.boolValue ?? true
        let deliveryMode = DeliveryMode.resolve(raw: action["deliveryMode"]?.stringValue, background: background)
        let confirmDangerous = action["confirmDangerous"]?.boolValue ?? false
        let elementIndex = action["elementIndex"]?.intValue
        let elementToken = action["elementToken"]?.stringValue

        switch type {
        case "click":
            return try InputEngine.shared.click(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                x: action["x"]?.doubleValue,
                y: action["y"]?.doubleValue,
                coordinateSpace: action["coordinateSpace"]?.stringValue ?? "window",
                mouseButton: action["mouseButton"]?.stringValue ?? "left",
                clickCount: action["clickCount"]?.intValue ?? 1,
                modifierKey: action["key"]?.stringValue,
                durationMs: action["durationMs"]?.doubleValue,
                useAXPress: action["useAXPress"]?.boolValue,
                deliveryMode: deliveryMode,
                confirmDangerous: confirmDangerous,
                headless: headless
            )

        case "hover":
            return try InputEngine.shared.hover(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                x: action["x"]?.doubleValue,
                y: action["y"]?.doubleValue,
                coordinateSpace: action["coordinateSpace"]?.stringValue ?? "window",
                deliveryMode: deliveryMode
            )

        case "drag":
            guard let fx = action["fromX"]?.doubleValue,
                  let fy = action["fromY"]?.doubleValue,
                  let tx = action["toX"]?.doubleValue,
                  let ty = action["toY"]?.doubleValue else {
                throw ServiceError(.invalidParams, "drag requires fromX, fromY, toX, toY.")
            }
            return try InputEngine.shared.drag(
                app: app,
                windowId: windowId,
                fromX: fx,
                fromY: fy,
                toX: tx,
                toY: ty,
                coordinateSpace: action["coordinateSpace"]?.stringValue ?? "window",
                durationMs: action["durationMs"]?.doubleValue ?? 320,
                steps: action["steps"]?.intValue ?? 18,
                deliveryMode: deliveryMode
            )

        case "scroll":
            guard let dir = action["direction"]?.stringValue else {
                throw ServiceError(.invalidParams, "scroll requires direction (up, down, left, right).")
            }
            return try InputEngine.shared.scroll(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                x: action["x"]?.doubleValue,
                y: action["y"]?.doubleValue,
                coordinateSpace: action["coordinateSpace"]?.stringValue ?? "window",
                direction: dir,
                pages: action["pages"]?.doubleValue ?? 1.0,
                pixels: action["pixels"]?.doubleValue,
                deliveryMode: deliveryMode
            )

        case "setValue":
            guard (elementIndex != nil || elementToken != nil),
                  let value = action["value"]?.stringValue else {
                throw ServiceError(.invalidParams, "setValue requires elementIndex (or elementToken) and value.")
            }
            return try InputEngine.shared.setValue(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                value: value,
                deliveryMode: deliveryMode
            )

        case "selectText":
            guard (elementIndex != nil || elementToken != nil),
                  let text = action["text"]?.stringValue else {
                throw ServiceError(.invalidParams, "selectText requires elementIndex (or elementToken) and text.")
            }
            return try InputEngine.shared.selectText(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                text: text,
                prefix: action["prefix"]?.stringValue,
                suffix: action["suffix"]?.stringValue,
                selectionType: action["selectionType"]?.stringValue ?? "text",
                deliveryMode: deliveryMode
            )

        case "performSecondaryAction":
            guard (elementIndex != nil || elementToken != nil),
                  let act = action["action"]?.stringValue else {
                throw ServiceError(.invalidParams, "performSecondaryAction requires elementIndex (or elementToken) and action.")
            }
            return try InputEngine.shared.performSecondaryAction(
                app: app,
                windowId: windowId,
                elementIndex: elementIndex,
                elementToken: elementToken,
                action: act,
                deliveryMode: deliveryMode,
                confirmDangerous: confirmDangerous,
                headless: headless
            )

        case "paste":
            guard let text = action["text"]?.stringValue else {
                throw ServiceError(.invalidParams, "paste requires text.")
            }
            return try InputEngine.shared.paste(
                app: app,
                windowId: windowId,
                text: text,
                format: action["format"]?.stringValue ?? "text",
                restoreClipboard: action["restoreClipboard"]?.boolValue ?? true,
                deliveryMode: deliveryMode
            )

        case "typeText":
            guard let text = action["text"]?.stringValue else {
                throw ServiceError(.invalidParams, "typeText requires text.")
            }
            return try InputEngine.shared.typeText(
                app: app,
                windowId: windowId,
                text: text,
                elementIndex: elementIndex,
                elementToken: elementToken,
                deliveryMode: deliveryMode
            )

        case "pressKey":
            guard let key = action["key"]?.stringValue else {
                throw ServiceError(.invalidParams, "pressKey requires key.")
            }
            return try InputEngine.shared.pressKey(
                app: app,
                windowId: windowId,
                key: key,
                durationMs: action["durationMs"]?.doubleValue,
                deliveryMode: deliveryMode
            )

        default:
            throw ServiceError(.invalidParams, "Unsupported action type '\(type)'.")
        }
    }
}
