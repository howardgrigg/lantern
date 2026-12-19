import Foundation

/// Everything the Settings window edits (plan §6.1). Stored as versioned JSON
/// in Application Support with a last-known-good backup. Credentials are NOT
/// here: they live in the Keychain (see `Secrets`).
public struct LanternSettings: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version = LanternSettings.currentVersion
    public var camera = CameraSettings()
    public var slides = SlidesSettings()
    public var audio = AudioSettings()
    public var stream = StreamSettings()
    public var recording = RecordingSettings()
    public var lampstand = LampstandSettings()
    public var midi = MIDISettings()
    public var scenes = SceneSettings()
    public var advanced = AdvancedSettings()

    public init() {}

    // Each section decodes leniently: a missing or new key falls back to its
    // default rather than invalidating the whole file.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        camera = try c.decodeIfPresent(CameraSettings.self, forKey: .camera) ?? .init()
        slides = try c.decodeIfPresent(SlidesSettings.self, forKey: .slides) ?? .init()
        audio = try c.decodeIfPresent(AudioSettings.self, forKey: .audio) ?? .init()
        stream = try c.decodeIfPresent(StreamSettings.self, forKey: .stream) ?? .init()
        recording = try c.decodeIfPresent(RecordingSettings.self, forKey: .recording) ?? .init()
        lampstand = try c.decodeIfPresent(LampstandSettings.self, forKey: .lampstand) ?? .init()
        midi = try c.decodeIfPresent(MIDISettings.self, forKey: .midi) ?? .init()
        scenes = try c.decodeIfPresent(SceneSettings.self, forKey: .scenes) ?? .init()
        advanced = try c.decodeIfPresent(AdvancedSettings.self, forKey: .advanced) ?? .init()
    }

    enum CodingKeys: String, CodingKey {
        case version, camera, slides, audio, stream, recording, lampstand, midi, scenes, advanced
    }
}

// MARK: - Camera

public enum PTZMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case ndi
    /// Sony-style VISCA over IP: 8-byte header, UDP 52381.
    case viscaUDP
    /// Raw VISCA bytes over TCP (many PTZOptics-style cameras, port 5678 or 1259).
    case viscaTCP
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .ndi: "NDI PTZ"
        case .viscaUDP: "VISCA over IP (UDP)"
        case .viscaTCP: "VISCA (TCP)"
        }
    }
}

public struct CameraPreset: Codable, Sendable, Equatable, Identifiable, Hashable {
    /// Stable id used by scenes.json and MIDI mappings, e.g. "band".
    public var id: String
    public var name: String
    /// The preset slot in the camera's own memory.
    public var number: Int
    /// Locked focus for this shot (0 infinity … 1 close), set by "Focus on
    /// the speaker". Sent after the preset is recalled when focus is locked.
    public var focus: Double?
    public init(id: String, name: String, number: Int, focus: Double? = nil) {
        self.id = id
        self.name = name
        self.number = number
        self.focus = focus
    }
}

public enum CameraWhiteBalanceMode: Int, Codable, Sendable, CaseIterable, Identifiable {
    case auto = 0, indoor, outdoor, oneShot, manual
    public var id: Int { rawValue }
}

/// What the camera itself is told about exposure, white balance and focus
/// (over NDI or VISCA). Lantern's own correction comes after this.
public struct CameraImageSettings: Codable, Sendable, Equatable {
    /// Off: the camera's auto exposure. On: a fixed level (`exposureLevel`),
    /// which Lantern can steer to keep faces right (`exposeForFaces`).
    public var manualExposure = false
    /// 0 (dark) … 1 (bright).
    public var exposureLevel = 0.5
    /// While exposure is manual, Lantern measures faces (or the middle of
    /// the picture) and nudges the level slowly to keep them well exposed.
    public var exposeForFaces = false
    /// Mid-grey-ish brightness Lantern aims faces at (0…1, gamma-encoded).
    public var faceTarget = 0.5
    public var whiteBalance: CameraWhiteBalanceMode = .auto
    /// Manual white balance, 0…1 (set by "Set from a white sheet").
    public var red = 0.5
    public var blue = 0.5
    /// Off: the camera's autofocus. On: focus stays where Lantern put it
    /// (the preset's focus, or the last "Focus on the speaker").
    public var focusLocked = false
    /// 0 (infinity) … 1 (close), when locked and the preset has none.
    public var focus = 0.5
    public init() {}
}

