@preconcurrency import AVFoundation
import AppKit
import CaptureCore
import Combine
import DeviceKit
import EncoderKit
import Foundation
import OSLog
import ScreenCaptureKit

/// Single source of truth for the UI. Owns a `CaptureSession`, a
/// `DeviceManager`, and the user's current selection.
@MainActor
public final class RecordingViewModel: ObservableObject {

    public enum SourceKind: String, CaseIterable, Identifiable {
        case display = "Display"
        case window  = "Window"
        case app     = "App"
        case region  = "Region"
        public var id: String { rawValue }
    }

    public enum Status: Equatable {
        case idle
        case loadingContent
        case ready
        case recording(startedAt: Date)
        case paused(startedAt: Date, pausedAt: Date)
        case stopping
        case finished(URL)
        case error(String)
    }

    // ── Shareable content ──────────────────────────────────────────────────
    @Published public private(set) var displays: [DisplayInfo] = []
    @Published public private(set) var windows:  [WindowInfo]  = []
    @Published public private(set) var apps:     [AppInfo]     = []

    // ── User selection ─────────────────────────────────────────────────────
    @Published public var sourceKind: SourceKind = .display {
        didSet { syncWebcamTargetDisplay() }
    }
    @Published public var selectedDisplayID: CGDirectDisplayID? {
        didSet { syncWebcamTargetDisplay() }
    }
    @Published public var selectedWindowID: CGWindowID?
    @Published public var selectedAppPID: pid_t?
    @Published public var selectedRegion: RegionSelection? {
        didSet { syncWebcamTargetDisplay() }
    }
    @Published public var selectedMicID: String?
    @Published public var captureSystemAudio: Bool = true
    @Published public var captureMicrophone: Bool = false
    @Published public var codec: OutputCodec = .h264
    @Published public var fps: Int = 60
    @Published public var showsCursor: Bool = true
    @Published public var customWidth: Int?
    @Published public var customHeight: Int?

    @Published public private(set) var status: Status = .idle

    private var outputFolder: URL
    public let devices: DeviceManager
    public let levels: AudioLevelMonitor
    public let library: RecordingsLibrary
    public let presets: PresetsStore
    public let settings: AppSettings
    public let permissions: PermissionsMonitor
    public let webcam: WebcamOverlayController
    public let clickHighlights: ClickHighlightController
    public let keystrokes: KeystrokeOverlayController
    public let hotkeys: GlobalHotkeyController
    private let session: CaptureSession
    private var settingsCancellable: AnyCancellable?
    private var webcamCancellable: AnyCancellable?

    // ── Circular Webcam state ──────────────────────────────────────────────
    @Published public var webcamEnabled: Bool = false
    @Published public private(set) var isWebcamVisible: Bool = false
    @Published public var webcamOnlyWhileRecording: Bool = false {
        didSet {
            guard webcamOnlyWhileRecording != oldValue else { return }
            settings.webcamOnlyWhileRecording = webcamOnlyWhileRecording
        }
    }
    @Published public var selectedWebcamDeviceID: String? {
        didSet {
            settings.preferredWebcamDeviceID = selectedWebcamDeviceID
        }
    }
    @Published public var webcamCorner: WebcamCorner = .bottomRight {
        didSet {
            webcam.corner = webcamCorner
            settings.webcamCorner = webcamCorner
        }
    }
    @Published public var webcamSize: WebcamSize = .medium {
        didSet {
            webcam.size = webcamSize
            settings.webcamSize = webcamSize
        }
    }
    @Published public var webcamMirrored: Bool = true {
        didSet {
            webcam.mirrored = webcamMirrored
            settings.webcamMirrored = webcamMirrored
        }
    }
    @Published public var webcamBorderStyle: WebcamBorderStyle = .recordingRed {
        didSet {
            webcam.borderStyle = webcamBorderStyle
            settings.webcamBorderStyle = webcamBorderStyle
        }
    }

