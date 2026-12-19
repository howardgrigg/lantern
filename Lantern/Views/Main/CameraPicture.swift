import LanternCore
import SwiftUI

/// The camera's picture: what the camera itself does (exposure, white
/// balance, focus, with Lantern's assists), then Lantern's own correction
/// and straightening. Opened from the camera inspector, so the camera
/// preview stays in view while adjusting.
struct CameraPictureControls: View {
    @Environment(AppModel.self) private var model
    @State private var issues: [ValidationIssue] = []

    private var image: CameraImageSettings { model.settings.camera.image }
    private var correction: PictureCorrection { model.settings.camera.correction }
    private var busy: Bool { model.pictureActivity != nil }

    var body: some View {
        let b = SettingsBinder(model: model, issues: $issues)
        Form {
            Section {
                Picker("Exposure", selection: b.bind(\.camera.image.manualExposure)) {
                    Text("Auto").tag(false)
                    Text("Manual").tag(true)
                }
                .pickerStyle(.segmented)
                if image.manualExposure {
                    Slider(value: b.bind(\.camera.image.exposureLevel), in: 0...1) { Text("Level") }
                        .disabled(image.exposeForFaces)
                    Toggle(isOn: b.bind(\.camera.image.exposeForFaces)) {
                        Text("Keep faces well exposed")
                        Text(faceNote).font(.caption).foregroundStyle(.secondary)
                    }
                }

                Picker("White balance", selection: b.bind(\.camera.image.whiteBalance)) {
                    Text("Auto").tag(CameraWhiteBalanceMode.auto)
                    Text("Indoor").tag(CameraWhiteBalanceMode.indoor)
                    Text("Outdoor").tag(CameraWhiteBalanceMode.outdoor)
                    Text("Locked").tag(CameraWhiteBalanceMode.manual)
                }
                HStack {
                    Button("Set from a White Sheet…") { model.whiteBalanceFromSheet() }
                        .disabled(busy)
                        .help("Hold a sheet of white paper in the middle of the picture, then press this. Lantern sets the camera so the sheet is white, and keeps it there.")
                    if model.pictureActivity == .whiteBalance { ProgressView().controlSize(.small) }
                }

                Toggle("Lock focus", isOn: b.bind(\.camera.image.focusLocked))
                    .help("Stops the camera's autofocus hunting when people move or the slides change. Each preset keeps its own focus.")
                if image.focusLocked {
                    Slider(value: focusBinding, in: 0...1) { Text("Focus") } minimumValueLabel: {
                        Image(systemName: "mountain.2").imageScale(.small)
                    } maximumValueLabel: {
                        Image(systemName: "person").imageScale(.small)
                    }
                    .disabled(busy)
                }
                HStack {
                    Button("Focus on the Speaker") { model.focusOnSpeaker() }
                        .disabled(busy || model.ptzStatus.onAir)
                        .help(model.ptzStatus.onAir
                              ? "Not while the camera is on air: the picture goes in and out of focus for a few seconds."
                              : "Lantern racks the focus through and keeps the sharpest point on the face (or the middle of the picture), for this preset.")
                    if case .focusing(let progress) = model.pictureActivity {
                        ProgressView(value: progress).frame(width: 80)
                        Button("Stop") { model.cancelPictureAssist() }
                    }
                }
                if let m = model.pictureMessage {
                    Text(m).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Camera")
            } footer: {
                Text("Sent to the camera itself.").font(.caption).foregroundStyle(.secondary)
            }

            Section {
                slider("Brightness", \.camera.correction.exposure, -2...2, String(format: "%+.1f stops", correction.exposure), b)
                slider("Contrast", \.camera.correction.contrast, 0.5...1.5, percent(correction.contrast), b)
                slider("Saturation", \.camera.correction.saturation, 0...2, percent(correction.saturation), b)
                slider("Warmth", \.camera.correction.warmth, -1...1, signed(correction.warmth), b)
                slider("Tint", \.camera.correction.tint, -1...1, signed(correction.tint), b)
                slider("Straighten", \.camera.correction.rotation, -5...5, String(format: "%+.1f°", correction.rotation), b)
                Button("Reset") { _ = model.update { $0.camera.correction = .neutral } }
                    .disabled(correction.isNeutral)
            } header: {
                Text("Lantern")
            } footer: {
                Text("Lantern's own correction, on the camera only (not the slides or graphics). Straighten zooms in slightly to hide the corners.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            IssueList(issues: issues)
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .frame(minHeight: 560)
    }

    private var faceNote: String {
        guard image.exposeForFaces else { return "Lantern finds faces and sets the camera's exposure for them." }
        return model.pictureFaceFound ? "Following a face." : "No face in view: holding the exposure."
    }

    /// Focus for the active preset if it has its own, else the general one.
    private var focusBinding: Binding<Double> {
        Binding(
            get: {
                let id = model.ptzStatus.activePreset
                return model.settings.camera.presets.first { $0.id == id }?.focus ?? model.settings.camera.image.focus
            },
            set: { value in
                let id = model.ptzStatus.activePreset
                _ = model.update { s in
                    if let id, let i = s.camera.presets.firstIndex(where: { $0.id == id }) {
                        s.camera.presets[i].focus = value
                    } else {
                        s.camera.image.focus = value
                    }
                }
                model.setCameraFocus(value)
            }
        )
    }

    private func slider(_ title: String, _ path: WritableKeyPath<LanternSettings, Double>, _ range: ClosedRange<Double>, _ value: String,
                        _ b: SettingsBinder) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 78, alignment: .leading)
            Slider(value: b.bind(path), in: range)
            Text(value).monospacedDigit().foregroundStyle(.secondary).frame(width: 74, alignment: .trailing)
        }
    }

    private func percent(_ v: Double) -> String { String(format: "%.0f%%", v * 100) }
    private func signed(_ v: Double) -> String { String(format: "%+.2f", v) }
}
