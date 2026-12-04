import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Computes Codex-inspired natural curved cubic Bézier trajectories for virtual cursor motion.
/// Short hops travel straight and snappy; medium/long moves follow a subtle human-like arc
/// with spring-inspired deceleration.
enum CursorMotionPath {
    static let straightDistanceThreshold: CGFloat = 42.0

    struct Trajectory {
        let from: CGPoint
        let to: CGPoint
        let control1: CGPoint
        let control2: CGPoint
        let duration: TimeInterval
        let isCurved: Bool

        /// Evaluates position along the cubic Bézier curve for progress `t` in [0, 1].
        func point(at t: CGFloat) -> CGPoint {
            let u = 1.0 - t
            let tt = t * t
            let uu = u * u
            let uuu = uu * u
            let ttt = tt * t
            let x = uuu * from.x + 3 * uu * t * control1.x + 3 * u * tt * control2.x + ttt * to.x
            let y = uuu * from.y + 3 * uu * t * control1.y + 3 * u * tt * control2.y + ttt * to.y
            return CGPoint(x: x, y: y)
        }

        /// Builds a CoreGraphics path suitable for `CAKeyframeAnimation.path`.
        func makeCGPath() -> CGPath {
            let p = CGMutablePath()
            p.move(to: from)
            if isCurved {
                p.addCurve(to: to, control1: control1, control2: control2)
            } else {
                p.addLine(to: to)
            }
            return p
        }
    }

    /// Spring-inspired ease-out timing curve (quick energetic departure, silky cushioned landing).
    static func easeSpringOut(_ x: CGFloat) -> CGFloat {
        let t = max(0, min(1, x))
        // Smooth quintic-cubic blend closely matching critically damped spring response
        let inv = 1.0 - t
        return 1.0 - inv * inv * inv * (1.0 + 0.35 * t * inv)
    }

    static func compute(
        from: CGPoint,
        to: CGPoint,
        maxArcOffset: CGFloat = 34.0,
        durationScale: Double = 1.0,
        durationOverride: TimeInterval? = nil
    ) -> Trajectory {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let dist = hypot(dx, dy)

        let autoDuration: TimeInterval
        if dist < 2.0 {
            autoDuration = 0.0
        } else {
            let raw = (0.095 + Double(dist) / 2400.0) * durationScale
            autoDuration = max(0.095, min(0.24, raw))
        }
        let duration = durationOverride ?? autoDuration

        guard dist >= straightDistanceThreshold else {
            return Trajectory(
                from: from,
                to: to,
                control1: CGPoint(x: from.x + dx * 0.33, y: from.y + dy * 0.33),
                control2: CGPoint(x: from.x + dx * 0.66, y: from.y + dy * 0.66),
                duration: duration,
                isCurved: false
            )
        }

        // Unit perpendicular vector for gentle arc curvature
        let invDist = 1.0 / dist
        let perpX = -dy * invDist
        let perpY = dx * invDist

        // Natural arc direction: gently bow upward/outward based on horizontal direction
        let arcSign: CGFloat = (dx >= 0) ? -1.0 : 1.0
        let arcMag = min(maxArcOffset, dist * 0.13) * arcSign

        let c1 = CGPoint(
            x: from.x + dx * 0.30 + perpX * arcMag * 0.85,
            y: from.y + dy * 0.30 + perpY * arcMag * 0.85
        )
        let c2 = CGPoint(
            x: from.x + dx * 0.72 + perpX * arcMag * 0.65,
            y: from.y + dy * 0.72 + perpY * arcMag * 0.65
        )
        return Trajectory(
            from: from,
            to: to,
            control1: c1,
            control2: c2,
            duration: duration,
            isCurved: true
        )
    }
}

/// Custom CoreGraphics/CoreAnimation view rendering a rounded, frosted-outline
/// virtual pointer arrow (Codex / FogCursor glass pointer aesthetic) with a soft
/// luminous outer rim, smoked translucent interior, click nod, and subtle tip ripple.
final class VirtualCursorView: NSView {
    static let canvasSize: CGFloat = 72
    /// Hotspot position in top-left-origin canvas coordinates (where the rounded arrow tip sits).
    static let hotspotTopLeft = CGPoint(x: 24, y: 24)
    /// Hotspot position in AppKit bottom-left-origin view coordinates.
    static var hotspotCocoa: CGPoint {
        CGPoint(x: hotspotTopLeft.x, y: canvasSize - hotspotTopLeft.y)
    }

    private let cursorLayer = CALayer()
    private let rippleLayer = CAShapeLayer()
    private var isPressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setupLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        guard let root = layer else { return }