    @Published public var clickHighlightsEnabled: Bool = false
    @Published public var keystrokesEnabled: Bool = false
    private let log = Logger(subsystem: "com.freemacscreenrecorder.app", category: "ViewModel")
    private let bundleID: String

    public init(bundleID: String = "com.freemacscreenrecorder.app", settings: AppSettings? = nil) {
        self.bundleID = bundleID
        let settings = settings ?? AppSettings.shared
        self.settings = settings
        self.devices = DeviceManager()
        let levels = AudioLevelMonitor()
        self.levels = levels
        self.session = CaptureSession(ourBundleID: bundleID, levels: levels)

        self.outputFolder = settings.outputFolder
        self.library = RecordingsLibrary(folder: settings.outputFolder)
        self.presets = PresetsStore()
        self.permissions = PermissionsMonitor()
        self.webcam = WebcamOverlayController()
        self.clickHighlights = ClickHighlightController()
        self.keystrokes = KeystrokeOverlayController()
        self.hotkeys = GlobalHotkeyController()

        // Apply settings defaults to the working state.
        self.codec = settings.defaultCodec
        self.fps = settings.defaultFPS
        self.showsCursor = settings.defaultShowsCursor
        self.captureSystemAudio = settings.defaultCaptureSystemAudio

        // Restore saved circular webcam preferences.
        self.webcamOnlyWhileRecording = settings.webcamOnlyWhileRecording
        self.webcamCorner = settings.webcamCorner
        self.webcamSize = settings.webcamSize
        self.webcamMirrored = settings.webcamMirrored
        self.webcamBorderStyle = settings.webcamBorderStyle
        self.selectedWebcamDeviceID = settings.preferredWebcamDeviceID ?? devices.cameras.first?.id

        self.webcam.corner = settings.webcamCorner
        self.webcam.size = settings.webcamSize
        self.webcam.mirrored = settings.webcamMirrored
        self.webcam.borderStyle = settings.webcamBorderStyle

        // Forward webcam visibility changes so SwiftUI views re-render.
        self.webcamCancellable = webcam.$isVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                self?.isWebcamVisible = visible
            }

