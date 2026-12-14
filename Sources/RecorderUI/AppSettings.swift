import AppKit
import Combine
import EncoderKit
import Foundation

/// User preferences persisted to `UserDefaults`. Read once at init, written
/// on every change.
@MainActor
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    private struct Keys {
        static let codec = "FMSR.defaults.codec"
        static let fps = "FMSR.defaults.fps"
        static let cursor = "FMSR.defaults.cursor"
        static let systemAudio = "FMSR.defaults.systemAudio"
        static let folderPath = "FMSR.defaults.outputFolderPath"
        static let webcamOnlyWhileRecording = "FMSR.webcam.onlyWhileRecording"
        static let webcamCorner = "FMSR.webcam.corner"
        static let webcamSize = "FMSR.webcam.size"
        static let webcamMirrored = "FMSR.webcam.mirrored"
        static let webcamBorderStyle = "FMSR.webcam.borderStyle"
        static let webcamDeviceID = "FMSR.webcam.deviceID"
    }

    @Published public var defaultCodec: OutputCodec {
        didSet { UserDefaults.standard.set(defaultCodec.rawValue, forKey: Keys.codec) }
    }
    @Published public var defaultFPS: Int {
        didSet { UserDefaults.standard.set(defaultFPS, forKey: Keys.fps) }
    }
    @Published public var defaultShowsCursor: Bool {
        didSet { UserDefaults.standard.set(defaultShowsCursor, forKey: Keys.cursor) }
    }
    @Published public var defaultCaptureSystemAudio: Bool {
        didSet { UserDefaults.standard.set(defaultCaptureSystemAudio, forKey: Keys.systemAudio) }
    }
    @Published public var outputFolder: URL {
        didSet { UserDefaults.standard.set(outputFolder.path, forKey: Keys.folderPath) }
    }

    // MARK: - Circular Webcam Preferences

    @Published public var webcamOnlyWhileRecording: Bool {
        didSet { UserDefaults.standard.set(webcamOnlyWhileRecording, forKey: Keys.webcamOnlyWhileRecording) }
    }
    @Published public var webcamCorner: WebcamCorner {
        didSet { UserDefaults.standard.set(webcamCorner.rawValue, forKey: Keys.webcamCorner) }
    }
    @Published public var webcamSize: WebcamSize {
        didSet { UserDefaults.standard.set(webcamSize.rawValue, forKey: Keys.webcamSize) }
    }
    @Published public var webcamMirrored: Bool {
        didSet { UserDefaults.standard.set(webcamMirrored, forKey: Keys.webcamMirrored) }
    }
    @Published public var webcamBorderStyle: WebcamBorderStyle {
        didSet { UserDefaults.standard.set(webcamBorderStyle.rawValue, forKey: Keys.webcamBorderStyle) }
    }
    @Published public var preferredWebcamDeviceID: String? {
        didSet { UserDefaults.standard.set(preferredWebcamDeviceID, forKey: Keys.webcamDeviceID) }
    }

    public init() {
        let d = UserDefaults.standard
        self.defaultCodec = OutputCodec(rawValue: d.string(forKey: Keys.codec) ?? "") ?? .h264
        let storedFPS = d.integer(forKey: Keys.fps)
        self.defaultFPS = storedFPS == 0 ? 60 : storedFPS
        // Provide explicit default so missing key isn't read as `false`.
        self.defaultShowsCursor = d.object(forKey: Keys.cursor) as? Bool ?? true
        self.defaultCaptureSystemAudio = d.object(forKey: Keys.systemAudio) as? Bool ?? true

        self.webcamOnlyWhileRecording = d.object(forKey: Keys.webcamOnlyWhileRecording) as? Bool ?? false
        self.webcamCorner = WebcamCorner(rawValue: d.string(forKey: Keys.webcamCorner) ?? "") ?? .bottomRight
        self.webcamSize = WebcamSize(rawValue: d.string(forKey: Keys.webcamSize) ?? "") ?? .medium
        self.webcamMirrored = d.object(forKey: Keys.webcamMirrored) as? Bool ?? true
        self.webcamBorderStyle = WebcamBorderStyle(rawValue: d.string(forKey: Keys.webcamBorderStyle) ?? "") ?? .recordingRed
        self.preferredWebcamDeviceID = d.string(forKey: Keys.webcamDeviceID)

        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
                    ?? FileManager.default.homeDirectoryForCurrentUser
        let fallback = movies.appendingPathComponent("Free Mac Screen Recorder", isDirectory: true)
        if let stored = d.string(forKey: Keys.folderPath), !stored.isEmpty {
            self.outputFolder = URL(fileURLWithPath: stored, isDirectory: true)
        } else {
            self.outputFolder = fallback
        }
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
    }

    public func pickOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = outputFolder
        panel.message = "Choose where Free Mac Screen Recorder saves recordings"
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            outputFolder = url
        }
    }
}
