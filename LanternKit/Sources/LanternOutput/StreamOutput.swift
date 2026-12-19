@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import HaishinKit
import LanternAudio
import LanternCore
import RTMPHaishinKit
import Synchronization
import VideoToolbox

/// RTMPS to YouTube via HaishinKit (plan §4.6).
///
/// Video: H.264 High, 1080p at the program frame rate, CBR ~6 Mbps, keyframe
/// every 2 s, encoded here (`StreamVideoEncoder`). Audio: AAC-LC 160 kbps
/// 48 kHz, encoded by HaishinKit.
///
/// **Delay and loudness.** Everything waits `delaySeconds` (5 s by
/// default) before it's sent, both uncompressed: video copied out of the
/// compositor's pool as NV12 (about 3 MB a 1080p frame), audio as PCM. Video
/// is encoded as it leaves (`StreamVideoEncoder`), so bitrate changes apply
/// at once to what's being sent. The audio is measured as it goes in and levelled as it comes out
/// (`LoudnessLeveler`), so the leveller hears what's coming. The release
/// clock is the program feed's own timeline: whatever is `delaySeconds`
/// older than the newest thing in. Ending the stream plays out what's still
/// waiting (`finish()`), so viewers get the end of the service.
///
/// Once started it keeps itself connected: on a drop it reconnects with
/// exponential backoff capped at 10 s, and after three failures alternates
/// to the backup ingest (plan §7.3). Each new connection starts with a forced
/// keyframe, with the audio from that same moment. Compositing and recording
/// carry on meanwhile; what comes out of the delay while disconnected is
/// dropped.
public final class StreamOutput: SupervisedComponent, ProgramSink, @unchecked Sendable {
    public let id: ComponentID = .stream
    public let displayName = "Stream (YouTube)"

    public struct Config: Sendable, Equatable {
        public var primaryURL: String
        public var backupURL: String
        public var streamKey: String
        public var fps: Int
        public var videoBitrateKbps: Int
        public var minimumBitrateKbps: Int
        public var audioBitrateKbps: Int
        /// How far behind the program the stream runs, in seconds.
        public var delaySeconds: Double
        /// Loudness levelling, or nil for none.
        public var leveler: LoudnessLeveler.Config?
        public init(primaryURL: String, backupURL: String, streamKey: String, fps: Int, videoBitrateKbps: Int,
                    minimumBitrateKbps: Int, audioBitrateKbps: Int, delaySeconds: Double = 0,
                    leveler: LoudnessLeveler.Config? = nil) {
            self.primaryURL = primaryURL
            self.backupURL = backupURL
            self.streamKey = streamKey
            self.fps = fps
            self.videoBitrateKbps = videoBitrateKbps
            self.minimumBitrateKbps = minimumBitrateKbps
            self.audioBitrateKbps = audioBitrateKbps
            self.delaySeconds = delaySeconds
            self.leveler = leveler
        }
    }

    public struct Stats: Sendable, Equatable {
        public var connected = false
        public var usingBackup = false
        public var reconnects = 0
        public var currentBitrateKbps = 0
        public var targetBitrateKbps = 0
        public var sentKbps = 0
        public var queuedBytes = 0
        public var droppedFrames = 0
        public var framesSent = 0
        /// Times the video encoder was restarted because it stopped producing.
        public var encoderRestarts = 0
        /// Seconds of program waiting in the delay.
        public var delayedSeconds = 0.0
        /// The leveller's gain now, and the stream's loudness around now
        /// after it (nil when not levelling, or in silence).
        public var levelerGainDB: Double?
        public var loudnessLUFS: Double?
        /// Deepest limiting in the last second, dB (0 = none).
        public var limiterDB = 0.0
        /// Integrated loudness of everything sent so far.
        public var integratedLUFS: Double?
        public init() {}
    }

