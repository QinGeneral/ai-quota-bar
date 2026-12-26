import AppKit

@MainActor
enum ProviderIcons {
    private static var cache: [Provider: NSImage] = [:]

    static func image(for provider: Provider, pointSize: CGFloat = 15) -> NSImage? {
        let base: NSImage?
        if let cached = cache[provider] {
            base = cached
        } else if let url = iconURL(for: provider), let loaded = NSImage(contentsOf: url) {
            cache[provider] = loaded
            base = loaded
        } else {
            base = nil
        }
        guard let copy = base?.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: pointSize, height: pointSize)
        return copy
    }

    static func iconURL(for provider: Provider) -> URL? {
        if let url = Bundle.main.url(forResource: provider.rawValue, withExtension: "png", subdirectory: "Icons") {
            return url
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let candidate = executable
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Icons/\(provider.rawValue).png")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }
}
