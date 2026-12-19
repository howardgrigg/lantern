import LanternAudio
import LanternCore
import LanternIntegrations
import LanternOutput
import LanternSources
import SwiftUI

/// The Settings window (plan §6.1). Every field validates as you type;
/// invalid values show inline and aren't saved.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Camera", systemImage: "video") { CameraSettingsTab() }
            Tab("Slides", systemImage: "rectangle.on.rectangle") { SlidesSettingsTab() }
            Tab("Audio", systemImage: "waveform") { AudioSettingsTab() }
            Tab("Stream", systemImage: "antenna.radiowaves.left.and.right") { StreamSettingsTab() }
            Tab("Recording", systemImage: "record.circle") { RecordingSettingsTab() }
            Tab("Lampstand", systemImage: "book") { LampstandSettingsTab() }
            Tab("MIDI", systemImage: "pianokeys") { MIDISettingsTab() }
            Tab("Scenes", systemImage: "rectangle.3.group") { ScenesSettingsTab() }
            Tab("Advanced", systemImage: "gearshape.2") { AdvancedSettingsTab() }
        }
        .frame(width: 680, height: 560)
    }
}

/// A binding into the model's settings that saves on every change and keeps
/// any validation problems for display.
@MainActor
struct SettingsBinder {
    let model: AppModel
    let issues: Binding<[ValidationIssue]>

    func bind<T>(_ keyPath: WritableKeyPath<LanternSettings, T>) -> Binding<T> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { value in issues.wrappedValue = model.update { $0[keyPath: keyPath] = value } }
        )
    }
}

struct IssueList: View {
    let issues: [ValidationIssue]
    var body: some View {
        ForEach(issues, id: \.description) { i in
            Label(i.description, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.caption)
        }
    }
}

// MARK: Camera

