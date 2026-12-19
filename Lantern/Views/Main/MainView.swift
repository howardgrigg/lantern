import LanternCore
import LanternEngine
import SwiftUI

/// The operate window (plan §6), organised by task:
///
/// - **Toolbar:** what's happening (service, LIVE timer), how it's going
///   (one status light with a plain sentence), and the big action (Go Live /
///   End Stream) in a fixed place.
/// - **Picture:** the program monitor with tall audio meters beside it, and
///   one line under it that answers "ready?" before going live and "is it
///   getting out?" once live.
/// - **Scenes:** live thumbnails, so volunteers pick by picture, not name.
/// - **Music:** the pre-service playlist in its own bar.
/// - **Camera:** a native inspector with one movement control and presets
///   shown as pictures. Pinned open while live.
///
/// Red is kept for "on air" (tally, LIVE, End Stream); problems are orange.
struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var mode: Mode = .operate
    @State private var showCamera = true
    @State private var showPreflight = false
    @State private var confirmGoLive = false

    enum Mode: String, CaseIterable, Identifiable {
        case operate = "Operate"
        case setup = "Setup"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            BannerStack()
            if let offer = model.resumeOffer, !model.isLive {
                ResumeBanner(journal: offer)
            }
            switch mode {
            case .operate:
                operate
                    .inspector(isPresented: inspectorShown) {
                        CameraInspector()
                            .inspectorColumnWidth(min: 300, ideal: 340, max: 420)
                            .background { snapshotBackground }
                    }
            case .setup:
                SetupView()
            }
        }
        .toolbar { toolbar }
        .sheet(isPresented: $showPreflight) { PreflightSheet(forGoLive: false) }
        .sheet(isPresented: $confirmGoLive) { PreflightSheet(forGoLive: true) }
        .sheet(isPresented: Bindable(model).showSetupAssistant) { SetupAssistant() }
        .navigationTitle("Lantern")
        .toolbar(removing: .title)
        .preferredColorScheme(model.mainWindowScheme)
        .onAppear { model.thumbnailsWanted += 1 }
        .onDisappear { model.thumbnailsWanted -= 1 }
    }

    /// Offscreen captures don't draw the sidebar material, so snapshots get
    /// a plain background in its place.
    @ViewBuilder private var snapshotBackground: some View {
        #if DEBUG
        if model.snapshotScheme != nil { Color(nsColor: .windowBackgroundColor) }
        #endif
    }

    /// The camera inspector can't be closed while live: it's where the
    /// camera is driven from.
    private var inspectorShown: Binding<Bool> {
        Binding(get: { showCamera || model.isLive }, set: { showCamera = $0 })
    }

    private var operate: some View {
        GeometryReader { g in
            // Scene tiles take their height from the width available; the
            // monitor gets the rest.
            let tileWidth = (g.size.width - 32 - SceneStrip.spacing * 5) / 6
            let stripHeight = (tileWidth - 6) * 9 / 16 + 6 + 7 + 20
            VStack(spacing: 14) {
                MonitorRow()
                    .frame(maxHeight: .infinity)
                StatusLine { showPreflight = true }
                SceneStrip()
                    .frame(height: stripHeight)
                MusicBar()
            }
            .padding(16)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("Operate runs the service. Setup frames the camera and checks the week's details.")
        }
        ToolbarItem(placement: .principal) {
            ServiceTitle()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            HealthButton()
            Button {
                openWindow(id: "layout")
            } label: {
                Label("Layout", systemImage: "rectangle.3.group")
            }
            .help("Adjust how the scenes look")
            Button {
                showCamera.toggle()
            } label: {
                Label("Camera", systemImage: "sidebar.trailing")
            }
            .disabled(model.isLive)
            .help(model.isLive ? "The camera panel stays open while live" : "Show or hide the camera panel")
        }
        ToolbarItem(placement: .primaryAction) {
            GoLiveControl(confirmGoLive: $confirmGoLive)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

// MARK: Toolbar pieces

/// Service title, and under it the start time or the LIVE timer.
private struct ServiceTitle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 1) {
            Text(model.service.title)
                .font(.headline)
                .lineLimit(1)
            if model.isLive, let since = model.liveSince {
                HStack(spacing: 5) {
                    Image(systemName: model.isPractice ? "graduationcap.fill" : "circle.fill")
                        .font(.system(size: 7))
                        .symbolEffect(.pulse, options: .repeating, isActive: !model.isPractice)
                    Text(model.isPractice ? "PRACTICE" : "LIVE").fontWeight(.bold)
                    Text(since, style: .timer).monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(model.isPractice ? Color.blue : Color.red)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(Self.startLine(model.service.startsAt, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(minWidth: 260)
    }

    static func startLine(_ start: Date, now: Date) -> String {
        let time = start.formatted(date: .omitted, time: .shortened)
        let minutes = Int((start.timeIntervalSince(now) / 60).rounded(.up))
        switch minutes {
        case ...0: return "Started \(time)"
        case 1: return "Starts \(time) · in 1 min"
        case 2...120: return "Starts \(time) · in \(minutes) min"
        default: return "Starts \(start.formatted(date: .abbreviated, time: .shortened))"
        }
    }
}

/// The one status light, with a sentence saying what (if anything) is wrong.
private struct HealthButton: View {
    @Environment(AppModel.self) private var model
    @State private var show = false

    var body: some View {
        Button {
            show.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(color(model.health.overall))
                    .frame(width: 9, height: 9)
                Text(summary)
                    .lineLimit(1)
            }
            .frame(maxWidth: 260)
        }
        .popover(isPresented: $show, arrowEdge: .bottom) { HealthDetail() }
        .help("What every part of Lantern is doing")
    }

    var summary: String {
        guard let worst = model.health.problems.first else { return "All good" }
        return "\(worst.name): \(Self.short(worst.state))"
    }

    static func short(_ s: ComponentState) -> String {
        switch s {
        case .degraded(let why), .failed(let why):
            let first = why.split(separator: ";").first.map(String.init) ?? why
            return first.count > 34 ? String(first.prefix(32)) + "…" : first
        case .restarting: return "reconnecting…"
        default: return s.description
        }
    }
}

/// Go Live (opens the checks) or End Stream (hold), sized for the toolbar.
private struct GoLiveControl: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmGoLive: Bool

    var body: some View {
        if model.isEndingStream {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Finishing…").font(.body.bold())
            }
            .padding(.horizontal, 14)
            .help("YouTube runs \(model.settings.stream.delaySeconds) seconds behind, so Lantern is sending the last of the service before it stops.")
        } else if model.isLive {
            HoldToConfirmButton(title: model.isPractice ? "End Practice" : "End Stream",
                                seconds: model.isPractice ? 1 : 2, compact: true) {
                Task { await model.endStream() }
            }
        } else {
            Button {
                confirmGoLive = true
            } label: {
                Label(model.isGoingLive ? "Going Live…" : "Go Live", systemImage: "dot.radiowaves.left.and.right")
                    .labelStyle(.titleAndIcon)
                    .font(.body.bold())
            }
            .buttonStyle(SolidButtonStyle(color: .red, compact: true))
            .disabled(model.isGoingLive)
            .help("Check everything, then start streaming")
            .modifier(Pulse(active: model.shouldGoLiveSoon))
        }
    }
}