        rippleLayer.frame = bounds
        rippleLayer.fillColor = NSColor.white.withAlphaComponent(0.14).cgColor
        rippleLayer.strokeColor = NSColor.white.withAlphaComponent(0.78).cgColor
        rippleLayer.lineWidth = 1.8
        rippleLayer.opacity = 0
        root.addSublayer(rippleLayer)

        let anchorX = Self.hotspotCocoa.x / Self.canvasSize
        let anchorY = Self.hotspotCocoa.y / Self.canvasSize
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: Self.canvasSize, height: Self.canvasSize)
        cursorLayer.anchorPoint = CGPoint(x: anchorX, y: anchorY)
        cursorLayer.position = Self.hotspotCocoa
        cursorLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        cursorLayer.contents = Self.renderCursorCGImage(scale: 2.0)
        root.addSublayer(cursorLayer)
    }

    /// Triggers a tactile press bounce + subtle -6° click nod + translucent white ripple at the tip.
    func playClickFeedback() {
        CATransaction.begin()
        CATransaction.setDisableActions(false)

        let scaleAnim = CAKeyframeAnimation(keyPath: "transform.scale")
        scaleAnim.values = [1.0, 0.85, 1.03, 1.0]
        scaleAnim.keyTimes = [0.0, 0.34, 0.78, 1.0]
        scaleAnim.duration = 0.22
        scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let tiltAnim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        tiltAnim.values = [0.0, 0.105, -0.02, 0.0] // ~6° tactile click nod around tip
        tiltAnim.keyTimes = [0.0, 0.34, 0.78, 1.0]
        tiltAnim.duration = 0.22
        tiltAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        cursorLayer.removeAnimation(forKey: "clickScale")
        cursorLayer.removeAnimation(forKey: "clickTilt")
        cursorLayer.add(scaleAnim, forKey: "clickScale")
        cursorLayer.add(tiltAnim, forKey: "clickTilt")

        let center = Self.hotspotCocoa
        let startPath = CGPath(ellipseIn: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6), transform: nil)
        let endPath = CGPath(ellipseIn: CGRect(x: center.x - 16, y: center.y - 16, width: 32, height: 32), transform: nil)

        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = startPath
        pathAnim.toValue = endPath

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.85
        opacityAnim.toValue = 0.0

        let widthAnim = CABasicAnimation(keyPath: "lineWidth")
        widthAnim.fromValue = 2.0
        widthAnim.toValue = 0.6

        let group = CAAnimationGroup()
        group.animations = [pathAnim, opacityAnim, widthAnim]
        group.duration = 0.34
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = true

        rippleLayer.removeAllAnimations()
        rippleLayer.path = endPath
        rippleLayer.opacity = 0
        rippleLayer.add(group, forKey: "clickRipple")

        CATransaction.commit()
    }

    func setPressed(_ pressed: Bool) {
        guard pressed != isPressed else { return }
        isPressed = pressed
        let anim = CABasicAnimation(keyPath: "transform.scale")
        anim.fromValue = cursorLayer.presentation()?.value(forKeyPath: "transform.scale") ?? (pressed ? 1.0 : 0.88)
        anim.toValue = pressed ? 0.88 : 1.0
        anim.duration = 0.12
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        cursorLayer.transform = pressed
            ? CATransform3DMakeScale(0.88, 0.88, 1.0)
            : CATransform3DIdentity
        cursorLayer.add(anim, forKey: "pressScale")
    }

    static func buildDartPath(inCanvasWithHotspot tip: CGPoint) -> CGPath {
        let ox = tip.x - 2.6
        let oy = tip.y - 2.7

        let v0 = CGPoint(x: ox + 0.0, y: oy + 0.0)
        let v1 = CGPoint(x: ox + 22.8, y: oy + 9.2)
        let v2 = CGPoint(x: ox + 12.2, y: oy + 12.6)
        let v3 = CGPoint(x: ox + 8.6, y: oy + 23.0)

        let rTip: CGFloat = 2.7
        let rWing: CGFloat = 2.3
        let rNotch: CGFloat = 3.8

        let mid01 = CGPoint(x: (v0.x + v1.x) * 0.5, y: (v0.y + v1.y) * 0.5)
        let path = CGMutablePath()
        path.move(to: mid01)
        path.addArc(tangent1End: v1, tangent2End: v2, radius: rWing)
        path.addArc(tangent1End: v2, tangent2End: v3, radius: rNotch)
        path.addArc(tangent1End: v3, tangent2End: v0, radius: rWing)
        path.addArc(tangent1End: v0, tangent2End: v1, radius: rTip)
        path.closeSubpath()
        return path
    }

    static func renderCursorCGImage(scale: CGFloat = 2.0) -> CGImage? {
        let size = canvasSize
        let pxW = Int(size * scale)
        let pxH = Int(size * scale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

        let path = buildDartPath(inCanvasWithHotspot: hotspotTopLeft)

        // 1. Subtle dark drop shadow beneath the stroked silhouette (crisp separation on light UIs)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5),
            blur: 4.5,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36)
        )
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(red: 0.85, green: 0.86, blue: 0.89, alpha: 0.42))
        ctx.setLineWidth(3.2)
        ctx.strokePath()
        ctx.restoreGState()

        // 2. Soft frosted outer silver-white luminous rim
        ctx.saveGState()
        ctx.setShadow(
            offset: .zero,
            blur: 3.0,
            color: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.28)
        )
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(red: 0.88, green: 0.89, blue: 0.92, alpha: 0.38))
        ctx.setLineWidth(3.0)
        ctx.strokePath()
        ctx.restoreGState()

        // 3. Translucent smoked-glass interior fill
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let grad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 0.68),
                CGColor(red: 0.20, green: 0.20, blue: 0.23, alpha: 0.50),
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: hotspotTopLeft.x, y: hotspotTopLeft.y),
                end: CGPoint(x: hotspotTopLeft.x + 24, y: hotspotTopLeft.y + 24),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        // 4. Crisp bright white primary rim stroke
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 0.95))
        ctx.setLineWidth(1.65)
        ctx.strokePath()
        ctx.restoreGState()

        // 5. Subtle outer hairline sheen for frosted double-rim depth
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24))
        ctx.setLineWidth(2.6)
        ctx.strokePath()
        ctx.restoreGState()

        return ctx.makeImage()
    }
}