struct CameraSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []
    @State private var searching = false

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Section("NDI source") {
                HStack {
                    Picker("Camera", selection: b.bind(\.camera.ndiSourceName)) {
                        Text("Choose…").tag("")
                        ForEach(sourceNames, id: \.self) { Text($0).tag($0) }
                    }
                    Button {
                        searching = true
                        Task {
                            await model.discoverNDI()
                            searching = false
                        }
                    } label: {
                        if searching { ProgressView().controlSize(.small) } else { Text("Search") }
                    }
                }
                TextField("Extra IP addresses", text: b.bind(\.camera.extraIPs), prompt: Text("e.g. 192.168.1.50"))
                    .help("Comma-separated. Use when the camera isn't found automatically (different subnet or mDNS blocked).")
            }
            Section("Control") {
                Picker("Control method", selection: b.bind(\.camera.ptzMethod)) {
                    Text("NDI").tag(PTZMethod.ndi)
                    Text("VISCA over IP (UDP)").tag(PTZMethod.viscaUDP)
                    Text("VISCA over TCP").tag(PTZMethod.viscaTCP)
                }
                if model.settings.camera.ptzMethod != .ndi {
                    TextField("Camera IP", text: b.bind(\.camera.ipAddress))
                    TextField("Port", value: b.bind(\.camera.viscaPort), format: .number.grouping(.never))
                }
                LabeledContent("Recall speed") {
                    Slider(value: b.bind(\.camera.recallSpeed), in: 0.05...1)
                }
                LabeledContent("On-air speed limit") {
                    Slider(value: b.bind(\.camera.onAirMaxSpeed), in: 0.05...1)
                }
                Toggle("Keep manual adjustment when the next scene uses the same preset", isOn: b.bind(\.camera.keepAdjustmentOnSamePreset))
                Toggle("Game controller", isOn: b.bind(\.camera.gameControllerEnabled))
            }
            Section("Presets") {
                ForEach(Array(model.settings.camera.presets.enumerated()), id: \.element.id) { i, p in
                    HStack {
                        TextField("Name", text: b.bind(\.camera.presets[i].name))
                        TextField("Slot", value: b.bind(\.camera.presets[i].number), format: .number)
                            .frame(width: 70)
                        if i >= 2 {
                            Button(role: .destructive) {
                                issues = model.update { $0.camera.presets.remove(at: i) }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .help(i < 2 ? "\(p.name) is used by the scenes and can't be removed" : "")
                }
                Button("Add Preset") {
                    issues = model.update {
                        let n = $0.camera.presets.count + 1
                        $0.camera.presets.append(.init(id: "preset\(n)", name: "Preset \(n)", number: n))
                    }
                }
                .disabled(model.settings.camera.presets.count >= 6)
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
    }

    var sourceNames: [String] {
        var names = model.ndiSources
        let current = model.settings.camera.ndiSourceName
        if !current.isEmpty, !names.contains(current) { names.insert(current, at: 0) }
        return names
    }
}

// MARK: Slides

struct SlidesSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Section("Proclaim") {
                Picker("Source", selection: b.bind(\.slides.source)) {
                    Text("Capture a display").tag(SlideSourceKind.display)
                    Text("NDI (not recommended)").tag(SlideSourceKind.ndi)
                }
                Picker("Display", selection: b.bind(\.slides.displayName)) {
                    Text("Second display (automatic)").tag("")
                    ForEach(model.displays, id: \.name) { d in Text("\(d.name) — \(d.width)×\(d.height)").tag(d.name) }
                }
                Button("Refresh Displays") { model.refreshDevices() }
                if !ScreenSource.hasPermission {
                    Label("Screen Recording permission isn't granted. Open System Settings › Privacy & Security › Screen & System Audio Recording.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Button("Ask for Permission") { ScreenSource.requestPermission() }
                }
            }
            Section("Lyrics key (Band + lyrics)") {
                LabeledContent("Threshold") { Slider(value: b.bind(\.slides.defaultKey.threshold), in: 0...1) }
                LabeledContent("Softness") { Slider(value: b.bind(\.slides.defaultKey.softness), in: 0...0.5) }
                Text("Fine-tune per scene in Layout mode, with the matte view.").font(.caption).foregroundStyle(.secondary)
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
    }
}

// MARK: Audio

struct AudioSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Section("Desk (X32 USB)") {
                Picker("Input device", selection: b.bind(\.audio.inputDeviceUID)) {
                    Text("Choose…").tag("")
                    ForEach(model.inputDevices, id: \.uid) { Text($0.name).tag($0.uid) }
                }
                Picker("Channels", selection: b.bind(\.audio.inputChannelPair)) {
                    ForEach(0..<channelPairs(for: model.settings.audio.inputDeviceUID, input: true), id: \.self) { p in
                        Text("\(p * 2 + 1)–\(p * 2 + 2)").tag(p)
                    }
                }
                LabeledContent("Trim") {
                    Slider(value: b.bind(\.audio.deskGainDB), in: -20...20) { Text("") } minimumValueLabel: { Text("−20") } maximumValueLabel: { Text("+20") }
                }
                LabeledContent("Lip-sync delay") {
                    HStack {
                        Slider(value: b.bind(\.audio.delayMs), in: 0...500, step: 10)
                        Text("\(Int(model.settings.audio.delayMs)) ms").monospacedDigit().frame(width: 60)
                    }
                }
            }
            Section("Pre-service music") {
                HStack {
                    TextField("Playlist folder", text: b.bind(\.audio.playlistFolder))
                    Button("Choose…") { chooseFolder() }
                }
                Toggle("Shuffle", isOn: b.bind(\.audio.shuffle))
                LabeledContent("Crossfade") { Stepper("\(model.settings.audio.crossfadeSeconds, specifier: "%.0f") s", value: b.bind(\.audio.crossfadeSeconds), in: 0...10) }
                LabeledContent("Fade out on leaving Pre-service") { Stepper("\(model.settings.audio.preServiceFadeSeconds, specifier: "%.0f") s", value: b.bind(\.audio.preServiceFadeSeconds), in: 0...10) }
                LabeledContent("Music level on stream") {
                    Slider(value: b.bind(\.audio.playlistStreamGainDB), in: -30...6)
                }
            }
            Section("Foyer") {
                Picker("Output device", selection: b.bind(\.audio.foyerDeviceUID)) {
                    Text("None").tag("")
                    ForEach(model.outputDevices, id: \.uid) { Text($0.name).tag($0.uid) }
                }
                Picker("Channels", selection: b.bind(\.audio.foyerChannelPair)) {
                    ForEach(0..<channelPairs(for: model.settings.audio.foyerDeviceUID, input: false), id: \.self) { p in
                        Text("\(p * 2 + 1)–\(p * 2 + 2)").tag(p)
                    }
                }
                Toggle("Fade foyer music with the stream", isOn: b.bind(\.audio.foyerFadesWithStream))
                    .help("Off: the foyer music is faded by hand at the desk.")
            }
            Button("Refresh Devices") { model.refreshDevices() }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
    }

    func channelPairs(for uid: String, input: Bool) -> Int {
        guard let d = (input ? model.inputDevices : model.outputDevices).first(where: { $0.uid == uid }) else { return 1 }
        return max(1, (input ? d.inputChannels : d.outputChannels) / 2)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            issues = model.update { $0.audio.playlistFolder = url.path }
        }
    }
}