        // Reload library if the user changes the output folder.
        self.settingsCancellable = settings.$outputFolder
            .dropFirst()
            .sink { [weak self] url in
                self?.outputFolder = url
                self?.library.relocate(to: url)
            }
    }

    public var isRecordingOrPaused: Bool {
        switch status {
        case .recording, .paused: return true
        default: return false
        }
    }

    public var isCameraPermissionDenied: Bool {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        return auth == .denied || auth == .restricted
    }

    /// Install global hotkeys after the app is ready. Called from App.
    public func installGlobalHotkeys() {
        hotkeys.install(
            start: { [weak self] in Task { @MainActor in
                guard let self else { return }
                if case .recording = self.status { return }
                await self.startRecording()
            }},
            stop: { [weak self] in Task { @MainActor in
                guard let self else { return }
                if case .recording = self.status { await self.stopRecording() }
            }}
        )
    }

    // MARK: - Circular Webcam Controls

    public func toggleWebcam() async {
        await setWebcamEnabled(!webcamEnabled)
    }

    public func setWebcamEnabled(_ enabled: Bool) async {
        if !enabled {
            webcam.hide()
            webcamEnabled = false
            await refreshActiveCaptureOverlays()
            return
        }

        guard await ensureCameraPermission() else { return }
        devices.refresh()

        guard let id = resolvedWebcamDeviceID() else {
            status = .error("No camera detected. Connect a webcam and click Refresh.")
            return
        }
        selectedWebcamDeviceID = id
        syncWebcamTargetDisplay()

        if webcamOnlyWhileRecording && !isRecordingOrPaused {
            // Armed to appear automatically the moment recording begins.
            webcamEnabled = true
            return
        }

        do {
            try webcam.show(deviceID: id)
            webcamEnabled = true
            if isRecordingOrPaused {
                try? await Task.sleep(nanoseconds: 150_000_000)
                await refreshActiveCaptureOverlays()
            }
        } catch {
            status = .error("Couldn't start webcam: \(error.localizedDescription)")
        }
    }

    public func setWebcamOnlyWhileRecording(_ onlyWhileRecording: Bool) async {
        webcamOnlyWhileRecording = onlyWhileRecording
        guard webcamEnabled else { return }

        if onlyWhileRecording && !isRecordingOrPaused {
            webcam.hide()
        } else if !onlyWhileRecording && !webcam.isVisible {
            guard await ensureCameraPermission(), let id = resolvedWebcamDeviceID() else { return }
            selectedWebcamDeviceID = id
            syncWebcamTargetDisplay()
            do {
                try webcam.show(deviceID: id)
            } catch {
                status = .error("Couldn't show webcam preview: \(error.localizedDescription)")
            }
        }
    }

    /// Allows checking/positioning the circular face bubble while idle even when
    /// "Only show while recording" is enabled.
    public func toggleWebcamPreview() async {
        if webcam.isVisible {
            webcam.hide()
            return
        }
        guard await ensureCameraPermission() else { return }
        devices.refresh()
        guard let id = resolvedWebcamDeviceID() else {
            status = .error("No camera detected.")
            return
        }
        selectedWebcamDeviceID = id
        syncWebcamTargetDisplay()
        do {
            try webcam.show(deviceID: id)
        } catch {
            status = .error("Couldn't start webcam preview: \(error.localizedDescription)")
        }
    }

    public func selectWebcamDevice(_ deviceID: String?) {
        selectedWebcamDeviceID = deviceID
        guard let id = deviceID, webcam.isVisible else { return }
        do {
            try webcam.setDevice(id)
        } catch {
            status = .error("Couldn't switch camera: \(error.localizedDescription)")
        }
    }

    private func resolvedWebcamDeviceID() -> String? {
        if let id = selectedWebcamDeviceID, devices.cameras.contains(where: { $0.id == id }) {
            return id
        }
        if let saved = settings.preferredWebcamDeviceID, devices.cameras.contains(where: { $0.id == saved }) {
            return saved
        }
        return devices.cameras.first?.id
    }

    private func ensureCameraPermission() async -> Bool {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            permissions.refresh()
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permissions.refresh()
            devices.refresh()
            if !granted {
                status = .error("Camera access denied. Grant Camera permission in System Settings → Privacy & Security → Camera.")
            }
            return granted
        case .denied, .restricted:
            permissions.refresh()
            status = .error("Camera access is blocked. Enable Camera in System Settings → Privacy & Security → Camera.")
            return false
        @unknown default:
            return false
        }
    }

    private func syncWebcamTargetDisplay() {
        switch sourceKind {
        case .region:
            webcam.targetDisplayID = selectedRegion?.displayID ?? selectedDisplayID
        default:
            webcam.targetDisplayID = selectedDisplayID
        }
    }

    public func toggleClickHighlights() {
        if clickHighlightsEnabled {
            clickHighlights.hide()
            clickHighlightsEnabled = false
        } else {
            clickHighlights.show()
            clickHighlightsEnabled = true
        }
        if isRecordingOrPaused {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                await self?.refreshActiveCaptureOverlays()
            }
        }
    }

    public func toggleKeystrokes() {
        if keystrokesEnabled {
            keystrokes.hide()
            keystrokesEnabled = false
        } else {
            keystrokes.show()
            keystrokesEnabled = true
        }
        if isRecordingOrPaused {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                await self?.refreshActiveCaptureOverlays()
            }
        }
    }

    private func activeOverlayWindowIDs() -> [CGWindowID] {
        var exceptions: [CGWindowID] = []
        if webcamEnabled, let id = webcam.windowID { exceptions.append(id) }
        if clickHighlightsEnabled { exceptions.append(contentsOf: clickHighlights.windowIDs) }
        if keystrokesEnabled, let id = keystrokes.windowID { exceptions.append(id) }
        return exceptions
    }

    private func refreshActiveCaptureOverlays() async {
        guard isRecordingOrPaused else { return }
        await session.updateExceptingWindowIDs(activeOverlayWindowIDs())
    }

    // MARK: - Presets

    /// Capture the current settings into a new preset.
    public func snapshotPreset(named name: String) -> Preset {
        Preset(
            name: name,
            sourceKindRaw: sourceKind.rawValue,
            codec: codec,
            fps: fps,
            showsCursor: showsCursor,
            captureSystemAudio: captureSystemAudio,
            captureMicrophone: captureMicrophone,
            customWidth: customWidth,
            customHeight: customHeight
        )
    }

    public func saveCurrentAsPreset(named name: String) {
        presets.add(snapshotPreset(named: name))
    }

    public func apply(_ preset: Preset) {
        if let kind = SourceKind(rawValue: preset.sourceKindRaw) { sourceKind = kind }
        codec = preset.codec
        fps = preset.fps
        showsCursor = preset.showsCursor
        captureSystemAudio = preset.captureSystemAudio
        captureMicrophone = preset.captureMicrophone
        customWidth = preset.customWidth
        customHeight = preset.customHeight
    }

    // MARK: - Loading

    public func loadAvailableContent() async {
        status = .loadingContent
        permissions.refresh()
        devices.refresh()
        if selectedWebcamDeviceID == nil {
            selectedWebcamDeviceID = resolvedWebcamDeviceID()
        }
        do {
            let content = try await ShareableContentLoader.load(excludingBundleID: bundleID)
            self.displays = content.displays
            self.windows  = content.windows
            self.apps     = content.apps
            if selectedDisplayID == nil { selectedDisplayID = displays.first?.id }
            syncWebcamTargetDisplay()
            status = .ready
        } catch {
            log.error("Could not load shareable content: \(error.localizedDescription, privacy: .public)")
            status = .error(
                "Couldn't enumerate screens. Grant Screen Recording in System Settings → Privacy & Security, then quit and relaunch."
            )
        }
    }

    // MARK: - Recording

    public func toggleRecording() async {
        switch status {
        case .recording, .paused: await stopRecording()
        default:                  await startRecording()
        }
    }

    public func togglePause() {
        switch status {
        case .recording(let started):
            session.pause()
            status = .paused(startedAt: started, pausedAt: Date())
        case .paused(let started, _):
            session.resume()
            status = .recording(startedAt: started)
        default:
            break
        }
    }

    public func startRecording() async {
        // Friendly preflight: surface the most common reason recording fails.
        permissions.refresh()
        guard permissions.hasScreenRecording else {
            permissions.requestScreenRecordingPrompt()
            status = .error("Screen Recording permission is missing. Grant it in System Settings, then quit & relaunch.")
            return
        }
        guard let source = currentSource() else {
            status = .error("Pick a source to record first.")
            return
        }

        // If circular webcam is enabled (including "Only show while recording"
        // mode), bring the circular bubble on-screen BEFORE building the
        // ScreenCaptureKit filter so SCShareableContent sees its windowID.
        var autoOpenedWebcam = false
        if webcamEnabled && !webcam.isVisible {
            guard await ensureCameraPermission() else { return }
            devices.refresh()
            if let camID = resolvedWebcamDeviceID() {
                selectedWebcamDeviceID = camID
                syncWebcamTargetDisplay()
                do {
                    try webcam.show(deviceID: camID)
                    autoOpenedWebcam = true
                    // Give WindowServer a moment to register the new overlay
                    // window in SCShareableContent.current.
                    try? await Task.sleep(nanoseconds: 180_000_000)
                } catch {
                    status = .error("Couldn't start webcam for recording: \(error.localizedDescription)")
                    return
                }
            }
        }

        let geometry = currentGeometry(for: source)
        let url = freshOutputURL()

        var settings = RecordingSettings(
            width: geometry.outputWidth,
            height: geometry.outputHeight,
            fps: geometry.fps,
            codec: codec,
            captureMicrophone: captureMicrophone && selectedMicID != nil,
            captureSystemAudio: captureSystemAudio,
            microphoneDeviceID: captureMicrophone ? selectedMicID : nil,
            outputURL: url
        )
        settings.codec = codec

        let exceptions = activeOverlayWindowIDs()

        do {
            try await session.start(
                source: source,
                geometry: geometry,
                settings: settings,
                exceptingWindowIDs: exceptions
            )
            webcam.isRecordingActive = true
            status = .recording(startedAt: Date())
        } catch let captureError as CaptureSession.CaptureError {
            if autoOpenedWebcam && webcamOnlyWhileRecording { webcam.hide() }
            webcam.isRecordingActive = false
            status = .error(captureError.errorDescription ?? "Recording failed.")
        } catch {
            if autoOpenedWebcam && webcamOnlyWhileRecording { webcam.hide() }
            webcam.isRecordingActive = false
            // Surface the underlying NSError message — this is usually the most
            // informative thing (e.g. SCK's TCC error string).
            let ns = error as NSError
            let detail = ns.localizedFailureReason ?? ns.localizedDescription
            status = .error("Recording failed: \(detail)")
        }
    }

    public func stopRecording() async {
        status = .stopping
        webcam.isRecordingActive = false
        do {
            let url = try await session.stop()
            if webcamOnlyWhileRecording {
                webcam.hide()
            }
            status = .finished(url)
            await library.reload()
        } catch {
            if webcamOnlyWhileRecording {
                webcam.hide()
            }
            status = .error(error.localizedDescription)
        }
    }

    public func revealLastRecording() {
        if case .finished(let url) = status {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Present the region-selection overlay. The host app window stays open;
    /// it just gets covered by the translucent panel until the user finishes.
    public func pickRegion() async {
        let selector = RegionSelector()
        if let pick = await selector.present() {
            selectedRegion = pick
            sourceKind = .region
        }
    }

    // MARK: - Helpers

    private func currentSource() -> CaptureSource? {
        switch sourceKind {
        case .display:
            guard let id = selectedDisplayID else { return nil }
            return .display(id: id, region: nil)
        case .window:
            guard let id = selectedWindowID else { return nil }
            return .window(id: id)
        case .app:
            guard let pid = selectedAppPID,
                  let displayID = selectedDisplayID ?? displays.first?.id
            else { return nil }
            return .application(pid: pid, displayID: displayID)
        case .region:
            guard let pick = selectedRegion else { return nil }
            return .display(id: pick.displayID, region: pick.rect)
        }
    }

    private func currentGeometry(for source: CaptureSource) -> CaptureGeometry {
        let (w, h) = nativeSize(for: source)
        let outW = customWidth  ?? w
        let outH = customHeight ?? h
        return CaptureGeometry(outputWidth: outW, outputHeight: outH, fps: fps, showsCursor: showsCursor)
    }

    private func nativeSize(for source: CaptureSource) -> (Int, Int) {
        switch source {
        case .display(let id, let region):
            if let region { return (Int(region.width), Int(region.height)) }
            if let d = displays.first(where: { $0.id == id }) { return (d.width, d.height) }
            return (1920, 1080)
        case .window(let id):
            if let w = windows.first(where: { $0.id == id }) {
                return (Int(w.frame.width), Int(w.frame.height))
            }
            return (1920, 1080)
        case .application(_, let did):
            if let d = displays.first(where: { $0.id == did }) { return (d.width, d.height) }
            return (1920, 1080)
        }
    }

    private func freshOutputURL() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        return outputFolder.appendingPathComponent("Recording_\(stamp).\(codec.fileExtension)")
    }
}
