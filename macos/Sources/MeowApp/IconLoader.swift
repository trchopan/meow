import AppKit
import Foundation

public enum IconLoader {
    public static let menuBarImage: NSImage? = {
        let fileManager = FileManager.default
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "meow-menu-bar", withExtension: "png"),
            Bundle.main.resourceURL?.appendingPathComponent("meow-menu-bar.png"),
            URL(fileURLWithPath: fileManager.currentDirectoryPath)
                .appendingPathComponent("macos/Resources/meow-menu-bar.png"),
            URL(fileURLWithPath: fileManager.currentDirectoryPath)
                .appendingPathComponent("Resources/meow-menu-bar.png")
        ]

        for candidate in candidates.compactMap({ $0 }) {
            if fileManager.isReadableFile(atPath: candidate.path),
               let image = NSImage(contentsOf: candidate) {
                image.size = NSSize(width: 18, height: 18)
                image.isTemplate = true
                return image
            }
        }
        return nil
    }()
}
