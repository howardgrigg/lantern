import CoreMedia
import Foundation
import LanternCore
import Synchronization
import VideoToolbox

/// The stream's H.264 encoder. Lantern encodes the video itself rather than
/// letting HaishinKit do it: it sits at the far end of the stream delay, so
/// bitrate changes apply to what's being sent, a new connection can ask for
/// a keyframe straight away, and a dead encoder session is noticed directly.
/// (It also measured much cheaper than HaishinKit's video path.)
///
/// Settings match what HaishinKit used: H.264 High, constant bitrate,
/// keyframe every 2 s, no B-frames, hardware encoder when available,
/// tagged BT.709.
///
/// If VideoToolbox loses its session (GPU reset, sleep) frames stop coming
/// out; `rebuild()` starts a fresh session, which begins on a keyframe.
final class StreamVideoEncoder: @unchecked Sendable {
    let framesIn = Atomic<Int>(0)
    let framesOut = Atomic<Int>(0)
    /// Set by a failed encode; cleared by `rebuild()`.
    let failed = Atomic<Bool>(false)
    /// Fault injection: swallow output as a dead encoder would.
    let blackholed = Atomic<Bool>(false)

    private struct State {
        var session: UnsafeSendable<VTCompressionSession>?
        var width = 0
        var height = 0
        var bitrateKbps: Int
    }
    private let state: Mutex<State>
    private let fps: Int
    private let output: @Sendable (CMSampleBuffer) -> Void
    private let log = Log.logger("Encoder")

    init(fps: Int, bitrateKbps: Int, output: @escaping @Sendable (CMSampleBuffer) -> Void) {
        self.fps = fps
        self.output = output
        state = Mutex(State(bitrateKbps: bitrateKbps))
    }

    deinit { invalidate() }

    nonisolated(unsafe) private static let forceKeyframe = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary

    /// Encodes one frame. `keyframe` forces an IDR (a new connection's
    /// first frame).
    func encode(_ pb: CVPixelBuffer, pts: CMTime, duration: CMTime, keyframe: Bool = false) {
        framesIn.add(1, ordering: .relaxed)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard let session = session(width: w, height: h) else { return }
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: duration,
                                                     frameProperties: keyframe ? Self.forceKeyframe : nil,
                                                     infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self else { return }
            guard status == noErr else {
                self.failed.store(true, ordering: .relaxed)
                return
            }
            guard let sb, !self.blackholed.load(ordering: .relaxed) else { return }
            self.framesOut.add(1, ordering: .relaxed)
            self.output(sb)
        }
        if status != noErr { failed.store(true, ordering: .relaxed) }
    }

    /// Changes the bitrate (adaptive bitrate steps). If the running session
    /// won't take it, the next frame starts a new session at the new rate.
    func setBitrate(kbps: Int) {
        let session = state.withLock { s -> VTCompressionSession? in
            s.bitrateKbps = kbps
            return s.session?.value
        }
        guard let session else { return }
        if !Self.setBitrate(session, kbps: kbps) {
            log.info("Encoder wouldn't change bitrate in place; starting a new session")
            rebuild()
        }
    }

    /// Drops the session; the next frame starts a fresh one on a keyframe.
    func rebuild() {
        invalidate()
        failed.store(false, ordering: .relaxed)
        blackholed.store(false, ordering: .relaxed)
    }

    /// Emits any frames still inside the encoder.
    func flush() {
        guard let session = state.withLock({ $0.session?.value }) else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    func invalidate() {
        let old = state.withLock { s -> VTCompressionSession? in
            let o = s.session?.value
            s.session = nil
            return o
        }
        if let old {
            VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(old)
        }
    }

    private func session(width: Int, height: Int) -> VTCompressionSession? {
        let (existing, kbps) = state.withLock { s -> (VTCompressionSession?, Int) in
            (s.width == width && s.height == height ? s.session?.value : nil, s.bitrateKbps)
        }
        if let existing { return existing }
        invalidate()
        guard let made = makeSession(width: width, height: height, kbps: kbps) else {
            failed.store(true, ordering: .relaxed)
            return nil
        }
        state.withLock {
            $0.session = UnsafeSendable(made)
            $0.width = width
            $0.height = height
        }
        log.info("H.264 session \(width)×\(height) at \(kbps) kbps")
        return made
    }

    private func makeSession(width: Int, height: Int, kbps: Int) -> VTCompressionSession? {
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue] as CFDictionary
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let session = made else {
            log.error("Couldn't create the H.264 encoder (\(status))")
            return nil
        }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: kCFBooleanTrue as Any,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_H264EntropyMode: kVTH264EntropyMode_CABAC,
            kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse as Any,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2 as NSNumber,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: (fps * 2) as NSNumber,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps as NSNumber,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in props {
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        _ = Self.setBitrate(session, kbps: kbps)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    /// Constant bitrate where the encoder supports it, otherwise average
    /// bitrate with a 1.5× one-second cap.
    private static func setBitrate(_ session: VTCompressionSession, kbps: Int) -> Bool {
        let bps = kbps * 1000
        if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ConstantBitRate, value: bps as NSNumber) == noErr {
            return true
        }
        let limits = [Double(bps) / 8 * 1.5, 1.0] as CFArray
        let a = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as NSNumber)
        let b = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
        return a == noErr && b == noErr
    }
}

extension CMSampleBuffer {
    /// An H.264 IDR frame (a point a decoder can start from).
    var isKeyframe: Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }
}
