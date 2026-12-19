import LanternCore
import SwiftUI

/// Small camera-only preview, so the operator sees the camera even when the
/// program shows Proclaim.
struct CameraOnlyPreview: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let engine = model.engine {
                MetalPreviewView(source: engine.cameraPreview, framesPerSecond: 15)
            } else if let still = model.demoStill(for: .band) {
                Image(nsImage: still).resizable()
            } else {
                Color.black
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .topLeading) {
            if model.camera.signal != .live {
                Text(model.camera.signal == .none ? "No camera" : "Camera lost")
                    .font(.caption.bold()).padding(4)
                    .background(.orange, in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
            }
        }
        .onAppear { model.cameraPreviewWanted += 1 }
        .onDisappear { model.cameraPreviewWanted -= 1 }
    }
}

/// A drag pad: −1…1 on each axis, centred; releases send an explicit stop.
struct Joystick: View {
    let onMove: (Double, Double) -> Void
    let onRelease: () -> Void
    @State private var knob: CGSize = .zero

    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) / 2
            ZStack {
                Circle().fill(Color.primary.opacity(0.07))
                Circle().strokeBorder(Color.primary.opacity(0.18))
                Path { p in
                    p.move(to: CGPoint(x: r, y: 8))
                    p.addLine(to: CGPoint(x: r, y: 2 * r - 8))
                    p.move(to: CGPoint(x: 8, y: r))
                    p.addLine(to: CGPoint(x: 2 * r - 8, y: r))
                }
                .stroke(.secondary.opacity(0.25))
                Circle().fill(Color.accentColor.gradient)
                    .frame(width: r * 0.55, height: r * 0.55)
                    .offset(knob)
                    .shadow(radius: 2)
            }
            .frame(width: 2 * r, height: 2 * r)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        var dx = v.location.x - r, dy = v.location.y - r
                        let len = (dx * dx + dy * dy).squareRoot()
                        let maxLen = r * 0.75
                        if len > maxLen {
                            dx *= maxLen / len
                            dy *= maxLen / len
                        }
                        knob = CGSize(width: dx, height: dy)
                        onMove(Double(dx / maxLen), Double(-dy / maxLen))
                    }
                    .onEnded { _ in
                        withAnimation(.spring(duration: 0.2)) { knob = .zero }
                        onRelease()
                    }
            )
        }
        .accessibilityLabel("Pan and tilt")
        .help("Drag to pan and tilt. Small movements near the centre are slow.")
    }
}

struct ZoomRocker: View {
    let onZoom: (Double) -> Void
    let onRelease: () -> Void
    @State private var offset: CGFloat = 0

    var body: some View {
        GeometryReader { g in
            let half = g.size.height / 2
            ZStack {
                Capsule().fill(.quaternary)
                VStack {
                    Image(systemName: "plus.magnifyingglass")
                    Spacer()
                    Image(systemName: "minus.magnifyingglass")
                }
                .padding(.vertical, 10)
                .foregroundStyle(.secondary)
                Capsule().fill(Color.accentColor.gradient)
                    .frame(width: g.size.width - 10, height: 24)
                    .offset(y: offset)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let y = min(max(v.location.y - half, -half + 14), half - 14)
                        offset = y
                        onZoom(Double(-y / (half - 14)))
                    }
                    .onEnded { _ in
                        withAnimation(.spring(duration: 0.2)) { offset = 0 }
                        onRelease()
                    }
            )
        }
        .accessibilityLabel("Zoom")
        .help("Drag up to zoom in, down to zoom out")
    }
}

struct NudgePad: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                nudge("chevron.up", 0, 1)
                Color.clear.frame(width: 1, height: 1)
            }
            GridRow {
                nudge("chevron.left", -1, 0)
                Color.clear.frame(width: 1, height: 1)
                nudge("chevron.right", 1, 0)
            }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                nudge("chevron.down", 0, -1)
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .controlSize(.small)
    }

    func nudge(_ icon: String, _ dx: Double, _ dy: Double) -> some View {
        Button {
            model.cameraNudge(dx: dx, dy: dy, big: NSEvent.modifierFlags.contains(.shift))
        } label: {
            Image(systemName: icon).frame(width: 18, height: 18)
        }
        .help("Nudge (hold ⇧ for a bigger step)")
    }
}
