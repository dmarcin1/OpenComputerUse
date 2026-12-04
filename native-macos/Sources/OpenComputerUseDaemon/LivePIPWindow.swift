import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import ScreenCaptureKit

/// Non-activating borderless floating panel that supports dragging, double-click to focus,
/// and magnetic corner/edge snapping without ever stealing keyboard focus.
private final class LivePIPPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var onDragFinished: (() -> Void)?
    private var dragStartOrigin: NSPoint = .zero

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            dragStartOrigin = frame.origin
        }
        super.sendEvent(event)
        if event.type == .leftMouseUp {
            let moved = hypot(frame.origin.x - dragStartOrigin.x, frame.origin.y - dragStartOrigin.y)
            if moved > 4.0 {
                onDragFinished?()
            }
        }
    }
}

/// Circular translucent frosted control button (× stop / ⤢ focus) that accepts
/// first mouse click immediately without activating the panel.
private final class PIPCircleButton: NSButton {
    private var hoverTracking: NSTrackingArea?
    private var isHovered = false

    init(symbolName: String, tooltip: String, target: AnyObject?, action: Selector?) {
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 26))
        self.title = ""
        self.isBordered = false
        self.bezelStyle = .regularSquare
        self.target = target
        self.action = action
        self.toolTip = tooltip
        self.wantsLayer = true
        self.layer?.cornerRadius = 13
        self.layer?.borderWidth = 1.0
        updateStyle()

        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg) {
            self.image = sym
            self.imagePosition = .imageOnly
            self.contentTintColor = NSColor.white.withAlphaComponent(0.95)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTracking {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateStyle()
    }

    private func updateStyle() {
        layer?.backgroundColor = NSColor(white: isHovered ? 0.26 : 0.13, alpha: isHovered ? 0.88 : 0.66).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.42 : 0.22).cgColor
    }
}

/// Content view for the Codex-style floating PiP live preview card:
/// - Zero-copy IOSurface live video layer (100% unobstructed when not hovered)
/// - Embedded curved-arc frosted virtual pointer arrow + click tilt & ripple
/// - Hover-revealed frosted top bar (× stop, ⤢ bring to front, compact app pill)
/// - Double-click anywhere on preview to jump directly to the background app
/// - Subtle breathing active border glow while AI is working
private final class LivePIPContentView: NSView {
    private let cardLayer = CALayer()
    private let videoLayer = CALayer()
    private let rippleLayer = CAShapeLayer()
    private let cursorLayer = CALayer()
    private let borderLayer = CALayer()
    private let activeGlowLayer = CALayer()

    private let chromeOverlay = NSView()
    private let topVignette = CAGradientLayer()
    private let closeButton: PIPCircleButton
    private let focusButton: PIPCircleButton
    private let titlePill = NSView()
    private let titleDot = NSView()
    private let titleLabel = NSTextField(labelWithString: "")

    private var hoverTracking: NSTrackingArea?
    private var isHovered = false
    private var peekWorkItem: DispatchWorkItem?

    private var cursorVisible = false
    private var cursorPos: CGPoint = .zero
    private var cursorScale: CGFloat = 0.78
    private var cursorHideWorkItem: DispatchWorkItem?
    private var clickRippleWorkItem: DispatchWorkItem?
    private var isBusyGlowing = false

    var onCloseClicked: (() -> Void)?
    var onFocusClicked: (() -> Void)?

