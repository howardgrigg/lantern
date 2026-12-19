import LanternCore
import LanternEngine
import SwiftUI

// Under the picture: the status line, the scene thumbnails and the music bar.

/// Before going live: are we ready? Once live: is it getting out?
struct StatusLine: View {
    @Environment(AppModel.self) private var model
    let openPreflight: () -> Void

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 8) {
            if !model.isLive {
                ForEach(Readiness.items(for: model)) { item in
                    Chip(text: item.title, ok: item.ok, help: item.help)
                }
                Button("Check Everything…", action: openPreflight)
                    .buttonStyle(.link)
                    .font(.callout)
                    .padding(.leading, 4)
            } else if model.isPractice {
                Chip(text: "Practice run: nothing is going to YouTube", ok: true, icon: "graduationcap.fill", help: "")
                recordingChip
            } else {
                let s = model.streamStats
                Chip(text: s.connected ? (s.usingBackup ? "Connected (backup)" : "Connected") : "Reconnecting…", ok: s.connected,
                     icon: "antenna.radiowaves.left.and.right", help: "Lantern's connection to YouTube. " + delayNote)
                Chip(text: "\(s.sentKbps.formatted()) kbps", ok: s.sentKbps > 2000, icon: "speedometer",
                     help: "How fast the stream is leaving this Mac")
                if let h = model.youtubeHealth {
                    Chip(text: h.summary, ok: h.health == "good" || h.health == "ok", icon: "play.rectangle.fill",
                         help: "What YouTube says it's receiving")
                }
                loudnessChip
                recordingChip
            }
            Spacer(minLength: 12)
            Picker("Transition", selection: $model.transition) {
                Text("Cut").tag(TransitionKind.cut)
                Text("Fade").tag(TransitionKind.fade)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 110)
            .help("How the next scene comes in")
        }
        .frame(height: 26)
    }

    var delayNote: String {
        let d = model.settings.stream.delaySeconds
        return d > 0 ? "YouTube runs \(d) seconds behind the picture here." : ""
    }

    /// The stream's loudness after the leveller, and what it's doing.
    @ViewBuilder var loudnessChip: some View {
        let s = model.streamStats
        if let gain = s.levelerGainDB {
            let target = model.settings.stream.targetLUFS
            let text = s.loudnessLUFS.map { String(format: "%.0f LUFS", $0).replacingOccurrences(of: "-", with: "−") } ?? "Quiet"
            let ok = s.loudnessLUFS.map { abs($0 - target) <= 3 } ?? true
            let doing = abs(gain) < 0.5 ? "leaving it as it is" : String(format: "%@ it %.0f dB", gain > 0 ? "lifting" : "lowering", abs(gain))
            Chip(text: text, ok: ok, icon: "waveform",
                 help: String(format: "Stream loudness (aiming for %.0f LUFS, YouTube's level). Lantern is %@ right now. ", target, doing) + delayNote)
        }
    }

    @ViewBuilder var recordingChip: some View {
        if let file = model.recordingFile {
            Chip(text: "Recording", ok: true, icon: "record.circle", help: file)
        }
    }
}

private struct Chip: View {
    let text: String
    let ok: Bool
    var icon: String?
    let help: String

    var body: some View {
        Label {
            Text(text).lineLimit(1)
        } icon: {
            Image(systemName: icon ?? (ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill"))
                .foregroundStyle(ok ? Color.green : Color.orange)
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(ok ? AnyShapeStyle(.fill.quaternary) : AnyShapeStyle(Color.orange.opacity(0.2)), in: Capsule())
        .help(help)
    }
}

// MARK: Scenes

/// Scene buttons with live thumbnails. The tally ring slides to the scene
/// that's showing: accent colour before going live, red on air.
struct SceneStrip: View {
    @Environment(AppModel.self) private var model
    @Namespace private var tally
    static let spacing: CGFloat = 12

    var body: some View {
        HStack(alignment: .top, spacing: Self.spacing) {
            ForEach(Array(model.scenes.scenes.enumerated()), id: \.element.id) { index, scene in
                SceneTile(scene: scene, index: index, tally: tally)
            }
        }
        .animation(.snappy(duration: 0.25), value: model.currentScene)
    }
}

private struct SceneTile: View {
    @Environment(AppModel.self) private var model
    let scene: SceneSpec
    let index: Int
    let tally: Namespace.ID

    var active: Bool { scene.id == model.currentScene }
    var onAir: Bool { model.isLive && !model.isPractice }
    var tallyColor: Color { onAir ? .red : (model.isPractice ? .blue : .accentColor) }

    var body: some View {
        Button {
            model.take(scene.id)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                thumbnail
                Text(scene.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(active ? tallyColor : .primary)
                    .padding(.leading, 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .keyboardShortcut(KeyEquivalent(Character(scene.shortcut ?? "0")), modifiers: [])
        .help("\(scene.name) (key \(scene.shortcut ?? ""))")
        .accessibilityLabel("\(scene.name), key \(scene.shortcut ?? "")\(active ? ", showing" : "")")
    }

    var thumbnail: some View {
        SceneImage(source: index < ProgramEngine.maxThumbnails ? model.engine?.thumbnails[index] : nil, scene: scene.id, framesPerSecond: 4)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text(scene.shortcut ?? "")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(5)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: scene.audio == .playlist ? "music.note" : "slider.vertical.3")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(5)
                    .help(scene.audio == .playlist ? "Plays the music" : "Plays the desk sound")
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            }
            .padding(3)
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(tallyColor, lineWidth: 3)
                        .matchedGeometryEffect(id: "tally", in: tally)
                }
            }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: Music

/// The pre-service playlist. Dimmed while a desk scene is showing and the
/// music is stopped, since it's not part of the job then.
struct MusicBar: View {
    @Environment(AppModel.self) private var model

    var resting: Bool { !model.playlistPlaying && model.scenes[model.currentScene]?.audio == .desk }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note")
                .font(.title3)
                .foregroundStyle(model.playlistPlaying ? Color.accentColor : .secondary)
                .symbolEffect(.bounce, value: model.nowPlaying)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text("Pre-service music").font(.caption).foregroundStyle(.secondary)
                Text(model.nowPlaying ?? "Not playing").font(.callout).lineLimit(1)
            }
            Spacer()
            ControlGroup {
                Button {
                    model.playlistPlayPause()
                } label: {
                    Label(model.playlistPlaying ? "Pause" : "Play", systemImage: model.playlistPlaying ? "pause.fill" : "play.fill")
                }
                .help(model.playlistPlaying ? "Pause the music" : "Play the music")
                Button {
                    model.playlistSkip()
                } label: {
                    Label("Next", systemImage: "forward.fill")
                }
                .help("Next track")
            }
            .controlGroupStyle(.navigation)
            .frame(width: 90)
            Button("Fade Out") { model.playlistFadeOut() }
                .disabled(!model.playlistPlaying)
                .help("Fade the music out on the stream and in the foyer")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .opacity(resting ? 0.6 : 1)
        .animation(.easeInOut, value: resting)
    }
}