    private let config: Mutex<Config>
    private let statsBox = Mutex(Stats())
    /// Connected and published: what leaves the delay goes to YouTube.
    private let sending = Atomic<Bool>(false)
    private let wanted = Atomic<Bool>(false)
    /// No more program coming in (`finish()` is playing out the delay).
    private let inputClosed = Atomic<Bool>(false)
    /// One RTMP connection + stream. Every (re)connect makes a fresh one:
    /// HaishinKit 2.3.3 doesn't reset its chunk-header compression state when
    /// a connection object reconnects, which garbles the new session (found
    /// with spike-soak against a local server).
    private struct Session: Sendable {
        let connection: RTMPConnection
        let stream: RTMPStream
    }
    private let session = Mutex<Session?>(nil)

    /// A/V sync over RTMP. HaishinKit starts each track's timestamps at that
    /// track's first packet, so each connection starts both tracks at the
    /// same program moment: the first frame out of the delay (encoded as a
    /// keyframe), and the audio from that same sample. `codecWarmUp` gives HaishinKit's AAC
    /// encoder time to start first (it drops input until it's running).
    /// `sessionAudioTrim` then compensates the fixed audio lag (AAC priming,
    /// which FLV can't signal), measured with spike-soak + check-sync.py.
    /// `LANTERN_RTMP_AUDIO_TRIM` (frames) overrides it for re-tuning.
    static let codecWarmUp: Duration = .milliseconds(500)
    static let sessionAudioTrim: Int = {
        if let s = ProcessInfo.processInfo.environment["LANTERN_RTMP_AUDIO_TRIM"], let n = Int(s), n >= 0 { return n }
        return 74 * 48
    }()
    private var supervisorTask: Task<Void, Never>?
    private var encoderWatchdog: Task<Void, Never>?
    /// Read from the program feed queue, the delay queue and the
    /// watchdog, so kept behind a lock.
    private let encoderBox = Mutex<StreamVideoEncoder?>(nil)
    private var encoder: StreamVideoEncoder? { encoderBox.withLock { $0 } }

    // The delay. Delay queue only:
    private let delayQueue = DispatchQueue(label: "Lantern.StreamDelay", qos: .userInteractive)
    private struct RawFrame {
        let buffer: CVPixelBuffer
        let pts: CMTime
        let duration: CMTime
        var seconds: Double { pts.seconds }
    }
    private var waitingVideo: [RawFrame] = []
    /// The delay's own frames (the compositor's pool is small), and the
    /// BGRA → NV12 copy into them.
    private var framePool: PixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private var poolWarned = false
    private var waitingAudio: [(buffer: AVAudioPCMBuffer, sample: Int64)] = []
    /// Program time (seconds) of the newest thing in; the release clock.
    private var newestIn = -Double.infinity
    private var leveler: LoudnessLeveler?
    /// Where the current connection started: its first frame's time, as a
    /// sample (for audio) and as a timestamp (for encoded video).
    private var connectionStart: Int64?
    private var connectionStartPTS: CMTime?
    /// Encoded video waits for the connection's keyframe.
    private var awaitingKeyframe = true
    private var audioTrimRemaining = 0
    private var lastLevelerReport = Date.distantPast

    /// Fault injection (plan §7.7): drop the connection as a network outage
    /// would. The reconnect loop takes it from there.
    public func injectDisconnect() async {
        Log.event("Stream", "Injected disconnect")
        if let connection = session.withLock({ $0?.connection }) {
            _ = try? await withTimeout(.seconds(3)) { try await connection.close() }
        }
    }

    /// Fault injection (plan §7.7): simulate VideoToolbox losing its session.
    public func injectEncoderFault() {
        Log.event("Stream", "Injected encoder fault")
        encoder?.blackholed.store(true, ordering: .relaxed)
    }
    private var feederTask: Task<Void, Never>?
    private let feedBox = Mutex<AsyncStream<Item>.Continuation?>(nil)
    private var feed: AsyncStream<Item>.Continuation? { feedBox.withLock { $0 } }
    private var reporter: HealthReporter = .none
    private let log = Log.logger("Stream")

