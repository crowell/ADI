import AppKit

@MainActor
enum AboutADI {
    static func options(for bundle: Bundle = .main) -> [NSApplication.AboutPanelOptionKey: Any] {
        var info = bundle.infoDictionary ?? [:]
        var icon = bundle.url(forResource: "ADI", withExtension: "icns")

        // SwiftPM runs the executable from .build without an app bundle.
        // Resolve the checkout relative to the product, never the input file.
        let path = bundle.bundleURL.path
        if bundle.bundleURL.pathExtension != "app", let marker = path.range(of: "/.build/", options: .backwards) {
            let source = URL(filePath: String(path[..<marker.lowerBound])).appending(path: "App")
            if let data = try? Data(contentsOf: source.appending(path: "Info.plist")),
               let manifest = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                info = manifest
                icon = source.appending(path: "ADI.png")
            }
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3
        let credits = NSAttributedString(
            string: "Binary analysis for macOS\nradare2  ·  r2ghidra  ·  Kuna  ·  LLDB",
            attributes: [.paragraphStyle: paragraph, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.secondaryLabelColor]
        )
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: "ADI", .credits: credits]
        options[.applicationIcon] = icon.flatMap { NSImage(contentsOf: $0) }
        options[.applicationVersion] = info["CFBundleShortVersionString"]
        options[.version] = info["CFBundleVersion"]
        return options
    }
}
