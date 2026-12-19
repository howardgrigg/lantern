#if DEBUG
import AppKit
import LanternControl
import LanternCore
import LanternIntegrations
import LanternOutput
import SwiftUI

/// Debug builds only: `Lantern --snapshot <folder>` renders the main screens
/// offscreen with demo states into PNGs and quits. For reviewing layout
/// without hardware (or a screen).
@MainActor
enum Snapshots {
    /// The golden-image renders from the compositor tests, standing in for
    /// live video so the screens look real.
    static func loadDemoStills(_ model: AppModel) {
        guard model.demoStills.isEmpty else { return }
        let golden = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "LanternKit/Tests/LanternCompositorTests/Golden")
        let files: [SceneID: String] = [.preService: "preservice", .proclaimFull: "proclaim", .band: "band",
                                        .bandLyrics: "band-lyrics", .sermon: "sermon", .sermonSlide: "sermon-slide"]
        for (id, name) in files {
            if let image = NSImage(contentsOf: golden.appending(path: "\(name).png")) { model.demoStills[id] = image }
        }
    }

    static var folder: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    static func run(model: AppModel, appearance: NSAppearance.Name) {
        guard let dir = folder else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suffix = appearance == .darkAqua ? "dark" : "light"
        func shot<V: View>(_ name: String, _ size: CGSize, _ view: V) {
            render(view.environment(model).environment(Updater()), size: size, appearance: appearance, to: dir.appending(path: "\(name)-\(suffix).png"))
        }
        loadDemoStills(model)
        model.snapshotScheme = appearance == .darkAqua ? .dark : .light
        model.loadDemo(.idle)
        shot("warmup", CGSize(width: 400, height: 300), MainView())   // first render after launch is incomplete
        // The main window is rendered in a real (invisible) window so the
        // toolbar and inspector are included.
        func windowShot<V: View>(_ name: String, _ view: V) {
            renderWindow(view.environment(model).environment(Updater()), size: CGSize(width: 1440, height: 900), appearance: appearance,
                         to: dir.appending(path: "\(name)-\(suffix).png"))
        }
        windowShot("main-idle", MainView())
        model.loadDemo(.live)
        windowShot("main-live", MainView())
        model.loadDemo(.problems)
        windowShot("main-problems", MainView())
        shot("health", CGSize(width: 640, height: 560), HealthDetail())
        model.loadDemo(.idle)
        shot("preflight", CGSize(width: 560, height: 560), PreflightSheet(forGoLive: true))
        for step in SetupAssistant.Step.allCases {
            shot("assistant-\(step.rawValue)", CGSize(width: 820, height: 600), SetupAssistant(start: step))
        }
        shot("checklist", CGSize(width: 560, height: 680), SundayChecklist())
        shot("settings", CGSize(width: 680, height: 560), SettingsView())
        model.pictureMessage = "Focused on the face and saved it for Sermon."
        shot("camera-picture", CGSize(width: 380, height: 760), CameraPictureControls())
        model.pictureMessage = nil
        shot("layout", CGSize(width: 1500, height: 900), LayoutModeView())
        model.loadDemo(.idle)
        shot("setup", CGSize(width: 1440, height: 860), SetupView())
    }

    static func render<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name, to url: URL) {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        hosting.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        window.close()
    }
}


extension Snapshots {
    /// Renders a view in a real window, toolbar and all. The window is fully
    /// transparent, so nothing flashes on screen.
    static func renderWindow<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name, to url: URL) {
        let hosting = NSHostingController(rootView: view)
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        hosting.view.appearance = NSAppearance(named: appearance)
        window.contentViewController = hosting
        window.alphaValue = 0
        window.setContentSize(size)
        window.orderFrontRegardless()
        // Let SwiftUI lay out and install the toolbar.
        for _ in 0..<6 { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }
        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: url) }
        window.orderOut(nil)
    }
}
#endif