    enum Item: @unchecked Sendable {
        case video(CMSampleBuffer)
        case audio(AVAudioPCMBuffer, AVAudioTime)
    }

    public init(config: Config) {
        self.config = Mutex(config)
    }

    public func update(config new: Config) { config.withLock { $0 = new } }
    public var stats: Stats { statsBox.withLock { $0 } }

    // MARK: SupervisedComponent

    public func start(reporter: HealthReporter) async throws {
        self.reporter = reporter
        let cfg = config.withLock { $0 }
        guard !cfg.streamKey.isEmpty else { throw StreamError.noStreamKey }
        guard FieldValidation.isValidRTMPURL(cfg.primaryURL) else { throw StreamError.badURL(cfg.primaryURL) }

        statsBox.withLock {
            $0 = Stats()
            $0.currentBitrateKbps = cfg.videoBitrateKbps
            $0.targetBitrateKbps = cfg.videoBitrateKbps
        }
        inputClosed.store(false, ordering: .relaxed)
        delayQueue.sync {
            waitingVideo = []
            waitingAudio = []
            newestIn = -.infinity
            connectionStart = nil
            leveler = cfg.leveler.map { LoudnessLeveler(config: $0, delay: max(cfg.delaySeconds, 1)) }
        }
        if let lev = cfg.leveler, cfg.delaySeconds < LoudnessLeveler.preferredLookahead {
            log.info("Delay \(cfg.delaySeconds) s is under the leveller's preferred \(LoudnessLeveler.preferredLookahead) s look-ahead (target \(lev.targetLUFS))")
        }
        let newEncoder = StreamVideoEncoder(fps: cfg.fps, bitrateKbps: cfg.videoBitrateKbps) { [weak self] sb in
            let encoded = UnsafeSendable(sb)
            self?.delayQueue.async { self?.sendEncoded(encoded.value) }
        }
        encoderBox.withLock { $0 = newEncoder }

        // One consumer appends in order; if it falls behind, the oldest
        // items are dropped rather than queued (plan §7.3 memory growth).
        let (items, cont) = AsyncStream<Item>.makeStream(bufferingPolicy: .bufferingNewest(Int(cfg.fps) * 4))
        feedBox.withLock { $0 = cont }
        feederTask = Task.detached(priority: .high) { [weak self] in
            for await item in items {
                guard let self, self.sending.load(ordering: .relaxed), let stream = self.session.withLock({ $0?.stream }) else { continue }
                switch item {
                case .video(let sb): await stream.append(sb)
                case .audio(let buf, let when): await stream.append(buf, when: when)
                }
            }
        }

        wanted.store(true, ordering: .relaxed)
        // The first connection is tried here so Go Live shows the result
        // straight away. If it fails, the reconnect loop takes over (with the
        // backup ingest), rather than throwing: a supervisor restart would
        // only ever retry the primary. Configuration errors threw above.
        var connected = false
        do {
            try await connectAndPublish(cfg, useBackup: false)
            connected = true
        } catch {
            reporter.degraded("Not connected to YouTube yet; retrying. Recording continues.", detail: error.localizedDescription)
            Log.event("Stream", "First connection failed: \(error.localizedDescription)")
        }
        supervisorTask = Task { [weak self] in await self?.watchConnection(connected: connected) }
        encoderWatchdog = Task { [weak self] in await self?.watchEncoder() }
    }