/// Manages a single persistent, non-activating, click-through floating virtual cursor
/// that glides along curved cubic Bézier arcs so users can follow AI actions effortlessly.
final class VirtualCursorController {
    static let shared = VirtualCursorController()

    private var isHeadless = false
    private var panel: NSPanel?
    private var cursorView: VirtualCursorView?
    private var isVisible = false
    private var currentCGPoint: CGPoint?
    private var hideTimer: Timer?
    private var motionTimer: Timer?
    private var activeTrajectory: CursorMotionPath.Trajectory?
    private var motionStartTime: CFTimeInterval = 0
    private var motionClickOnArrive = false

    private init() {}

    func configure(headless: Bool) {
        self.isHeadless = headless
    }

    /// Estimates how long gliding from the current cursor position to `cgPoint` will take,
    /// allowing action dispatchers to pace pre-click arrival smoothly.
    func estimatedGlideDuration(to cgPoint: CGPoint) -> TimeInterval {
        guard !isHeadless else { return 0 }
        let prev = currentCGPoint ?? CGPoint(x: cgPoint.x + 18, y: cgPoint.y + 18)
        return CursorMotionPath.compute(from: prev, to: cgPoint).duration
    }

    func moveTo(cgPoint: CGPoint, duration: TimeInterval? = nil) {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.startCurvedMotion(to: cgPoint, durationOverride: duration, clickOnArrive: false)
        }
    }

    func clickAt(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.startCurvedMotion(to: cgPoint, durationOverride: nil, clickOnArrive: true)
        }
    }

    func pulseClickOnly(at cgPoint: CGPoint) {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.ensurePanel()
            if let panel = self.panel, let origin = self.panelOrigin(for: cgPoint) {
                self.stopMotionTimer()
                panel.setFrameOrigin(origin)
                panel.alphaValue = 1.0
                panel.orderFrontRegardless()
                self.isVisible = true
                self.currentCGPoint = cgPoint
                self.cursorView?.playClickFeedback()
                self.scheduleAutoHide()
            }
        }
    }

    func dragStart(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.startCurvedMotion(to: cgPoint, durationOverride: 0.11, clickOnArrive: false)
            self.cursorView?.setPressed(true)
        }
    }

    func dragMove(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.stopMotionTimer()
            self.ensurePanel()
            guard let panel = self.panel, let origin = self.panelOrigin(for: cgPoint) else { return }
            self.cancelHideTimer()
            if !self.isVisible {
                panel.alphaValue = 1.0
                panel.orderFrontRegardless()
                self.isVisible = true
            }
            panel.setFrameOrigin(origin)
            self.currentCGPoint = cgPoint
            self.scheduleAutoHide()
        }
    }

    func dragEnd(cgPoint: CGPoint) {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.stopMotionTimer()
            self.ensurePanel()
            if let panel = self.panel, let origin = self.panelOrigin(for: cgPoint) {
                panel.setFrameOrigin(origin)
                self.currentCGPoint = cgPoint
            }
            self.cursorView?.setPressed(false)
            self.scheduleAutoHide()
        }
    }

    func scrollAt(cgPoint: CGPoint) {
        moveTo(cgPoint: cgPoint)
    }

    func hideImmediately() {
        guard !isHeadless else { return }
        DispatchQueue.main.async {
            self.stopMotionTimer()
            self.cancelHideTimer()
            guard let panel = self.panel, self.isVisible else { return }
            self.cursorView?.setPressed(false)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                panel.animator().alphaValue = 0.0
            }, completionHandler: {
                panel.orderOut(nil)
                self.isVisible = false
            })
        }
    }

    // MARK: - Internal (Main Thread Only)

    private func ensurePanel() {
        guard panel == nil else { return }
        let size = VirtualCursorView.canvasSize
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: size, height: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        let view = VirtualCursorView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        p.contentView = view
        p.alphaValue = 0.0

        self.panel = p
        self.cursorView = view
    }

    private func panelOrigin(for cgPoint: CGPoint) -> NSPoint? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let cocoaX = cgPoint.x
        let cocoaY = primaryHeight - cgPoint.y
        return NSPoint(
            x: cocoaX - VirtualCursorView.hotspotCocoa.x,
            y: cocoaY - VirtualCursorView.hotspotCocoa.y
        )
    }

    private func startCurvedMotion(to cgPoint: CGPoint, durationOverride: TimeInterval?, clickOnArrive: Bool) {
        ensurePanel()
        guard let panel = self.panel, let targetOrigin = panelOrigin(for: cgPoint) else { return }
        stopMotionTimer()
        cancelHideTimer()

        let startCG: CGPoint
        if !isVisible {
            startCG = CGPoint(x: cgPoint.x + 18, y: cgPoint.y + 18)
            if let entryOrigin = panelOrigin(for: startCG) {
                panel.setFrameOrigin(entryOrigin)
            }
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            isVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                panel.animator().alphaValue = 1.0
            }
        } else {
            startCG = currentCGPoint ?? cgPoint
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }

        let traj = CursorMotionPath.compute(from: startCG, to: cgPoint, durationOverride: durationOverride)
        if traj.duration <= 0.01 {
            panel.setFrameOrigin(targetOrigin)
            currentCGPoint = cgPoint
            if clickOnArrive {
                cursorView?.playClickFeedback()
            }
            scheduleAutoHide()
            return
        }

        activeTrajectory = traj
        motionStartTime = CACurrentMediaTime()
        motionClickOnArrive = clickOnArrive

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.stepMotion()
        }
        RunLoop.main.add(timer, forMode: .common)
        motionTimer = timer
        scheduleAutoHide()
    }

    private func stepMotion() {
        guard let traj = activeTrajectory, let panel = panel else {
            stopMotionTimer()
            return
        }
        let elapsed = CACurrentMediaTime() - motionStartTime
        let rawProgress = CGFloat(min(1.0, max(0.0, elapsed / traj.duration)))
        let eased = CursorMotionPath.easeSpringOut(rawProgress)
        let pt = traj.point(at: eased)

        if let origin = panelOrigin(for: pt) {
            panel.setFrameOrigin(origin)
        }
        currentCGPoint = pt

        if rawProgress >= 1.0 {
            let shouldClick = motionClickOnArrive
            stopMotionTimer()
            currentCGPoint = traj.to
            if let finalOrigin = panelOrigin(for: traj.to) {
                panel.setFrameOrigin(finalOrigin)
            }
            if shouldClick {
                cursorView?.playClickFeedback()
            }
            scheduleAutoHide()
        }
    }

    private func stopMotionTimer() {
        motionTimer?.invalidate()
        motionTimer = nil
        activeTrajectory = nil
        motionClickOnArrive = false
    }

    private func cancelHideTimer() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    private func scheduleAutoHide() {
        cancelHideTimer()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.8, repeats: false) { [weak self] _ in
            guard let self = self, let panel = self.panel, self.isVisible else { return }
            self.stopMotionTimer()
            self.cursorView?.setPressed(false)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                panel.animator().alphaValue = 0.0
            }, completionHandler: {
                if panel.alphaValue < 0.05 {
                    panel.orderOut(nil)
                    self.isVisible = false
                }
            })
        }
    }
}
