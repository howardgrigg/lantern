import LanternCore
import SwiftUI

/// The README's Sunday checklist, in the app, tickable. Steps Lantern can
/// check for itself tick themselves; the rest are ticked by hand and reset
/// each day.
struct SundayChecklist: View {
    @Environment(AppModel.self) private var model
    @State private var ticks: Set<String> = []
    @State private var showPreflight = false

    private var dayKey: String { "checklist.\(Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)))" }

    struct Step: Identifiable {
        let id: String
        let title: String
        let detail: String
        /// nil = ticked by hand; otherwise Lantern decides.
        let auto: Bool?
    }

    var before: [Step] {
        [
            Step(id: "power", title: "Turn on the camera and the X32, and open Proclaim on the second screen",
                 detail: "Lantern ticks this when it can see all three.",
                 auto: model.camera.signal == .live && model.health[.slides]?.state == .running && model.health[.deskAudio]?.state == .running),
            Step(id: "details", title: "Check the title, passage and preacher",
                 detail: "Now: “\(model.titlePreview)”. Fix them in Setup › This Week's Service if they're wrong.", auto: nil),
            Step(id: "framing", title: "Check the camera framing",
                 detail: "Setup › Test next to Band and Sermon. If it's been bumped, line it up with the ghost and Save.", auto: nil),
            Step(id: "music", title: "Start the pre-service music",
                 detail: "Pre-service (key 1) selected and the music playing.",
                 auto: model.currentScene == .preService && model.playlistPlaying),
            Step(id: "checks", title: "Run the checks",
                 detail: "Everything green, or at least nothing red marked Required.",
                 auto: !model.preflight.isEmpty && !model.preflight.blocksGoLive && !model.preflight.contains { $0.status == .pending }),
        ]
    }

    var live: [Step] {
        [
            Step(id: "golive", title: "Press Go Live, about 10 minutes before the start",
                 detail: "The picture gets a red border and a LIVE timer.", auto: model.isLive),
            Step(id: "end", title: "After the service, hold End Stream for 2 seconds",
                 detail: "This ends the YouTube broadcast and closes the recording.", auto: nil),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Sunday Checklist").font(.largeTitle.bold())
                section("Before the service (about 30 minutes out)", before)
                section("Going live", live)
                VStack(alignment: .leading, spacing: 6) {
                    Text("During the service").font(.headline)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                        ForEach(model.scenes.scenes) { scene in
                            GridRow {
                                Text(scene.shortcut ?? "").font(.body.monospaced().bold())
                                Text(scene.name)
                            }
                        }
                    }
                    Text("Arrow keys nudge the camera (⇧ for bigger steps). If something looks wrong, click the coloured light in the bottom corner: it says what to do.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Run the Checks…") { showPreflight = true }
                    Spacer()
                    Button("Untick Everything") {
                        ticks = []
                        save()
                    }
                }
            }
            .padding(24)
        }
        .frame(width: 560, height: 680)
        .onAppear { ticks = Set(UserDefaults.standard.stringArray(forKey: dayKey) ?? []) }
        .sheet(isPresented: $showPreflight) { PreflightSheet(forGoLive: false) }
    }

    func section(_ title: String, _ steps: [Step]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            ForEach(steps) { step in
                let done = step.auto ?? ticks.contains(step.id)
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        guard step.auto == nil else { return }
                        if ticks.contains(step.id) { ticks.remove(step.id) } else { ticks.insert(step.id) }
                        save()
                    } label: {
                        Image(systemName: done ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .foregroundStyle(done ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(step.auto != nil)
                    .help(step.auto != nil ? "Lantern ticks this for you" : "Tick when done")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title).strikethrough(done, color: .secondary)
                        Text(step.detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    func save() { UserDefaults.standard.set(Array(ticks), forKey: dayKey) }
}
