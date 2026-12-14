import AppKit
import SwiftUI

/// Loads the bundled Free Mac Screen Recorder logo/icon from the `.app`
/// bundle (with graceful fallback when run directly via `swift run`).
public enum AppIconLoader {
    public static func loadLogoImage() -> NSImage? {
        if let url = Bundle.main.url(forResource: "AppLogo", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return nil
    }
}

/// Crisp brand logo view used in the main window header and Settings About pane.
public struct AppLogoView: View {
    public let size: CGFloat
    public let isRecording: Bool

    public init(size: CGFloat = 36, isRecording: Bool = false) {
        self.size = size
        self.isRecording = isRecording
    }

    public var body: some View {
        ZStack(alignment: .topTrailing) {
            if let img = AppIconLoader.loadLogoImage() {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
            } else {
                Image(systemName: "record.circle")
                    .font(.system(size: size * 0.78, weight: .medium))
                    .foregroundStyle(isRecording ? .red : .secondary)
                    .frame(width: size, height: size)
            }

            if isRecording {
                Circle()
                    .fill(Color.red)
                    .frame(width: max(8, size * 0.28), height: max(8, size * 0.28))
                    .overlay(
                        Circle()
                            .stroke(Color.white, lineWidth: 1.5)
                    )
                    .offset(x: 2, y: -2)
            }
        }
    }
}
