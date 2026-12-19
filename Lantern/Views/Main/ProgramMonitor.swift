import LanternCore
import LanternEngine
import SwiftUI

// The program monitor, with the meters beside it.

/// The program monitor with the meters beside it, sized so both share the
/// monitor's height.
struct MonitorRow: View {
    static let meterWidth: CGFloat = 132
    static let gap: CGFloat = 12

    var body: some View {
        GeometryReader { g in
            let monitorWidth = min(g.size.width - Self.meterWidth - Self.gap, g.size.height * 16 / 9)
            let height = monitorWidth * 9 / 16
            HStack(spacing: Self.gap) {
                ProgramMonitor()
                    .frame(width: monitorWidth, height: height)
                MeterStrip()
                    .frame(width: Self.meterWidth, height: height)
            }
            .frame(width: g.size.width, height: g.size.height)
        }
    }
}

private struct ProgramMonitor: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack(alignment: .topLeading) {
            SceneImage(source: model.engine?.programPreview, scene: model.currentScene, framesPerSecond: model.thermal == .critical ? 10 : 30)
                .overlay {
                    if model.engine == nil, !model.hasDemoStills {
                        ContentUnavailableView("No program output", systemImage: "exclamationmark.triangle",
                                               description: Text(model.compositorError ?? ""))
                            .foregroundStyle(.white)
                    }
                }
            if model.isLive {
                Label(model.isPractice ? "PRACTICE" : "ON AIR", systemImage: model.isPractice ? "graduationcap.fill" : "circle.fill")
                    .labelStyle(TallyLabelStyle())
                    .background(model.isPractice ? Color.blue : Color.red, in: Capsule())
                    .padding(12)
            }
            // Preview-only: viewers see the held frame, not this badge.
            if model.scenes[model.currentScene]?.usesCamera == true, model.camera.signal != .live {
                Label(model.camera.signal == .holding ? "Camera: holding last frame" : "Camera lost", systemImage: "video.slash.fill")
                    .font(.caption.bold())
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.orange, in: Capsule())
                    .foregroundStyle(.black)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topTrailing)
            }
        }
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tally, lineWidth: model.isLive ? 3 : 1)
        }
        .animation(.easeInOut(duration: 0.25), value: model.isLive)
    }

    var tally: Color {
        guard model.isLive else { return Color.primary.opacity(0.12) }
        return model.isPractice ? .blue : .red
    }
}

private struct TallyLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 7))
            configuration.title.font(.caption.weight(.heavy)).tracking(0.6)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9).padding(.vertical, 4)
    }
}

/// A live Metal preview, or in debug snapshots the scene's demo still.
struct SceneImage: View {
    @Environment(AppModel.self) private var model
    let source: TripleBuffer<CVPixelBuffer>?
    let scene: SceneID
    var framesPerSecond = 30

    var body: some View {
        Group {
            if let source {
                MetalPreviewView(source: source, framesPerSecond: framesPerSecond)
            } else if let still = model.demoStill(for: scene) {
                Image(nsImage: still).resizable().aspectRatio(16 / 9, contentMode: .fill)
            } else {
                Color.black
            }
        }
    }
}

/// Tall meters with a dB scale. Desk shows "No sound" when it's silent.
private struct MeterStrip: View {
    @Environment(AppModel.self) private var model
    static let marks: [Float] = [0, -6, -12, -20, -30, -40, -60]

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                scale
                Meter(peak: model.deskMeter.peak, rms: model.deskMeter.rms)
                Meter(peak: model.playlistMeter.peak, rms: model.playlistMeter.rms)
                Meter(peak: model.mixMeter.peak, rms: model.mixMeter.rms)
            }
            HStack(spacing: 6) {
                Color.clear.frame(width: 16, height: 1)
                label("Desk", warn: deskSilent)
                label("Music")
                label("Out")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Audio levels")
    }

    var deskSilent: Bool { model.health[.deskAudio]?.state == .running && !model.desk.hasRecentSignal }

    var scale: some View {
        GeometryReader { g in
            ForEach(Self.marks, id: \.self) { db in
                Text(db == 0 ? "0" : "\(Int(db))")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, alignment: .trailing)
                    .position(x: 8, y: g.size.height * (1 - Meter.level(db)))
            }
        }
        .frame(width: 16)
    }

    func label(_ text: String, warn: Bool = false) -> some View {
        VStack(spacing: 2) {
            Image(systemName: "speaker.slash.fill")
                .font(.system(size: 9))
                .foregroundStyle(.orange)
                .opacity(warn ? 1 : 0)
            Text(text)
                .font(.system(size: 9.5, weight: warn ? .bold : .medium))
                .foregroundStyle(warn ? Color.orange : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity)
        .help(warn ? "Connected to the desk, but no sound in the last 10 seconds" : "")
    }
}
