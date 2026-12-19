import AppKit
import Foundation
import LanternAudio
import LanternCompositor
import LanternControl
import LanternCore
import LanternEngine
import LanternIntegrations
import LanternOutput
import LanternSources
import Observation
import ServiceManagement
import SwiftUI

/// A non-blocking problem shown at the top of the main window (plan §7.1:
/// no modal dialogs while live).
struct Banner: Identifiable, Equatable {
    enum Kind { case info, warning, critical }
    let id: String
    var kind: Kind
    var message: String
}

enum ServiceOrigin: String {
    case lampstand = "Lampstand"
    case cache = "Saved copy"
    case manual = "Entered by hand"
    case placeholder = "Not fetched"
}

/// The app's single source of truth on the main actor. Owns every component,
/// the supervisor and the program engine, and turns operator actions into
/// changes to them. Views only read from here and call its methods.
@Observable
@MainActor
final class AppModel {
    // MARK: Settings and documents

    private(set) var settings: LanternSettings
    var settingsProblems: [String] = []
    private(set) var scenes: SceneDocument
    var scenesProblems: [String] = []

    // MARK: Program

    private(set) var currentScene: SceneID = .preService
    var transition: TransitionKind
    private(set) var health = HealthSnapshot()
    private(set) var service: ServiceInfo
    private(set) var serviceOrigin: ServiceOrigin = .placeholder
    var serviceError: String?
    var hoveredScene: SceneID? { didSet { updateAux() } }

    // MARK: Live

    private(set) var isLive = false
    #if DEBUG
    /// Debug snapshots: scene renders shown in place of live video, and a
    /// forced appearance for the main window.
    var demoStills: [SceneID: NSImage] = [:]
    var snapshotScheme: ColorScheme?
    #endif
    /// A practice run: the whole live flow and a local recording, but
    /// nothing goes to YouTube. For training volunteers on a weekday.
    private(set) var isPractice = false
    private(set) var liveSince: Date?
    private(set) var isGoingLive = false
    /// End Stream pressed: the delay is playing out to YouTube.
    private(set) var isEndingStream = false
    /// Going live, live or ending: no update checks or prompts (see Updater).
    var isStreamBusy: Bool { isLive || isGoingLive || isEndingStream }
    private(set) var broadcast: YouTubeBroadcast?
    /// What YouTube says it's receiving, polled every 30 s while live.
    private(set) var youtubeHealth: YouTubeStreamHealth?
    /// The service start time is near and we're not live, etc. (see
    /// `updateTimeAwareBanners`). Drives the Go Live button's emphasis too.
    private(set) var shouldGoLiveSoon = false
    private(set) var youtubeMessage: String?
    private(set) var youtubeSignedIn = false
    private(set) var streamKeyOnly = false
    private(set) var streamStats = StreamOutput.Stats()
    private(set) var recordingFile: String?
    private(set) var lastReport: URL?
    var resumeOffer: LiveJournal?
    /// Seconds until an automatic resume, after the watchdog relaunched us.
    private(set) var resumeCountdown: Int?
    private var resumeTask: Task<Void, Never>?
    private(set) var banners: [Banner] = []
    var preflight: [PreflightItem] = []
    private(set) var preflightRunning = false

    // MARK: Camera, audio, MIDI

    private(set) var ptzStatus = PTZControl.Status()
    private(set) var deskMeter: (peak: Float, rms: Float) = (-100, -100)
    private(set) var playlistMeter: (peak: Float, rms: Float) = (-100, -100)
    private(set) var mixMeter: (peak: Float, rms: Float) = (-100, -100)
    private(set) var nowPlaying: String?
    private(set) var playlistPlaying = false
    private(set) var midiLog: [MIDIEvent] = []
    var midiLearning = false
    private(set) var learnedTrigger: MIDITrigger?
    private(set) var ndiSources: [String] = []
    private(set) var displays: [DisplayInfo] = []
    private(set) var inputDevices: [AudioDevice] = []
    private(set) var outputDevices: [AudioDevice] = []
    private(set) var cpuPercent: Double = 0
    private(set) var thermal: ProcessInfo.ThermalState = .nominal
    private(set) var gameControllerName: String?

    // MARK: Layout mode

    var layoutEditing: SceneSpec? { didSet { updateAux() } }
    var layoutMatteLayer: String? { didSet { updateAux() } }
    var cameraPreviewWanted = 0 { didSet { updateAux() } }
    /// Views showing scene thumbnails (the main window's scene strip).
    var thumbnailsWanted = 0 { didSet { updateAux() } }

    // MARK: Camera picture (AppModel+CameraPicture.swift)

    /// What a picture assist is doing now, for the UI.
    var pictureActivity: PictureActivity?
    /// The last thing a picture assist reported (done, or why it couldn't).
    var pictureMessage: String?
    /// Whether the face exposure steering can see a face right now.
    var pictureFaceFound = false
    var pictureTask: Task<Void, Never>?
    var faceExposureTask: Task<Void, Never>?
    /// Assists using the analysis frames; the engine renders them while > 0.
    var cameraAnalysisUsers = 0 { didSet { engine?.cameraAnalysis.store(cameraAnalysisUsers > 0, ordering: .relaxed) } }

    // MARK: Components

    let supervisor = Supervisor()
    let camera: any NDICamera
    let slides: ScreenSource
    let desk: DeskInput
    let playlist: PlaylistPlayer
    let foyer: FoyerOutput
    let midi: MIDIControl
    let ptz: PTZControl
    let lampstand: LampstandClient
    let youtube: YouTubeClient
    private(set) var stream: StreamOutput?
    private(set) var recorder: RecordOutput?
    private(set) var engine: ProgramEngine?
    private(set) var compositorError: String?
    private let feed = ProgramFeed()
    private let gamepad = GameControllerInput()

    private var tasks: [Task<Void, Never>] = []
    private var activity: (any NSObjectProtocol)?
    private var bitrateSamples: [SessionReport.BitrateSample] = []
    private var lastCPU: (user: Double, wall: Date)?
    private var memory = MemoryWatermark()
    /// Peak memory while live, for the session report.
    private var livePeakMemoryMB: Double = 0
    private var started = false
    private var deskSilentSince: Date?
    private var backToPreServiceAt: Date?
    private var wasInDeskScene = false
    private var youtubeNoDataSince: Date?

    // MARK: Init