/// Lantern's own correction of the camera picture, after the camera's own
/// processing. Applied to the camera layer only (not slides or graphics).
public struct PictureCorrection: Codable, Sendable, Equatable {
    /// Brightness in stops (−2…2).
    public var exposure: Double = 0
    /// 0.5…1.5, 1 = unchanged.
    public var contrast: Double = 1
    /// 0…2, 1 = unchanged.
    public var saturation: Double = 1
    /// −1 (cooler, bluer) … 1 (warmer).
    public var warmth: Double = 0
    /// −1 (greener) … 1 (more magenta).
    public var tint: Double = 0
    /// Straightens a slightly wonky camera, degrees (−5…5, positive turns
    /// the picture clockwise). Zooms in just enough to hide the corners.
    public var rotation: Double = 0
    public init() {}

    public static let neutral = PictureCorrection()
    public var isNeutral: Bool { self == .neutral }

    /// Zoom needed so a rotated 16:9 picture still fills the frame.
    public static func zoomToFill(rotationDegrees: Double, aspect: Double = 16.0 / 9.0) -> Double {
        let t = abs(rotationDegrees) * .pi / 180
        return cos(t) + max(aspect, 1 / aspect) * sin(t)
    }

    public func validate() -> [String] {
        var issues: [String] = []
        if !(-2...2).contains(exposure) { issues.append("exposure must be −2…2 stops") }
        if !(0.5...1.5).contains(contrast) { issues.append("contrast must be 0.5…1.5") }
        if !(0...2).contains(saturation) { issues.append("saturation must be 0…2") }
        if !(-1...1).contains(warmth) || !(-1...1).contains(tint) { issues.append("warmth and tint must be −1…1") }
        if !(-5...5).contains(rotation) { issues.append("rotation must be −5…5°") }
        return issues
    }
}

public struct CameraSettings: Codable, Sendable, Equatable {
    public var ndiSourceName: String = ""
    public var ipAddress: String = ""
    /// Comma-separated, passed to NDI discovery for other subnets.
    public var extraIPs: String = ""
    public var ptzMethod: PTZMethod = .ndi
    public var viscaPort: Int = 52381
    /// Band and Sermon first, then up to four extras (plan §4.7).
    public var presets: [CameraPreset] = [
        CameraPreset(id: "band", name: "Band", number: 1),
        CameraPreset(id: "sermon", name: "Sermon", number: 2),
        CameraPreset(id: "wide", name: "Wide stage", number: 3),
        CameraPreset(id: "lectern", name: "Lectern / Notices", number: 4),
    ]
    /// 0…1 of the camera's maximum preset-recall speed.
    public var recallSpeed: Double = 0.5
    /// Maximum pan/tilt speed (0…1) while the camera is in the program.
    public var onAirMaxSpeed: Double = 0.25
    /// Don't re-recall a preset when the next scene uses the same one, so a
    /// live adjustment isn't undone (plan §4.7 scene-change rule).
    public var keepAdjustmentOnSamePreset: Bool = true
    public var gameControllerEnabled: Bool = true
    /// Lantern's correction of the picture (after the camera's own).
    public var correction = PictureCorrection()
    /// What the camera's own processing is set to.
    public var image = CameraImageSettings()

    public init() {}

    public func preset(_ id: String) -> CameraPreset? { presets.first { $0.id == id } }
}

// MARK: - Slides

public enum SlideSourceKind: String, Codable, Sendable, CaseIterable {
    case display, ndi
}

public struct SlidesSettings: Codable, Sendable, Equatable {
    public var source: SlideSourceKind = .display
    /// CGDirectDisplayID is not stable across reboots; match by name first,
    /// then fall back to "the display that isn't the main one".
    public var displayName: String = ""
    public var ndiSourceName: String = ""
    /// Defaults used when a scene's luma key is reset.
    public var defaultKey = KeySpec(mode: .luma, threshold: 0.12, softness: 0.25, gain: 1.2)
    public init() {}
}