    /// Plan §7.3 encoder errors. If VideoToolbox loses its session (GPU
    /// reset, sleep), frames go in and nothing comes out. After
    /// `encoderStallSeconds` of that, start a fresh encoder session; it
    /// begins on a keyframe, so viewers see a short freeze (a delay later)
    /// and the connection is untouched.
    private func watchEncoder() async {
        var stalledFor = 0
        var lastIn = 0, lastOut = 0
        while !Task.isCancelled, wanted.load(ordering: .relaxed) {
            try? await Task.sleep(for: .seconds(1))
            guard let encoder else { continue }
            let fin = encoder.framesIn.load(ordering: .relaxed), fout = encoder.framesOut.load(ordering: .relaxed)
            let fedNow = fin - lastIn, outNow = fout - lastOut
            lastIn = fin
            lastOut = fout
            if encoder.failed.load(ordering: .relaxed) || (fedNow > 0 && outNow == 0) {
                stalledFor += 1
            } else {
                stalledFor = 0
            }
            if stalledFor >= Self.encoderStallSeconds {
                stalledFor = 0
                Log.event("Stream", "No video from the encoder for \(Self.encoderStallSeconds) s; starting a new encoder session")
                statsBox.withLock { $0.encoderRestarts += 1 }
                encoder.rebuild()
            }
        }
    }

    static let encoderStallSeconds = 3

    /// Ends the stream gracefully: takes no more program, and plays out
    /// what's still waiting in the delay at normal speed, so viewers see
    /// the end of the service. Returns once it has all been sent (or after
    /// the delay plus a little, if YouTube isn't connected). Call before
    /// `stop()`.
    public func finish() async {
        guard wanted.load(ordering: .relaxed), !inputClosed.load(ordering: .relaxed) else { return }
        inputClosed.store(true, ordering: .relaxed)
        let delay = config.withLock { $0.delaySeconds }
        let started = ContinuousClock.now
        var last = started
        while sending.load(ordering: .relaxed), ContinuousClock.now - started < .seconds(delay + 2) {
            try? await Task.sleep(for: .milliseconds(20))
            let now = ContinuousClock.now
            let elapsed = now - last
            last = now
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let remaining: Bool = delayQueue.sync {
                newestIn += seconds
                release()
                return !waitingVideo.isEmpty || !waitingAudio.isEmpty
            }
            if !remaining { break }
        }
        // The last frames out of the encoder (its callbacks queue them on
        // the delay queue), then the feeder hands them to HaishinKit.
        encoder?.flush()
        delayQueue.sync {}
        // Let the feeder hand the last of it to HaishinKit, and HaishinKit
        // send it.
        feedBox.withLock { f in
            f?.finish()
            f = nil
        }
        if let feederTask { _ = try? await withTimeout(.seconds(3)) { await feederTask.value } }
        try? await Task.sleep(for: .milliseconds(500))
        Log.event("Stream", "Played out the delay")
    }

    public func stop() async {
        wanted.store(false, ordering: .relaxed)
        sending.store(false, ordering: .relaxed)
        supervisorTask?.cancel()
        supervisorTask = nil
        encoderWatchdog?.cancel()
        encoderWatchdog = nil
        encoderBox.withLock { e in
            e?.invalidate()
            e = nil
        }
        await closeSession()
        feedBox.withLock { f in
            f?.finish()
            f = nil
        }
        feederTask?.cancel()
        feederTask = nil
        let integrated = delayQueue.sync { () -> Double? in
            waitingVideo = []
            waitingAudio = []
            if let transfer { VTPixelTransferSessionInvalidate(transfer) }
            transfer = nil
            framePool = nil
            return leveler?.integratedOutputLUFS
        }
        statsBox.withLock {
            $0.connected = false
            if let integrated { $0.integratedLUFS = integrated }
        }
    }

    // MARK: ProgramSink (program feed queue)

    public func consume(video: CMSampleBuffer) {
        guard wanted.load(ordering: .relaxed), !inputClosed.load(ordering: .relaxed) else { return }
        let sample = UnsafeSendable(video)
        delayQueue.async { [self] in enterVideo(sample.value) }
    }

    public func consume(audio: AVAudioPCMBuffer, at time: CMTime) {
        guard wanted.load(ordering: .relaxed), !inputClosed.load(ordering: .relaxed) else { return }
        let sample = Int64((time.seconds * Double(LoudnessLeveler.sampleRate)).rounded())
        let buffer = UnsafeSendable(audio)
        delayQueue.async { [self] in enterAudio(buffer.value, at: sample) }
    }

