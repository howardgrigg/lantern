import LanternCore
import LanternSources
import SwiftUI

/// First-run setup, one thing at a time, with a live check at each step
/// (camera picture, slide picture, desk meter). Everything it changes is an
/// ordinary setting, so it can be re-run any time from the Lantern menu.
struct SetupAssistant: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var step: Step

    init(start: Step = .welcome) {
        _step = State(initialValue: start)
    }

    enum Step: Int, CaseIterable {
        case welcome, camera, slides, sound, service, youtube, done
        var title: String {
            switch self {
            case .welcome: "Welcome"
            case .camera: "Camera"
            case .slides: "Slides"
            case .sound: "Sound"
            case .service: "Service details"
            case .youtube: "YouTube"
            case .done: "All set"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // Step list.
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Step.allCases, id: \.self) { s in
                    HStack(spacing: 8) {
                        Image(systemName: s.rawValue < step.rawValue ? "checkmark.circle.fill" : s == step ? "circle.inset.filled" : "circle")
                            .foregroundStyle(s.rawValue < step.rawValue ? .green : s == step ? Color.accentColor : .secondary)
                        Text(s.title).fontWeight(s == step ? .semibold : .regular)
                    }
                    .padding(.vertical, 4)
                }
                Spacer()
            }
            .padding(20)
            .frame(width: 180)
            .background(.quaternary.opacity(0.5))

            VStack(alignment: .leading, spacing: 16) {
                Group {
                    switch step {
                    case .welcome: WelcomeStep()
                    case .camera: CameraStep()
                    case .slides: SlidesStep()
                    case .sound: SoundStep()
                    case .service: ServiceStep()
                    case .youtube: YouTubeStep()
                    case .done: DoneStep()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                HStack {
                    if step != .welcome {
                        Button("Back") { move(-1) }
                    }
                    Spacer()
                    if step != .done, step != .welcome {
                        Button("Skip for Now") { move(1) }
                            .help("You can set this up later in Settings")
                    }
                    Button(step == .done ? "Finish" : step == .welcome ? "Get Started" : "Next") {
                        if step == .done { finish() } else { move(1) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
        }
        .frame(width: 820, height: 600)
        .onChange(of: step) { syncPreview() }
        .onDisappear {
            model.layoutEditing = nil
        }
    }

    func move(_ by: Int) {
        if let next = Step(rawValue: step.rawValue + by) { step = next }
    }

    func finish() {
        UserDefaults.standard.set(true, forKey: "setupAssistant.done")
        dismiss()
    }

    /// The slides step previews the Proclaim scene through Layout mode's
    /// preview; nothing touches the program.
    func syncPreview() {
        model.layoutEditing = step == .slides ? model.scenes[.proclaimFull] : nil
    }
}

private struct StepHeader: View {
    let title: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title2.bold())
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct CheckRow: View {
    let ok: Bool
    let text: String
    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
        }
    }
}

private struct WelcomeStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "light.beacon.max.fill")
                .font(.system(size: 54))
                .foregroundStyle(.orange.gradient)
            StepHeader(title: "Let's set Lantern up",
                       detail: "This takes about five minutes, and you only do it once. Each step checks that things are actually working before you move on.")
            VStack(alignment: .leading, spacing: 8) {
                Text("Before you start:").font(.headline)
                Label("The camera is switched on and plugged into the network", systemImage: "video")
                Label("Proclaim is open, showing on the second screen", systemImage: "rectangle.on.rectangle")
                Label("The X32 is on and its USB cable is plugged into this Mac", systemImage: "slider.vertical.3")
            }
        }
    }
}

private struct CameraStep: View {
    @Environment(AppModel.self) private var model
    @State private var searching = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(title: "Camera", detail: "Pick the camera from the list. Its picture should appear below.")
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button {
                            searching = true
                            Task {
                                await model.discoverNDI()
                                searching = false
                            }
                        } label: {
                            if searching { ProgressView().controlSize(.small) } else { Label("Search Again", systemImage: "arrow.clockwise") }
                        }
                    }
                    if model.ndiSources.isEmpty, !searching {
                        Text("No cameras found yet. Check it's on and on the same network, then search again.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(model.ndiSources, id: \.self) { name in
                        Button {
                            model.update { $0.camera.ndiSourceName = name }
                        } label: {
                            HStack {
                                Image(systemName: model.settings.camera.ndiSourceName == name ? "largecircle.fill.circle" : "circle")
                                Text(name).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Divider()
                    CheckRow(ok: model.camera.signal == .live, text: model.camera.signal == .live ? "Receiving the camera" : "No picture yet")
                }
                .frame(width: 230, alignment: .leading)
                CameraOnlyPreview()
                    .frame(maxWidth: .infinity)
            }
        }
        .task {
            searching = true
            await model.discoverNDI()
            searching = false
        }
    }
}

private struct SlidesStep: View {
    @Environment(AppModel.self) private var model
    @State private var permission = ScreenSource.hasPermission

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(title: "Slides", detail: "Lantern captures Proclaim from the second screen. You should see the current slide below.")
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    CheckRow(ok: permission, text: permission ? "Screen recording allowed" : "Lantern needs permission to see the screen")
                    if !permission {
                        Button("Allow…") {
                            ScreenSource.requestPermission()
                            permission = ScreenSource.hasPermission
                        }
                        Text("If macOS asks you to quit and reopen Lantern, do that, then come back here from the Lantern menu.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker("Screen", selection: Binding(get: { model.settings.slides.displayName },
                                                        set: { v in model.update { $0.slides.displayName = v } })) {
                        Text("Second screen (automatic)").tag("")
                        ForEach(model.displays, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    CheckRow(ok: model.health[.slides]?.state == .running, text: model.health[.slides]?.state == .running ? "Capturing" : "Not capturing yet")
                }
                .frame(width: 230, alignment: .leading)
                Group {
                    if let engine = model.engine {
                        MetalPreviewView(source: engine.layoutPreview, framesPerSecond: 10)
                    } else {
                        Color.black
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: .infinity)
            }
        }
        .onAppear { model.refreshDevices() }
    }
}

