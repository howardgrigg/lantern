import AppKit
import LanternCore
import SwiftUI

@main
struct LanternApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()
    @State private var updater = Updater()

    var body: some Scene {
        Window("Lantern", id: "main") {
            MainView()
                .environment(model)
                .onAppear {
                    delegate.model = model
                    #if DEBUG
                    if Snapshots.folder != nil || CameraHelperTest.requested { return }
                    #endif
                    updater.isBusy = { [model] in model.isStreamBusy }
                    updater.start()
                    model.start()
                }
        }
        .defaultSize(width: 1440, height: 900)
        .commands { LanternCommands(model: model, updater: updater) }

        Window("Layout", id: "layout") {
            LayoutModeView()
                .environment(model)
        }
        .defaultSize(width: 1500, height: 900)

        Window("Sunday Checklist", id: "checklist") {
            SundayChecklist()
                .environment(model)
        }
        .windowResizability(.contentSize)

        Window("About Lantern", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView()
                .environment(model)
                .environment(updater)
        }
    }
}

/// Quitting while live needs a typed confirmation (plan §7.5).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var confirmedQuit = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isLive, !confirmedQuit else { return .terminateNow }
        // SwiftUI has no way to block termination with a sheet, so this one
        // prompt uses AppKit. It only appears when someone tries to quit live.
        let alert = NSAlert()
        alert.messageText = "Lantern is live"
        alert.informativeText = "Quitting ends the stream for everyone watching. To quit anyway, type END and choose Quit."
        alert.alertStyle = .critical
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = "END"
        alert.accessoryView = field
        alert.addButton(withTitle: "Keep Streaming")
        alert.addButton(withTitle: "Quit")
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        guard response == .alertSecondButtonReturn, field.stringValue.trimmingCharacters(in: .whitespaces).uppercased() == "END" else {
            return .terminateCancel
        }
        confirmedQuit = true
        Task {
            await model.endStream()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if CameraHelperTest.requested {
            Task { @MainActor in exit(await CameraHelperTest.run() ? 0 : 1) }
            return
        }
        if Snapshots.folder != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard let model = self.model else { return }
                Snapshots.run(model: model, appearance: .aqua)
                Snapshots.run(model: model, appearance: .darkAqua)
                exit(0)
            }
        }
        #endif
    }
}

struct LanternCommands: Commands {
    let model: AppModel
    let updater: Updater
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Lantern") { openWindow(id: "about") }
            if updater.isConfigured {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates || model.isStreamBusy)
            }
            Button("Setup Assistant…") { model.showSetupAssistant = true }
                .disabled(model.isLive)
        }
        CommandGroup(replacing: .help) {
            Button("Sunday Checklist") { openWindow(id: "checklist") }
                .keyboardShortcut("?", modifiers: .command)
        }
        CommandMenu("Program") {
            // The bare number keys live on the scene buttons in the main
            // window only, so typing in another window can't cut on air.
            ForEach(model.scenes.scenes) { scene in
                Button("\(scene.name)\t\(scene.shortcut ?? "")") { model.take(scene.id) }
            }
            Divider()
            Picker("Transition", selection: Binding(get: { model.transition }, set: { model.transition = $0 })) {
                Text("Cut").tag(TransitionKind.cut)
                Text("Fade").tag(TransitionKind.fade)
            }
            Divider()
            Button("Layout…") { openWindow(id: "layout") }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
        CommandMenu("Camera") {
            ForEach(model.settings.camera.presets) { p in
                Button("Recall \(p.name)") { model.recallPreset(p.id) }
            }
            Divider()
            Button("Return to Preset") { model.returnToPreset() }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Button("Autofocus") { model.autoFocus() }
        }
        if model.settings.advanced.showFaultInjectionMenu || Self.isDebug {
            CommandMenu("Faults") {
                ForEach(AppModel.Fault.allCases) { fault in
                    Button(fault.rawValue) { model.inject(fault) }
                }
            }
        }
    }

    static var isDebug: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "light.beacon.max.fill")
                .font(.system(size: 56))
                .foregroundStyle(.orange.gradient)
            Text("Lantern").font(.largeTitle.bold())
            Text("The streaming companion to Lampstand").foregroundStyle(.secondary)
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .font(.caption)
            Divider()
            Text("NDI® is a registered trademark of Vizrt NDI AB.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Streaming via HaishinKit (BSD 3-Clause). Updates via Sparkle (MIT).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(32)
        .frame(width: 380)
    }
}