    override init(frame frameRect: NSRect) {
        self.closeButton = PIPCircleButton(
            symbolName: "xmark",
            tooltip: "Stop & Dismiss Preview (Esc)",
            target: nil,
            action: nil
        )
        self.focusButton = PIPCircleButton(
            symbolName: "macwindow.on.rectangle",
            tooltip: "Bring Window to Front (Double-Click)",
            target: nil,
            action: nil
        )
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        setupLayers()
        setupControls()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onFocusClicked?()
            return
        }
        super.mouseDown(with: event)
    }

    private func setupLayers() {
        guard let root = layer else { return }

        cardLayer.frame = bounds
        cardLayer.cornerRadius = 16
        cardLayer.masksToBounds = true
        cardLayer.backgroundColor = NSColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.94).cgColor
        root.addSublayer(cardLayer)

        videoLayer.frame = bounds
        videoLayer.contentsGravity = .resizeAspectFill
        videoLayer.backgroundColor = NSColor.clear.cgColor
        cardLayer.addSublayer(videoLayer)

        rippleLayer.frame = bounds
        rippleLayer.fillColor = NSColor.white.withAlphaComponent(0.16).cgColor
        rippleLayer.strokeColor = NSColor.white.withAlphaComponent(0.82).cgColor
        rippleLayer.lineWidth = 1.6
        rippleLayer.opacity = 0
        cardLayer.addSublayer(rippleLayer)

        let canvas = VirtualCursorView.canvasSize
        let anchorX = VirtualCursorView.hotspotCocoa.x / canvas
        let anchorY = VirtualCursorView.hotspotCocoa.y / canvas
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: canvas, height: canvas)
        cursorLayer.anchorPoint = CGPoint(x: anchorX, y: anchorY)
        cursorLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        cursorLayer.contents = VirtualCursorView.renderCursorCGImage(scale: 2.0)
        cursorLayer.transform = CATransform3DMakeScale(cursorScale, cursorScale, 1.0)
        cursorLayer.opacity = 0
        cardLayer.addSublayer(cursorLayer)

        // Subtle breathing ice-white rim glow when AI is actively working
        activeGlowLayer.frame = bounds
        activeGlowLayer.cornerRadius = 16
        activeGlowLayer.borderWidth = 1.6
        activeGlowLayer.borderColor = NSColor(red: 0.72, green: 0.86, blue: 1.0, alpha: 0.65).cgColor
        activeGlowLayer.opacity = 0
        root.addSublayer(activeGlowLayer)

        borderLayer.frame = bounds
        borderLayer.cornerRadius = 16
        borderLayer.borderWidth = 1.0
        borderLayer.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        root.addSublayer(borderLayer)
    }

    private func setupControls() {
        chromeOverlay.wantsLayer = true
        chromeOverlay.layer?.cornerRadius = 16
        chromeOverlay.layer?.masksToBounds = true
        chromeOverlay.alphaValue = 0.0
        addSubview(chromeOverlay)

        topVignette.colors = [
            NSColor.black.withAlphaComponent(0.0).cgColor,
            NSColor.black.withAlphaComponent(0.50).cgColor,
        ]
        topVignette.startPoint = CGPoint(x: 0.5, y: 0.0)
        topVignette.endPoint = CGPoint(x: 0.5, y: 1.0)
        chromeOverlay.layer?.addSublayer(topVignette)

        closeButton.target = self
        closeButton.action = #selector(handleClose)
        chromeOverlay.addSubview(closeButton)

        focusButton.target = self
        focusButton.action = #selector(handleFocus)
        chromeOverlay.addSubview(focusButton)

        titlePill.wantsLayer = true
        titlePill.layer?.cornerRadius = 10
        titlePill.layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.66).cgColor
        titlePill.layer?.borderWidth = 0.75
        titlePill.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        titleDot.wantsLayer = true
        titleDot.layer?.cornerRadius = 3.0
        titleDot.layer?.backgroundColor = NSColor.systemBlue.cgColor
        titlePill.addSubview(titleDot)

        titleLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.94)
        titleLabel.lineBreakMode = .byTruncatingTail
        titlePill.addSubview(titleLabel)
        chromeOverlay.addSubview(titlePill)

        layoutSubviews()
    }

    override func layout() {
        super.layout()
        layoutSubviews()
    }

    private func layoutSubviews() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardLayer.frame = bounds
        videoLayer.frame = bounds
        rippleLayer.frame = bounds
        activeGlowLayer.frame = bounds
        borderLayer.frame = bounds
        chromeOverlay.frame = bounds
        topVignette.frame = CGRect(x: 0, y: max(0, bounds.height - 48), width: bounds.width, height: 48)
        CATransaction.commit()

        let topY = bounds.height - 35
        closeButton.frame = NSRect(x: 9, y: topY, width: 26, height: 26)
        focusButton.frame = NSRect(x: 41, y: topY, width: 26, height: 26)

        // Compact app name pill tucked cleanly at top-right (only shown when hovered/peeking)
        titleLabel.sizeToFit()
        let availW = bounds.width - 82
        if availW >= 46 {
            titlePill.isHidden = false
            let maxTextW = max(24, availW - 22)
            let textW = min(titleLabel.frame.width, maxTextW)
            let pillW = textW + 22
            titlePill.frame = NSRect(x: bounds.width - pillW - 9, y: topY + 3, width: pillW, height: 20)
            titleDot.frame = NSRect(x: 6.5, y: 7.0, width: 6.0, height: 6.0)
            titleLabel.frame = NSRect(x: 16, y: 3, width: textW, height: 14)
        } else {
            titlePill.isHidden = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTracking {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        peekWorkItem?.cancel()
        setChromeVisible(true, duration: 0.14)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        peekWorkItem?.cancel()
        setChromeVisible(false, duration: 0.24)
    }

    /// Briefly peeks the top glass controls on first appearance so users immediately discover
    /// `×` and `⤢`, then fades them out for a 100% clean Codex-style unobstructed view.
    func peekControlsBriefly() {
        peekWorkItem?.cancel()
        setChromeVisible(true, duration: 0.18)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isHovered else { return }
            self.setChromeVisible(false, duration: 0.35)
        }
        peekWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func setChromeVisible(_ visible: Bool, duration: TimeInterval) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            chromeOverlay.animator().alphaValue = visible ? 1.0 : 0.0
        }
    }

    /// Subtle breathing hairline border glow while AI is actively reading or acting.
    func setBusyGlowing(_ busy: Bool) {
        guard busy != isBusyGlowing else { return }
        isBusyGlowing = busy
        activeGlowLayer.removeAnimation(forKey: "busyPulse")
        if busy {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.15
            pulse.toValue = 0.72
            pulse.duration = 1.1
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            activeGlowLayer.opacity = 0.45
            activeGlowLayer.add(pulse, forKey: "busyPulse")
        } else {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = activeGlowLayer.presentation()?.opacity ?? activeGlowLayer.opacity
            fade.toValue = 0.0
            fade.duration = 0.35
            activeGlowLayer.opacity = 0.0
            activeGlowLayer.add(fade, forKey: "busyFadeOut")
        }
    }

    func setAppName(_ name: String) {
        titleLabel.stringValue = name
        layoutSubviews()
    }

    func updateFrame(surface: Any) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = surface
        CATransaction.commit()
    }

    func clearFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        cursorLayer.opacity = 0
        cursorVisible = false
        CATransaction.commit()
        setBusyGlowing(false)
    }

    /// Moves the embedded frosted pointer cursor along a natural cubic Bézier arc
    /// inside the PiP card using normalized top-left window coordinates u, v in [0, 1].
    func moveCursor(normalizedU u: CGFloat, normalizedV v: CGFloat, clickAfter: Bool, immediate: Bool = false) {
        cursorHideWorkItem?.cancel()
        clickRippleWorkItem?.cancel()

        let targetX = max(4, min(bounds.width - 4, u * bounds.width))
        let targetY = max(4, min(bounds.height - 4, (1.0 - v) * bounds.height))
        let target = CGPoint(x: targetX, y: targetY)

        let duration: TimeInterval
        if !cursorVisible {
            let entryPos = CGPoint(x: target.x + 12, y: target.y - 12)
            let traj = CursorMotionPath.compute(from: entryPos, to: target, maxArcOffset: 10.0, durationOverride: 0.14)
            duration = traj.duration

            let pathAnim = CAKeyframeAnimation(keyPath: "position")
            pathAnim.path = traj.makeCGPath()
            pathAnim.duration = duration
            pathAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

            let fadeAnim = CABasicAnimation(keyPath: "opacity")
            fadeAnim.fromValue = 0.0
            fadeAnim.toValue = 1.0
            fadeAnim.duration = duration

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.position = target
            cursorLayer.opacity = 1.0
            CATransaction.commit()

            cursorLayer.removeAnimation(forKey: "pipMove")
            cursorLayer.add(pathAnim, forKey: "pipMove")
            cursorLayer.add(fadeAnim, forKey: "pipFade")
            cursorVisible = true
        } else if immediate {
            duration = 0.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.removeAnimation(forKey: "pipMove")
            cursorLayer.position = target
            cursorLayer.opacity = 1.0
            CATransaction.commit()
        } else {
            let fromPos = cursorLayer.presentation()?.position ?? cursorPos
            let traj = CursorMotionPath.compute(from: fromPos, to: target, maxArcOffset: 20.0, durationScale: 0.92)
            duration = traj.duration

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.position = target
            cursorLayer.opacity = 1.0
            CATransaction.commit()

            if duration > 0.01 {
                let pathAnim = CAKeyframeAnimation(keyPath: "position")
                pathAnim.path = traj.makeCGPath()
                pathAnim.duration = duration
                pathAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                cursorLayer.removeAnimation(forKey: "pipMove")
                cursorLayer.add(pathAnim, forKey: "pipMove")
            }
        }

        cursorPos = target

        if clickAfter {
            let triggerRipple: () -> Void = { [weak self] in
                self?.playClickFeedback(at: target)
            }
            if duration <= 0.01 {
                triggerRipple()
            } else {
                let item = DispatchWorkItem(block: triggerRipple)
                clickRippleWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + duration * 0.78, execute: item)
            }
        }

        let hideItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = self.cursorLayer.opacity
            fade.toValue = 0.0
            fade.duration = 0.30
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.cursorLayer.opacity = 0.0
            self.cursorVisible = false
            CATransaction.commit()
            self.cursorLayer.add(fade, forKey: "pipHide")
        }
        cursorHideWorkItem = hideItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: hideItem)
    }

    func pulseClickAtCurrent(normalizedU u: CGFloat, normalizedV v: CGFloat) {
        let targetX = max(4, min(bounds.width - 4, u * bounds.width))
        let targetY = max(4, min(bounds.height - 4, (1.0 - v) * bounds.height))
        let target = CGPoint(x: targetX, y: targetY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.position = target
        cursorLayer.opacity = 1.0
        CATransaction.commit()
        cursorPos = target
        cursorVisible = true
        playClickFeedback(at: target)
    }

    func setCursorPressed(_ pressed: Bool) {
        let s = pressed ? cursorScale * 0.86 : cursorScale
        let anim = CABasicAnimation(keyPath: "transform.scale")
        anim.toValue = s
        anim.duration = 0.11
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.transform = CATransform3DMakeScale(s, s, 1.0)
        CATransaction.commit()
        cursorLayer.add(anim, forKey: "pipDragScale")
    }

    private func playClickFeedback(at center: CGPoint) {
        let s = cursorScale
        let scaleAnim = CAKeyframeAnimation(keyPath: "transform.scale")
        scaleAnim.values = [s, s * 0.84, s * 1.04, s]
        scaleAnim.keyTimes = [0.0, 0.34, 0.78, 1.0]
        scaleAnim.duration = 0.22
        scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let tiltAnim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        tiltAnim.values = [0.0, 0.105, -0.02, 0.0]
        tiltAnim.keyTimes = [0.0, 0.34, 0.78, 1.0]
        tiltAnim.duration = 0.22
        tiltAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        cursorLayer.removeAnimation(forKey: "pipClickScale")
        cursorLayer.removeAnimation(forKey: "pipClickTilt")
        cursorLayer.add(scaleAnim, forKey: "pipClickScale")
        cursorLayer.add(tiltAnim, forKey: "pipClickTilt")

        let startPath = CGPath(ellipseIn: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5), transform: nil)
        let endPath = CGPath(ellipseIn: CGRect(x: center.x - 13, y: center.y - 13, width: 26, height: 26), transform: nil)

        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = startPath
        pathAnim.toValue = endPath

        let opAnim = CABasicAnimation(keyPath: "opacity")
        opAnim.fromValue = 0.88
        opAnim.toValue = 0.0

        let wAnim = CABasicAnimation(keyPath: "lineWidth")
        wAnim.fromValue = 1.8
        wAnim.toValue = 0.5

        let group = CAAnimationGroup()
        group.animations = [pathAnim, opAnim, wAnim]
        group.duration = 0.32
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = true

        rippleLayer.removeAllAnimations()
        rippleLayer.path = endPath
        rippleLayer.opacity = 0
        rippleLayer.add(group, forKey: "pipRipple")
    }

    @objc private func handleClose() {
        onCloseClicked?()
    }

    @objc private func handleFocus() {
        onFocusClicked?()
    }
}

