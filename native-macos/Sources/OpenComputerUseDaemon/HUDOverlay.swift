import AppKit
import Foundation

final class HUDOverlayController: NSObject {
    static let shared = HUDOverlayController()

    private var statusItem: NSStatusItem?
    private var hudPanel: NSPanel?
    private var hudLabel: NSTextField?
    private var hudDot: NSView?
    private var hideTimer: Timer?
    private var isHeadless = false

    private override init() {
        super.init()
    }

    func setup(headless: Bool) {
        self.isHeadless = headless
        VirtualCursorController.shared.configure(headless: headless)
        LivePIPController.shared.configure(headless: headless)
        guard !headless else { return }

        DispatchQueue.main.async {
            self.setupStatusItem()
            self.setupHUDPanel()
            self.rebuildMenu()
        }

        SafetyMonitor.shared.onStateChanged = { [weak self] controlling, appName, stoppedBanner in
            DispatchQueue.main.async {
                self?.updateHUD(controlling: controlling, appName: appName, stoppedBanner: stoppedBanner)
                self?.rebuildMenu()
            }
        }

        PolicyEngine.shared.onPolicyChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.rebuildMenu()
            }
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let img = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Open Computer Use") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "OCU"
            }
            button.toolTip = "Open Computer Use"
        }
        self.statusItem = item
    }

    private func setupHUDPanel() {
        let width: CGFloat = 390
        let height: CGFloat = 38
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = false

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = height / 2
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let dot = NSView(frame: NSRect(x: 16, y: (height - 10) / 2, width: 10, height: 10))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = NSColor.systemBlue.cgColor
        effect.addSubview(dot)
        self.hudDot = dot

        let label = NSTextField(labelWithString: "Open Computer Use is active · Esc to stop")
        label.frame = NSRect(x: 34, y: 9, width: width - 108, height: 20)
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        effect.addSubview(label)
        self.hudLabel = label

        let stopBtn = NSButton(title: "Stop", target: self, action: #selector(handleStopClick))
        stopBtn.frame = NSRect(x: width - 66, y: 7, width: 54, height: 24)
        stopBtn.bezelStyle = .rounded
        stopBtn.controlSize = .small
        stopBtn.contentTintColor = .systemRed
        effect.addSubview(stopBtn)

        panel.contentView = effect
        self.hudPanel = panel
    }

    private func positionHUD() {
        guard let panel = hudPanel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let x = vf.midX - panel.frame.width / 2
        let y = vf.maxY - panel.frame.height - 10
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func updateHUD(controlling: Bool, appName: String?, stoppedBanner: String?) {
        guard !isHeadless, let panel = hudPanel else { return }
        hideTimer?.invalidate()
        hideTimer = nil

        if let stopped = stoppedBanner {
            PowerAssertionGuard.shared.setActive(false)
            LivePIPController.shared.setBusy(false)
            LivePIPController.shared.hideAndStop()
            VirtualCursorController.shared.hideImmediately()
            hudDot?.layer?.backgroundColor = NSColor.systemOrange.cgColor
            hudLabel?.stringValue = "Open Computer Use · \(stopped)"
            positionHUD()
            panel.orderFrontRegardless()
            hideTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak panel] _ in
                panel?.orderOut(nil)
            }
            return
        }

        PowerAssertionGuard.shared.setActive(controlling)
        LivePIPController.shared.setBusy(controlling)

        // When the floating Live PiP card is active & permitted, let it serve as the clean primary HUD
        // (matching Codex's minimal unobtrusive overlay); fall back to the top pill bar otherwise.
        if LivePIPController.shared.isEnabled && Permissions.hasScreenRecording() {
            panel.orderOut(nil)
            return
        }

        if controlling {
            hudDot?.layer?.backgroundColor = NSColor.systemBlue.cgColor
            let target = appName ?? "macOS"
            hudLabel?.stringValue = "Open Computer Use controlling \(target) · Esc to stop"
            positionHUD()
            panel.orderFrontRegardless()
        } else {
            hideTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak panel] _ in
                panel?.orderOut(nil)
            }
        }
    }

    /// Opens or updates the Codex-style floating Live PiP mini preview window for `app` (and optional pinned window).
    func attachLivePIP(app: ResolvedApp, windowId: CGWindowID? = nil) {
        guard !isHeadless else { return }
        LivePIPController.shared.attach(app: app, windowId: windowId)
    }

    /// Pre-click curved cursor glide: starts gliding the virtual pointer to `cgPoint`
    /// right before dispatching the click and sleeps briefly (~85–145ms when visible, 0ms headless)
    /// so the visual cursor arrives smoothly on target right as the click lands.
    func prepareClickGlide(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .move)
        let showOnScreen = !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint)
        if showOnScreen {
            VirtualCursorController.shared.moveTo(cgPoint: cgPoint)
        }
        let est = VirtualCursorController.shared.estimatedGlideDuration(to: cgPoint)
        let waitSec = max(0.08, min(0.15, est * 0.78))
        Thread.sleep(forTimeInterval: waitSec)
    }

    /// Fires the tactile click nod + frosted white ripple right as the click executes.
    func triggerClickPulse(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .pulseClick)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.pulseClickOnly(at: cgPoint)
        }
    }

    /// Glides the floating virtual pointer arrow to `cgPoint` (inside PiP and on visible target window)
    /// and triggers a frosted click pulse.
    func showClickIndicator(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .click)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.clickAt(cgPoint: cgPoint)
        }
    }

    func moveVirtualCursor(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .move)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.moveTo(cgPoint: cgPoint)
        }
    }

    func showDragStart(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .dragStart)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.dragStart(cgPoint: cgPoint)
        }
    }

    func showDragMove(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .dragMove)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.dragMove(cgPoint: cgPoint)
        }
    }

    func showDragEnd(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .dragEnd)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.dragEnd(cgPoint: cgPoint)
        }
    }

    func showScrollIndicator(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        let pipHandled = LivePIPController.shared.updateCursor(cgPoint: cgPoint, kind: .move)
        if !pipHandled || LivePIPController.shared.isTargetWindowVisibleAt(cgPoint: cgPoint) {
            VirtualCursorController.shared.scrollAt(cgPoint: cgPoint)
        }
    }

    private func rebuildMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        let state = SafetyMonitor.shared.isCurrentlyControlling()
        let perms = Permissions.snapshot()
        let policyMode = PolicyEngine.shared.currentMode

        let titleStr = state.controlling
            ? "● Controlling: \(state.appName ?? "App")"
            : "○ Open Computer Use Ready (Idle)"
        let statusEntry = NSMenuItem(title: titleStr, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        let stopItem = NSMenuItem(title: "Emergency Stop (Esc)", action: #selector(handleStopClick), keyEquivalent: "")
        stopItem.target = self
        menu.addItem(stopItem)

        let pipItem = NSMenuItem(title: "Show Live PiP Preview Window", action: #selector(handleTogglePIP), keyEquivalent: "")
        pipItem.target = self
        pipItem.state = LivePIPController.shared.isEnabled ? .on : .off
        menu.addItem(pipItem)

        menu.addItem(.separator())

        let axItem = NSMenuItem(
            title: perms.accessibility ? "Accessibility: Granted ✓" : "Grant Accessibility Permission…",
            action: #selector(handleGrantAccessibility),
            keyEquivalent: ""
        )
        axItem.target = self
        menu.addItem(axItem)

        let srItem = NSMenuItem(
            title: perms.screenRecording ? "Screen Recording: Granted ✓" : "Grant Screen Recording Permission…",
            action: #selector(handleGrantScreenRecording),
            keyEquivalent: ""
        )
        srItem.target = self
        menu.addItem(srItem)

        menu.addItem(.separator())

        let policyMenu = NSMenu()
        let modes: [(PolicyMode, String)] = [
            (.prompt, "Ask Per App (Recommended)"),
            (.allowAll, "Allow All Apps (Except Protected)"),
            (.allowlist, "Strict Allowlist (~/.open-computer-use/policy.json)"),
        ]
        for (mode, label) in modes {
            let mItem = NSMenuItem(title: label, action: #selector(handleSelectPolicyMode(_:)), keyEquivalent: "")
            mItem.target = self
            mItem.representedObject = mode.rawValue
            mItem.state = (mode == policyMode) ? .on : .off
            policyMenu.addItem(mItem)
        }
        let policyParent = NSMenuItem(title: "App Approval Policy", action: nil, keyEquivalent: "")
        policyParent.submenu = policyMenu
        menu.addItem(policyParent)

        let clearItem = NSMenuItem(title: "Clear Session Approvals", action: #selector(handleClearSessionApprovals), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let openDirItem = NSMenuItem(title: "Reveal Data Folder in Finder", action: #selector(handleOpenDataDir), keyEquivalent: "")
        openDirItem.target = self
        menu.addItem(openDirItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Open Computer Use", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
    }

    @objc private func handleStopClick() {
        SafetyMonitor.shared.triggerStop(code: .userStoppedSession, banner: "Stopped by user")
    }

    @objc private func handleTogglePIP() {
        LivePIPController.shared.setEnabled(!LivePIPController.shared.isEnabled)
        rebuildMenu()
    }

    @objc private func handleGrantAccessibility() {
        _ = Permissions.hasAccessibility(prompt: true)
        Permissions.openAccessibilitySettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.rebuildMenu()
        }
    }

    @objc private func handleGrantScreenRecording() {
        _ = Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.rebuildMenu()
        }
    }

    @objc private func handleSelectPolicyMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = PolicyMode(rawValue: raw) else { return }
        PolicyEngine.shared.setMode(mode)
    }

    @objc private func handleClearSessionApprovals() {
        PolicyEngine.shared.clearSessionApprovals()
    }

    @objc private func handleOpenDataDir() {
        OpenCUAPaths.ensureDirectories()
        NSWorkspace.shared.open(OpenCUAPaths.rootDir)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
