import LanternCore
import SwiftUI

/// The traffic-light colour for a health level.
func color(_ level: HealthLevel) -> Color {
    switch level {
    case .green: .green
    case .amber: .orange
    case .red: .red
    }
}

struct HealthDetail: View {
    @Environment(AppModel.self) private var model

    /// Problems first (worst first), then everything else in its usual order.
    var sorted: [ComponentHealth] {
        let problems = model.health.problems
        let ids = Set(problems.map(\.id))
        return problems + model.health.components.filter { !ids.contains($0.id) }
    }

    /// Same rules as the traffic light; parts not started yet are grey.
    func dot(_ c: ComponentHealth) -> Color {
        c.state == .idle ? .secondary : color(model.health.level(of: c))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Health").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sorted) { c in
                        row(c)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 460)
            if model.isLive {
                Text("Stream: \(model.streamStats.reconnects) reconnects, \(model.streamStats.droppedFrames) dropped frames, target \(model.streamStats.currentBitrateKbps) kbps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Reveal Logs") { NSWorkspace.shared.activateFileViewerSelecting([Log.file.currentFile]) }
                if let report = model.lastReport {
                    Button("Last Session Report") { NSWorkspace.shared.open(report) }
                }
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 520)
    }

    func row(_ c: ComponentHealth) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(dot(c)).frame(width: 10, height: 10).padding(.top, 4)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(c.name).bold()
                    Text(c.state.description + (c.detail.map { " · \($0)" } ?? ""))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(c.since, style: .relative)
                        .font(.caption).foregroundStyle(.tertiary)
                        .help("How long it's been like this")
                }
                if let advice = Advice.forComponent(c.id, state: c.state, detail: c.detail) {
                    Label(advice, systemImage: "lightbulb")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if c.state.level != .green, c.id != .lampstand, c.id != .youtube {
                Button("Try Again") { Task { await model.supervisor.restart(c.id) } }
                    .controlSize(.small)
                    .help("Restart \(c.name) now instead of waiting")
            }
        }
        .padding(.vertical, 7)
    }
}