    init() {
        let s = LanternSettings.load()
        settings = s.value
        settingsProblems = s.problems
        let sceneLoad = SceneDocument.load(from: s.value.scenesURL)
        scenes = sceneLoad.value
        scenesProblems = sceneLoad.problems
        transition = s.value.scenes.defaultTransition
        if let cached = LampstandClient.cached() {
            service = cached
            serviceOrigin = .cache
        } else {
            service = .placeholder()
        }

        let cameraConfig = NDISource.Config(sourceName: s.value.camera.ndiSourceName, extraIPs: s.value.camera.extraIPs)
        // NDI runs in the camera helper process unless turned off in
        // Settings › Advanced (which takes effect on the next launch).
        camera = s.value.advanced.cameraInHelper ? NDIRemoteSource(config: cameraConfig) : NDISource(config: cameraConfig)
        slides = ScreenSource(config: .init(displayName: s.value.slides.displayName, fps: s.value.stream.frameRate.rawValue))
        desk = DeskInput(config: .init(deviceUID: s.value.audio.inputDeviceUID, channelPair: s.value.audio.inputChannelPair))
        playlist = PlaylistPlayer(config: Self.playlistConfig(s.value.audio))
        foyer = FoyerOutput(playlist: playlist, config: .init(deviceUID: s.value.audio.foyerDeviceUID, channelPair: s.value.audio.foyerChannelPair))
        midi = MIDIControl(config: .init(destinationName: s.value.midi.virtualDestinationName, listenSources: s.value.midi.listenSources))
        ptz = PTZControl(config: .init(s.value.camera), ndiSource: camera)
        lampstand = LampstandClient(config: .init(baseURL: s.value.lampstand.serverURL, location: s.value.lampstand.location))
        youtube = YouTubeClient(clientID: s.value.stream.googleClientID)
        streamKeyOnly = s.value.stream.streamKeyOnly
    }

    static func playlistConfig(_ a: AudioSettings) -> PlaylistPlayer.Config {
        .init(folder: a.playlistFolder.isEmpty ? nil : URL(fileURLWithPath: (a.playlistFolder as NSString).expandingTildeInPath),
              shuffle: a.shuffle, crossfadeSeconds: a.crossfadeSeconds)
    }

    // MARK: Start-up