    // MARK: The delay (delay queue)

    private func enterVideo(_ sb: CMSampleBuffer) {
        guard let source = CMSampleBufferGetImageBuffer(sb) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        guard let copy = copyForDelay(source) else {
            statsBox.withLock { $0.droppedFrames += 1 }
            return
        }
        waitingVideo.append(RawFrame(buffer: copy, pts: pts, duration: CMSampleBufferGetDuration(sb)))
        newestIn = max(newestIn, pts.seconds)
        release()
    }

    /// Copies a program frame into the delay's pool as NV12 (BT.709, video
    /// range: what the encoder wants anyway). Nil if the pool is full, which
    /// only happens if frames arrive much faster than the frame rate.
    private func copyForDelay(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        if framePool?.width != w || framePool?.height != h {
            let cfg = config.withLock { $0 }
            let frames = Int((cfg.delaySeconds + 2) * Double(cfg.fps)) + 10
            framePool = PixelBufferPool(width: w, height: h, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                        maxBuffers: frames)
            log.info("Stream delay holds up to \(frames) frames of \(w)×\(h)")
        }
        if transfer == nil {
            var made: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &made)
            if let made {
                VTSessionSetProperty(made, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                     value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                VTSessionSetProperty(made, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                                     value: kCVImageBufferColorPrimaries_ITU_R_709_2)
                VTSessionSetProperty(made, key: kVTPixelTransferPropertyKey_DestinationTransferFunction,
                                     value: kCVImageBufferTransferFunction_ITU_R_709_2)
            }
            transfer = made
        }
        guard let transfer, let dest = framePool?.make() else {
            if !poolWarned {
                poolWarned = true
                log.error("Stream delay couldn't get a frame buffer; dropping frames")
            }
            return nil
        }
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: dest) == noErr else { return nil }
        return dest
    }

    private func enterAudio(_ buffer: AVAudioPCMBuffer, at sample: Int64) {
        if let leveler, let ch = buffer.floatChannelData, buffer.format.channelCount >= 2 {
            leveler.analyse(left: ch[0], right: ch[1], frames: Int(buffer.frameLength), at: sample)
        }
        waitingAudio.append((buffer, sample))
        let end = Double(sample + Int64(buffer.frameLength)) / Double(LoudnessLeveler.sampleRate)
        newestIn = max(newestIn, end)
        release()
    }

    /// Sends everything at least `delaySeconds` older than the newest thing
    /// in, in time order (video first on a tie, so a keyframe can open a
    /// connection before its audio).
    private func release() {
        let limit = newestIn - config.withLock { $0.delaySeconds }
        let rate = Double(LoudnessLeveler.sampleRate)
        while true {
            let v = waitingVideo.first?.seconds
            let a = waitingAudio.first.map { Double($0.sample) / rate }
            if let v, v <= limit, a.map({ v <= $0 }) ?? true {
                send(video: waitingVideo.removeFirst())
            } else if let a, a <= limit {
                let (buffer, sample) = waitingAudio.removeFirst()
                send(audio: buffer, at: sample)
            } else {
                break
            }
        }
        let oldest = [waitingVideo.first?.seconds,
                      waitingAudio.first.map { Double($0.sample) / rate }].compactMap { $0 }.min()
        let delayed = oldest.map { max(0, newestIn - $0) } ?? 0
        statsBox.withLock { $0.delayedSeconds = delayed }
    }

    /// A frame leaving the delay: encode it if anyone's watching.
    private func send(video frame: RawFrame) {
        guard sending.load(ordering: .relaxed), let encoder else {
            connectionStart = nil
            if wanted.load(ordering: .relaxed) { statsBox.withLock { $0.droppedFrames += 1 } }
            return
        }
        var keyframe = false
        if connectionStart == nil {
            // A new connection starts here, with a keyframe, and its audio
            // from the same sample.
            connectionStart = Int64((frame.seconds * Double(LoudnessLeveler.sampleRate)).rounded())
            connectionStartPTS = frame.pts
            audioTrimRemaining = Self.sessionAudioTrim
            awaitingKeyframe = true
            keyframe = true
        }
        encoder.encode(frame.buffer, pts: frame.pts, duration: frame.duration, keyframe: keyframe)
    }

    /// Encoded video, from the encoder's callback (via the delay queue).
    private func sendEncoded(_ sb: CMSampleBuffer) {
        guard sending.load(ordering: .relaxed), let feed, let startPTS = connectionStartPTS,
              CMSampleBufferGetPresentationTimeStamp(sb) >= startPTS else { return }
        if awaitingKeyframe {
            guard sb.isKeyframe else { return }
            awaitingKeyframe = false
        }
        if case .dropped = feed.yield(.video(sb)) { statsBox.withLock { $0.droppedFrames += 1 } }
        statsBox.withLock { $0.framesSent += 1 }
    }

    private func send(audio buffer: AVAudioPCMBuffer, at sample: Int64) {
        // Level everything in order, sent or not, so the gain stays smooth
        // across a reconnect.
        let out = level(buffer, at: sample)
        guard sending.load(ordering: .relaxed), let feed, let start = connectionStart else { return }
        // Skip what comes before the connection's first keyframe, then the
        // fixed AAC lag.
        let skip = Int(max(0, start - sample)) + audioTrimRemaining
        let n = Int(out.frameLength)
        if skip >= n {
            if sample + Int64(n) > start { audioTrimRemaining = skip - n }
            return
        }
        audioTrimRemaining = 0
        let trimmed = skip > 0 ? Self.dropFrames(skip, from: out) : out
        guard let trimmed else { return }
        let when = AVAudioTime(sampleTime: sample + Int64(skip), atRate: out.format.sampleRate)
        feed.yield(.audio(trimmed, when))
    }

    /// A levelled copy (the program feed's buffer is shared with the
    /// recorder, which must keep the original).
    private func level(_ buffer: AVAudioPCMBuffer, at sample: Int64) -> AVAudioPCMBuffer {
        guard let leveler, let src = buffer.floatChannelData, buffer.format.channelCount >= 2,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let dst = copy.floatChannelData else { return buffer }
        let n = Int(buffer.frameLength)
        leveler.apply(left: src[0], right: src[1], outLeft: dst[0], outRight: dst[1], frames: n, at: sample)
        copy.frameLength = buffer.frameLength
        let now = Date.now
        if now.timeIntervalSince(lastLevelerReport) >= 1 {
            lastLevelerReport = now
            let gain = leveler.currentGainDB
            let loudness = leveler.windowLUFS.map { $0 + gain }
            let limit = leveler.takeLimiterReduction()
            let integrated = leveler.integratedOutputLUFS
            statsBox.withLock {
                $0.levelerGainDB = gain
                $0.loudnessLUFS = loudness
                $0.limiterDB = limit
                $0.integratedLUFS = integrated
            }
        }
        return copy
    }

    private static func dropFrames(_ count: Int, from buf: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let rest = Int(buf.frameLength) - count
        guard rest > 0, let out = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: AVAudioFrameCount(rest)),
              let src = buf.floatChannelData, let dst = out.floatChannelData else { return nil }
        for c in 0..<Int(buf.format.channelCount) {
            dst[c].update(from: src[c].advanced(by: count), count: rest)
        }
        out.frameLength = AVAudioFrameCount(rest)
        return out
    }

    // MARK: Connection

    private func makeSession(_ cfg: Config) async throws -> Session {
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        try await stream.setVideoSettings(Self.videoSettings(cfg, bitrateKbps: cfg.videoBitrateKbps))
        try await stream.setAudioSettings(AudioCodecSettings(bitRate: cfg.audioBitrateKbps * 1000, downmix: false, sampleRate: 48000))
        let strategy = SteppedBitRateStrategy(maximumKbps: cfg.videoBitrateKbps, minimumKbps: cfg.minimumBitrateKbps) { [weak self] kbps, report in
            if let kbps { self?.encoder?.setBitrate(kbps: kbps) }
            self?.statsBox.withLock {
                if let kbps { $0.currentBitrateKbps = kbps }
                if let report {
                    $0.sentKbps = report.currentBytesOutPerSecond * 8 / 1000
                    $0.queuedBytes = report.currentQueueBytesOut
                }
            }
        }
        await stream.setBitRateStrategy(strategy)
        return Session(connection: connection, stream: stream)
    }

    private func closeSession() async {
        sending.store(false, ordering: .relaxed)
        guard let old = session.withLock({ s -> Session? in
            let o = s
            s = nil
            return o
        }) else { return }
        _ = try? await withTimeout(.seconds(3)) { _ = try await old.stream.close() }
        _ = try? await withTimeout(.seconds(3)) { try await old.connection.close() }
    }

    private func connectAndPublish(_ cfg: Config, useBackup: Bool) async throws {
        await closeSession()
        let url = useBackup && FieldValidation.isValidRTMPURL(cfg.backupURL) ? cfg.backupURL : cfg.primaryURL
        log.info("Connecting to \(useBackup ? "backup" : "primary", privacy: .public) ingest")
        let new = try await makeSession(cfg)
        do {
            _ = try await withTimeout(.seconds(15)) { _ = try await new.connection.connect(url) }
            _ = try await withTimeout(.seconds(10)) { _ = try await new.stream.publish(cfg.streamKey) }
        } catch {
            _ = try? await withTimeout(.seconds(3)) { try await new.connection.close() }
            Log.event("Stream", "Connect failed: \(String(describing: error))")
            throw StreamError.connectFailed(Self.describe(error))
        }
        session.withLock { $0 = new }
        try? await Task.sleep(for: Self.codecWarmUp)
        delayQueue.async { [self] in connectionStart = nil }   // the next frame out starts it
        sending.store(true, ordering: .relaxed)
        statsBox.withLock {
            $0.connected = true
            $0.usingBackup = useBackup
        }
        reporter.running(detail: useBackup ? "Live (backup ingest)" : "Live")
        Log.event("Stream", "Publishing to \(useBackup ? "backup" : "primary") ingest")
    }

    /// Watches for the connection closing and reconnects (backoff capped at
    /// 10 s, alternating to the backup ingest after three failures).
    private func watchConnection(connected initiallyConnected: Bool) async {
        let policy = RestartPolicy(initial: .milliseconds(500), multiplier: 2, cap: .seconds(10), jitter: 0.2)
        var connected = initiallyConnected
        while !Task.isCancelled, wanted.load(ordering: .relaxed) {
            if connected, let connection = session.withLock({ $0?.connection }) {
                // Wait for a close.
                for await status in await connection.status {
                    if status.code == RTMPConnection.Code.connectClosed.rawValue
                        || status.code == RTMPConnection.Code.connectFailed.rawValue
                        || status.code == RTMPConnection.Code.connectIdleTimeOut.rawValue {
                        break
                    }
                }
                guard !Task.isCancelled, wanted.load(ordering: .relaxed) else { return }
                sending.store(false, ordering: .relaxed)
                statsBox.withLock { $0.connected = false }
                reporter.degraded("Disconnected from YouTube; reconnecting. Recording continues.")
                Log.event("Stream", "Connection closed; reconnecting")
            }
            connected = false

            var attempt = 0
            var useBackup = false
            while !Task.isCancelled, wanted.load(ordering: .relaxed) {
                attempt += 1
                if attempt > 3 { useBackup.toggle() }
                let delay = policy.delay(forAttempt: attempt) ?? .seconds(10)
                try? await Task.sleep(for: delay)
                let cfg = config.withLock { $0 }
                do {
                    try await connectAndPublish(cfg, useBackup: useBackup)
                    statsBox.withLock { $0.reconnects += 1 }
                    connected = true
                    break
                } catch {
                    reporter.degraded("Reconnecting to YouTube (attempt \(attempt))… Recording continues.", detail: error.localizedDescription)
                }
            }
        }
    }

    static func videoSettings(_ cfg: Config, bitrateKbps: Int) -> VideoCodecSettings {
        VideoCodecSettings(
            videoSize: CGSize(width: 1920, height: 1080),
            bitRate: bitrateKbps * 1000,
            profileLevel: kVTProfileLevel_H264_High_AutoLevel as String,
            scalingMode: .trim,
            bitRateMode: .constant,
            maxKeyFrameIntervalDuration: 2,
            allowFrameReordering: false,
            isHardwareAcceleratedEnabled: true,
            expectedFrameRate: Double(cfg.fps))
    }

    /// Plain words for volunteers; the raw error goes to the log.
    static func describe(_ error: any Error) -> String {
        switch error {
        case RTMPConnection.Error.socketErrorOccurred: "YouTube's server can't be reached. Is the internet connected?"
        case RTMPConnection.Error.connectionTimedOut, is TimeoutError: "YouTube's server isn't answering (timed out)."
        case RTMPConnection.Error.requestFailed: "YouTube refused the connection."
        case RTMPStream.Error.requestFailed: "YouTube refused the stream. Check the stream key in Settings › Stream."
        case let e as StreamError: e.errorDescription ?? "\(e)"
        default: (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }
}

public enum StreamError: Error, LocalizedError, Equatable {
    case noStreamKey
    case badURL(String)
    case notStarted
    case connectFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noStreamKey: "There's no stream key. Sign in to YouTube, or enter a stream key in Settings › Stream."
        case .badURL(let u): "\(u) isn't an RTMP address."
        case .notStarted: "The stream isn't set up."
        case .connectFailed(let why): why
        }
    }
}

