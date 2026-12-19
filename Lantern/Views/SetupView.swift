import LanternCore
import LanternIntegrations
import SwiftUI

/// The Setup tab (plan §6): weekly camera framing, the service details from
/// Lampstand (editable), and the YouTube broadcast.
struct SetupView: View {
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            CameraSetup()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ServiceEditor()
                    Divider()
                    YouTubeStatus()
                }
                .padding(18)
            }
            .frame(width: 420)
        }
    }
}

/// Weekly camera setup (plan §4.7, key volunteer feature): big preview with
/// joystick, zoom and focus, a ghost of last week's still, and Save/Test
/// buttons for each preset.
struct CameraSetup: View {
    @Environment(AppModel.self) private var model
    @State private var ghostPreset: String? = "band"
    @State private var ghostOpacity = 0.4
    @State private var ghostVersion = 0
    @State private var confirmSave: CameraPreset?

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                if let engine = model.engine {
                    MetalPreviewView(source: engine.cameraPreview, framesPerSecond: 25)
                } else {
                    Color.black
                }
                if let id = ghostPreset, let image = NSImage(contentsOf: AppModel.referenceStillURL(for: id)) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .opacity(ghostOpacity)
                        .allowsHitTesting(false)
                        .id(ghostVersion)
                }
                // Rule-of-thirds guides for framing.
                GeometryReader { g in
                    Path { p in
                        for i in 1...2 {
                            let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                            p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                        }
                    }
                    .stroke(.white.opacity(0.25), lineWidth: 1)
                }
                .allowsHitTesting(false)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(.black)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onAppear { model.cameraPreviewWanted += 1 }
            .onDisappear { model.cameraPreviewWanted -= 1 }

            HStack(alignment: .top, spacing: 24) {
                HStack(spacing: 14) {
                    Joystick(onMove: { model.cameraJoystick(x: $0, y: $1) }, onRelease: { model.cameraRelease() })
                        .frame(width: 140, height: 140)
                    ZoomRocker(onZoom: { model.cameraZoom($0) }, onRelease: { model.cameraRelease() })
                        .frame(width: 44, height: 140)
                    VStack {
                        NudgePad()
                        Button("Autofocus") { model.autoFocus() }.controlSize(.small)
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Ghost").font(.subheadline.bold())
                        Picker("Ghost", selection: $ghostPreset) {
                            Text("Off").tag(String?.none)
                            ForEach(model.settings.camera.presets) { Text($0.name).tag(String?.some($0.id)) }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        Slider(value: $ghostOpacity, in: 0.3...0.5)
                            .frame(width: 110)
                            .help("Ghost opacity")
                    }
                    Text("Line the picture up with last week’s ghost, then save.")
                        .font(.caption).foregroundStyle(.secondary)
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                        ForEach(model.settings.camera.presets) { p in
                            GridRow {
                                Text(p.name).frame(width: 130, alignment: .leading)
                                Button("Save as \(p.name)") { confirmSave = p }
                                    .buttonStyle(.borderedProminent)
                                Button("Test") {
                                    model.recallPreset(p.id)
                                    ghostPreset = p.id
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .confirmationDialog("Save the camera’s position as \(confirmSave?.name ?? "")?", isPresented: Binding(
            get: { confirmSave != nil }, set: { if !$0 { confirmSave = nil } })) {
            Button("Save") {
                if let p = confirmSave {
                    model.storePreset(p.id)
                    ghostPreset = p.id
                    Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        ghostVersion += 1
                    }
                }
            }
        } message: {
            Text("This replaces the preset stored in the camera and the reference still.")
        }
    }
}

/// Service details: fetched from Lampstand, editable by hand.
struct ServiceEditor: View {
    @Environment(AppModel.self) private var model
    @State private var draft: ServiceInfo = .placeholder()
    @State private var editing = false
    @State private var refreshing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("This Week’s Service").font(.title3.bold())
                Spacer()
                Button {
                    refreshing = true
                    Task {
                        await model.refreshService()
                        refreshing = false
                        draft = model.service
                    }
                } label: {
                    if refreshing { ProgressView().controlSize(.small) } else { Label("Fetch", systemImage: "arrow.clockwise") }
                }
                .help("Fetch from Lampstand")
            }
            Text("Source: \(model.serviceOrigin.rawValue)").font(.caption).foregroundStyle(.secondary)
            if let err = model.serviceError {
                Text(err).font(.caption).foregroundStyle(.orange)
            }
            Form {
                TextField("Title", text: $draft.title)
                TextField("Passage", text: Binding(get: { draft.passage ?? "" }, set: { draft.passage = $0.isEmpty ? nil : $0 }))
                TextField("Series", text: Binding(get: { draft.series ?? "" }, set: { draft.series = $0.isEmpty ? nil : $0 }))
                TextField("Preacher", text: Binding(get: { draft.preacher?.name ?? "" },
                                                    set: { draft.preacher = $0.isEmpty ? nil : .init(name: $0, role: draft.preacher?.role) }))
                DatePicker("Starts", selection: $draft.startsAt)
            }
            .formStyle(.columns)
            .onChange(of: draft) { editing = draft != model.service }
            HStack {
                Spacer()
                Button("Revert") { draft = model.service }.disabled(!editing)
                Button("Use These Details") { model.setService(draft, origin: .manual) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!editing)
            }
            LabeledContent("YouTube title") { Text(model.titlePreview).textSelection(.enabled) }
                .font(.callout)
        }
        .onAppear { draft = model.service }
        .onChange(of: model.service) { if !editing { draft = model.service } }
    }
}

struct YouTubeStatus: View {
    @Environment(AppModel.self) private var model
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("YouTube").font(.title3.bold())
            if model.streamKeyOnly {
                Label("Stream key only: Lantern won’t create the broadcast.", systemImage: "key")
                    .font(.callout)
            } else if !model.youtubeSignedIn {
                Text("Not signed in. Sign in under Settings › Stream, or use stream key only.").font(.callout)
            } else if let b = model.broadcast {
                LabeledContent("Broadcast", value: b.title)
                LabeledContent("Status", value: b.lifeCycleStatus)
                LabeledContent("Privacy", value: b.privacy)
                HStack {
                    if let url = b.studioURL { Link("Open in YouTube Studio", destination: url) }
                    if let url = b.watchURL { Link("Watch page", destination: url) }
                }
            } else {
                Text("No broadcast yet. Lantern creates it at Go Live, or now:").font(.callout)
            }
            if model.youtubeSignedIn, !model.streamKeyOnly {
                Button {
                    working = true
                    Task {
                        await model.prepareBroadcast()
                        working = false
                    }
                } label: {
                    if working { ProgressView().controlSize(.small) } else { Text(model.broadcast == nil ? "Create Broadcast Now" : "Update Broadcast") }
                }
                .disabled(working || model.isLive)
            }
            if let m = model.youtubeMessage { Text(m).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