// MARK: - Audio

public struct AudioSettings: Codable, Sendable, Equatable {
    /// Core Audio device UID (stable across reboots), not the transient ID.
    public var inputDeviceUID: String = ""
    /// 0-based first channel of the stereo pair carrying the stream mix.
    public var inputChannelPair: Int = 0
    public var foyerDeviceUID: String = ""
    public var foyerChannelPair: Int = 0
    /// Delay applied to the desk audio for lip sync, 0…500 ms.
    public var delayMs: Double = 0
    public var playlistFolder: String = ""
    public var shuffle: Bool = true
    public var crossfadeSeconds: Double = 3
    /// Fade time when leaving pre-service.
    public var preServiceFadeSeconds: Double = 3
    /// Default false: the sound desk fades the foyer music by hand (plan §9).
    public var foyerFadesWithStream: Bool = false
    /// Playlist level on the stream, in dB.
    public var playlistStreamGainDB: Double = -6
    public var deskGainDB: Double = 0
    public init() {}
}

// MARK: - Stream

public enum FrameRate: Int, Codable, Sendable, CaseIterable, Identifiable {
    case fps25 = 25
    case fps50 = 50
    public var id: Int { rawValue }
}

public enum YouTubePrivacy: String, Codable, Sendable, CaseIterable, Identifiable {
    case `public`, unlisted, `private`
    public var id: String { rawValue }
}

public struct StreamSettings: Codable, Sendable, Equatable {
    public var frameRate: FrameRate = .fps25
    public var videoBitrateKbps: Int = 6000
    /// Adaptive bitrate never goes below this.
    public var minimumBitrateKbps: Int = 3000
    public var audioBitrateKbps: Int = 160
    public var primaryIngest: String = "rtmps://a.rtmps.youtube.com/live2"
    public var backupIngest: String = "rtmps://b.rtmps.youtube.com/live2?backup=1"
    public var privacy: YouTubePrivacy = .public
    public var titleTemplate: String = "{title} | {passage} | {preacher.name}"
    public var descriptionTemplate: String = "{series}\n{passage}\nPreacher: {preacher.name}"
    /// Google OAuth client ID for an installed app (not secret, but per-church).
    public var googleClientID: String = ""
    /// Use only the stream key, no YouTube API (fallback mode).
    public var streamKeyOnly: Bool = false
    /// Make the broadcast's thumbnail from the series artwork (Lampstand).
    public var seriesThumbnail: Bool = true
    /// Even out the stream's loudness (look-ahead leveller). Needs the delay.
    public var levelLoudness: Bool = true
    /// YouTube normalises to −14 LUFS, so aiming there means it's left alone.
    public var targetLUFS: Double = -14
    /// The most the leveller will lift a quiet passage, dB.
    public var maxBoostDB: Double = 12
    /// How far YouTube runs behind the program, seconds. The leveller uses
    /// it to hear what's coming.
    public var delaySeconds: Int = 5
    public init() {}

    /// Shortest delay the leveller works well with.
    public static let minimumLevellingDelay = 3
}

// MARK: - Recording

public enum RecordingCodec: String, Codable, Sendable, CaseIterable, Identifiable {
    case h264, hevc
    public var id: String { rawValue }
}

public struct RecordingSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = true
    public var folder: String = "~/Movies/Lantern"
    public var codec: RecordingCodec = .h264
    public var bitrateKbps: Int = 15000
    public var minimumFreeGB: Int = 20
    public init() {}

    public var folderURL: URL {
        URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
    }
}

// MARK: - Lampstand

public struct LampstandSettings: Codable, Sendable, Equatable {
    public var serverURL: String = ""
    public var location: String = "city"
    public init() {}
}

// MARK: - MIDI

public enum MIDIMessageType: String, Codable, Sendable, CaseIterable {
    case note, programChange, controlChange
}