// MARK: Stream

struct StreamSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []
    @State private var fallbackKey = ""
    @State private var clientSecret = ""

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Section("YouTube") {
                HStack {
                    Text(model.youtubeSignedIn ? "Signed in" : "Not signed in")
                    Spacer()
                    if model.youtubeSignedIn {
                        Button("Sign Out") { Task { await model.signOutYouTube() } }
                    } else {
                        Button("Sign In with Google…") { Task { await model.signInYouTube() } }
                            .disabled(model.settings.stream.googleClientID.isEmpty)
                    }
                }
                if let m = model.youtubeMessage { Text(m).font(.caption).foregroundStyle(.secondary) }
                TextField("Google OAuth client ID", text: b.bind(\.stream.googleClientID))
                SecureField("Client secret (if the client needs one)", text: $clientSecret)
                    .onSubmit { Secrets.set(clientSecret, for: .googleClientSecret) }
                Toggle("Stream key only (don't create broadcasts)", isOn: b.bind(\.stream.streamKeyOnly))
                Toggle("Use the series artwork as the thumbnail", isOn: b.bind(\.stream.seriesThumbnail))
                    .disabled(model.settings.stream.streamKeyOnly)
                    .help("From Lampstand. YouTube only allows custom thumbnails on verified channels.")
                SecureField("Fallback stream key", text: $fallbackKey)
                    .onSubmit {
                        Secrets.set(fallbackKey.trimmingCharacters(in: .whitespacesAndNewlines), for: .fallbackStreamKey)
                        model.secretsChanged()
                    }
                    .help("Used if YouTube's API isn't available. Stored in the Keychain.")
            }
            Section("Broadcast") {
                Picker("Privacy", selection: b.bind(\.stream.privacy)) {
                    Text("Public").tag(YouTubePrivacy.public)
                    Text("Unlisted").tag(YouTubePrivacy.unlisted)
                    Text("Private").tag(YouTubePrivacy.private)
                }
                TextField("Title template", text: b.bind(\.stream.titleTemplate))
                LabeledContent("Preview", value: model.titlePreview).font(.caption)
                TextField("Description template", text: b.bind(\.stream.descriptionTemplate), axis: .vertical)
                    .lineLimit(3...6)
                Text("Placeholders: {title} {series} {passage} {preacher.name} {date} {time} {location}")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Encoding") {
                Picker("Frame rate", selection: b.bind(\.stream.frameRate)) {
                    Text("25 fps").tag(FrameRate.fps25)
                    Text("50 fps").tag(FrameRate.fps50)
                }
                .disabled(model.isLive)
                TextField("Video bitrate (kbps)", value: b.bind(\.stream.videoBitrateKbps), format: .number.grouping(.never))
                TextField("Lowest bitrate when the network struggles (kbps)", value: b.bind(\.stream.minimumBitrateKbps), format: .number.grouping(.never))
                TextField("Audio bitrate (kbps)", value: b.bind(\.stream.audioBitrateKbps), format: .number.grouping(.never))
            }
            Section("Loudness") {
                Toggle("Even out the stream's loudness", isOn: b.bind(\.stream.levelLoudness))
                Stepper(value: b.bind(\.stream.targetLUFS), in: -24 ... -10, step: 1) {
                    LabeledContent("Aim for", value: String(format: "%.0f LUFS", model.settings.stream.targetLUFS)
                        + (model.settings.stream.targetLUFS == -14 ? " (YouTube's level)" : ""))
                }
                .disabled(!model.settings.stream.levelLoudness)
                Stepper(value: b.bind(\.stream.maxBoostDB), in: 0...20, step: 1) {
                    LabeledContent("Lift quiet parts by at most", value: String(format: "%.0f dB", model.settings.stream.maxBoostDB))
                }
                .disabled(!model.settings.stream.levelLoudness)
                Stepper(value: b.bind(\.stream.delaySeconds), in: 0...10) {
                    LabeledContent("Stream delay", value: "\(model.settings.stream.delaySeconds) s")
                }
                Text("YouTube runs this far behind, which lets Lantern hear what's coming and set the level smoothly: down before the band starts, up gently once someone quiet starts speaking. The recording isn't changed. Takes effect next time you go live.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(model.isLive)
            Section("Ingest") {
                TextField("Primary", text: b.bind(\.stream.primaryIngest))
                TextField("Backup", text: b.bind(\.stream.backupIngest))
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
        .onAppear {
            fallbackKey = Secrets.get(.fallbackStreamKey) ?? ""
            clientSecret = Secrets.get(.googleClientSecret) ?? ""
        }
    }
}

// MARK: Recording

struct RecordingSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Toggle("Record a local copy", isOn: b.bind(\.recording.enabled))
            HStack {
                TextField("Folder", text: b.bind(\.recording.folder))
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { issues = model.update { $0.recording.folder = url.path } }
                }
            }
            Picker("Codec", selection: b.bind(\.recording.codec)) {
                Text("H.264").tag(RecordingCodec.h264)
                Text("HEVC").tag(RecordingCodec.hevc)
            }
            TextField("Bitrate (kbps)", value: b.bind(\.recording.bitrateKbps), format: .number.grouping(.never))
            Stepper("Warn below \(model.settings.recording.minimumFreeGB) GB free", value: b.bind(\.recording.minimumFreeGB), in: 5...200, step: 5)
            if let free = RecordOutput.freeSpaceGB(at: model.settings.recording.folderURL) {
                LabeledContent("Free space", value: String(format: "%.0f GB", free))
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
    }
}