    func start() {
        guard !started else { return }
        started = true
        Log.event("App", "Lantern starting")
        Diagnostics.shared.start()
        writeScenesIfMissing()
        preventSleep()
        buildEngine()
        updateFaceExposure()

        Task {
            await supervisor.register(camera)
            await supervisor.register(slides)
            await supervisor.register(desk)
            await supervisor.register(playlist)
            await supervisor.register(foyer)
            await supervisor.register(midi, policy: .slow)
            await supervisor.register(ptz)
            await supervisor.registerPassive(id: .lampstand, name: "Lampstand")
            await supervisor.registerPassive(id: .youtube, name: "YouTube")
            await supervisor.startAll()
        }

        tasks.append(Task { [weak self] in
            guard let updates = await self?.supervisor.updates() else { return }
            for await snap in updates { self?.healthChanged(snap) }
        })
        tasks.append(Task { [weak self] in
            guard let updates = await self?.ptz.updates() else { return }
            for await s in updates { self?.ptzStatus = s }
        })
        tasks.append(Task { [weak self] in
            guard let events = self?.midi.events else { return }
            for await e in events { self?.handleMIDI(e) }
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(66))
                self?.pollMeters()
            }
        })
        tasks.append(Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                n += 1
                self?.pollStats(second: n)
            }
        })
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermalChanged() }
        }

        refreshDevices()
        startGamepad()
        if needsSetup { showSetupAssistant = true }
        Task { await refreshService() }
        Task { youtubeSignedIn = await youtube.isSignedIn }
        enterScene(.preService, kind: .cut)

        if let journal = LiveJournal.read(), journal.shouldOfferResume() {
            resumeOffer = journal
            // Relaunched by the watchdog after a crash: nobody may be at the
            // desk, so resume by itself unless someone says not to.
            if CommandLine.arguments.contains("--resume") { startResumeCountdown(journal) }
        } else {
            LiveJournal.clear()
        }
        if !settingsProblems.isEmpty {
            post(Banner(id: "settings", kind: .warning, message: "Settings had problems and an older or default copy was used: \(settingsProblems.joined(separator: "; "))"))
        }
        if !scenesProblems.isEmpty {
            post(Banner(id: "scenes", kind: .warning, message: "scenes.json had problems; using \(scenesProblems.count > 1 ? "the defaults" : "the last good copy"): \(scenesProblems.joined(separator: "; "))"))
        }
    }

    private func buildEngine() {
        engine?.stop()
        let fps = settings.stream.frameRate.rawValue
        do {
            let compositor = try Compositor(assetsFolder: settings.scenesURL.deletingLastPathComponent())
            compositor.setSources(.init(camera: camera, slides: slides))
            compositor.setCameraCorrection(settings.camera.correction)
            let mixer = StreamMixer(deskRing: desk.ring, deskRate: desk.deviceRate, playlistRing: playlist.streamRing)
            applyAudioLevels(to: mixer)
            let e = ProgramEngine(compositor: compositor, mixer: mixer, feed: feed, fps: fps)
            engine = e
            publishProgram(from: nil)
            e.cameraAnalysis.store(cameraAnalysisUsers > 0, ordering: .relaxed)
            e.start()
            compositorError = nil
        } catch {
            compositorError = error.localizedDescription
            post(Banner(id: "compositor", kind: .critical, message: error.localizedDescription))
        }
    }

    private func writeScenesIfMissing() {
        let url = settings.scenesURL
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? scenes.save(to: url)
    }

    // MARK: Scenes

    func take(_ scene: SceneID) {
        enterScene(scene, kind: transition)
    }

    func enterScene(_ scene: SceneID, kind: TransitionKind) {
        guard let spec = scenes[scene] else { return }
        let previous = currentScene
        currentScene = scene
        publishProgram(from: kind == .fade && previous != scene ? previous : nil)

        // Audio follows the scene (plan §4.5).
        engine?.mixer.select(spec.audio, playlistFade: settings.audio.preServiceFadeSeconds)
        if spec.audio == .playlist {
            playlist.play()
            foyer.fade(to: 1, over: 0.5)
        } else if previous == .preService, settings.audio.foyerFadesWithStream {
            foyer.fade(to: 0, over: settings.audio.preServiceFadeSeconds)
        }

        // Camera follows the scene (plan §4.7).
        let keep = settings.camera.keepAdjustmentOnSamePreset
        let onAir = spec.usesCamera
        Task {
            await ptz.setOnAir(onAir)
            await ptz.sceneWantsPreset(spec.cameraPreset, keepAdjustmentOnSamePreset: keep)
        }
        writeJournal()
        Log.event("Program", "Scene \(spec.name) (\(kind.rawValue))")
    }

    private func publishProgram(from: SceneID?, fromDocument: SceneDocument? = nil) {
        var state = ProgramState(document: scenes, scene: currentScene, service: service)
        if let from {
            state.fromScene = from
            state.transitionStart = DispatchTime.now().uptimeNanoseconds
            state.transitionDuration = Double(settings.scenes.fadeDurationMs) / 1000
            state.fromDocument = fromDocument
        }
        engine?.compositor.setProgram(state)
        updateAux()
    }

    /// Layout mode's Apply: validate, save atomically with a backup, hot-reload,
    /// and crossfade the change in if the scene is on air (plan §6.2).
    func applyLayout(_ doc: SceneDocument) throws {
        try doc.save(to: settings.scenesURL)
        let old = scenes
        scenes = doc
        engine?.compositor.reloadImages()
        publishProgram(from: currentScene, fromDocument: old)
        Log.event("Layout", "Applied layout changes")
    }

    func restorePreviousLayout() throws {
        let backup = AtomicFile.backupURL(for: settings.scenesURL)
        let r = ValidatedJSON.load(SceneDocument.self, from: backup, defaults: scenes) { $0.validate().map(\.description) }
        guard r.origin != .defaults else { throw LayoutError.noBackup }
        try applyLayout(r.value)
    }

    func reloadScenesFromDisk() {
        let r = SceneDocument.load(from: settings.scenesURL)
        scenesProblems = r.problems
        if r.origin != .defaults || scenes == .standard {
            let old = scenes
            scenes = r.value
            engine?.compositor.reloadImages()
            publishProgram(from: currentScene, fromDocument: old)
        }
        if !r.problems.isEmpty {
            post(Banner(id: "scenes", kind: .warning, message: "scenes.json: \(r.problems.joined(separator: "; "))"))
        }
    }

    private func updateAux() {
        var aux = ProgramEngine.AuxState()
        aux.cameraPreviewEnabled = cameraPreviewWanted > 0
        aux.layoutScene = layoutEditing ?? hoveredScene.flatMap { scenes[$0] }
        aux.layoutMatteLayer = layoutMatteLayer
        if thumbnailsWanted > 0 { aux.thumbnailScenes = scenes.scenes }
        aux.service = service
        engine?.setAux(aux)
    }

    // MARK: Settings

    /// Apply a settings change. Invalid values are never saved; changes that
    /// would interrupt the output are refused while live (plan §6.1).
    @discardableResult
    func update(_ change: (inout LanternSettings) -> Void) -> [ValidationIssue] {
        var next = settings
        change(&next)
        let issues = next.validate()
        guard issues.isEmpty else { return issues }
        if isLive, next.stream.frameRate != settings.stream.frameRate || next.audio.inputDeviceUID != settings.audio.inputDeviceUID
            || next.audio.inputChannelPair != settings.audio.inputChannelPair {
            return [ValidationIssue("live", "This can't change while live.")]
        }
        let old = settings
        settings = next
        do { try next.save() } catch { post(Banner(id: "settings-save", kind: .warning, message: error.localizedDescription)) }
        apply(old: old, new: next)
        return []
    }

    private func apply(old: LanternSettings, new: LanternSettings) {
        if old.camera.ndiSourceName != new.camera.ndiSourceName || old.camera.extraIPs != new.camera.extraIPs {
            camera.update(config: .init(sourceName: new.camera.ndiSourceName, extraIPs: new.camera.extraIPs))
            Task { await supervisor.restart(.camera) }
        }
        if old.camera != new.camera { Task { await ptz.update(config: .init(new.camera)) } }
        if old.camera.correction != new.camera.correction { engine?.compositor.setCameraCorrection(new.camera.correction) }
        if old.camera.image.manualExposure != new.camera.image.manualExposure || old.camera.image.exposeForFaces != new.camera.image.exposeForFaces {
            updateFaceExposure()
        }
        if old.slides.displayName != new.slides.displayName || old.stream.frameRate != new.stream.frameRate {
            slides.update(config: .init(displayName: new.slides.displayName, fps: new.stream.frameRate.rawValue))
            Task { await supervisor.restart(.slides) }
        }
        if old.audio.inputDeviceUID != new.audio.inputDeviceUID || old.audio.inputChannelPair != new.audio.inputChannelPair {
            desk.update(config: .init(deviceUID: new.audio.inputDeviceUID, channelPair: new.audio.inputChannelPair))
            Task { await supervisor.restart(.deskAudio) }
        }
        if old.audio.foyerDeviceUID != new.audio.foyerDeviceUID || old.audio.foyerChannelPair != new.audio.foyerChannelPair {
            foyer.update(config: .init(deviceUID: new.audio.foyerDeviceUID, channelPair: new.audio.foyerChannelPair))
            Task { await supervisor.restart(.foyerAudio) }
        }
        if old.audio.playlistFolder != new.audio.playlistFolder || old.audio.shuffle != new.audio.shuffle
            || old.audio.crossfadeSeconds != new.audio.crossfadeSeconds {
            playlist.update(config: Self.playlistConfig(new.audio))
        }
        if let mixer = engine?.mixer { applyAudioLevels(to: mixer) }
        if old.midi.virtualDestinationName != new.midi.virtualDestinationName || old.midi.listenSources != new.midi.listenSources {
            midi.update(config: .init(destinationName: new.midi.virtualDestinationName, listenSources: new.midi.listenSources))
            Task { await supervisor.restart(.midi) }
        }
        if old.lampstand != new.lampstand {
            Task { await lampstand.update(config: .init(baseURL: new.lampstand.serverURL, location: new.lampstand.location)) }
        }
        if old.stream.googleClientID != new.stream.googleClientID {
            Task { await youtube.update(clientID: new.stream.googleClientID) }
        }
        if old.stream.frameRate != new.stream.frameRate, !isLive { buildEngine() }
        if old.scenes.scenesFile != new.scenes.scenesFile { reloadScenesFromDisk() }
        streamKeyOnly = new.stream.streamKeyOnly
        gamepad.enabled = new.camera.gameControllerEnabled
    }

    private func applyAudioLevels(to mixer: StreamMixer) {
        mixer.delayMs.store(Float(settings.audio.delayMs))
        mixer.deskTrim.store(settings.audio.deskGainDB.dbToGain)
        mixer.playlistTrim.store(settings.audio.playlistStreamGainDB.dbToGain)
    }

    func exportSettings(to url: URL) throws {
        try AtomicFile.write(try ValidatedJSON.encode(settings), to: url, keepBackup: false)
    }

    func importSettings(from url: URL) throws {
        let data = try Data(contentsOf: url)
        let s = try JSONDecoder().decode(LanternSettings.self, from: data)
        let issues = update { $0 = s }
        if !issues.isEmpty { throw LayoutError.invalid(issues.map(\.description).joined(separator: "; ")) }
    }

    func resetSettings() {
        update { $0 = LanternSettings() }
    }

    // MARK: Devices

    func refreshDevices() {
        inputDevices = AudioDevices.inputs()
        outputDevices = AudioDevices.outputs()
        Task { displays = await ScreenSource.displays() }
    }

    func discoverNDI() async {
        if let remote = camera as? NDIRemoteSource {
            ndiSources = (try? await remote.discover(extraIPs: settings.camera.extraIPs, seconds: 3)) ?? []
        } else {
            ndiSources = (try? await NDIFinder.discover(extraIPs: settings.camera.extraIPs, seconds: 3)) ?? []
        }
    }

    // MARK: Service info

    func refreshService() async {
        guard !settings.lampstand.serverURL.isEmpty else {
            serviceError = LampstandError.notConfigured.localizedDescription
            return
        }
        do {
            let s = try await lampstand.nextService()
            setService(s, origin: .lampstand)
            serviceError = nil
            await supervisor.report(.lampstand, .running, detail: s.title)
        } catch {
            serviceError = error.localizedDescription
            await supervisor.report(.lampstand, .degraded("Using \(serviceOrigin.rawValue.lowercased())"), detail: error.localizedDescription)
        }
    }

    func setService(_ s: ServiceInfo, origin: ServiceOrigin) {
        service = s
        serviceOrigin = origin
        publishProgram(from: nil)
    }

    func connectLampstand() async throws -> String {
        let name = Host.current().localizedName ?? "Mac"
        let c = try await lampstand.connect(deviceName: name) { url in NSWorkspace.shared.open(url) }
        await refreshService()
        return c.name
    }

    var titlePreview: String {
        service.youtube?.title ?? TemplateRenderer(service: service).render(settings.stream.titleTemplate)
    }

    var descriptionPreview: String {
        service.youtube?.description ?? TemplateRenderer(service: service).render(settings.stream.descriptionTemplate)
    }

    // MARK: YouTube

    func signInYouTube() async {
        do {
            try await youtube.signIn { url in NSWorkspace.shared.open(url) }
            youtubeSignedIn = true
            secretsChanged()
            youtubeMessage = "Signed in"
            await supervisor.report(.youtube, .running, detail: "Signed in")
        } catch {
            youtubeMessage = error.localizedDescription
        }
    }

    func signOutYouTube() async {
        await youtube.signOut()
        youtubeSignedIn = false
        youtubeMessage = nil
    }

    private var broadcastMemoryKey: String {
        "broadcast.\(service.id).\(service.startsAt.formatted(.iso8601.year().month().day().dateSeparator(.dash)))"
    }

    /// Create (or find) this week's broadcast ahead of time, from Setup.
    func prepareBroadcast() async {
        do {
            let info = try await youtube.persistentStream()
            Secrets.set(info.streamKey, for: .youtubeStreamKey)
            UserDefaults.standard.set(info.id, forKey: "youtube.streamID")
            let privacy = service.youtube?.privacy.flatMap(YouTubePrivacy.init(rawValue:)) ?? settings.stream.privacy
            let known = UserDefaults.standard.string(forKey: broadcastMemoryKey)
            broadcast = try await youtube.prepareBroadcast(title: titlePreview, description: descriptionPreview,
                                                           scheduledStart: service.startsAt, privacy: privacy, streamID: info.id,
                                                           knownID: known)
            if let id = broadcast?.id { UserDefaults.standard.set(id, forKey: broadcastMemoryKey) }
            youtubeMessage = "Broadcast ready"
            await supervisor.report(.youtube, .running, detail: broadcast?.title)
            await setSeriesThumbnail()
        } catch {
            youtubeMessage = error.localizedDescription
            await supervisor.report(.youtube, .degraded(error.localizedDescription), detail: nil)
        }
    }

    /// The series artwork from Lampstand (16:9 if it has one, else square)
    /// as the broadcast's thumbnail, once
    /// per broadcast and picture. Failing is fine (the channel may not be
    /// verified for custom thumbnails): it's noted, and YouTube picks a frame.
    private func setSeriesThumbnail() async {
        guard settings.stream.seriesThumbnail, let id = broadcast?.id,
              let art = service.seriesArtworkWide ?? service.seriesArtwork, let url = URL(string: art.url) else { return }
        let key = "thumbnail.\(id)"
        guard UserDefaults.standard.string(forKey: key) != art.url else { return }
        do {
            try await youtube.setThumbnail(broadcastID: id, artworkURL: url)
            UserDefaults.standard.set(art.url, forKey: key)
            Log.event("YouTube", "Thumbnail set from the series artwork")
        } catch {
            Log.event("YouTube", "Thumbnail not set: \(error.localizedDescription)")
            youtubeMessage = "Broadcast ready (thumbnail not set: \(error.localizedDescription))"
        }
    }

    // MARK: Preflight (plan §6, §7.5)

    func runPreflight(includeUploadTest: Bool = true) async {
        preflightRunning = true
        defer { preflightRunning = false }
        var items: [PreflightItem] = []
        func add(_ id: String, _ title: String, _ ok: Bool, _ detail: String, hard: Bool = false, warnOnly: Bool = false) {
            items.append(PreflightItem(id: id, title: title, status: ok ? .pass : (warnOnly ? .warn : .fail), detail: detail, hard: hard))
        }
        let snap = await supervisor.snapshot()
        let cam = camera.signal
        add("camera", "Camera found and receiving", cam == .live, cam == .live ? (snap[.camera]?.detail ?? "OK") : (snap[.camera]?.state.description ?? "Not connected"))
        let slidesOK = ScreenSource.hasPermission && snap[.slides]?.state == .running
        add("slides", "Display 2 capturing, permission granted", slidesOK,
            ScreenSource.hasPermission ? (snap[.slides]?.state.description ?? "") : "Screen Recording permission isn't granted")
        let deskPresent = AudioDevices.device(uid: settings.audio.inputDeviceUID) != nil
        add("desk", "X32 input present and showing signal", deskPresent && desk.hasRecentSignal,
            !deskPresent ? "The desk input isn't connected" : desk.hasRecentSignal ? "Signal OK" : "Present, but no signal in the last 10 s")
        add("foyer", "Foyer output device present", AudioDevices.device(uid: settings.audio.foyerDeviceUID) != nil,
            settings.audio.foyerDeviceUID.isEmpty ? "Not chosen" : "", warnOnly: true)
        add("lampstand", "Lampstand data fetched", serviceOrigin == .lampstand, serviceError ?? serviceOrigin.rawValue, warnOnly: true)
        let haveKey = streamKey() != nil
        if streamKeyOnly || !youtubeSignedIn {
            add("youtube", "YouTube", haveKey, haveKey ? "Stream key only: set the title on YouTube by hand" : "No stream key and not signed in", hard: true)
        } else {
            add("youtube", "YouTube authorised and broadcast created", broadcast != nil,
                broadcast?.title ?? youtubeMessage ?? "Not created yet: it will be created at Go Live", warnOnly: true)
            add("key", "Stream key available", haveKey, haveKey ? "OK" : "No stream key", hard: true)
        }
        let free = RecordOutput.freeSpaceGB(at: settings.recording.folderURL) ?? 0
        add("disk", "Recording disk has more than \(settings.recording.minimumFreeGB) GB free",
            !settings.recording.enabled || free > Double(settings.recording.minimumFreeGB),
            settings.recording.enabled ? String(format: "%.0f GB free", free) : "Recording is off", warnOnly: true)
        add("midi", "MIDI destination online", snap[.midi]?.state == .running, snap[.midi]?.detail ?? "", warnOnly: true)
        add("engine", "Compositor running", engine != nil, compositorError ?? "OK", hard: true)
        preflight = items
        if includeUploadTest {
            var upload = PreflightItem(id: "upload", title: "Upload at least 2× the stream bitrate", status: .pending, detail: "Measuring…", hard: false)
            preflight.append(upload)
            let mbps = await UploadTest.measure()
            let need = Double(settings.stream.videoBitrateKbps + settings.stream.audioBitrateKbps) * 2 / 1000
            if let mbps {
                upload.status = mbps >= need ? .pass : .warn
                upload.detail = String(format: "%.1f Mbps up (need %.1f)", mbps, need)
            } else {
                upload.status = .warn
                upload.detail = "Couldn't measure"
            }
            if let i = preflight.firstIndex(where: { $0.id == "upload" }) { preflight[i] = upload }
        }
    }

    // MARK: Go Live / End (plan §4.8, §7.4)

    /// Bumped when Keychain secrets change, so views reading
    /// `hasStreamKey` refresh (the Keychain itself isn't observable).
    private(set) var secretsVersion = 0
    func secretsChanged() { secretsVersion += 1 }
    var hasStreamKey: Bool {
        _ = secretsVersion
        return streamKey() != nil
    }

    /// Shown on first launch, and from the Lantern menu.
    var showSetupAssistant = false
    var needsSetup: Bool {
        !UserDefaults.standard.bool(forKey: "setupAssistant.done")
            && settings.camera.ndiSourceName.isEmpty && settings.audio.inputDeviceUID.isEmpty
    }

    private func streamKey() -> String? {
        if !streamKeyOnly, let k = Secrets.get(.youtubeStreamKey), !k.isEmpty { return k }
        if let k = Secrets.get(.fallbackStreamKey), !k.isEmpty { return k }
        return Secrets.get(.youtubeStreamKey)
    }

    func goLive(resuming journal: LiveJournal? = nil, practice: Bool = false) async {
        guard !isLive, !isGoingLive else { return }
        isGoingLive = true
        defer { isGoingLive = false }
        let s = settings.stream
        feed.reset()

        if practice {
            // Recording only (to a Practice folder), no YouTube, no journal.
            await startRecording(folder: settings.recording.folderURL.appending(path: "Practice"), baseName: "Practice")
            isPractice = true
            isLive = true
            wasInDeskScene = false
            liveSince = .now
            bitrateSamples = []
            dismiss("golive-reminder")
            Log.event("App", "Started a practice run")
            return
        }

        // YouTube: make sure the broadcast exists and is bound, unless we're in
        // stream-key-only mode or resuming one. API failure never blocks going
        // live if we have a key (plan §4.8).
        if let journal {
            if let id = journal.broadcastID { broadcast = try? await youtube.broadcast(id: id) }
        } else if !streamKeyOnly, youtubeSignedIn {
            await prepareBroadcast()
        }
        guard let key = streamKey() else {
            post(Banner(id: "golive", kind: .critical, message: StreamError.noStreamKey.localizedDescription))
            return
        }

        let out = StreamOutput(config: .init(primaryURL: s.primaryIngest, backupURL: s.backupIngest, streamKey: key,
                                             fps: s.frameRate.rawValue, videoBitrateKbps: s.videoBitrateKbps,
                                             minimumBitrateKbps: s.minimumBitrateKbps, audioBitrateKbps: s.audioBitrateKbps,
                                             delaySeconds: Double(s.delaySeconds),
                                             leveler: s.levelLoudness ? .init(targetLUFS: s.targetLUFS, maxBoostDB: s.maxBoostDB) : nil))
        stream = out
        feed.add(out)
        await supervisor.register(out)
        await supervisor.start(.stream)

        if settings.recording.enabled {
            await startRecording(folder: settings.recording.folderURL, baseName: service.title)
        }

        isLive = true
        wasInDeskScene = false
        youtubeHealth = nil
        youtubeNoDataSince = nil
        dismiss("golive-reminder")
        registerWatchdog()
        liveSince = journal?.wentLiveAt ?? .now
        bitrateSamples = []
        resumeOffer = nil
        if let journal { enterScene(journal.sceneID, kind: .cut) }
        writeJournal()
        Log.event("App", journal == nil ? "Went live" : "Resumed stream")
    }

    /// Local recording of the program, supervised (a failed recording never
    /// stops the stream).
    private func startRecording(folder: URL, baseName: String) async {
        let r = settings.recording
        let rec = RecordOutput(config: .init(folder: folder, codec: r.codec, bitrateKbps: r.bitrateKbps,
                                             fps: settings.stream.frameRate.rawValue, minimumFreeGB: r.minimumFreeGB, baseName: baseName))
        recorder = rec
        feed.add(rec)
        await supervisor.register(rec, policy: RestartPolicy(initial: .seconds(2), cap: .seconds(30), maxAttempts: 5))
        await supervisor.start(.recording)
        recordingFile = rec.currentFile?.lastPathComponent
    }

    func endStream() async {
        guard isLive, !isEndingStream else { return }
        Log.event("App", "Ending stream")
        let started = liveSince ?? .now
        // Viewers are `delaySeconds` behind: send them the rest first. The
        // recording keeps going meanwhile, so it ends at the same moment.
        if let stream {
            isEndingStream = true
            await stream.finish()
            isEndingStream = false
        }
        await supervisor.stop(.stream)
        let stats = stream?.stats ?? .init()
        let files = recorder?.files.map(\.path) ?? []
        if let stream { feed.remove(stream) }
        if let id = broadcast?.id {
            do { try await youtube.complete(broadcastID: id) } catch {
                post(Banner(id: "end", kind: .warning, message: "The stream stopped, but YouTube didn't confirm the end: \(error.localizedDescription). End it in YouTube Studio."))
            }
        }
        await supervisor.stop(.recording)
        if let recorder { feed.remove(recorder) }
        let wasPractice = isPractice
        isLive = false
        isPractice = false
        liveSince = nil
        LiveJournal.clear()
        try? FileManager.default.removeItem(at: LanternSettings.defaultFolder.appending(path: "watchdog-relaunches"))

        let report = SessionReport(serviceTitle: wasPractice ? "Practice run" : service.title, broadcastID: broadcast?.id, startedAt: started, endedAt: .now,
                                   reconnects: stats.reconnects, droppedFrames: stats.droppedFrames + (engine?.droppedTicks ?? 0),
                                   totalFrames: stats.framesSent, bitrate: bitrateSamples,
                                   faults: await supervisor.faults.filter { $0.at >= started }, recordingFiles: files)
        var finalReport = report
        finalReport.peakMemoryMB = Int(livePeakMemoryMB)
        finalReport.encoderRestarts = stats.encoderRestarts
        finalReport.streamLoudnessLUFS = stats.integratedLUFS
        lastReport = try? finalReport.save()
        livePeakMemoryMB = 0
        stream = nil
        recorder = nil
        broadcast = nil
        recordingFile = nil
        youtubeHealth = nil
        for id in ["desk-silent", "end-reminder", "youtube-health", "stream", "desk", "camera"] { dismiss(id) }
    }

    func dismissResume() {
        resumeTask?.cancel()
        resumeTask = nil
        resumeCountdown = nil
        resumeOffer = nil
        LiveJournal.clear()
    }

    func resumeNow() {
        guard let journal = resumeOffer else { return }
        resumeTask?.cancel()
        resumeTask = nil
        resumeCountdown = nil
        Task { await goLive(resuming: journal) }
    }

    private func startResumeCountdown(_ journal: LiveJournal) {
        resumeCountdown = 15
        Log.event("App", "Relaunched after a crash while live; resuming in 15 s unless cancelled")
        resumeTask = Task { [weak self] in
            for n in stride(from: 15, to: 0, by: -1) {
                self?.resumeCountdown = n
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            guard let self, self.resumeOffer != nil, !self.isLive else { return }
            self.resumeCountdown = nil
            await self.goLive(resuming: journal)
        }
    }

    private func writeJournal() {
        guard isLive, !isPractice else { return }
        LiveJournal(live: true, broadcastID: broadcast?.id, sceneID: currentScene, recordingPath: recorder?.currentFile?.path,
                    wentLiveAt: liveSince ?? .now, streamKeyOnly: streamKeyOnly).write()
    }

    // MARK: Camera

    func cameraJoystick(x: Double, y: Double) { Task { await ptz.joystick(x: x, y: y) } }
    func cameraZoom(_ s: Double) { Task { await ptz.zoom(s) } }
    func cameraRelease() { Task { await ptz.release() } }
    func cameraNudge(dx: Double, dy: Double, big: Bool) { Task { await ptz.nudge(dx: dx, dy: dy, big: big) } }
    func recallPreset(_ id: String) { Task { await ptz.recall(presetID: id) } }
    func returnToPreset() { Task { await ptz.returnToPreset() } }
    func autoFocus() { Task { await ptz.autoFocus() } }
    func setCameraFocus(_ position: Double) { Task { await ptz.setFocus(position) } }

    /// Save the camera's position as a preset, with a reference still for the
    /// ghost overlay (plan §4.7 setup mode).
    func storePreset(_ id: String) {
        Task { await ptz.store(presetID: id) }
        saveReferenceStill(for: id)
    }

    func updateActivePresetFromCurrent() {
        Task {
            await ptz.updateActivePresetFromCurrent()
            if let id = await ptz.status.activePreset { saveReferenceStill(for: id) }
        }
    }

    static func referenceStillURL(for presetID: String) -> URL {
        LanternSettings.defaultFolder.appending(path: "Reference/\(presetID).png")
    }

    private func saveReferenceStill(for presetID: String) {
        guard let pb = engine?.cameraPreview.latestForSnapshot() ?? nil, let image = PixelBuffers.image(from: pb) else { return }
        let url = Self.referenceStillURL(for: presetID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        ImageFile.writePNG(image, to: url)
    }

    private func startGamepad() {
        gamepad.enabled = settings.camera.gameControllerEnabled
        let presetIDs = settings.camera.presets.map(\.id)
        gamepad.start(.init(
            move: { [weak self] x, y in self?.cameraJoystick(x: x, y: y) },
            zoom: { [weak self] z in self?.cameraZoom(z) },
            release: { [weak self] in self?.cameraRelease() },
            preset: { [weak self] i in if i < presetIDs.count { self?.recallPreset(presetIDs[i]) } },
            returnToPreset: { [weak self] in self?.returnToPreset() }))
    }

    // MARK: Playlist

    func playlistPlayPause() {
        if playlist.isPlaying { playlist.pause() } else { playlist.play() }
    }

    func playlistSkip() { playlist.skip() }

    /// Fade the music out on the stream and in the foyer.
    func playlistFadeOut() {
        engine?.mixer.playlistFadeSeconds.store(Float(settings.audio.preServiceFadeSeconds))
        engine?.mixer.playlistTarget.store(0)
        foyer.fade(to: 0, over: settings.audio.preServiceFadeSeconds)
        Task {
            try? await Task.sleep(for: .seconds(settings.audio.preServiceFadeSeconds + 0.2))
            playlist.pause()
        }
    }

    func foyerFadeIn() { foyer.fade(to: 1, over: 1) }

    // MARK: MIDI

    private func handleMIDI(_ e: MIDIEvent) {
        midiLog.insert(e, at: 0)
        if midiLog.count > 50 { midiLog.removeLast() }
        if midiLearning {
            learnedTrigger = e.trigger
            midiLearning = false
            return
        }
        guard let action = MIDIParser.action(for: e, in: settings.midi.mappings) else { return }
        perform(action)
    }

    func perform(_ action: LanternAction) {
        switch action {
        case .scene(let id): take(id)
        case .transition(let t): transition = t
        case .ptzPreset(let p): recallPreset(p)
        case .playlist(let c):
            switch c {
            case .start: playlist.play()
            case .stop: playlist.pause()
            case .fade: playlistFadeOut()
            case .skip: playlist.skip()
            }
        }
    }

    func clearLearned() { learnedTrigger = nil }

    // MARK: Polling

    private func pollMeters() {
        deskMeter = (desk.meter.peakDB, desk.meter.rmsDB)
        playlistMeter = (playlist.meter.peakDB, playlist.meter.rmsDB)
        if let m = engine?.mixer.mixMeter { mixMeter = (m.peakDB, m.rmsDB) }
    }

    private func pollStats(second: Int) {
        if let stream {
            streamStats = stream.stats
            if second % 5 == 0 { bitrateSamples.append(.init(at: .now, kbps: streamStats.sentKbps)) }
        }
        nowPlaying = playlist.currentState.nowPlaying
        playlistPlaying = playlist.isPlaying
        gameControllerName = gamepad.controllerName
        updateCPU()
        if let warning = memory.sample(second: second) {
            post(Banner(id: "memory", kind: .warning, message: warning))
        }
        if isLive { livePeakMemoryMB = max(livePeakMemoryMB, memory.peakMB) }
        if isLive, second % 3 == 0 { writeJournal() }
        if second % 60 == 0, !isLive { Task { await refreshService() } }
        if isLive, second % 30 == 5 { Task { await pollYouTubeHealth() } }
        updateTimeAwareBanners()
    }

    /// Ask YouTube whether it's actually receiving us. Catches the cases our
    /// own connection can't see (wrong key, YouTube-side ingest trouble).
    private func pollYouTubeHealth() async {
        guard isLive, !isPractice, youtubeSignedIn, !streamKeyOnly, let id = UserDefaults.standard.string(forKey: "youtube.streamID") else { return }
        guard let h = try? await youtube.streamHealth(streamID: id) else { return }
        youtubeHealth = h
        if h.isReceiving {
            youtubeNoDataSince = nil
            dismiss("youtube-health")
            await supervisor.report(.youtube, h.health == "bad" ? .degraded(h.issue ?? h.summary) : .running, detail: h.summary)
        } else if streamStats.connected {
            let since = youtubeNoDataSince ?? .now
            youtubeNoDataSince = since
            if Date.now.timeIntervalSince(since) > 50 {
                post(Banner(id: "youtube-health", kind: .warning,
                            message: "Lantern is sending, but YouTube says it isn't receiving anything. Check the stream key in Settings › Stream, or open YouTube Studio."))
                await supervisor.report(.youtube, .degraded("YouTube isn't receiving the stream"), detail: h.issue)
            }
        }
    }

    /// Prompts that depend on the clock and on what's happening (plan §6:
    /// the app should tell volunteers what to do next).
    private func updateTimeAwareBanners() {
        let now = Date.now
        let start = service.startsAt
        let minutesToStart = start.timeIntervalSince(now) / 60

        // Go live in good time.
        if !isLive, !isGoingLive, minutesToStart <= 10, minutesToStart > -90 {
            shouldGoLiveSoon = true
            if minutesToStart > 0 {
                post(Banner(id: "golive-reminder", kind: .info,
                            message: "The service starts at \(start.formatted(date: .omitted, time: .shortened)). Time to press Go Live (it shows the countdown until then)."))
            } else {
                post(Banner(id: "golive-reminder", kind: .warning,
                            message: "The service started \(Int(-minutesToStart)) min ago and Lantern isn't live. Press Go Live if you mean to stream today."))
            }
        } else {
            shouldGoLiveSoon = false
            dismiss("golive-reminder")
        }

        // Desk silence while the stream is carrying the desk.
        let inDeskScene = scenes[currentScene]?.audio == .desk
        if isLive, inDeskScene, health[.deskAudio]?.state == .running, deskMeter.peak < -55 {
            let since = deskSilentSince ?? now
            deskSilentSince = since
            if now.timeIntervalSince(since) > 20 {
                post(Banner(id: "desk-silent", kind: .warning,
                            message: "The stream isn't hearing anything from the desk. Check the X32's USB send (and that nothing is muted)."))
            }
        } else {
            deskSilentSince = nil
            dismiss("desk-silent")
        }

        // Back on Pre-service after the service: remind them to end.
        if isLive, inDeskScene { wasInDeskScene = true }
        if isLive, wasInDeskScene, currentScene == .preService {
            let since = backToPreServiceAt ?? now
            backToPreServiceAt = since
            if now.timeIntervalSince(since) > 8 * 60 {
                post(Banner(id: "end-reminder", kind: .info,
                            message: "Service finished? When you're ready, hold End Stream to finish the broadcast and the recording."))
            }
        } else {
            backToPreServiceAt = nil
            dismiss("end-reminder")
        }
    }

    private func updateCPU() {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        let now = Date.now
        if let last = lastCPU {
            let wall = now.timeIntervalSince(last.wall)
            if wall > 0 { cpuPercent = (user - last.user) / wall / Double(ProcessInfo.processInfo.activeProcessorCount) * 100 }
        }
        lastCPU = (user, now)
    }

    /// When the camera stopped sending, after it had been working.
    private var cameraDownSince: Date?
    private var cameraHasRun = false

    /// Plan §7.3: when the camera comes back after a real outage (it may
    /// have rebooted and gone home), send it to the current scene's preset.
    /// Short blips, like a camera-helper restart, leave it alone so a hand
    /// adjustment isn't undone.
    private func cameraHealthChanged(_ state: ComponentState?) {
        if case .running = state {
            defer { cameraDownSince = nil }
            cameraHasRun = true
            guard let since = cameraDownSince, Date().timeIntervalSince(since) >= 5,
                  let preset = scenes[currentScene]?.cameraPreset else { return }
            Log.event("Camera", "Camera back after \(Int(Date().timeIntervalSince(since))) s; recalling preset \(preset)")
            Task { await ptz.recall(presetID: preset) }
        } else if cameraHasRun, cameraDownSince == nil {
            cameraDownSince = .now
        }
    }

    private func healthChanged(_ snap: HealthSnapshot) {
        health = snap
        cameraHealthChanged(snap[.camera]?.state)
        // Big red banner for desk audio while live (plan §7.3).
        if isLive, let d = snap[.deskAudio], case .failed = d.state {
            post(Banner(id: "desk", kind: .critical, message: "No desk audio. The stream is carrying silence until the X32 USB comes back."))
            if settings.advanced.alertSound { NSSound.beep() }
        } else if isLive, let d = snap[.deskAudio], case .restarting = d.state {
            post(Banner(id: "desk", kind: .critical, message: "No desk audio. The stream is carrying silence until the X32 USB comes back."))
        } else {
            dismiss("desk")
        }
        if let s = snap[.stream], case .degraded(let why) = s.state {
            post(Banner(id: "stream", kind: .warning, message: why))
        } else {
            dismiss("stream")
        }
        if let c = snap[.camera], case .failed = c.state, isLive, scenes[currentScene]?.usesCamera == true {
            post(Banner(id: "camera", kind: .warning, message: "Camera lost: viewers see the “We’ll be right back” slate. Switch to Proclaim full, or wait while Lantern reconnects."))
        } else {
            dismiss("camera")
        }
        if let r = snap[.recording], case .failed(let why) = r.state {
            post(Banner(id: "recording", kind: .warning, message: why))
        }
    }

    private func thermalChanged() {
        thermal = ProcessInfo.processInfo.thermalState
        switch thermal {
        case .serious:
            engine?.previewDivider.store(2, ordering: .relaxed)
            post(Banner(id: "thermal", kind: .warning, message: "The Mac is hot: previews slowed down to protect the stream."))
        case .critical:
            engine?.previewDivider.store(4, ordering: .relaxed)
            post(Banner(id: "thermal", kind: .critical, message: "The Mac is very hot: previews slowed right down. Check its vents."))
        default:
            engine?.previewDivider.store(1, ordering: .relaxed)
            dismiss("thermal")
        }
    }

    // MARK: Banners

    func post(_ b: Banner) {
        if let i = banners.firstIndex(where: { $0.id == b.id }) { banners[i] = b } else { banners.append(b) }
    }

    func dismiss(_ id: String) { banners.removeAll { $0.id == id } }

    // MARK: System

    /// Prevent sleep and App Nap while running (plan §7.5).
    private func preventSleep() {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "Lantern is running the live stream")
    }

    private func registerWatchdog() {
        let service = SMAppService.agent(plistName: "nz.co.cityonahill.Lantern.watchdog.plist")
        if service.status != .enabled {
            do { try service.register() } catch {
                Log.event("App", "Couldn't register the relaunch watchdog: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Fault injection (plan §7.7; dev builds or when turned on)

    enum Fault: String, CaseIterable, Identifiable {
        case killCamera = "Kill camera receiver"
        case crashCameraHelper = "Crash the camera helper process"
        case stopScreenCapture = "Stop screen capture"
        case removeDeskAudio = "Remove desk audio device"
        case dropStream = "Drop the stream connection"
        case corruptConfig = "Corrupt settings.json"
        case encoderError = "Force an encoder error"
        case crash = "Crash the app"
        var id: String { rawValue }
    }

    private func notLive() {
        post(Banner(id: "fault", kind: .info, message: "That fault needs a live stream: go live (or stream to a test server) first."))
    }

    func inject(_ fault: Fault) {
        Log.event("Fault", "Injecting: \(fault.rawValue)")
        Task {
            switch fault {
            case .killCamera:
                await camera.stop()
                await supervisor.report(.camera, .failed("Injected fault"), detail: nil)
            case .crashCameraHelper:
                if let remote = camera as? NDIRemoteSource {
                    remote.crashHelperForTesting()
                } else {
                    post(Banner(id: "fault", kind: .info, message: "The camera runs inside Lantern (Settings › Advanced), so there's no helper to crash."))
                }
            case .stopScreenCapture:
                await slides.stop()
                await supervisor.report(.slides, .failed("Injected fault"), detail: nil)
            case .removeDeskAudio:
                await desk.stop()
                await supervisor.report(.deskAudio, .failed("Injected fault: no desk audio"), detail: nil)
            case .dropStream:
                if let stream { await stream.injectDisconnect() } else { notLive() }
            case .encoderError:
                if let stream { stream.injectEncoderFault() } else { notLive() }
            case .corruptConfig:
                try? Data("{ corrupt".utf8).write(to: LanternSettings.defaultURL)
                let r = LanternSettings.load()
                post(Banner(id: "settings", kind: .warning, message: "Settings reloaded from \(r.origin): \(r.problems.joined(separator: "; "))"))
                try? settings.save()
            case .crash:
                raise(SIGABRT)
            }
        }
    }
}

enum LayoutError: Error, LocalizedError {
    case noBackup
    case invalid(String)
    var errorDescription: String? {
        switch self {
        case .noBackup: "There's no previous layout to restore."
        case .invalid(let s): s
        }
    }
}

extension TripleBuffer where Value == CVPixelBuffer {
    /// The latest value for a one-off snapshot from the main thread. Only used
    /// where the main thread is the buffer's consumer.
    func latestForSnapshot() -> CVPixelBuffer? { latest().value }
}

#if DEBUG
// Demo states for `--snapshot` (Snapshots.swift). In this file because they
// set private state.
extension AppModel {
    func demoState(_ change: (AppModel) -> Void) { change(self) }
    var currentSceneForDemo: SceneID {
        get { currentScene }
        set { currentScene = newValue }
    }
}

extension AppModel {
    enum Demo { case idle, live, problems }

    func loadDemo(_ demo: Demo) {
        var s = ServiceInfo.placeholder()
        s.title = "The Light Has Come"
        s.series = "Advent 2026"
        s.passage = "John 1:1–14"
        s.preacher = .init(name: "Sam Preacher", role: "Pastor")
        s.startsAt = Date.now.addingTimeInterval(demo == .idle ? 7 * 60 : -25 * 60)
        setService(s, origin: .lampstand)
        func h(_ id: ComponentID, _ name: String, _ state: ComponentState, _ detail: String? = nil) -> ComponentHealth {
            ComponentHealth(id: id, name: name, state: state, since: .now.addingTimeInterval(-600), detail: detail)
        }
        var comps = [
            h(.camera, "Camera", .running, "1080p25"), h(.slides, "Slides", .running, "Display 2"),
            h(.deskAudio, "Desk audio", .running, "X32"), h(.foyerAudio, "Foyer", .running),
            h(.playlist, "Playlist", .running), h(.midi, "MIDI", .running), h(.ptz, "Camera control", .running, "NDI"),
            h(.lampstand, "Lampstand", .running), h(.youtube, "YouTube", .running, "Signed in"),
        ]
        demoState { m in
            m.banners = []
            m.isLive = false
            m.liveSince = nil
            m.deskMeter = (-14, -22)
            m.playlistMeter = (-12, -18)
            m.mixMeter = (-10, -17)
            m.nowPlaying = "Be Thou My Vision — Audrey Assad"
            m.playlistPlaying = true
            m.currentSceneForDemo = .preService
            m.preflight = [
                PreflightItem(id: "camera", title: "Camera found and receiving", status: .pass, detail: "1080p25", hard: false),
                PreflightItem(id: "slides", title: "Display 2 capturing, permission granted", status: .pass, detail: "", hard: false),
                PreflightItem(id: "desk", title: "X32 input present and showing signal", status: .pass, detail: "Signal OK", hard: false),
                PreflightItem(id: "foyer", title: "Foyer output device present", status: .pass, detail: "", hard: false),
                PreflightItem(id: "youtube", title: "YouTube authorised and broadcast created", status: .warn,
                              detail: "Not created yet: it will be created at Go Live", hard: false),
                PreflightItem(id: "key", title: "Stream key available", status: .pass, detail: "OK", hard: true),
                PreflightItem(id: "disk", title: "Recording disk has more than 20 GB free", status: .pass, detail: "412 GB free", hard: false),
                PreflightItem(id: "upload", title: "Upload at least 2× the stream bitrate", status: .pass, detail: "38.2 Mbps up (need 12.3)", hard: false),
            ]
            switch demo {
            case .idle:
                m.shouldGoLiveSoon = true
                m.post(Banner(id: "golive-reminder", kind: .info, message: "The service starts at 10:00 am. Time to press Go Live (it shows the countdown until then)."))
            case .live:
                m.isLive = true
                m.liveSince = .now.addingTimeInterval(-1520)
                m.shouldGoLiveSoon = false
                m.currentSceneForDemo = .sermonSlide
                m.playlistPlaying = false
                m.streamStats.connected = true
                m.streamStats.sentKbps = 6134
                m.streamStats.levelerGainDB = 6
                m.streamStats.loudnessLUFS = -14.3
                m.youtubeHealth = YouTubeStreamHealth(streamStatus: "active", health: "good", issue: nil)
                m.ptzStatus.adjusted = true
                m.ptzStatus.activePreset = "sermon"
                m.ptzStatus.onAir = true
                m.ptzStatus.connected = true
                m.ptzStatus.method = "NDI"
                m.recordingFile = "2026-12-20 The Light Has Come.mp4"
            case .problems:
                m.isLive = true
                m.liveSince = .now.addingTimeInterval(-900)
                m.currentSceneForDemo = .band
                comps[0] = h(.camera, "Camera", .restarting(attempt: 3, after: .seconds(4)), "Connection lost")
                comps[2] = h(.deskAudio, "Desk audio", .failed("The X32 USB device disappeared"))
                m.streamStats.connected = false
                m.post(Banner(id: "desk", kind: .critical, message: "No desk audio. The stream is carrying silence until the X32 USB comes back."))
                m.post(Banner(id: "camera", kind: .warning, message: "Camera lost: viewers see the “We’ll be right back” slate. Switch to Proclaim full, or wait while Lantern reconnects."))
            }
            m.health = HealthSnapshot(components: comps + [h(.stream, "Stream (YouTube)", m.isLive ? (demo == .problems ? .degraded("Reconnecting") : .running) : .idle, m.isLive ? "Live" : nil),
                                                          h(.recording, "Recording", m.isLive ? .running : .idle)])
        }
    }
}
#endif

// MARK: Appearance and stills for the main window

extension AppModel {
    /// The main window's appearance: dark unless turned off in Settings.
    var mainWindowScheme: ColorScheme? {
        #if DEBUG
        if let snapshotScheme { return snapshotScheme }
        #endif
        return settings.advanced.darkMainWindow ? .dark : nil
    }

    /// The reference still saved with a camera preset, if any.
    func presetStill(_ presetID: String) -> NSImage? {
        #if DEBUG
        if hasDemoStills {
            switch presetID {
            case "band": return demoStill(for: .band)
            case "sermon": return demoStill(for: .sermon)
            default: return nil
            }
        }
        #endif
        return NSImage(contentsOf: Self.referenceStillURL(for: presetID))
    }

    /// Debug snapshots show the golden-test renders in place of live video.
    func demoStill(for scene: SceneID) -> NSImage? {
        #if DEBUG
        return demoStills[scene]
        #else
        return nil
        #endif
    }

    var hasDemoStills: Bool {
        #if DEBUG
        return !demoStills.isEmpty
        #else
        return false
        #endif
    }
}
