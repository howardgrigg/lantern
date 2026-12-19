@preconcurrency import AVFoundation
import Foundation
import LanternCore
import Synchronization

/// Pre-service music (plan §4.5): a folder of audio files, shuffled and
/// looped, with crossfades between tracks.
///
/// A decoder thread reads ahead into two ring buffers at 48 kHz stereo: one
/// for the foyer output and one for the stream mix. Each consumer runs on its
/// own clock; the stream side corrects drift with `DriftResampler`. A ring
/// whose consumer has stopped is skipped rather than allowed to stall the
/// other.
///
/// A corrupt or missing file is skipped; if nothing is playable, both rings
/// stay empty (silence) and the component reports degraded.
public final class PlaylistPlayer: SupervisedComponent, @unchecked Sendable {
    public let id: ComponentID = .playlist
    public let displayName = "Pre-service playlist"

    public static let sampleRate: Double = 48000
    public let streamRing = AudioRingBuffer(capacityFrames: 48000 * 4, channels: 2)
    public let foyerRing = AudioRingBuffer(capacityFrames: 48000 * 4, channels: 2)
    public let meter = MeterValue()

    /// Set by the foyer output while it is consuming.
    public let foyerActive = Atomic<Bool>(false)

    private let config: Mutex<Config>
    private let playing = Atomic<Bool>(false)
    private let running = Atomic<Bool>(false)
    private let skipRequested = Atomic<Bool>(false)
    private let state = Mutex<State>(State())
    private var thread: Thread?
    private var reporter: HealthReporter = .none

    public struct Config: Sendable, Equatable {
        public var folder: URL?
        public var shuffle: Bool
        public var crossfadeSeconds: Double
        public init(folder: URL?, shuffle: Bool = true, crossfadeSeconds: Double = 3) {
            self.folder = folder
            self.shuffle = shuffle
            self.crossfadeSeconds = crossfadeSeconds
        }
    }

    public struct State: Sendable, Equatable {
        public var tracks: [URL] = []
        public var nowPlaying: String?
        public var unplayable: Set<URL> = []
    }

    public init(config: Config) {
        self.config = Mutex(config)
    }

    public func update(config new: Config) {
        config.withLock { $0 = new }
        reloadTracks()
    }

    public var isPlaying: Bool { playing.load(ordering: .relaxed) }
    public var currentState: State { state.withLock { $0 } }

    public func play() { playing.store(true, ordering: .relaxed) }
    public func pause() { playing.store(false, ordering: .relaxed) }
    public func skip() { skipRequested.store(true, ordering: .relaxed) }

