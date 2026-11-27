import AppKit
import WebKit

/// `-CentralSnapshot /path/out.png` renders the main window to a PNG and quits.
/// Used for design review and docs; works even when the screen is locked or
/// screen recording isn't granted, because it draws the view tree directly.
@MainActor
enum WindowSnapshot {
    static func runIfRequested(includeWebContent: @escaping @MainActor () -> Bool) {
        guard let path = UserDefaults.standard.string(forKey: "CentralSnapshot") else { return }
        let delay = UserDefaults.standard.double(forKey: "CentralSnapshotDelay")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay > 0 ? delay : 2.5))
            await capture(to: URL(fileURLWithPath: path), includeWeb: includeWebContent())
            NSApp.terminate(nil)
        }
    }

    /// Web content is composited on top of the window, so leave it out when an
    /// overlay (palette, composer …) covers the reader.
    static func capture(to url: URL, includeWeb: Bool) async {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let root = window.contentView?.superview ?? window.contentView else { return }
        root.layoutSubtreeIfNeeded()
        let bounds = root.bounds
        guard let rep = root.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        root.cacheDisplay(in: bounds, to: rep)

        // Web views draw out of process; composite their own snapshots on top.
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        var overlays: [(NSImage, NSRect)] = []
        for web in includeWeb ? webViews(in: root) : [] where !web.isHiddenOrHasHiddenAncestor {
            // Only the part actually on screen (the web view sits in a scroll view).
            let visible = web.visibleRect
            guard !visible.isEmpty else { continue }
            let config = WKSnapshotConfiguration()
            config.rect = visible
            if let shot = try? await web.takeSnapshot(configuration: config) {
                overlays.append((shot, web.convert(visible, to: root)))
            }
        }
        let final = NSImage(size: bounds.size, flipped: false) { rect in
            rep.draw(in: rect)
            for (shot, frame) in overlays {
                let y = root.isFlipped ? bounds.height - frame.maxY : frame.minY
                shot.draw(in: NSRect(x: frame.minX, y: y, width: frame.width, height: frame.height))
            }
            return true
        }
        guard let tiff = final.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        if let web = view as? WKWebView { return [web] }
        return view.subviews.flatMap(webViews(in:))
    }
}