/// Adaptive bitrate (plan §7.3): step down 6 → 4.5 → 3 Mbps when the send
/// buffer grows, step back up one notch after 60 s of good health.
final actor SteppedBitRateStrategy: StreamBitRateStrategy {
    nonisolated let mamimumVideoBitRate: Int
    nonisolated let mamimumAudioBitRate: Int = 0
    let steps: [Int]
    private var index = 0
    private var healthySeconds = 0
    private let onChange: @Sendable (Int?, NetworkMonitorReport?) -> Void

    init(maximumKbps: Int, minimumKbps: Int, onChange: @escaping @Sendable (Int?, NetworkMonitorReport?) -> Void) {
        mamimumVideoBitRate = maximumKbps * 1000
        steps = Self.steps(max: maximumKbps, min: minimumKbps)
        self.onChange = onChange
    }

    static func steps(max: Int, min: Int) -> [Int] {
        guard max > min else { return [max] }
        let mid = (max + min) / 2
        return [max, mid, min].reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    func adjustBitrate(_ event: NetworkMonitorEvent, stream: some StreamConvertible) async {
        switch event {
        case .status(let report):
            onChange(nil, report)
            healthySeconds += 1
            if healthySeconds >= 60, index > 0 {
                index -= 1
                healthySeconds = 0
                await apply(stream)
            }
        case .publishInsufficientBWOccured(let report):
            onChange(nil, report)
            healthySeconds = 0
            if index < steps.count - 1 {
                index += 1
                await apply(stream)
            }
        case .reset:
            healthySeconds = 0
        }
    }

    private func apply(_ stream: some StreamConvertible) async {
        var v = await stream.videoSettings
        v.bitRate = steps[index] * 1000
        try? await stream.setVideoSettings(v)
        onChange(steps[index], nil)
        Log.event("Stream", "Bitrate now \(steps[index]) kbps")
    }
}
