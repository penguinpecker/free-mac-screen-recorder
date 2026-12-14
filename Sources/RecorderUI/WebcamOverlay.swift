@preconcurrency import AVFoundation
import AppKit
import CoreGraphics
import OSLog
import QuartzCore

/// Position of the circular webcam overlay on the chosen display.
public enum WebcamCorner: String, CaseIterable, Identifiable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .topLeft:     return "Top Left"
        case .topRight:    return "Top Right"
        case .bottomLeft:  return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }
}

/// Preset diameters for the circular webcam picture-in-picture bubble.
public enum WebcamSize: String, CaseIterable, Identifiable, Sendable {
    case small, medium, large, extraLarge
    public var id: String { rawValue }

    public var diameter: CGFloat {
        switch self {
        case .small:      return 160
        case .medium:     return 220
        case .large:      return 300
        case .extraLarge: return 380
        }
    }

    public var pixels: CGSize {
        CGSize(width: diameter, height: diameter)
    }

    public var displayName: String {
        switch self {
        case .small:      return "Small (160 px)"
        case .medium:     return "Medium (220 px)"
        case .large:      return "Large (300 px)"
        case .extraLarge: return "XL (380 px)"
        }
    }
}

/// Visual ring drawn around the circular webcam overlay.
public enum WebcamBorderStyle: String, CaseIterable, Identifiable, Sendable {
    case white, accent, recordingRed, none
    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .white:        return "Crisp White"
        case .accent:       return "System Accent"
        case .recordingRed: return "Recording Ring"
        case .none:         return "No Border"
        }
    }
}

/// Floating, circular, draggable picture-in-picture preview of a chosen
/// `AVCaptureDevice`. Exposes its `windowID` so `CaptureSession` can except
/// it from the recorder's `SCContentFilter` exclusion list, capturing the
/// circular face bubble cleanly in display, app, and region recordings.
@MainActor
public final class WebcamOverlayController: ObservableObject {

    @Published public private(set) var isVisible: Bool = false

    @Published public var corner: WebcamCorner = .bottomRight {
        didSet {
            hasCustomDraggedPosition = false
            reposition()
        }
    }

    @Published public var size: WebcamSize = .medium {
        didSet { applySizeChange() }
    }

    @Published public var mirrored: Bool = true {
        didSet { applyMirror() }
    }

    @Published public var borderStyle: WebcamBorderStyle = .white {
        didSet { updateBorderAppearance() }
    }

    @Published public var isRecordingActive: Bool = false {
        didSet { updateBorderAppearance() }
    }

    /// Preferred display for automatic corner positioning (matches the user's
    /// selected recording display when available).
    public var targetDisplayID: CGDirectDisplayID? {
        didSet {
            guard targetDisplayID != oldValue, !hasCustomDraggedPosition else { return }
            reposition()
        }
    }

    private let log = Logger(subsystem: "com.freemacscreenrecorder.app", category: "Webcam")
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.freemacscreenrecorder.webcam.session", qos: .userInitiated)
    private var window: WebcamPanel?
    private var circleView: WebcamCircleView?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var currentDeviceID: String?
    private var hasCustomDraggedPosition: Bool = false
    private var isProgrammaticMove: Bool = false
    private var observers: [NSObjectProtocol] = []

    /// Transparent padding around the circle so our soft circular drop shadow
    /// renders smoothly without being clipped by the borderless window frame.
    private let shadowPadding: CGFloat = 18

