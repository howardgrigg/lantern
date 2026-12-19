import LanternCore

/// What a volunteer should do about a problem, in plain words. Shown under
/// the problem in the health popover and the readiness strip.
enum Advice {
    static func forComponent(_ id: ComponentID, state: ComponentState, detail: String?) -> String? {
        let text = [state.description, detail ?? ""].joined(separator: " ").lowercased()
        switch state {
        case .running, .idle, .starting: return nil
        default: break
        }
        switch id {
        case .camera:
            if text.contains("ndi runtime") || text.contains("libndi") {
                return "This Mac needs NDI installed: download “NDI Tools” from ndi.video, install it, then reopen Lantern."
            }
            return "Check the camera is switched on and its network cable is plugged in. Lantern keeps trying every few seconds. Until then, use Proclaim full (key 2)."
        case .slides:
            if text.contains("permission") {
                return "Allow Lantern in System Settings › Privacy & Security › Screen & System Audio Recording, then quit and reopen Lantern."
            }
            return "Check Proclaim's screen (the second display) is connected and switched on."
        case .deskAudio:
            return "Check the USB cable from the X32 to the Mac, and that the X32 is on. The stream carries silence until it's back."
        case .foyerAudio:
            return "Check the foyer speakers' audio interface is plugged in. This doesn't affect the stream."
        case .playlist:
            return "Check the music folder in Settings › Audio has songs in it."
        case .stream:
            return "Check the internet connection. Lantern keeps retrying by itself and the recording carries on meanwhile."
        case .recording:
            return "Check the recording disk has space (Settings › Recording). The stream isn't affected."
        case .midi:
            return "Proclaim's cues won't switch scenes for now. Use the scene buttons instead."
        case .ptz:
            return "Camera moves won't work for now. Check the camera's network cable; the picture itself may still be fine."
        case .lampstand:
            return "Lantern is using the saved or typed-in service details. Check them in Setup › This Week's Service."
        case .youtube:
            if text.contains("receiving") {
                return "Check the stream key in Settings › Stream matches YouTube Studio, or open YouTube Studio to see what it reports."
            }
            return "Lantern can still stream with the stream key. You may need to set the title in YouTube Studio by hand."
        case .compositor:
            return "Quit and reopen Lantern. If it happens again, restart the Mac."
        default:
            return nil
        }
    }
}
