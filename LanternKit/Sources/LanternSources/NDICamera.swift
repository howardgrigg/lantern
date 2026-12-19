import Foundation
import LanternCore

/// The camera as the rest of Lantern sees it: frames, health and PTZ. Two
/// implementations: `NDIRemoteSource` runs the NDI library in a separate
/// helper process (the default, plan §7.4), and `NDISource` runs it in
/// process (spikes, tests, and a fallback in Settings › Advanced).
public protocol NDICamera: SupervisedComponent, VideoSource {
    var mailbox: FrameMailbox { get }
    var currentStats: NDISource.Stats { get }
    func update(config: NDISource.Config)
    /// PTZ commands over NDI. Fire-and-forget.
    var ptzCommands: any NDIPTZCommands { get }
}

/// `NDIlib_recv_ptz_*`, as plain commands.
public protocol NDIPTZCommands: Sendable {
    /// pan/tilt −1…1 (positive pans left / tilts up, per the SDK).
    func panTilt(pan: Float, tilt: Float)
    /// −1…1, positive zooms in.
    func zoom(speed: Float)
    func autoFocus()
    /// 0 (infinity) … 1 (close).
    func focus(_ value: Float)
    func store(preset: Int)
    /// speed 0…1.
    func recall(preset: Int, speed: Float)
    /// `CameraWhiteBalanceMode` raw value; red and blue 0…1 for manual.
    func whiteBalance(mode: Int, red: Float, blue: Float)
    /// Auto, or a fixed level 0 (dark) … 1 (bright).
    func exposure(auto: Bool, level: Float)
}

/// What the camera watchdog needs from a receiver (in-process or helper).
protocol CameraWatchdogHost: AnyObject, Sendable {
    var mailbox: FrameMailbox { get }
    var currentStats: NDISource.Stats { get }
    func recordFPS(_ fps: Double)
}

extension CameraWatchdogHost {
    /// The camera's health, checked every second, with the same rules for
    /// both receivers: no frame for 1 s → hold the last frame (degraded),
    /// 10 s → lost, reported as failed so the supervisor reconnects. Also
    /// works out the frame rate. Ends when the camera is lost or cancelled.
    func startCameraWatchdog(reporter: HealthReporter) -> Task<Void, Never> {
        Task { [weak self] in
            var lastFrames = self?.currentStats.framesReceived ?? 0
            var lastSignal: SourceSignal = .none
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                let signal = self.mailbox.updateWatchdog()
                let st = self.currentStats
                let fps = Double(st.framesReceived - lastFrames)
                lastFrames = st.framesReceived
                self.recordFPS(fps)
                guard signal != lastSignal || signal == .live else { continue }
                switch signal {
                case .live: reporter.running(detail: "\(st.width)×\(st.height) · \(Int(fps)) fps")
                case .holding: reporter.degraded("No frames from camera; holding last frame")
                case .lost:
                    reporter.failed("Camera lost")
                    return
                case .none: break
                }
                lastSignal = signal
            }
        }
    }
}
