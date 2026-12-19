@preconcurrency import AVFoundation
import Foundation
import LanternCore
import Synchronization

/// Plays the pre-service music to the foyer through a chosen output device and
/// channel pair (the 3.5 mm jack or X32 USB), on its own engine and clock.
/// Losing this device never affects the stream (plan §7.3).
public final class FoyerOutput: SupervisedComponent, @unchecked Sendable {
    public let id: ComponentID = .foyerAudio
    public let displayName = "Foyer output"

    private let playlist: PlaylistPlayer
    private let config: Mutex<Config>
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var deviceListener: DeviceListenerToken?
    /// Linear gain the foyer fades towards.
    public let targetGain = AtomicFloat(1)
    /// Seconds for a gain change to complete.
    public let fadeSeconds = AtomicFloat(3)
    public let meter = MeterValue()

    public struct Config: Sendable, Equatable {
        public var deviceUID: String
        public var channelPair: Int
        public init(deviceUID: String, channelPair: Int) {
            self.deviceUID = deviceUID
            self.channelPair = channelPair
        }
    }

    public init(playlist: PlaylistPlayer, config: Config) {
        self.playlist = playlist
        self.config = Mutex(config)
    }

    public func update(config new: Config) { config.withLock { $0 = new } }

    public func start(reporter: HealthReporter) async throws {
        let cfg = config.withLock { $0 }
        guard !cfg.deviceUID.isEmpty else { throw AudioDeviceError.notChosen("foyer output") }
        guard let device = AudioDevices.device(uid: cfg.deviceUID), device.outputChannels > 0 else {
            throw AudioDeviceError.notFound("The foyer output")
        }
        let engine = AVAudioEngine()
        try engine.outputNode.withAudioUnit { (unit) throws(AudioDeviceError) in
            guard let unit else { throw .osStatus("Opening the foyer output", -1) }
            try unit.setDevice(device.id)
            try? unit.setOutputChannelMap(pair: cfg.channelPair, deviceChannels: device.outputChannels)
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: PlaylistPlayer.sampleRate, channels: 2) else {
            throw AudioDeviceError.osStatus("Making the foyer format", -1)
        }
        let ring = playlist.foyerRing
        let target = targetGain, fade = fadeSeconds, meter = self.meter
        let gainState = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        gainState.initialize(to: target.load())
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 8192 * 2)
        let holder = UnsafeSendable((gainState, scratch))

        let source = AVAudioSourceNode(format: format) { _, _, frameCount, abl -> OSStatus in
            // Realtime thread: read interleaved from the ring, de-interleave.
            let (gain, buf) = holder.value
            let list = UnsafeMutableAudioBufferListPointer(abl)
            let n = min(Int(frameCount), 8192)
            let got = ring.read(into: buf, frames: n)
            if got < n { (buf + got * 2).update(repeating: 0, count: (n - got) * 2) }
            let step = 1 / max(fade.load() * 48000, 1)
            let goal = target.load()
            var g = gain.pointee
            var peak: Float = 0
            guard list.count >= 2, let l = list[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            for i in 0..<n {
                if g < goal { g = min(goal, g + step) } else if g > goal { g = max(goal, g - step) }
                l[i] = buf[i * 2] * g
                r[i] = buf[i * 2 + 1] * g
                peak = max(peak, abs(l[i]), abs(r[i]))
            }
            gain.pointee = g
            meter.update(peak: peak, rms: peak * 0.7)
            return noErr
        }
        engine.attach(source)
        try engine.connectNode(source, to: engine.mainMixerNode, format: format)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            reporter.failed("Foyer output configuration changed")
        }
        let uid = cfg.deviceUID
        deviceListener = AudioDevices.addDeviceListener {
            if AudioDevices.device(uid: uid) == nil { reporter.failed("Foyer output device has gone") }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            gainState.deallocate()
            scratch.deallocate()
            throw AudioDeviceError.osStatus("Starting the foyer output", OSStatus((error as NSError).code))
        }
        self.engine = engine
        playlist.foyerActive.store(true, ordering: .relaxed)
        reporter.running(detail: "\(device.name) \(cfg.channelPair * 2 + 1)–\(cfg.channelPair * 2 + 2)")
        // The two small buffers live as long as the process; one pair per
        // (re)start is a few KB and avoids freeing under a running render block.
    }

    public func stop() async {
        playlist.foyerActive.store(false, ordering: .relaxed)
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let deviceListener { AudioDevices.removeListener(deviceListener) }
        deviceListener = nil
        engine?.stop()
        engine = nil
    }

    /// Fade the foyer music to `gain` (0…1) over `seconds`.
    public func fade(to gain: Float, over seconds: Double) {
        fadeSeconds.store(Float(max(0.01, seconds)))
        targetGain.store(gain)
    }
}