// MARK: Lampstand

struct LampstandSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []
    @State private var status: String?

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            TextField("Server", text: b.bind(\.lampstand.serverURL), prompt: Text("https://lampstand.example.org"))
            TextField("Location", text: b.bind(\.lampstand.location))
            HStack {
                Text(Secrets.get(.lampstandToken) == nil ? "Not connected" : "Connected")
                Spacer()
                LampstandConnectButton(status: $status)
                Button("Fetch Now") { Task { await model.refreshService() } }
            }
            if let status { Text(status).font(.caption) }
            if let err = model.serviceError { Text(err).font(.caption).foregroundStyle(.orange) }
            LabeledContent("Next service", value: "\(model.service.title) — \(model.service.startsAt.formatted(date: .abbreviated, time: .shortened))")
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
    }
}

// MARK: MIDI

struct MIDISettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []
    @State private var learningFor: LanternAction?

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Section("Destination") {
                TextField("Virtual destination name", text: b.bind(\.midi.virtualDestinationName))
                Text("Proclaim sends to “\(model.settings.midi.virtualDestinationName)”. Lantern also listens to every MIDI source.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mappings") {
                ForEach(LanternAction.allCommon(presets: model.settings.camera.presets), id: \.self) { action in
                    HStack {
                        Text(action.label)
                        Spacer()
                        if let m = model.settings.midi.mappings.first(where: { $0.action == action }) {
                            Text(m.trigger.label).font(.callout.monospaced())
                            Button {
                                issues = model.update { $0.midi.mappings.removeAll { $0.action == action } }
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                        Button(learningFor == action ? "Listening…" : "Learn") {
                            learningFor = action
                            model.clearLearned()
                            model.midiLearning = true
                        }
                        .controlSize(.small)
                    }
                }
            }
            Section("Incoming messages") {
                if model.midiLog.isEmpty {
                    Text("Nothing received yet.").foregroundStyle(.secondary)
                }
                ForEach(Array(model.midiLog.prefix(12).enumerated()), id: \.offset) { _, e in
                    Text("\(e.at.formatted(date: .omitted, time: .standard))  \(e.sourceName)  \(e.trigger.label)  value \(e.value)").font(.caption.monospaced())
                }
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
        .onChange(of: model.learnedTrigger) {
            guard let trigger = model.learnedTrigger, let action = learningFor else { return }
            issues = model.update {
                $0.midi.mappings.removeAll { $0.action == action || $0.trigger == trigger }
                $0.midi.mappings.append(.init(trigger: trigger, action: action))
            }
            learningFor = nil
            model.clearLearned()
        }
    }
}

// MARK: Scenes

struct ScenesSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var issues: [ValidationIssue] = []

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Picker("Default transition", selection: b.bind(\.scenes.defaultTransition)) {
                Text("Cut").tag(TransitionKind.cut)
                Text("Fade").tag(TransitionKind.fade)
            }
            LabeledContent("Fade length") {
                Stepper("\(model.settings.scenes.fadeDurationMs) ms", value: b.bind(\.scenes.fadeDurationMs), in: 100...2000, step: 100)
            }
            LabeledContent("scenes.json", value: model.settings.scenesURL.path)
                .font(.caption)
            HStack {
                Button("Open Layout Mode") { openWindow(id: "layout") }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.settings.scenesURL]) }
                Button("Reload from Disk") { model.reloadScenesFromDisk() }
            }
            if !model.scenesProblems.isEmpty {
                IssueList(issues: model.scenesProblems.map { ValidationIssue("scenes", $0) })
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
    }
}

