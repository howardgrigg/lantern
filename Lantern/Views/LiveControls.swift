import LanternCore
import SwiftUI

/// A button that only fires after being held down for `seconds`.
struct HoldToConfirmButton: View {
    let title: String
    let seconds: Double
    /// Toolbar size.
    var compact = false
    let action: () -> Void
    @State private var progress: Double = 0
    @State private var holding = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        Label(holding ? "Keep holding…" : title, systemImage: "stop.fill")
            .labelStyle(.titleAndIcon)
            .font(compact ? .body.bold() : .title3.bold())
            .foregroundStyle(progress > 0.5 ? Color.white : Color.red)
            .padding(.horizontal, compact ? 14 : 18).padding(.vertical, compact ? 5 : 10)
            .frame(minWidth: compact ? 150 : 180)
            .background(
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08))
                    GeometryReader { g in
                        RoundedRectangle(cornerRadius: 10).fill(Color.red).frame(width: g.size.width * progress)
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.red, lineWidth: 2))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !holding { begin() } }
                    .onEnded { _ in cancel() }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Hold for \(Int(seconds)) seconds")
            .help("Hold for \(Int(seconds)) seconds to end the stream")
    }

    private func begin() {
        holding = true
        progress = 0
        task = Task { @MainActor in
            let steps = 40
            for i in 1...steps {
                try? await Task.sleep(for: .seconds(seconds / Double(steps)))
                if Task.isCancelled { return }
                progress = Double(i) / Double(steps)
            }
            holding = false
            progress = 0
            action()
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        holding = false
        withAnimation(.easeOut(duration: 0.2)) { progress = 0 }
    }
}

/// The preflight checklist, at launch, on demand and before Go Live.
struct PreflightSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let forGoLive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(forGoLive ? "Ready to go live?" : "Preflight").font(.title2.bold())
            if forGoLive {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.titlePreview).font(.headline)
                    Text(model.streamKeyOnly || !model.youtubeSignedIn ? "Stream key only" : "YouTube: \(model.settings.stream.privacy.rawValue)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            List(model.preflight) { item in
                HStack(alignment: .top) {
                    statusIcon(item.status)
                    VStack(alignment: .leading) {
                        Text(item.title)
                        if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if item.hard, item.status == .fail { Text("Required").font(.caption.bold()).foregroundStyle(.red) }
                }
            }
            .frame(minHeight: 340)
            HStack {
                if model.preflightRunning { ProgressView().controlSize(.small) }
                Button("Check Again") { Task { await model.runPreflight() } }
                    .disabled(model.preflightRunning)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if forGoLive {
                    Button("Practice Run") {
                        dismiss()
                        Task { await model.goLive(practice: true) }
                    }
                    .help("Run through everything and record locally, without sending anything to YouTube")
                    Button {
                        dismiss()
                        Task { await model.goLive() }
                    } label: {
                        Text("Go Live").bold()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.preflight.blocksGoLive || model.preflight.isEmpty)
                    .help(model.preflight.blocksGoLive ? "Fix the required items first" : "Start streaming")
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { await model.runPreflight(includeUploadTest: !forGoLive || model.preflight.isEmpty) }
    }

    @ViewBuilder func statusIcon(_ s: PreflightItem.Status) -> some View {
        switch s {
        case .pending: ProgressView().controlSize(.small)
        case .pass: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warn: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .fail: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}

/// A gentle glow that pulses while `active` (and costs nothing otherwise).
struct Pulse: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.phaseAnimator([false, true]) { view, phase in
                view.shadow(color: .red.opacity(phase ? 0.85 : 0.1), radius: phase ? 14 : 4)
            } animation: { _ in .easeInOut(duration: 0.9) }
        } else {
            content
        }
    }
}

/// A filled button that keeps its colour when the window isn't active
/// (system prominent buttons turn grey then, and volunteers are often
/// clicking in Proclaim).
struct SolidButtonStyle: ButtonStyle {
    let color: Color
    /// Toolbar size.
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 14 : 18).padding(.vertical, compact ? 5 : 10)
            .frame(minWidth: compact ? 120 : 150)
            .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
