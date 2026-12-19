import LanternCore
import SwiftUI

struct BannerStack: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ForEach(model.banners) { b in
                HStack {
                    Image(systemName: b.kind == .critical ? "exclamationmark.octagon.fill" : b.kind == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    Text(b.message).font(b.kind == .critical ? .title3.bold() : .callout)
                    Spacer()
                    Button {
                        model.dismiss(b.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                }
                .padding(.horizontal, 14).padding(.vertical, b.kind == .critical ? 12 : 7)
                .foregroundStyle(b.kind == .critical ? .white : .primary)
                .background(b.kind == .critical ? Color.red : b.kind == .warning ? Color.orange.opacity(0.3) : Color.blue.opacity(0.15))
            }
        }
        .animation(.default, value: model.banners)
    }
}

struct ResumeBanner: View {
    @Environment(AppModel.self) private var model
    let journal: LiveJournal

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.clockwise.circle.fill").font(.title)
            VStack(alignment: .leading) {
                Text("Lantern stopped while live").font(.headline)
                Text("Went live at \(journal.wentLiveAt.formatted(date: .omitted, time: .shortened)). YouTube is holding the broadcast open.")
                    .font(.callout)
                if let n = model.resumeCountdown {
                    Text("Resuming by itself in \(n) s…").font(.callout.bold())
                }
            }
            Spacer()
            Button(model.resumeCountdown == nil ? "Not Now" : "Don't Resume") { model.dismissResume() }
            Button {
                model.resumeNow()
            } label: {
                Text(model.resumeCountdown == nil ? "Resume Stream" : "Resume Now").bold()
            }
            .buttonStyle(SolidButtonStyle(color: .red))
        }
        .padding(14)
        .background(.yellow.opacity(0.35))
    }
}

/// A glanceable "are we ready?" row shown before going live. Each item is
/// green when ready; anything else shows what to do on hover, and a click
/// opens the full preflight.
/// What has to be right before going live, shown as chips under the
/// program monitor.
enum Readiness {

    struct Item: Identifiable {
        let id: String
        let title: String
        let icon: String
        let ok: Bool
        let help: String
    }

    @MainActor static func items(for model: AppModel) -> [Item] {
        func comp(_ id: ComponentID, _ title: String, _ icon: String) -> Item {
            let h = model.health[id]
            let ok = h?.state == .running
            let help = h.flatMap { Advice.forComponent(id, state: $0.state, detail: $0.detail) } ?? (h?.state.description ?? "Not set up")
            return Item(id: id.rawValue, title: title, icon: icon, ok: ok, help: ok ? (h?.detail ?? "Ready") : help)
        }
        var list = [comp(.camera, "Camera", "video"), comp(.slides, "Slides", "rectangle.on.rectangle")]
        let deskOK = model.health[.deskAudio]?.state == .running && model.desk.hasRecentSignal
        list.append(Item(id: "desk", title: "Desk sound", icon: "slider.vertical.3", ok: deskOK,
                         help: deskOK ? "Hearing the desk" : (model.health[.deskAudio]?.state == .running
                            ? "Connected, but no sound in the last 10 seconds. Check the X32's USB send."
                            : Advice.forComponent(.deskAudio, state: .failed(""), detail: nil) ?? "")))
        let ytOK = model.streamKeyOnly ? model.hasStreamKey : (model.youtubeSignedIn || model.hasStreamKey)
        list.append(Item(id: "youtube", title: "YouTube", icon: "play.rectangle", ok: ytOK,
                         help: ytOK ? (model.broadcast?.title ?? "Ready to stream") : "Sign in to YouTube or add a stream key in Settings › Stream."))
        list.append(Item(id: "service", title: "Service details", icon: "book", ok: model.serviceOrigin != .placeholder,
                         help: model.serviceOrigin == .placeholder ? "Fetch from Lampstand, or type them in Setup." : "From \(model.serviceOrigin.rawValue.lowercased())"))
        return list
    }
}