    public init() {
        let startObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionDidStartRunning,
            object: captureSession,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyMirror()
            }
        }
        observers.append(startObserver)
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// `CGWindowID` of the floating circular panel — used by `SCContentFilter`
    /// exceptions so the webcam appears in recordings.
    public var windowID: CGWindowID? {
        guard let w = window, w.isVisible else { return nil }
        return CGWindowID(w.windowNumber)
    }

    public func show(deviceID: String) throws {
        try configureSession(deviceID: deviceID)
        if window == nil {
            let (panel, view) = makePanel()
            self.window = panel
            self.circleView = view
            attachPreviewLayer(to: view)
            installMoveObserver(for: panel)
        }
        currentDeviceID = deviceID
        updateBorderAppearance()
        if !hasCustomDraggedPosition {
            reposition()
        }
        window?.orderFront(nil)
        startCaptureSession()
        applyMirror()
        isVisible = true
        log.info("Circular webcam overlay shown")
    }

    public func hide() {
        stopCaptureSession()
        window?.orderOut(nil)
        isVisible = false
        log.info("Circular webcam overlay hidden")
    }

    public func setDevice(_ deviceID: String) throws {
        guard deviceID != currentDeviceID else { return }
        try configureSession(deviceID: deviceID)
        currentDeviceID = deviceID
        applyMirror()
    }

    public func resetPositionToCorner() {
        hasCustomDraggedPosition = false
        reposition()
    }

    // MARK: - Session Management

    private func configureSession(deviceID: String) throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw NSError(
                domain: "Webcam",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Selected camera is not available."]
            )
        }
        let input = try AVCaptureDeviceInput(device: device)
        let session = captureSession
        sessionQueue.sync {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            session.inputs.forEach { session.removeInput($0) }
            if session.canAddInput(input) {
                session.addInput(input)
            }
            if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            } else if session.canSetSessionPreset(.high) {
                session.sessionPreset = .high
            } else if session.canSetSessionPreset(.medium) {
                session.sessionPreset = .medium
            }
        }
    }

    private func startCaptureSession() {
        let session = captureSession
        sessionQueue.async {
            if !session.isRunning {
                session.startRunning()
            }
        }
    }

    private func stopCaptureSession() {
        let session = captureSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    // MARK: - Window & Circular Layer Construction

    private func makePanel() -> (WebcamPanel, WebcamCircleView) {
        let panelSize = panelDimensions(for: size.diameter)
        let frame = NSRect(origin: .zero, size: panelSize)
        let panel = WebcamPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Disable rectangular AppKit window shadow — WebcamCircleView renders a
        // true circular CALayer shadow inside `shadowPadding`.
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true

        let view = WebcamCircleView(frame: frame, diameter: size.diameter, shadowPadding: shadowPadding)
        panel.contentView = view
        return (panel, view)
    }

    private func attachPreviewLayer(to view: WebcamCircleView) {
        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        view.attachPreviewLayer(layer)
        previewLayer = layer
        applyMirror()
    }

    private func installMoveObserver(for panel: WebcamPanel) {
        let moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isProgrammaticMove else { return }
                self.hasCustomDraggedPosition = true
            }
        }
        observers.append(moveObserver)
    }

    private func applyMirror() {
        guard let conn = previewLayer?.connection else { return }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = mirrored
        }
    }

    private func updateBorderAppearance() {
        guard let circleView else { return }
        let color: NSColor
        let width: CGFloat
        switch borderStyle {
        case .white:
            color = NSColor.white.withAlphaComponent(0.88)
            width = 3.0
        case .accent:
            color = NSColor.controlAccentColor.withAlphaComponent(0.95)
            width = 3.5
        case .recordingRed:
            color = isRecordingActive
                ? NSColor.systemRed.withAlphaComponent(0.95)
                : NSColor.white.withAlphaComponent(0.82)
            width = isRecordingActive ? 4.0 : 3.0
        case .none:
            color = .clear
            width = 0
        }
        circleView.updateBorder(color: color, width: width)
    }

    // MARK: - Positioning & Resizing

    private func panelDimensions(for diameter: CGFloat) -> CGSize {
        let total = diameter + shadowPadding * 2
        return CGSize(width: total, height: total)
    }

    private func applySizeChange() {
        guard let panel = window, let circleView else { return }
        let newSize = panelDimensions(for: size.diameter)
        if hasCustomDraggedPosition {
            // Keep the circle centered where the user dragged it.
            let oldFrame = panel.frame
            let newOrigin = NSPoint(
                x: oldFrame.midX - newSize.width / 2,
                y: oldFrame.midY - newSize.height / 2
            )
            setPanelFrame(panel, NSRect(origin: newOrigin, size: newSize))
            circleView.updateDiameter(size.diameter)
        } else {
            reposition()
        }
    }

    private func targetScreen() -> NSScreen? {
        if let targetDisplayID {
            let match = NSScreen.screens.first { screen in
                let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                return num?.uint32Value == targetDisplayID
            }
            if let match { return match }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func reposition() {
        guard let panel = window, let screen = targetScreen() else { return }
        let diameter = size.diameter
        let panelSize = panelDimensions(for: diameter)
        let visibleFrame = screen.visibleFrame
        let margin: CGFloat = 24
        // Offset by shadowPadding so the visible circle edge sits at `margin`
        // from the screen edges.
        let origin: NSPoint
        switch corner {
        case .topLeft:
            origin = NSPoint(
                x: visibleFrame.minX + margin - shadowPadding,
                y: visibleFrame.maxY - diameter - margin - shadowPadding
            )
        case .topRight:
            origin = NSPoint(
                x: visibleFrame.maxX - diameter - margin - shadowPadding,
                y: visibleFrame.maxY - diameter - margin - shadowPadding
            )
        case .bottomLeft:
            origin = NSPoint(
                x: visibleFrame.minX + margin - shadowPadding,
                y: visibleFrame.minY + margin - shadowPadding
            )
        case .bottomRight:
            origin = NSPoint(
                x: visibleFrame.maxX - diameter - margin - shadowPadding,
                y: visibleFrame.minY + margin - shadowPadding
            )
        }
        setPanelFrame(panel, NSRect(origin: origin, size: panelSize))
        circleView?.updateDiameter(diameter)
    }

    private func setPanelFrame(_ panel: WebcamPanel, _ frame: NSRect) {
        isProgrammaticMove = true
        panel.setFrame(frame, display: true, animate: false)
        isProgrammaticMove = false
    }
}

// MARK: - Circular Layer-Hosting View

/// Layer-hosting view that renders a guaranteed circular camera bubble with
/// a CAShapeLayer mask, crisp anti-aliased ring border, and circular drop shadow.
private final class WebcamCircleView: NSView {
    private let shadowPadding: CGFloat
    private var diameter: CGFloat

    private let rootLayer = CALayer()
    private let shadowLayer = CALayer()
    private let clipLayer = CALayer()
    private let clipMaskLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private weak var previewLayer: AVCaptureVideoPreviewLayer?

    private var currentBorderColor: NSColor = NSColor.white.withAlphaComponent(0.88)
    private var currentBorderWidth: CGFloat = 3.0

    init(frame: NSRect, diameter: CGFloat, shadowPadding: CGFloat) {
        self.diameter = diameter
        self.shadowPadding = shadowPadding
        super.init(frame: frame)

        // Layer-hosting setup (assign `layer` before `wantsLayer = true`).
        self.layer = rootLayer
        self.wantsLayer = true

        rootLayer.backgroundColor = NSColor.clear.cgColor
        rootLayer.masksToBounds = false

        // Soft circular drop shadow.
        shadowLayer.backgroundColor = NSColor.black.cgColor
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.42
        shadowLayer.shadowRadius = 11
        shadowLayer.shadowOffset = CGSize(width: 0, height: -4)
        rootLayer.addSublayer(shadowLayer)

        // Circular clipped container for the live camera preview.
        clipLayer.backgroundColor = NSColor(white: 0.08, alpha: 1.0).cgColor
        clipLayer.masksToBounds = true
        clipLayer.mask = clipMaskLayer
        rootLayer.addSublayer(clipLayer)

        // Crisp ring border drawn above the clipped camera video.
        borderLayer.fillColor = nil
        rootLayer.addSublayer(borderLayer)

        layoutCircleLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer?.removeFromSuperlayer()
        previewLayer = layer
        clipLayer.addSublayer(layer)
        layoutCircleLayers()
    }

    func updateDiameter(_ newDiameter: CGFloat) {
        diameter = newDiameter
        let total = newDiameter + shadowPadding * 2
        frame = NSRect(origin: .zero, size: CGSize(width: total, height: total))
        layoutCircleLayers()
    }

    func updateBorder(color: NSColor, width: CGFloat) {
        currentBorderColor = color
        currentBorderWidth = width
        layoutCircleLayers()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only intercept drags inside the circle so clicks in the transparent
        // shadow corners pass through to apps underneath.
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let dx = point.x - center.x
        let dy = point.y - center.y
        let radius = diameter / 2
        return (dx * dx + dy * dy) <= (radius * radius) ? self : nil
    }

    private func layoutCircleLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let circleRect = CGRect(x: shadowPadding, y: shadowPadding, width: diameter, height: diameter)
        let circleBounds = CGRect(origin: .zero, size: circleRect.size)
        let radius = diameter / 2
        let ellipsePath = CGPath(ellipseIn: circleBounds, transform: nil)

        rootLayer.frame = bounds

        shadowLayer.frame = circleRect
        shadowLayer.cornerRadius = radius
        shadowLayer.shadowPath = ellipsePath

        clipLayer.frame = circleRect
        clipLayer.cornerRadius = radius
        clipMaskLayer.frame = circleBounds
        clipMaskLayer.path = ellipsePath

        previewLayer?.frame = circleBounds

        borderLayer.frame = circleRect
        borderLayer.strokeColor = currentBorderColor.cgColor
        borderLayer.lineWidth = currentBorderWidth
        let inset = currentBorderWidth / 2
        borderLayer.path = CGPath(ellipseIn: circleBounds.insetBy(dx: inset, dy: inset), transform: nil)
    }
}

/// Non-activating `NSPanel` so the circular webcam bubble floats smoothly above
/// all spaces and full-screen windows without stealing focus from the recorded app.
private final class WebcamPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