public struct MIDITrigger: Codable, Sendable, Hashable {
    /// 1…16.
    public var channel: Int
    public var type: MIDIMessageType
    public var number: Int
    public init(channel: Int, type: MIDIMessageType, number: Int) {
        self.channel = channel
        self.type = type
        self.number = number
    }
    public var label: String {
        switch type {
        case .note: "Ch \(channel) Note \(number)"
        case .programChange: "Ch \(channel) Program \(number)"
        case .controlChange: "Ch \(channel) CC \(number)"
        }
    }
}

public enum LanternAction: Codable, Sendable, Hashable {
    case scene(SceneID)
    case transition(TransitionKind)
    case ptzPreset(String)
    case playlist(PlaylistCommand)

    public var label: String {
        switch self {
        case .scene(let id): "Scene: \(id)"
        case .transition(let t): "Transition: \(t.rawValue)"
        case .ptzPreset(let p): "Camera preset: \(p)"
        case .playlist(let c): "Playlist: \(c.rawValue)"
        }
    }
}

public enum TransitionKind: String, Codable, Sendable, CaseIterable {
    case cut, fade
}

public enum PlaylistCommand: String, Codable, Sendable, CaseIterable {
    case start, stop, fade, skip
}

public struct MIDIMapping: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var trigger: MIDITrigger
    public var action: LanternAction
    public init(trigger: MIDITrigger, action: LanternAction) {
        self.trigger = trigger
        self.action = action
    }
}

public struct MIDISettings: Codable, Sendable, Equatable {
    public var virtualDestinationName: String = "Lantern"
    /// Names of existing MIDI sources to also listen to.
    public var listenSources: [String] = []
    public var mappings: [MIDIMapping] = []
    public init() {}
}

// MARK: - Scenes

public struct SceneSettings: Codable, Sendable, Equatable {
    public var defaultTransition: TransitionKind = .fade
    public var fadeDurationMs: Int = 400
    /// Empty means Application Support/Lantern/scenes.json.
    public var scenesFile: String = ""
    public init() {}
}

// MARK: - Advanced

public struct AdvancedSettings: Codable, Sendable, Equatable {
    public var showFaultInjectionMenu: Bool = false
    /// Run NDI in the camera helper process (plan §7.4). Off runs it inside
    /// Lantern; only for troubleshooting. Takes effect on relaunch.
    public var cameraInHelper: Bool = true
    /// The main window always uses the dark appearance (easier on the eyes
    /// in a dim room, and the picture stands out). Off follows the system.
    public var darkMainWindow: Bool = true
    public var alertSound: Bool = true
    public init() {}
}

// MARK: - Validation

public enum FieldValidation {
    public static func isValidIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { p in
            guard !p.isEmpty, p.count <= 3, p.allSatisfy(\.isASCIIDigit), let v = Int(p) else { return false }
            return v <= 255 && !(p.count > 1 && p.first == "0")
        }
    }

    public static func isValidPort(_ p: Int) -> Bool { (1...65535).contains(p) }

    public static func isValidHTTPURL(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host(), !host.isEmpty else { return false }
        return scheme == "https" || scheme == "http"
    }

    public static func isValidRTMPURL(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), u.host() != nil else { return false }
        return scheme == "rtmp" || scheme == "rtmps"
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