    public static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "caf", "flac", "alac"]

    func reloadTracks() {
        let cfg = config.withLock { $0 }
        guard let folder = cfg.folder else {
            state.withLock { $0.tracks = [] }
            return
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let tracks = files.filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        state.withLock {
            $0.tracks = cfg.shuffle ? tracks.shuffled() : tracks
            $0.unplayable = []
        }
    }

    public func start(reporter: HealthReporter) async throws {
        self.reporter = reporter
        reloadTracks()
        let count = state.withLock { $0.tracks.count }
        running.store(true, ordering: .relaxed)
        let t = Thread { [weak self] in self?.decodeLoop() }
        t.name = "Lantern.Playlist.decode"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
        if count == 0 {
            reporter.degraded("No music in the playlist folder")
        } else {
            reporter.running(detail: "\(count) tracks")
        }
    }

    public func stop() async {
        running.store(false, ordering: .relaxed)
        for _ in 0..<20 where thread?.isFinished == false {
            try? await Task.sleep(for: .milliseconds(25))
        }
        thread = nil
    }

    // MARK: - Decoding (decoder thread)

    private func decodeLoop() {
        let chunk = 4096
        let lowWater = Int(Self.sampleRate * 0.75)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2),
              let bufA = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)),
              let bufB = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)) else { return }
        let interleaved = UnsafeMutablePointer<Float>.allocate(capacity: chunk * 2)
        defer { interleaved.deallocate() }

        var index = 0
        var current: TrackReader?
        var next: TrackReader?

        while running.load(ordering: .relaxed) {
            guard playing.load(ordering: .relaxed) else {
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            let foyerOn = foyerActive.load(ordering: .relaxed)
            let fills = [streamRing.availableToRead] + (foyerOn ? [foyerRing.availableToRead] : [])
            guard let minFill = fills.min(), minFill < lowWater else {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }

            if skipRequested.exchange(false, ordering: .relaxed) {
                current = next ?? nil
                next = nil
            }
            if current == nil {
                current = openNext(&index, format: format)
                if current == nil {
                    Thread.sleep(forTimeInterval: 0.5)   // nothing playable: silence
                    continue
                }
                state.withLock { $0.nowPlaying = current?.title }
            }
            guard let cur = current else { continue }

            let frames = cur.read(into: bufA, frames: chunk)
            let crossfadeFrames = Int(config.withLock { $0.crossfadeSeconds } * Self.sampleRate)
            var mixedNext = 0
            if crossfadeFrames > 0, cur.remaining < crossfadeFrames {
                if next == nil { next = openNext(&index, format: format) }
                if let nx = next {
                    mixedNext = nx.read(into: bufB, frames: chunk)
                }
            }

            let n = max(frames, mixedNext)
            guard let a = bufA.floatChannelData else { continue }
            let b = bufB.floatChannelData
            var peak: Float = 0
            for i in 0..<n {
                // Equal-power crossfade across the overlap.
                var gA: Float = 1, gB: Float = 0
                if mixedNext > 0, crossfadeFrames > 0 {
                    let pos = Float(max(0, crossfadeFrames - (cur.remaining + frames - i))) / Float(crossfadeFrames)
                    let x = min(max(pos, 0), 1)
                    gA = cos(x * .pi / 2)
                    gB = sin(x * .pi / 2)
                }
                let la = i < frames ? a[0][i] : 0, ra = i < frames ? a[1][i] : 0
                let lb = (i < mixedNext ? b?[0][i] : nil) ?? 0, rb = (i < mixedNext ? b?[1][i] : nil) ?? 0
                let l = la * gA + lb * gB, r = ra * gA + rb * gB
                interleaved[i * 2] = l
                interleaved[i * 2 + 1] = r
                peak = max(peak, abs(l), abs(r))
            }
            meter.update(peak: peak, rms: peak * 0.7)
            if n > 0 {
                streamRing.write(interleaved, frames: n)
                if foyerOn { foyerRing.write(interleaved, frames: n) }
            }

            if frames == 0 || cur.remaining <= 0 {
                current = next
                next = nil
                state.withLock { $0.nowPlaying = current?.title }
            }
        }
    }

    private func openNext(_ index: inout Int, format: AVAudioFormat) -> TrackReader? {
        let (tracks, bad) = state.withLock { ($0.tracks, $0.unplayable) }
        guard !tracks.isEmpty, bad.count < tracks.count else {
            reporter.degraded(tracks.isEmpty ? "No music in the playlist folder" : "None of the playlist files will play")
            return nil
        }
        for _ in 0..<tracks.count {
            let url = tracks[index % tracks.count]
            index += 1
            if index >= tracks.count {
                index = 0
                if config.withLock({ $0.shuffle }) {
                    let reshuffled = tracks.shuffled()
                    state.withLock { $0.tracks = reshuffled }
                }
            }
            if bad.contains(url) { continue }
            if let reader = TrackReader(url: url, format: format) { return reader }
            Log.event("Playlist", "Skipping unplayable file \(url.lastPathComponent)")
            _ = state.withLock { $0.unplayable.insert(url) }
        }
        return nil
    }
}

/// Reads one file, converting to 48 kHz stereo float.
final class TrackReader {
    let file: AVAudioFile
    let converter: AVAudioConverter?
    let title: String
    private let inputBuffer: AVAudioPCMBuffer
    private var ended = false
    private(set) var remaining: Int

    init?(url: URL, format: AVAudioFormat) {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { return nil }
        self.file = file
        inputBuffer = input
        title = url.deletingPathExtension().lastPathComponent
        let src = file.processingFormat
        if src.sampleRate == format.sampleRate && src.channelCount == format.channelCount {
            converter = nil
        } else {
            converter = AVAudioConverter(from: src, to: format)
            if converter == nil { return nil }
            // Mono files go to both channels.
            if src.channelCount == 1 { converter?.channelMap = [0, 0] }
        }
        remaining = Int(Double(file.length) * format.sampleRate / src.sampleRate)
    }

    /// Reads up to `frames` into `buffer`; returns frames read (0 at the end).
    func read(into buffer: AVAudioPCMBuffer, frames: Int) -> Int {
        buffer.frameLength = 0
        guard !ended else { return 0 }
        if let converter {
            var error: NSError?
            buffer.frameLength = 0
            let status = converter.convert(to: buffer, error: &error) { [self] count, outStatus in
                inputBuffer.frameLength = 0
                do {
                    try file.read(into: inputBuffer, frameCount: min(count, inputBuffer.frameCapacity))
                } catch {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inputBuffer.frameLength == 0 {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if status == .endOfStream || status == .error { ended = true }
        } else {
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            } catch {
                ended = true
            }
            if buffer.frameLength == 0 { ended = true }
        }
        let n = Int(buffer.frameLength)
        remaining = ended ? 0 : max(0, remaining - n)
        return n
    }
}
