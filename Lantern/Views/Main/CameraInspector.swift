import LanternCore
import SwiftUI

/// The camera as a native inspector: a big camera-only preview, one way to
/// move (pad + zoom; arrow keys nudge), and presets as pictures.
struct CameraInspector: View {
    @Environment(AppModel.self) private var model
    @State private var confirmUpdate = false
    @State private var showPicture = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Camera").font(.title3.bold())
                    Spacer()
                    if model.ptzStatus.onAir {
                        Label("Slow moves on air", systemImage: "tortoise.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                CameraOnlyPreview()

                HStack(spacing: 16) {
                    Joystick(onMove: { model.cameraJoystick(x: $0, y: $1) }, onRelease: { model.cameraRelease() })
                        .frame(width: 168, height: 168)
                    ZoomRocker(onZoom: { model.cameraZoom($0) }, onRelease: { model.cameraRelease() })
                        .frame(width: 44, height: 168)
                }
                .frame(maxWidth: .infinity)

                if model.ptzStatus.adjusted {
                    HStack {
                        Label("Moved by hand", systemImage: "hand.draw.fill")
                            .font(.callout.bold())
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Return") { model.returnToPreset() }
                        Button("Update…") { confirmUpdate = true }
                            .disabled(model.ptzStatus.activePreset == nil)
                    }
                    .controlSize(.small)
                }

                Text("Presets").font(.headline)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(model.settings.camera.presets) { p in
                        PresetTile(preset: p)
                    }
                }

                HStack {
                    Button("Autofocus") { model.autoFocus() }
                        .controlSize(.small)
                        .disabled(model.settings.camera.image.focusLocked)
                    Button("Picture…") { showPicture = true }
                        .controlSize(.small)
                        .popover(isPresented: $showPicture, arrowEdge: .leading) { CameraPictureControls() }
                    Spacer()
                    Circle().fill(model.ptzStatus.connected ? Color.green : Color.orange).frame(width: 7, height: 7)
                    Text(model.ptzStatus.connected ? "Control: \(model.ptzStatus.method)" : "Camera control offline")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Arrow keys nudge the camera (⇧ for bigger steps).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
            let big = press.modifiers.contains(.shift)
            switch press.key {
            case .upArrow: model.cameraNudge(dx: 0, dy: 1, big: big)
            case .downArrow: model.cameraNudge(dx: 0, dy: -1, big: big)
            case .leftArrow: model.cameraNudge(dx: -1, dy: 0, big: big)
            case .rightArrow: model.cameraNudge(dx: 1, dy: 0, big: big)
            default: return .ignored
            }
            return .handled
        }
        .confirmationDialog("Update \(presetName) to the camera’s current position?", isPresented: $confirmUpdate) {
            Button("Update Preset") { model.updateActivePresetFromCurrent() }
        } message: {
            Text("Every later recall of \(presetName) will use this framing. Use this when the tripod has been bumped.")
        }
    }

    var presetName: String {
        model.ptzStatus.activePreset.flatMap { model.settings.camera.preset($0)?.name } ?? "the preset"
    }
}

/// A preset as a picture: the reference still saved with it.
private struct PresetTile: View {
    @Environment(AppModel.self) private var model
    let preset: CameraPreset

    var active: Bool { model.ptzStatus.activePreset == preset.id }
    var ringColor: Color { model.ptzStatus.adjusted ? .orange : .accentColor }

    var body: some View {
        Button {
            model.recallPreset(preset.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Group {
                    if let image = model.presetStill(preset.id) {
                        Image(nsImage: image).resizable().aspectRatio(16 / 9, contentMode: .fill)
                    } else {
                        ZStack {
                            Rectangle().fill(.fill.tertiary)
                            Image(systemName: "video").foregroundStyle(.secondary)
                        }
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(active ? ringColor : Color.primary.opacity(0.1), lineWidth: active ? 2.5 : 1)
                }
                Text(preset.name)
                    .font(.caption.weight(active ? .semibold : .regular))
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .help("Move the camera to \(preset.name)")
    }
}