/// Manages Codex-style floating Picture-in-Picture (PiP) live window preview powered
/// by zero-copy ScreenCaptureKit `SCStream` (`IOSurface`), curved-arc virtual cursor,
/// magnetic corner snapping, double-click to focus, and real-time window bounds tracking.
final class LivePIPController: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = LivePIPController()

    private let streamQueue = DispatchQueue(label: "dev.opencomputeruse.pip.stream", qos: .userInteractive)
    private let stateLock = NSLock()

    private var isHeadless = false
    private(set) var isEnabled: Bool = true
    private(set) var isShowing: Bool = false

    private var panel: LivePIPPanel?
    private var contentView: LivePIPContentView?
    private var userSnappedOrigin: NSPoint?

    private var activeBundleId: String?
    private var activePid: pid_t = 0
    private var activeWindowID: CGWindowID = 0
    private var activeWindowFrame: CGRect = .zero
    private var activeDisplayName: String = ""
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestPixelBufferWindowID: CGWindowID = 0

    private var activeStream: SCStream?
    private var attachGeneration: UInt64 = 0
    private var idleTimer: Timer?
    private var boundsSyncTimer: Timer?
    private var hasPeekedControlsThisSession = false

    private override init() {
        super.init()
    }

    func configure(headless: Bool) {
        self.isHeadless = headless
    }

    func setEnabled(_ enabled: Bool) {
        self.isEnabled = enabled
        if !enabled {
            hideAndStop()
        }
    }

    func setBusy(_ busy: Bool) {
        guard !isHeadless else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contentView?.setBusyGlowing(busy)
            if busy {
                self?.resetIdleTimer()
            }
        }
    }

    /// Attaches the floating PiP mini live window to `app`'s pinned or primary window (zero focus steal).
    func attach(app: ResolvedApp, windowId: CGWindowID? = nil) {
        guard !isHeadless, isEnabled, Permissions.hasScreenRecording() else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.resetIdleTimer()

            let cachedFrame = AXTreeEngine.shared.cachedWindowFrame(bundleId: app.bundleId, windowId: windowId)
            let targetWid = (windowId != nil && windowId != 0)
                ? windowId!
                : (AXTreeEngine.shared.cachedWindowID(bundleId: app.bundleId, windowId: windowId) ?? 0)

            if self.isShowing,
               self.activeBundleId == app.bundleId,
               self.activePid == app.pid,
               self.activeStream != nil,
               (targetWid == 0 || targetWid == self.activeWindowID) {
                if let cf = cachedFrame, cf.width >= 40, cf.height >= 40 {
                    self.stateLock.lock()
                    self.activeWindowFrame = cf
                    self.stateLock.unlock()
                }
                return
            }

            self.attachGeneration &+= 1
            let gen = self.attachGeneration
            self.activeBundleId = app.bundleId
            self.activePid = app.pid
            self.activeDisplayName = app.displayName

            Task { [weak self] in
                await self?.startStreamForApp(
                    app: app,
                    preferredWindowID: targetWid,
                    preferredFrame: cachedFrame,
                    generation: gen
                )
            }
        }
    }

    enum CursorEventKind {
        case move
        case click
        case pulseClick
        case dragStart
        case dragMove
        case dragEnd
    }

    /// Updates the embedded curved-arc virtual cursor inside the PiP card.
    /// Returns true if PiP is actively displaying this target window.
    @discardableResult
    func updateCursor(cgPoint: CGPoint, kind: CursorEventKind) -> Bool {
        guard !isHeadless, isEnabled else { return false }

        stateLock.lock()
        let showing = isShowing
        let frame = activeWindowFrame
        stateLock.unlock()

        guard showing, frame.width >= 20, frame.height >= 20 else { return false }

        let u = (cgPoint.x - frame.origin.x) / frame.width
        let v = (cgPoint.y - frame.origin.y) / frame.height
        guard u >= -0.15, u <= 1.15, v >= -0.15, v <= 1.15 else { return false }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.resetIdleTimer()
            switch kind {
            case .move:
                self.contentView?.moveCursor(normalizedU: u, normalizedV: v, clickAfter: false)
            case .click:
                self.contentView?.moveCursor(normalizedU: u, normalizedV: v, clickAfter: true)
            case .pulseClick:
                self.contentView?.pulseClickAtCurrent(normalizedU: u, normalizedV: v)
            case .dragStart:
                self.contentView?.moveCursor(normalizedU: u, normalizedV: v, clickAfter: false)
                self.contentView?.setCursorPressed(true)
            case .dragMove:
                self.contentView?.moveCursor(normalizedU: u, normalizedV: v, clickAfter: false, immediate: true)
            case .dragEnd:
                self.contentView?.moveCursor(normalizedU: u, normalizedV: v, clickAfter: false, immediate: true)
                self.contentView?.setCursorPressed(false)
            }
        }
        return true
    }

    /// Checks whether `cgPoint` on the currently active PiP target window is visible
    /// on screen (not covered by another app's layer-0 window).
    func isTargetWindowVisibleAt(cgPoint: CGPoint) -> Bool {
        stateLock.lock()
        let pid = activePid
        let wid = activeWindowID
        let showing = isShowing
        stateLock.unlock()

        guard showing, pid > 0 else { return true }
        let myPid = ProcessInfo.processInfo.processIdentifier

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }

        for info in list {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue }
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if ownerPid == myPid { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.contains(cgPoint) else {
                continue
            }

            let infoWid = CGWindowID((info[kCGWindowNumber as String] as? UInt32) ?? 0)
            if ownerPid == pid && (wid == 0 || infoWid == wid) {
                return true
            }
            return false
        }
        return false
    }

    func hideAndStop() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.attachGeneration &+= 1
            self.idleTimer?.invalidate()
            self.idleTimer = nil
            self.boundsSyncTimer?.invalidate()
            self.boundsSyncTimer = nil
            self.hasPeekedControlsThisSession = false

            let streamToStop = self.activeStream
            self.activeStream = nil

            self.stateLock.lock()
            self.isShowing = false
            self.activeBundleId = nil
            self.activePid = 0
            self.activeWindowID = 0
            self.activeWindowFrame = .zero
            self.latestPixelBuffer = nil
            self.latestPixelBufferWindowID = 0
            self.stateLock.unlock()

            if let s = streamToStop {
                Task {
                    try? await s.stopCapture()
                }
            }

            guard let panel = self.panel, panel.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                panel.animator().alphaValue = 0.0
            }, completionHandler: {
                if !self.isShowing {
                    panel.orderOut(nil)
                    self.contentView?.clearFrame()
                }
            })
        }
    }

    // MARK: - SCStream Setup & Real-Time Window Bounds Sync

    private func startStreamForApp(
        app: ResolvedApp,
        preferredWindowID: CGWindowID,
        preferredFrame: CGRect?,
        generation: UInt64
    ) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            let candidates = content.windows.filter {
                $0.owningApplication?.processID == app.pid
                && $0.windowLayer == 0
                && $0.frame.width >= 40
                && $0.frame.height >= 40
            }

            let targetWin: SCWindow? = {
                if preferredWindowID != 0, let exact = candidates.first(where: { $0.windowID == preferredWindowID }) {
                    return exact
                }
                if let pf = preferredFrame,
                   let nearest = candidates.min(by: {
                       frameDist($0.frame, pf) < frameDist($1.frame, pf)
                   }) {
                    return nearest
                }
                return candidates.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
            }()

            guard let win = targetWin else { return }

            let pipSize = Self.computePIPSize(for: win.frame)
            let filter = SCContentFilter(desktopIndependentWindow: win)
            let cfg = SCStreamConfiguration()
            let backingScale: CGFloat = 2.0
            cfg.width = max(120, Int((pipSize.width * backingScale).rounded()))
            cfg.height = max(120, Int((pipSize.height * backingScale).rounded()))
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false
            cfg.scalesToFit = true
            cfg.queueDepth = 3

            let initialImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)

            let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
            try await newStream.startCapture()

            await MainActor.run {
                guard self.attachGeneration == generation, self.isEnabled, !self.isHeadless else {
                    Task { try? await newStream.stopCapture() }
                    return
                }

                let oldStream = self.activeStream
                self.activeStream = newStream
                if let old = oldStream {
                    Task { try? await old.stopCapture() }
                }

                self.stateLock.lock()
                self.activeWindowID = win.windowID
                self.activeWindowFrame = win.frame
                self.activePid = app.pid
                self.activeBundleId = app.bundleId
                self.isShowing = true
                self.stateLock.unlock()

                self.presentPanel(size: pipSize, appName: app.displayName, initialImage: initialImage)
                self.startBoundsSyncTimer()
                self.resetIdleTimer()
            }
        } catch {
            // Non-fatal: PiP preview must never break automation RPCs
        }
    }

    /// Lightweight `WindowBoundsObserver`: keeps `activeWindowFrame` and PiP aspect ratio
    /// synced if the target window is moved or resized mid-session.
    private func startBoundsSyncTimer() {
        boundsSyncTimer?.invalidate()
        let timer = Timer(timeInterval: 0.65, repeats: true) { [weak self] _ in
            self?.syncActiveWindowBounds()
        }
        RunLoop.main.add(timer, forMode: .common)
        boundsSyncTimer = timer
    }

    private func syncActiveWindowBounds() {
        stateLock.lock()
        let wid = activeWindowID
        let prevFrame = activeWindowFrame
        let showing = isShowing
        stateLock.unlock()

        guard showing, wid != 0 else { return }
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
              let info = list.first,
              let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
              let liveRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
              liveRect.width >= 40, liveRect.height >= 40 else {
            return
        }

        stateLock.lock()
        activeWindowFrame = liveRect
        stateLock.unlock()

        // If aspect ratio changed significantly (>8%), smoothly resize PiP card to match
        let oldAspect = prevFrame.height > 0 ? prevFrame.width / prevFrame.height : 1.0
        let newAspect = liveRect.width / liveRect.height
        if abs(oldAspect - newAspect) / max(0.01, oldAspect) > 0.08,
           let panel = self.panel, panel.isVisible {
            let newSize = Self.computePIPSize(for: liveRect)
            let snapped = Self.snapOrigin(panel.frame.origin, size: newSize, on: panel.screen ?? NSScreen.main)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(NSRect(origin: snapped, size: newSize), display: true)
            }
        }
    }

    private func frameDist(_ a: CGRect, _ b: CGRect) -> Double {
        abs(a.origin.x - b.origin.x) + abs(a.origin.y - b.origin.y)
            + abs(a.width - b.width) + abs(a.height - b.height)
    }

    private static func computePIPSize(for windowFrame: CGRect) -> CGSize {
        let w = max(1.0, Double(windowFrame.width))
        let h = max(1.0, Double(windowFrame.height))
        let aspect = w / h

        if aspect < 0.85 {
            let targetH = 264.0
            let rawW = targetH * aspect
            let clampedW = max(136.0, min(198.0, rawW))
            let finalH = clampedW / aspect
            return CGSize(width: clampedW.rounded(), height: min(290.0, finalH).rounded())
        } else {
            let targetW = 286.0
            let rawH = targetW / aspect
            let clampedH = max(150.0, min(216.0, rawH))
            let finalW = clampedH * aspect
            return CGSize(width: min(320.0, finalW).rounded(), height: clampedH.rounded())
        }
    }

    /// Snaps a dragged PiP panel cleanly into screen bounds and magnetically pulls toward
    /// the nearest horizontal edge / corner when released near screen edges.
    private static func snapOrigin(_ raw: NSPoint, size: CGSize, on screen: NSScreen?) -> NSPoint {
        let vf = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 20

        let minX = vf.minX + margin
        let maxX = max(minX, vf.maxX - size.width - margin)
        let minY = vf.minY + margin
        let maxY = max(minY, vf.maxY - size.height - margin)

        var x = max(minX, min(maxX, raw.x))
        var y = max(minY, min(maxY, raw.y))

        // Magnetic snap to left/right and top/bottom corners if within 110pt
        let snapDist: CGFloat = 110
        if abs(x - minX) < snapDist {
            x = minX
        } else if abs(x - maxX) < snapDist {
            x = maxX
        }
        if abs(y - maxY) < snapDist {
            y = maxY
        } else if abs(y - minY) < snapDist {
            y = minY
        }

        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    private func snapPanelAfterDrag() {
        guard let panel = self.panel, panel.isVisible else { return }
        let targetOrigin = Self.snapOrigin(panel.frame.origin, size: panel.frame.size, on: panel.screen ?? NSScreen.main)
        userSnappedOrigin = targetOrigin
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrameOrigin(targetOrigin)
        }
    }

    private func presentPanel(size: CGSize, appName: String, initialImage: CGImage?) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let origin: NSPoint
        if let saved = userSnappedOrigin {
            origin = Self.snapOrigin(saved, size: size, on: screen)
        } else {
            origin = NSPoint(x: vf.minX + 24, y: vf.maxY - size.height - 20)
        }

        if panel == nil {
            let p = LivePIPPanel(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.onDragFinished = { [weak self] in
                self?.snapPanelAfterDrag()
            }

            let view = LivePIPContentView(frame: NSRect(origin: .zero, size: size))
            view.onCloseClicked = { [weak self] in
                self?.hideAndStop()
                SafetyMonitor.shared.triggerStop(code: .userStoppedSession, banner: "Stopped by user")
            }
            view.onFocusClicked = { [weak self] in
                self?.bringActiveAppToFront()
            }
            p.contentView = view
            p.alphaValue = 0.0

            self.panel = p
            self.contentView = view
        }

        guard let panel = self.panel, let view = self.contentView else { return }
        view.setAppName(appName)
        if let img = initialImage {
            view.updateFrame(surface: img)
        }

        let targetFrame = NSRect(origin: origin, size: size)
        if !panel.isVisible || panel.alphaValue < 0.05 {
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
            }
            if !hasPeekedControlsThisSession {
                hasPeekedControlsThisSession = true
                view.peekControlsBriefly()
            }
        } else {
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
                panel.animator().alphaValue = 1.0
            }
        }
    }

    private func bringActiveAppToFront() {
        stateLock.lock()
        let pid = activePid
        let bundleId = activeBundleId ?? ""
        stateLock.unlock()

        guard pid > 0, let running = NSRunningApplication(processIdentifier: pid) else { return }
        running.activate(options: [.activateAllWindows])
        if let axWin = AXTreeEngine.shared.cachedPrimaryWindow(bundleId: bundleId) {
            _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        }
    }

    private func resetIdleTimer() {
        idleTimer?.invalidate()
        // 12s idle window keeps PiP rock-steady across multi-turn AI thinking gaps without blinking
        idleTimer = Timer.scheduledTimer(withTimeInterval: 12.0, repeats: false) { [weak self] _ in
            self?.hideAndStop()
        }
    }

    // MARK: - Zero-Copy Visual Change Fingerprinting (For Sparse-AX / Qt / Canvas Verification)

    /// Samples a coarse 12x12 (144-cell) quantized RGB grid directly from the live SCStream
    /// CVPixelBuffer (< 0.1ms, zero focus steal, zero extra screenshot). Returns nil if PiP
    /// is not currently streaming `windowId`.
    func captureVisualGrid(windowId: CGWindowID?) -> [UInt32]? {
        stateLock.lock()
        let buf = latestPixelBuffer
        let bufWid = latestPixelBufferWindowID
        stateLock.unlock()

        guard let pixelBuffer = buf else { return nil }
        if let wid = windowId, wid != 0, bufWid != 0, bufWid != wid {
            return nil
        }

        let status = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard status == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= 24, height >= 24, bytesPerRow >= width * 4 else { return nil }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let cols = 12
        let rows = 12
        var grid = [UInt32]()
        grid.reserveCapacity(cols * rows)

        // Exclude top 8% (window titlebar/traffic lights) and sample 12x12 interior points
        for r in 0..<rows {
            let y = min(height - 1, Int(Double(height) * (0.08 + (Double(r) + 0.5) * 0.88 / Double(rows))))
            let rowOff = y * bytesPerRow
            for c in 0..<cols {
                let x = min(width - 1, Int(Double(width) * ((Double(c) + 0.5) / Double(cols))))
                let off = rowOff + x * 4
                // Quantize top 5 bits per channel to ignore subtle subpixel/compression jitter
                let b = UInt32(ptr[off] >> 3)
                let g = UInt32(ptr[off + 1] >> 3)
                let rCh = UInt32(ptr[off + 2] >> 3)
                grid.append((rCh << 10) | (g << 5) | b)
            }
        }
        return grid
    }

    /// Returns true if at least `minChangedCells` out of 144 grid cells changed,
    /// cleanly ignoring 1-2px blinking text carets while detecting real scrolls/clicks/UI updates.
    static func visualGridChanged(_ before: [UInt32]?, _ after: [UInt32]?, minChangedCells: Int = 3) -> Bool {
        guard let a = before, let b = after, a.count == b.count, !a.isEmpty else {
            return false
        }
        var diff = 0
        for i in 0..<a.count {
            if a[i] != b[i] {
                diff += 1
                if diff >= minChangedCells { return true }
            }
        }
        return false
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }

        stateLock.lock()
        self.latestPixelBuffer = pixelBuffer
        self.latestPixelBufferWindowID = self.activeWindowID
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.activeStream === stream else { return }
            self.contentView?.updateFrame(surface: ioSurface)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.activeStream === stream else { return }
            self.activeStream = nil
        }
    }
}