private struct SoundStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(title: "Sound", detail: "Choose the X32, then play something or talk into a mic: the Desk meter should move.")
            Form {
                Picker("Desk input", selection: Binding(get: { model.settings.audio.inputDeviceUID },
                                                       set: { v in model.update { $0.audio.inputDeviceUID = v } })) {
                    Text("Choose…").tag("")
                    ForEach(model.inputDevices, id: \.uid) { Text($0.name).tag($0.uid) }
                }
                Picker("Channels", selection: Binding(get: { model.settings.audio.inputChannelPair },
                                                     set: { v in model.update { $0.audio.inputChannelPair = v } })) {
                    ForEach(0..<pairs, id: \.self) { p in Text("\(p * 2 + 1) and \(p * 2 + 2)").tag(p) }
                }
                .help("Which pair of USB channels carries the stream mix from the X32")
                LabeledContent("Desk level") {
                    HStack {
                        Meter(peak: model.deskMeter.peak, rms: model.deskMeter.rms)
                            .frame(width: 14, height: 50)
                        CheckRow(ok: model.desk.hasRecentSignal, text: model.desk.hasRecentSignal ? "Hearing the desk" : "Nothing heard yet")
                    }
                }
                Picker("Foyer speakers", selection: Binding(get: { model.settings.audio.foyerDeviceUID },
                                                           set: { v in model.update { $0.audio.foyerDeviceUID = v } })) {
                    Text("None").tag("")
                    ForEach(model.outputDevices, id: \.uid) { Text($0.name).tag($0.uid) }
                }
                LabeledContent("Pre-service music") {
                    HStack {
                        Text(model.settings.audio.playlistFolder.isEmpty ? "No folder chosen" : (model.settings.audio.playlistFolder as NSString).lastPathComponent)
                            .foregroundStyle(model.settings.audio.playlistFolder.isEmpty ? .secondary : .primary)
                        Button("Choose…") { chooseFolder() }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .onAppear { model.refreshDevices() }
    }

    var pairs: Int {
        guard let d = model.inputDevices.first(where: { $0.uid == model.settings.audio.inputDeviceUID }) else { return 1 }
        return max(1, d.inputChannels / 2)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use This Folder"
        if panel.runModal() == .OK, let url = panel.url {
            model.update { $0.audio.playlistFolder = url.path }
        }
    }
}

private struct ServiceStep: View {
    @Environment(AppModel.self) private var model
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(title: "Service details",
                       detail: "Lantern gets each week's title, passage and preacher from Lampstand, for the pre-service screen and the YouTube title. You can skip this and type them in each week.")
            Form {
                TextField("Lampstand address", text: Binding(get: { model.settings.lampstand.serverURL },
                                                            set: { v in model.update { $0.lampstand.serverURL = v } }),
                          prompt: Text("https://…"))
                HStack {
                    LampstandConnectButton(status: $status)
                    if let status { Text(status).font(.callout) }
                }
                if model.serviceOrigin == .lampstand {
                    CheckRow(ok: true, text: "Next service: \(model.service.title)")
                }
            }
            .formStyle(.grouped)
        }
    }
}

private struct YouTubeStep: View {
    @Environment(AppModel.self) private var model
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(title: "YouTube",
                       detail: "Signing in lets Lantern create each week's broadcast with the right title. Or just paste the stream key from YouTube Studio and set titles there.")
            Form {
                Section("Sign in (recommended)") {
                    HStack {
                        CheckRow(ok: model.youtubeSignedIn, text: model.youtubeSignedIn ? "Signed in" : "Not signed in")
                        Spacer()
                        Button("Sign In with Google…") { Task { await model.signInYouTube() } }
                            .disabled(model.settings.stream.googleClientID.isEmpty || model.youtubeSignedIn)
                    }
                    if model.settings.stream.googleClientID.isEmpty {
                        Text("Signing in needs a Google client ID in Settings › Stream (ask Howard). Use a stream key for now.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Or use a stream key") {
                    SecureField("Stream key", text: $key)
                        .onSubmit(save)
                    HStack {
                        CheckRow(ok: model.hasStreamKey, text: model.hasStreamKey ? "Stream key saved" : "No key yet")
                        Spacer()
                        Button("Save Key", action: save).disabled(key.isEmpty)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    func save() {
        guard !key.isEmpty else { return }
        Secrets.set(key.trimmingCharacters(in: .whitespacesAndNewlines), for: .fallbackStreamKey)
        key = ""
        model.secretsChanged()
    }
}

private struct DoneStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(title: "All set", detail: "Here's where things stand. Anything not ticked can be sorted later in Settings, and the readiness row on the main screen keeps an eye on it every Sunday.")
            VStack(alignment: .leading, spacing: 8) {
                CheckRow(ok: model.camera.signal == .live, text: "Camera")
                CheckRow(ok: model.health[.slides]?.state == .running, text: "Slides")
                CheckRow(ok: model.desk.hasRecentSignal, text: "Desk sound")
                CheckRow(ok: !model.settings.audio.playlistFolder.isEmpty, text: "Pre-service music")
                CheckRow(ok: model.serviceOrigin == .lampstand, text: "Lampstand")
                CheckRow(ok: model.youtubeSignedIn || model.hasStreamKey, text: "YouTube")
            }
            .font(.title3)
            Text("Next: on Sunday, follow the checklist in the README (Help › Sunday Checklist).")
                .foregroundStyle(.secondary)
        }
    }
}