// MARK: Advanced

struct AdvancedSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Environment(Updater.self) private var updater
    @State private var issues: [ValidationIssue] = []
    @State private var confirmReset = false

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Toggle("Show the Faults menu (testing only)", isOn: b.bind(\.advanced.showFaultInjectionMenu))
            Toggle("Sound an alert when desk audio is lost while live", isOn: b.bind(\.advanced.alertSound))
            Section("Appearance") {
                Toggle("Dark main window", isOn: b.bind(\.advanced.darkMainWindow))
                Text("Easier on the eyes in a dim room, and the picture stands out. Off follows the Mac's own setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Camera") {
                Toggle("Run the camera in a separate helper process", isOn: b.bind(\.advanced.cameraInHelper))
                Text("Recommended. If the NDI software crashes, only the helper stops and Lantern restarts it while the stream carries on. Changes take effect next time Lantern opens.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if updater.isConfigured {
                Section("Updates") {
                    Toggle("Check for updates automatically", isOn: Binding(
                        get: { updater.automaticallyChecks },
                        set: { updater.automaticallyChecks = $0 }
                    ))
                    HStack {
                        Button("Check Now") { updater.checkForUpdates() }
                            .disabled(!updater.canCheckForUpdates || model.isStreamBusy)
                        if let last = updater.lastChecked {
                            Text("Last checked \(last.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("Lantern checks once a day and asks before installing anything. It never checks or asks while it's live.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Settings file") {
                HStack {
                    Button("Export…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "Lantern Settings.json"
                        if panel.runModal() == .OK, let url = panel.url { try? model.exportSettings(to: url) }
                    }
                    Button("Import…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.json]
                        if panel.runModal() == .OK, let url = panel.url {
                            do { try model.importSettings(from: url) } catch { issues = [ValidationIssue("import", error.localizedDescription)] }
                        }
                    }
                    Button("Reset to Defaults…", role: .destructive) { confirmReset = true }
                        .disabled(model.isLive)
                }
                Button("Reveal Settings Folder") { NSWorkspace.shared.open(LanternSettings.defaultFolder) }
                Button("Reveal Logs") { NSWorkspace.shared.open(Log.folder) }
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset all settings to their defaults?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { model.resetSettings() }
        } message: {
            Text("Keychain secrets (stream keys, sign-ins) are kept. Your scenes.json isn't touched.")
        }
    }
}

extension LanternAction {
    /// The actions offered for MIDI Learn.
    static func allCommon(presets: [CameraPreset]) -> [LanternAction] {
        SceneDocument.standard.scenes.map { .scene($0.id) }
            + TransitionKind.allCases.map { .transition($0) }
            + presets.map { .ptzPreset($0.id) }
            + PlaylistCommand.allCases.map { .playlist($0) }
    }
}

/// Connect… for Lampstand (Settings and the setup assistant): opens the
/// browser to approve Lantern, then reports who it's connected as.
struct LampstandConnectButton: View {
    @Environment(AppModel.self) private var model
    @Binding var status: String?
    @State private var working = false

    var body: some View {
        Button {
            working = true
            Task {
                do { status = "Connected as \(try await model.connectLampstand())" } catch { status = error.localizedDescription }
                working = false
            }
        } label: {
            if working { ProgressView().controlSize(.small) } else { Text("Connect…") }
        }
        .disabled(model.settings.lampstand.serverURL.isEmpty || working)
    }
}
