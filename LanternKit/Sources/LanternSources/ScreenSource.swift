import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import LanternCore
@preconcurrency import ScreenCaptureKit
import Synchronization

public enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case displayNotFound(String)
    case streamFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Lantern needs Screen Recording permission. Turn it on in System Settings › Privacy & Security › Screen & System Audio Recording."
        case .displayNotFound(let name): name.isEmpty ? "The Proclaim display isn't connected." : "\(name) isn't connected."
        case .streamFailed(let why): "Slide capture stopped: \(why)"
        }
    }
}

public struct DisplayInfo: Sendable, Identifiable, Hashable {
    public var id: CGDirectDisplayID
    public var name: String
    public var width: Int
    public var height: Int
    public var isMain: Bool
    public var label: String { "\(name) (\(width)×\(height))" }
}

/// Captures Proclaim's output on display 2 with ScreenCaptureKit (plan §4.3).
/// No cursor, at the output frame rate, scaled to 1920×1080.
///
/// When the stream stops (display unplugged, resolution change) it reports a
/// failure and the supervisor restarts it, which looks the display up again.
/// The compositor keeps the last slide until the mailbox times out, then
/// hides the slide layer (plan §7.3).
public final class ScreenSource: NSObject, SupervisedComponent, VideoSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let id: ComponentID = .slides
    public let displayName = "Slides (display capture)"

    public let mailbox = FrameMailbox()
    private let config: Mutex<Config>
    private var stream: SCStream?
    private var reporter: HealthReporter = .none
    private let queue = DispatchQueue(label: "Lantern.ScreenCapture", qos: .userInteractive)
    private let sequence = Atomic<UInt64>(0)
    private var watchdog: Task<Void, Never>?

    public struct Config: Sendable, Equatable {
        public var displayName: String
        public var width: Int
        public var height: Int
        public var fps: Int
        public init(displayName: String, width: Int = 1920, height: Int = 1080, fps: Int = 25) {
            self.displayName = displayName
            self.width = width
            self.height = height
            self.fps = fps
        }
    }

    public init(config: Config) {
        self.config = Mutex(config)
    }

    public func update(config new: Config) { config.withLock { $0 = new } }

    public func latestFrame() -> VideoFrame? { mailbox.latestFrame() }
    public var signal: SourceSignal { mailbox.signal }

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// Connected displays, with names from NSScreen.
    public static func displays() async -> [DisplayInfo] {
        await MainActor.run {
            NSScreen.screens.compactMap { screen -> DisplayInfo? in
                guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                let id = CGDirectDisplayID(n.uint32Value)
                return DisplayInfo(id: id, name: screen.localizedName,
                                   width: Int(CGDisplayPixelsWide(id)), height: Int(CGDisplayPixelsHigh(id)),
                                   isMain: CGDisplayIsMain(id) != 0)
            }
        }
    }

    /// Match by name; if empty or not found, use the first display that isn't
    /// the main one (Proclaim's output is "display 2").
    static func pick(_ displays: [DisplayInfo], named name: String) -> DisplayInfo? {
        if !name.isEmpty, let d = displays.first(where: { $0.name == name }) { return d }
        if !name.isEmpty { return nil }
        return displays.first { !$0.isMain }
    }

    public func start(reporter: HealthReporter) async throws {
        self.reporter = reporter
        guard Self.hasPermission else { throw ScreenCaptureError.permissionDenied }
        let cfg = config.withLock { $0 }
        let displays = await Self.displays()
        guard let target = Self.pick(displays, named: cfg.displayName) else { throw ScreenCaptureError.displayNotFound(cfg.displayName) }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == target.id }) else {
            throw ScreenCaptureError.displayNotFound(target.name)
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let sc = SCStreamConfiguration()
        sc.width = cfg.width
        sc.height = cfg.height
        sc.pixelFormat = kCVPixelFormatType_32BGRA
        sc.showsCursor = false
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(cfg.fps))
        sc.queueDepth = 4
        sc.scalesToFit = true
        sc.colorSpaceName = CGColorSpace.sRGB

        let s = SCStream(filter: filter, configuration: sc, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        reporter.running(detail: "\(target.name) \(target.width)×\(target.height)")

        // Proclaim slides are static, so ScreenCaptureKit only sends frames
        // when something changes. Idle is fine; only a stopped stream is a
        // failure, so the watchdog just keeps the mailbox "live".
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.stream != nil else { return }
                if self.mailbox.secondsSinceLastFrame != nil { self.mailbox.signal = .live }
            }
        }
    }

    public func stop() async {
        watchdog?.cancel()
        watchdog = nil
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
        }
        // Hide the slide layer after the hold period by letting the mailbox
        // age out; a restart brings it back.
        Task { [mailbox] in
            try? await Task.sleep(for: .seconds(3))
            if mailbox.secondsSinceLastFrame ?? 99 > 3 { mailbox.signal = .lost }
        }
    }

    // MARK: SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // Only "complete" frames carry new pixels; idle/blank frames don't.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus), status == .complete,
              let pb = sampleBuffer.imageBuffer else { return }
        let seq = sequence.add(1, ordering: .relaxed).newValue
        mailbox.post(VideoFrame(pixelBuffer: pb, layout: .bgra, width: CVPixelBufferGetWidth(pb),
                                height: CVPixelBufferGetHeight(pb), sequence: seq))
    }

    // MARK: SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Log.event("Slides", "Capture stopped: \(error.localizedDescription)")
        self.stream = nil
        reporter.failed(ScreenCaptureError.streamFailed(error.localizedDescription).localizedDescription)
    }
}
