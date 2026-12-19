@preconcurrency import AVFoundation
import Foundation
import LanternCore
import Synchronization

/// The X32 USB input (plan §4.5). Its own AVAudioEngine bound to the input
/// device; a sink node copies the chosen channel pair into a ring buffer that
/// the stream mixer reads at the program clock's rate.
///
/// If the device disappears, the stream keeps going with silence (the mixer
/// simply finds the ring empty) and this reports failed, so the supervisor
/// retries until the device returns. Engine configuration changes rebuild the
/// graph the same way.
public final class DeskInput: SupervisedComponent, @unchecked Sendable {
    public let id: ComponentID = .deskAudio
    public let displayName = "Desk audio (X32)"

    public let ring = AudioRingBuffer(capacityFrames: 48000 * 2, channels: 2)
    public let meter = MeterValue()
    private let config: Mutex<Config>
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var deviceListener: DeviceListenerToken?
    /// The device's actual rate, for the resampler's nominal ratio.
    public let deviceRate = AtomicFloat(48000)
    private let lastSignalNanos = Synchronization.Atomic<UInt64>(0)

    public struct Config: Sendable, Equatable {
        public var deviceUID: String
        public var channelPair: Int
        public init(deviceUID: String, channelPair: Int) {
            self.deviceUID = deviceUID
            self.channelPair = channelPair
        }
    }

    public init(config: Config) {
        self.config = Mutex(config)
    }

    public func update(config new: Config) { config.withLock { $0 = new } }

    /// True if the input has carried anything above −60 dBFS in the last 10 s
    /// (preflight "showing signal").
    public var hasRecentSignal: Bool {
        let last = lastSignalNanos.load(ordering: .relaxed)
        return last > 0 && DispatchTime.now().uptimeNanoseconds &- last < 10_000_000_000
    }

    public func start(reporter: HealthReporter) async throws {
        let cfg = config.withLock { $0 }
        guard !cfg.deviceUID.isEmpty else { throw AudioDeviceError.notChosen("desk input") }
        guard let device = AudioDevices.device(uid: cfg.deviceUID), device.inputChannels > 0 else {
            throw AudioDeviceError.notFound("The desk input")
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        try input.withAudioUnit { (unit) throws(AudioDeviceError) in
            guard let unit else { throw .osStatus("Opening the input", -1) }
            try unit.setDevice(device.id)
        }

        let format = input.outputFormat(forBus: 0)
        let channels = Int(format.channelCount)
        guard channels >= 1, format.sampleRate > 0 else { throw AudioDeviceError.notFound("The desk input") }
        let left = min(cfg.channelPair * 2, channels - 1)
        let right = min(cfg.channelPair * 2 + 1, channels - 1)
        deviceRate.store(Float(format.sampleRate))

        let ring = self.ring, meter = self.meter
        let lastSignal = UnsafeSendable(self)
        let sink = AVAudioSinkNode { _, frameCount, abl -> OSStatus in
            // Realtime thread: no allocation, no locks.
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
            let n = Int(frameCount)
            guard list.count > 0 else { return noErr }
            // Non-interleaved float32: one buffer per channel.
            let lBuf = list[min(left, list.count - 1)]
            let rBuf = list[min(right, list.count - 1)]
            guard let lp = lBuf.mData?.assumingMemoryBound(to: Float.self),
                  let rp = rBuf.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            var peak: Float = 0, sum: Float = 0
            for i in 0..<n {
                let a = max(abs(lp[i]), abs(rp[i]))
                peak = max(peak, a)
                sum += (lp[i] * lp[i] + rp[i] * rp[i]) * 0.5
            }
            meter.update(peak: peak, rms: n > 0 ? (sum / Float(n)).squareRoot() : 0)
            if peak > 0.001 { lastSignal.value.lastSignalNanos.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed) }
            ring.writeStereo(left: lp, right: rp, frames: n)
            return noErr
        }
        engine.attach(sink)
        try engine.connectNode(input, to: sink, format: format)

        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            reporter.failed("Desk audio configuration changed")
        }
        // Device unplugged: AVAudioEngine may just go quiet, so watch the
        // device list too.
        let uid = cfg.deviceUID
        deviceListener = AudioDevices.addDeviceListener {
            if AudioDevices.device(uid: uid) == nil { reporter.failed("No desk audio: the X32 USB device has gone") }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw AudioDeviceError.osStatus("Starting the desk input", OSStatus((error as NSError).code))
        }
        self.engine = engine
        reporter.running(detail: "\(device.name) \(left + 1)–\(right + 1) @ \(Int(format.sampleRate / 1000)) kHz")
    }

    public func stop() async {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let deviceListener { AudioDevices.removeListener(deviceListener) }
        deviceListener = nil
        engine?.stop()
        engine = nil
        meter.update(peak: 0, rms: 0)
    }
}

