@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import LanternCore
import Synchronization

/// Crash-safe local recording (plan §4.6): AVAssetWriter writing fragmented
/// MP4 (a fragment every 2 s), so a crash still leaves a playable file.
/// Encoded separately from the stream at a higher bitrate, into a dated file.
/// A resume after a crash starts a new "part" file rather than appending.
public final class RecordOutput: SupervisedComponent, ProgramSink, @unchecked Sendable {
    public let id: ComponentID = .recording
    public let displayName = "Recording"

    public struct Config: Sendable, Equatable {
        public var folder: URL
        public var codec: RecordingCodec
        public var bitrateKbps: Int
        public var fps: Int
        public var minimumFreeGB: Int
        public var baseName: String
        public init(folder: URL, codec: RecordingCodec, bitrateKbps: Int, fps: Int, minimumFreeGB: Int, baseName: String) {
            self.folder = folder
            self.codec = codec
            self.bitrateKbps = bitrateKbps
            self.fps = fps
            self.minimumFreeGB = minimumFreeGB
            self.baseName = baseName
        }
    }

    private let config: Mutex<Config>
    private let queue = DispatchQueue(label: "Lantern.Record", qos: .userInitiated)
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var startTime: CMTime?
    private var audioStart: CMTime?
    private var diskTask: Task<Void, Never>?
    private let active = Atomic<Bool>(false)
    public private(set) var files: [URL] = []
    private let droppedBox = Atomic<Int>(0)
    private var reporter: HealthReporter = .none

    public init(config: Config) {
        self.config = Mutex(config)
    }

    public func update(config new: Config) { config.withLock { $0 = new } }
    public var droppedFrames: Int { droppedBox.load(ordering: .relaxed) }
    public var currentFile: URL? { queue.sync { writer?.outputURL } }

    public static func freeSpaceGB(at url: URL) -> Double? {
        let probe = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return Double(bytes) / 1_000_000_000
    }

    public func start(reporter: HealthReporter) async throws {
        self.reporter = reporter
        let cfg = config.withLock { $0 }
        try FileManager.default.createDirectory(at: cfg.folder, withIntermediateDirectories: true)
        if let free = Self.freeSpaceGB(at: cfg.folder), free < Double(cfg.minimumFreeGB) / 2 {
            throw RecordError.lowDisk(free)
        }
        let url = nextFileURL(cfg)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let codec: AVVideoCodecType = cfg.codec == .hevc ? .hevc : .h264
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: cfg.bitrateKbps * 1000,
            AVVideoExpectedSourceFrameRateKey: cfg.fps,
            AVVideoMaxKeyFrameIntervalKey: cfg.fps * 2,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if cfg.codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 1920, AVVideoHeightKey: 1080,
            AVVideoCompressionPropertiesKey: compression,
        ])
        video.expectsMediaDataInRealTime = true
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000,
        ])
        audio.expectsMediaDataInRealTime = true
        guard writer.canAdd(video), writer.canAdd(audio) else { throw RecordError.setup("inputs") }
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw RecordError.setup(writer.error?.localizedDescription ?? "startWriting") }

        queue.sync {
            self.writer = writer
            videoInput = video
            audioInput = audio
            startTime = nil
            audioStart = nil
            files.append(url)
        }
        active.store(true, ordering: .relaxed)
        reporter.running(detail: url.lastPathComponent)
        Log.event("Record", "Recording to \(url.path)")

        diskTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                let cfg = self.config.withLock { $0 }
                if let free = Self.freeSpaceGB(at: cfg.folder) {
                    if free < 2 {
                        // Stop before the disk fills; the stream is unaffected.
                        await self.finish()
                        reporter.failed(RecordError.lowDisk(free).localizedDescription)
                        return
                    } else if free < Double(cfg.minimumFreeGB) {
                        reporter.degraded(String(format: "Low disk space: %.0f GB left", free))
                    }
                }
                if let error = self.queue.sync(execute: { self.writer?.error }) {
                    reporter.failed("Recording error: \(error.localizedDescription)")
                    return
                }
            }
        }
    }

    public func stop() async {
        diskTask?.cancel()
        diskTask = nil
        await finish()
    }

    private func finish() async {
        active.store(false, ordering: .relaxed)
        let w: AVAssetWriter? = queue.sync {
            let w = writer
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            writer = nil
            videoInput = nil
            audioInput = nil
            return w
        }
        guard let w, w.status == .writing else { return }
        await w.finishWriting()
        Log.event("Record", "Finished \(w.outputURL.lastPathComponent)")
    }

    private func nextFileURL(_ cfg: Config) -> URL {
        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let safe = cfg.baseName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: " -")
        var part = 1
        var url: URL
        repeat {
            url = cfg.folder.appending(path: "\(stamp) \(safe)\(part > 1 ? " (part \(part))" : "").mp4")
            part += 1
        } while FileManager.default.fileExists(atPath: url.path)
        return url
    }

    // MARK: ProgramSink

    public func consume(video: CMSampleBuffer) {
        guard active.load(ordering: .relaxed) else { return }
        let sb = UnsafeSendable(video)
        queue.async { [self] in
            guard let writer, writer.status == .writing, let videoInput else { return }
            if startTime == nil {
                let t = sb.value.presentationTimeStamp
                startTime = t
                writer.startSession(atSourceTime: t)
            }
            if videoInput.isReadyForMoreMediaData {
                if !videoInput.append(sb.value) { droppedBox.add(1, ordering: .relaxed) }
            } else {
                droppedBox.add(1, ordering: .relaxed)
            }
        }
    }

    public func consume(audio: AVAudioPCMBuffer, at time: CMTime) {
        guard active.load(ordering: .relaxed) else { return }
        let buf = UnsafeSendable(audio)
        queue.async { [self] in
            guard let writer, writer.status == .writing, let audioInput, let startTime else { return }
            // Audio and video share one timeline from zero; skip audio from
            // before the session started.
            let duration = CMTime(value: CMTimeValue(buf.value.frameLength), timescale: time.timescale)
            guard CMTimeAdd(time, duration) > startTime, audioInput.isReadyForMoreMediaData,
                  let sb = Self.sampleBuffer(buf.value, at: time) else { return }
            audioInput.append(sb)
        }
    }

    static func sampleBuffer(_ buffer: AVAudioPCMBuffer, at time: CMTime) -> CMSampleBuffer? {
        let format = buffer.format.formatDescription
        var sb: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: time.timescale), presentationTimeStamp: time,
                                        decodeTimeStamp: .invalid)
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                                   formatDescription: format, sampleCount: CMItemCount(buffer.frameLength), sampleTimingEntryCount: 1,
                                   sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr,
              let sb else { return nil }
        guard CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
                                                             bufferList: buffer.audioBufferList) == noErr else { return nil }
        return sb
    }
}

public enum RecordError: Error, LocalizedError {
    case lowDisk(Double)
    case setup(String)
    public var errorDescription: String? {
        switch self {
        case .lowDisk(let gb): String(format: "Recording stopped: only %.1f GB free on the recording disk.", gb)
        case .setup(let why): "Recording couldn't start: \(why)"
        }
    }
}
