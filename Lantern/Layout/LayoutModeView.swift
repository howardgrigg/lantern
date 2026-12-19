import LanternCore
import SwiftUI

/// Layout mode (plan §6.2): a visual editor for scenes.json. Edits show in a
/// separate preview, never on air, until Apply.
struct LayoutModeView: View {
    @Environment(AppModel.self) private var model
    @State private var draft: SceneDocument = .standard
    @State private var original: SceneDocument = .standard
    @State private var sceneID: SceneID = .sermonSlide
    @State private var layerID: String?
    @State private var showMatte = false
    @State private var snap = true
    @State private var undoStack: [SceneDocument] = []
    @State private var redoStack: [SceneDocument] = []
    @State private var error: String?
    @State private var confirmApplyLive = false

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { layerID.map { "layer:\($0)" } ?? "scene:\(sceneID.rawValue)" },
                                    set: { select($0) })) {
                ForEach(draft.scenes) { scene in
                    Section {
                        Label(scene.name, systemImage: scene.id == model.currentScene ? "dot.radiowaves.left.and.right" : "rectangle")
                            .tag("scene:\(scene.id.rawValue)")
                        if scene.id == sceneID {
                            ForEach(scene.layers.reversed()) { layer in
                                HStack {
                                    Image(systemName: icon(layer.source))
                                    Text(layer.name ?? layer.id)
                                    Spacer()
                                    Button {
                                        edit(layer: layer.id) { $0.enabled.toggle() }
                                    } label: {
                                        Image(systemName: layer.enabled ? "eye" : "eye.slash")
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(.leading, 14)
                                .tag("layer:\(layer.id)")
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240)
        } detail: {
            HStack(spacing: 0) {
                VStack(spacing: 10) {
                    LayoutCanvas(draft: $draft, sceneID: sceneID, layerID: $layerID, snap: snap, onBeginEdit: pushUndo)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                    }
                    if !issues.isEmpty {
                        ForEach(issues, id: \.description) { Text($0.description).font(.caption).foregroundStyle(.red) }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity)
                Divider()
                LayerInspector(draft: $draft, sceneID: sceneID, layerID: layerID, showMatte: $showMatte, onBeginEdit: pushUndo)
                    .frame(width: 300)
            }
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button { undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                        .keyboardShortcut("z", modifiers: .command)
                        .disabled(undoStack.isEmpty)
                    Button { redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                        .keyboardShortcut("z", modifiers: [.command, .shift])
                        .disabled(redoStack.isEmpty)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Toggle(isOn: $snap) { Label("Snap", systemImage: "squareshape.split.3x3") }
                        .help("Snap to edges, centre and other layers")
                    Menu {
                        Button("Reset This Scene to Default") { resetScene() }
                        Button("Restore Previous Saved Layout") {
                            do { try model.restorePreviousLayout(); load() } catch { self.error = error.localizedDescription }
                        }
                        Button("Discard Changes") { load() }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    Button("Apply") {
                        if model.isLive, changedScenes.contains(model.currentScene) { confirmApplyLive = true } else { apply() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(draft == original || !issues.isEmpty)
                }
            }
        }
        .onAppear { load() }
        .onDisappear {
            model.layoutEditing = nil
            model.layoutMatteLayer = nil
        }
        .onChange(of: draft) { syncPreview() }
        .onChange(of: sceneID) { syncPreview() }
        .onChange(of: showMatte) { syncPreview() }
        .onChange(of: layerID) { syncPreview() }
        .confirmationDialog("“\(draft[model.currentScene]?.name ?? "")” is on air", isPresented: $confirmApplyLive) {
            Button("Apply Now (crossfades in)") { apply() }
        } message: {
            Text("Viewers will see the change. It crossfades in over the fade time.")
        }
    }

    var issues: [ValidationIssue] { draft.validate() }

    var changedScenes: [SceneID] {
        draft.scenes.filter { s in original[s.id] != s }.map(\.id)
    }

    func select(_ tag: String) {
        if tag.hasPrefix("scene:"), let id = Optional(SceneID(String(tag.dropFirst(6)))) {
            sceneID = id
            layerID = nil
        } else if tag.hasPrefix("layer:") {
            layerID = String(tag.dropFirst(6))
        }
    }

    func load() {
        draft = model.scenes
        original = model.scenes
        undoStack = []
        redoStack = []
        error = nil
        syncPreview()
    }

    func syncPreview() {
        model.layoutEditing = draft[sceneID]
        model.layoutMatteLayer = showMatte ? layerID : nil
    }

    func pushUndo() {
        undoStack.append(draft)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack = []
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(draft)
        draft = last
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(draft)
        draft = next
    }

    func edit(layer id: String, _ change: (inout LayerSpec) -> Void) {
        pushUndo()
        guard let si = draft.scenes.firstIndex(where: { $0.id == sceneID }),
              let li = draft.scenes[si].layers.firstIndex(where: { $0.id == id }) else { return }
        change(&draft.scenes[si].layers[li])
    }

    func resetScene() {
        guard let def = SceneDocument.standard[sceneID], let si = draft.scenes.firstIndex(where: { $0.id == sceneID }) else { return }
        pushUndo()
        draft.scenes[si] = def
    }

    func apply() {
        do {
            try model.applyLayout(draft)
            original = draft
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func icon(_ s: LayerSource) -> String {
        switch s.kind {
        case .camera: "video"
        case .slides: "rectangle.on.rectangle"
        case .image: "photo"
        case .text: "textformat"
        case .color: "square.fill"
        case .gradient: "square.fill.on.square.fill"
        }
    }
}

/// The editing canvas: the layout preview with handles for the selected
/// layer's frame and, for perspective layers, its four corners.
struct LayoutCanvas: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: SceneDocument
    let sceneID: SceneID
    @Binding var layerID: String?
    let snap: Bool
    let onBeginEdit: () -> Void
    @State private var dragStart: LayerSpec?

    var body: some View {
        GeometryReader { g in
            let canvas = CGSize(width: Double(draft.canvas.width), height: Double(draft.canvas.height))
            let fit = aspectFitRect(canvas: canvas, in: g.size)
            let scale = fit.width / canvas.width
            ZStack(alignment: .topLeading) {
                if let engine = model.engine {
                    MetalPreviewView(source: engine.layoutPreview, framesPerSecond: 30)
                        .frame(width: fit.width, height: fit.height)
                        .offset(x: fit.minX, y: fit.minY)
                }
                if let layer = selectedLayer {
                    handles(layer, fit: fit, scale: scale)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                let p = CGPoint(x: (location.x - fit.minX) / scale, y: (location.y - fit.minY) / scale)
                layerID = hitTest(p)
            }
        }
        .background(.black.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    var scene: SceneSpec? { draft[sceneID] }
    var selectedLayer: LayerSpec? { scene?.layers.first { $0.id == layerID } }

    func hitTest(_ p: CGPoint) -> String? {
        scene?.layers.last { l in
            l.enabled && CGRect(x: l.frame.x, y: l.frame.y, width: l.frame.width, height: l.frame.height).contains(p)
                && !(l.frame.width >= Double(draft.canvas.width) && l.frame.height >= Double(draft.canvas.height) && l.source.kind != .camera)
        }?.id
    }

    @ViewBuilder
    func handles(_ layer: LayerSpec, fit: CGRect, scale: CGFloat) -> some View {
        let r = CGRect(x: fit.minX + layer.frame.x * scale, y: fit.minY + layer.frame.y * scale,
                       width: layer.frame.width * scale, height: layer.frame.height * scale)
        ZStack(alignment: .topLeading) {
            if let corners = layer.corners, corners.count == 4 {
                Path { p in
                    let pts = corners.map { CGPoint(x: fit.minX + $0.x * scale, y: fit.minY + $0.y * scale) }
                    p.addLines(pts)
                    p.closeSubpath()
                }
                .stroke(Color.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                ForEach(0..<4, id: \.self) { i in
                    handle(color: .yellow)
                        .position(x: fit.minX + corners[i].x * scale, y: fit.minY + corners[i].y * scale)
                        .gesture(cornerDrag(i, scale: scale))
                }
            }
            Rectangle()
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .frame(width: r.width, height: r.height)
                .offset(x: r.minX, y: r.minY)
                .contentShape(Rectangle())
                .gesture(moveDrag(scale: scale))
            handle(color: .accentColor)
                .position(x: r.maxX, y: r.maxY)
                .gesture(resizeDrag(scale: scale))
        }
    }

    func handle(color: Color) -> some View {
        Circle().fill(.white).overlay(Circle().strokeBorder(color, lineWidth: 2)).frame(width: 14, height: 14)
    }

    private func mutate(_ change: (inout LayerSpec) -> Void) {
        guard let id = layerID, let si = draft.scenes.firstIndex(where: { $0.id == sceneID }),
              let li = draft.scenes[si].layers.firstIndex(where: { $0.id == id }) else { return }
        change(&draft.scenes[si].layers[li])
    }

    private func begin() {
        if dragStart == nil {
            dragStart = selectedLayer
            onBeginEdit()
        }
    }

    func moveDrag(scale: CGFloat) -> some Gesture {
        DragGesture()
            .onChanged { v in
                begin()
                guard let start = dragStart else { return }
                var dx = v.translation.width / scale, dy = v.translation.height / scale
                if snap {
                    dx = snapped(start.frame.x + dx, size: start.frame.width, axis: Double(draft.canvas.width)) - start.frame.x
                    dy = snapped(start.frame.y + dy, size: start.frame.height, axis: Double(draft.canvas.height)) - start.frame.y
                }
                mutate { l in
                    l.frame.x = (start.frame.x + dx).rounded()
                    l.frame.y = (start.frame.y + dy).rounded()
                    if let c = start.corners { l.corners = c.map { PixelPoint(x: ($0.x + dx).rounded(), y: ($0.y + dy).rounded()) } }
                }
            }
            .onEnded { _ in dragStart = nil }
    }

    func resizeDrag(scale: CGFloat) -> some Gesture {
        DragGesture()
            .onChanged { v in
                begin()
                guard let start = dragStart else { return }
                let aspect = start.frame.width / max(start.frame.height, 1)
                var w = max(40, start.frame.width + v.translation.width / scale)
                var h = max(40, start.frame.height + v.translation.height / scale)
                // Hold Shift to resize freely; otherwise keep the aspect ratio.
                if !NSEvent.modifierFlags.contains(.shift) { h = w / aspect }
                if snap { w = snapEdge(start.frame.x + w, axis: Double(draft.canvas.width)) - start.frame.x }
                mutate { l in
                    let sx = w / start.frame.width, sy = h / start.frame.height
                    l.frame.width = w.rounded()
                    l.frame.height = h.rounded()
                    if let c = start.corners {
                        l.corners = c.map { PixelPoint(x: (start.frame.x + ($0.x - start.frame.x) * sx).rounded(),
                                                       y: (start.frame.y + ($0.y - start.frame.y) * sy).rounded()) }
                    }
                }
            }
            .onEnded { _ in dragStart = nil }
    }

    func cornerDrag(_ i: Int, scale: CGFloat) -> some Gesture {
        DragGesture()
            .onChanged { v in
                begin()
                guard let start = dragStart, let c = start.corners, c.count == 4 else { return }
                mutate { l in
                    var corners = c
                    corners[i] = PixelPoint(x: (c[i].x + v.translation.width / scale).rounded(), y: (c[i].y + v.translation.height / scale).rounded())
                    l.corners = corners
                }
            }
            .onEnded { _ in dragStart = nil }
    }

    /// Snap a position so the layer's leading edge, centre or trailing edge
    /// lands on the canvas edge or centre, within 12 px.
    func snapped(_ pos: Double, size: Double, axis: Double) -> Double {
        let targets = [0, axis / 2, axis]
        for t in targets {
            if abs(pos - t) < 12 { return t }
            if abs(pos + size / 2 - t) < 12 { return t - size / 2 }
            if abs(pos + size - t) < 12 { return t - size }
        }
        return pos
    }

    func snapEdge(_ edge: Double, axis: Double) -> Double {
        for t in [axis / 2, axis] where abs(edge - t) < 12 { return t }
        return edge
    }
}

/// The inspector for the selected layer.
struct LayerInspector: View {
    @Binding var draft: SceneDocument
    let sceneID: SceneID
    let layerID: String?
    @Binding var showMatte: Bool
    let onBeginEdit: () -> Void

    var body: some View {
        Form {
            if let si = draft.scenes.firstIndex(where: { $0.id == sceneID }) {
                if let id = layerID, let li = draft.scenes[si].layers.firstIndex(where: { $0.id == id }) {
                    layerForm(binding(si, li))
                } else {
                    sceneForm(si)
                }
            }
        }
        .formStyle(.grouped)
    }

    func binding(_ si: Int, _ li: Int) -> Binding<LayerSpec> {
        Binding(get: { draft.scenes[si].layers[li] },
                set: { draft.scenes[si].layers[li] = $0 })
    }

    @ViewBuilder
    func sceneForm(_ si: Int) -> some View {
        let scene = Binding(get: { draft.scenes[si] }, set: { draft.scenes[si] = $0 })
        Section("Scene") {
            TextField("Name", text: undoable(scene.name))
            Picker("Audio", selection: undoable(scene.audio)) {
                Text("Playlist").tag(SceneAudio.playlist)
                Text("Desk").tag(SceneAudio.desk)
            }
            TextField("Camera preset", text: Binding(get: { scene.wrappedValue.cameraPreset ?? "" },
                                                     set: { scene.wrappedValue.cameraPreset = $0.isEmpty ? nil : $0 }))
        }
        Text("Select a layer to edit it, or click it in the preview.").font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder
    func layerForm(_ layer: Binding<LayerSpec>) -> some View {
        Section(layer.wrappedValue.name ?? layer.wrappedValue.id) {
            Toggle("Visible", isOn: undoable(layer.enabled))
            LabeledContent("Opacity") { Slider(value: undoable(layer.opacity), in: 0...1) }
            LabeledContent("Corner radius") { Slider(value: undoable(layer.cornerRadius), in: 0...80) }
        }
        Section("Position (pixels)") {
            numberRow("X", undoable(layer.frame.x))
            numberRow("Y", undoable(layer.frame.y))
            numberRow("Width", undoable(layer.frame.width))
            numberRow("Height", undoable(layer.frame.height))
        }
        if layer.wrappedValue.source.kind == .camera || layer.wrappedValue.source.kind == .slides {
            Section("Crop (0–1 of the source)") {
                numberRow("Left", undoable(layer.crop.x), fraction: true)
                numberRow("Top", undoable(layer.crop.y), fraction: true)
                numberRow("Width", undoable(layer.crop.width), fraction: true)
                numberRow("Height", undoable(layer.crop.height), fraction: true)
            }
            Section("Perspective") {
                Toggle("Tilt in 3D", isOn: Binding(
                    get: { layer.wrappedValue.corners != nil },
                    set: { on in
                        onBeginEdit()
                        layer.wrappedValue.corners = on ? Quad.tilted(layer.wrappedValue.frame, degrees: -10).points : nil
                    }))
                if layer.wrappedValue.corners != nil {
                    LabeledContent("Angle") {
                        Slider(value: Binding(
                            get: { layer.wrappedValue.quad.approximateTiltDegrees },
                            set: { layer.wrappedValue.corners = Quad.tilted(layer.wrappedValue.frame, degrees: $0).points }),
                               in: -35...35, onEditingChanged: { if $0 { onBeginEdit() } })
                    }
                    Text("Drag the yellow corners for free perspective.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Key") {
                Picker("Key", selection: undoable(layer.key.mode)) {
                    Text("None").tag(KeySpec.Mode.none)
                    Text("Luma (dark → clear)").tag(KeySpec.Mode.luma)
                    Text("Screen blend").tag(KeySpec.Mode.screen)
                }
                if layer.wrappedValue.key.mode != .none {
                    let key = layer.key
                    LabeledContent("Threshold") { Slider(value: undoable(key.threshold), in: 0...1) }
                    LabeledContent("Softness") { Slider(value: undoable(key.softness), in: 0...0.5) }
                    LabeledContent("Gain") { Slider(value: undoable(key.gain), in: 0.5...3) }
                    Toggle("Show matte", isOn: $showMatte)
                        .help("White is kept, black is keyed out")
                }
            }
        }
        Section("Shadow") {
            Toggle("Drop shadow", isOn: Binding(get: { layer.wrappedValue.shadow != nil },
                                                set: { on in
                                                    onBeginEdit()
                                                    layer.wrappedValue.shadow = on ? ShadowSpec() : nil
                                                }))
            if layer.wrappedValue.shadow != nil {
                let shadow = Binding(get: { layer.wrappedValue.shadow ?? ShadowSpec() }, set: { layer.wrappedValue.shadow = $0 })
                LabeledContent("Blur") { Slider(value: undoable(shadow.blur), in: 0...120) }
                LabeledContent("Offset Y") { Slider(value: undoable(shadow.offsetY), in: -60...60) }
                LabeledContent("Opacity") { Slider(value: undoable(shadow.opacity), in: 0...1) }
            }
        }
        if layer.wrappedValue.source.kind == .text {
            Section("Text") {
                TextField("Template", text: Binding(get: { layer.wrappedValue.source.template ?? "" },
                                                    set: { layer.wrappedValue.source.template = $0 }))
                Text("e.g. {title}, {passage} · {preacher.name}, {countdown}").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    func numberRow(_ label: String, _ value: Binding<Double>, fraction: Bool = false) -> some View {
        LabeledContent(label) {
            TextField(label, value: value, format: fraction ? .number.precision(.fractionLength(0...4)) : .number.precision(.fractionLength(0...1)))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 90)
        }
    }

    /// Wraps a binding so the first change in a burst records an undo step.
    func undoable<T: Equatable>(_ b: Binding<T>) -> Binding<T> {
        Binding(get: { b.wrappedValue }, set: { v in
            if v != b.wrappedValue {
                UndoCoalescer.shared.touch(onBeginEdit)
                b.wrappedValue = v
            }
        })
    }
}

/// Groups rapid changes (a slider drag, typing) into one undo step.
@MainActor
final class UndoCoalescer {
    static let shared = UndoCoalescer()
    private var last = Date.distantPast

    func touch(_ begin: () -> Void) {
        if Date.now.timeIntervalSince(last) > 0.6 { begin() }
        last = .now
    }
}