public extension LanternSettings {
    /// Inline validation messages, keyed by field (plan §6.1 Behaviour).
    func validate() -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        if !camera.ipAddress.isEmpty, !FieldValidation.isValidIPv4(camera.ipAddress) {
            issues.append(.init("camera.ipAddress", "Enter an IPv4 address such as 192.168.1.50"))
        }
        for ip in camera.extraIPs.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !ip.isEmpty {
            if !FieldValidation.isValidIPv4(ip) { issues.append(.init("camera.extraIPs", "\(ip) isn't an IPv4 address")) }
        }
        if !FieldValidation.isValidPort(camera.viscaPort) { issues.append(.init("camera.viscaPort", "Port must be 1–65535")) }
        if !(0...1).contains(camera.recallSpeed) { issues.append(.init("camera.recallSpeed", "Must be 0–1")) }
        if !(0.02...1).contains(camera.onAirMaxSpeed) { issues.append(.init("camera.onAirMaxSpeed", "Must be 0.02–1")) }
        if Set(camera.presets.map(\.id)).count != camera.presets.count { issues.append(.init("camera.presets", "Preset ids must be unique")) }
        if camera.presets.count > 6 { issues.append(.init("camera.presets", "At most six presets")) }
        for p in camera.presets where !(0...254).contains(p.number) {
            issues.append(.init("camera.presets", "\(p.name): preset number must be 0–254"))
        }
        if !(0...500).contains(audio.delayMs) { issues.append(.init("audio.delayMs", "Delay must be 0–500 ms")) }
        if audio.inputChannelPair < 0 || audio.foyerChannelPair < 0 { issues.append(.init("audio", "Channel pairs can't be negative")) }
        if !(0...30).contains(audio.preServiceFadeSeconds) { issues.append(.init("audio.preServiceFadeSeconds", "Must be 0–30 s")) }
        if !(1000...20000).contains(stream.videoBitrateKbps) { issues.append(.init("stream.videoBitrateKbps", "Must be 1000–20000 kbps")) }
        for issue in camera.correction.validate() { issues.append(.init("camera.correction", issue)) }
        if !(0...10).contains(stream.delaySeconds) { issues.append(.init("stream.delaySeconds", "Must be 0–10 seconds")) }
        if stream.levelLoudness, stream.delaySeconds < StreamSettings.minimumLevellingDelay {
            issues.append(.init("stream.delaySeconds", "Levelling needs at least \(StreamSettings.minimumLevellingDelay) seconds of delay (5 works well)"))
        }
        if !(-24.0 ... -10.0).contains(stream.targetLUFS) { issues.append(.init("stream.targetLUFS", "Must be −24 to −10 LUFS")) }
        if !(0.0...20.0).contains(stream.maxBoostDB) { issues.append(.init("stream.maxBoostDB", "Must be 0–20 dB")) }
        if stream.minimumBitrateKbps > stream.videoBitrateKbps || stream.minimumBitrateKbps < 500 {
            issues.append(.init("stream.minimumBitrateKbps", "Must be 500 kbps or more, and no more than the stream bitrate"))
        }
        if ![96, 128, 160, 192, 256, 320].contains(stream.audioBitrateKbps) { issues.append(.init("stream.audioBitrateKbps", "Choose 96–320 kbps")) }
        if !FieldValidation.isValidRTMPURL(stream.primaryIngest) { issues.append(.init("stream.primaryIngest", "Must be an rtmp:// or rtmps:// URL")) }
        if !FieldValidation.isValidRTMPURL(stream.backupIngest) { issues.append(.init("stream.backupIngest", "Must be an rtmp:// or rtmps:// URL")) }
        if !(2000...100_000).contains(recording.bitrateKbps) { issues.append(.init("recording.bitrateKbps", "Must be 2000–100000 kbps")) }
        if !lampstand.serverURL.isEmpty, !FieldValidation.isValidHTTPURL(lampstand.serverURL) {
            issues.append(.init("lampstand.serverURL", "Enter a URL such as https://lampstand.example.org"))
        }
        if !(0...5000).contains(scenes.fadeDurationMs) { issues.append(.init("scenes.fadeDurationMs", "Must be 0–5000 ms")) }
        return issues
    }

    static var defaultFolder: URL {
        URL.applicationSupportDirectory.appending(path: "Lantern", directoryHint: .isDirectory)
    }

    static var defaultURL: URL { defaultFolder.appending(path: "settings.json") }

    static func load(from url: URL = defaultURL) -> LoadResult<LanternSettings> {
        ValidatedJSON.load(LanternSettings.self, from: url, defaults: LanternSettings(), mergeOverDefaults: true) { $0.validate().map(\.description) }
    }

    func save(to url: URL = defaultURL) throws {
        let issues = validate()
        guard issues.isEmpty else { throw SceneSaveError.invalid(issues) }
        try AtomicFile.write(try ValidatedJSON.encode(self), to: url)
    }

    var scenesURL: URL {
        scenes.scenesFile.isEmpty
            ? Self.defaultFolder.appending(path: "scenes.json")
            : URL(fileURLWithPath: (scenes.scenesFile as NSString).expandingTildeInPath)
    }
}
