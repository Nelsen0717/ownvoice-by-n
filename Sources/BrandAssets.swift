import AppKit

/// All surfaces use derivatives of the one approved artwork.
@MainActor
enum BrandAssets {
    static var resourceDirectory = Bundle.main.resourceURL
    static let artwork = load("OwnVoiceBrand", extension: "png")
    static let mark: NSImage? = {
        let image = load("OwnVoiceMark", extension: "png")
        image?.isTemplate = true
        if let image { image.size = NSSize(width: 22, height: 22 * image.size.height / image.size.width) }
        return image
    }()
    static let icon = load("OwnVoice", extension: "icns")

    private static func load(_ name: String, extension suffix: String) -> NSImage? {
        resourceDirectory.flatMap { NSImage(contentsOf: $0.appendingPathComponent("\(name).\(suffix)")) }
    }
}
