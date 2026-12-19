import CoreVideo
import Foundation
import LanternControl
import LanternCore
import LanternEngine

/// A picture assist in progress.
enum PictureActivity: Equatable {
    case focusing(progress: Double)
    case whiteBalance
}

/// Lantern steering the camera's own picture from what it measures
/// (`CameraAnalysis`, decisions in `CameraAssist`): faces kept well exposed,
/// focus found by sweeping, white balance from a white sheet.
extension AppModel {
    // MARK: Measuring

    /// A fresh measurement of the camera as the camera made it: waits for a
    /// frame newer than the call (up to a second).
    func measureCamera(faces: Bool = true, knownFace: CGRect? = nil) async -> CameraMeasurement? {
        guard let engine else { return nil }
        _ = engine.cameraAnalysisFrames.latest()   // drop anything older than now
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            let (frame, isNew) = engine.cameraAnalysisFrames.latest()
            guard isNew, let frame else { continue }
            let box = UnsafeSendable(frame)
            return await Task.detached(priority: .utility) {
                CameraAnalysis.measure(box.value, faces: faces && knownFace == nil, knownFace: knownFace)
            }.value
        }
        return nil
    }

    private func withAnalysis<T>(_ body: () async -> T) async -> T {
        cameraAnalysisUsers += 1
        defer { cameraAnalysisUsers -= 1 }
        return await body()
    }

    // MARK: Faces well exposed

    /// Starts or stops the face exposure steering to match the settings.
    func updateFaceExposure() {
        let wanted = settings.camera.image.manualExposure && settings.camera.image.exposeForFaces
        if !wanted {
            faceExposureTask?.cancel()
            faceExposureTask = nil
            pictureFaceFound = false
            return
        }
        guard faceExposureTask == nil else { return }
        faceExposureTask = Task { [weak self] in
            guard let self else { return }
            await self.withAnalysis {
                var level = self.settings.camera.image.exposureLevel
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    // Busy with something that moves the picture on purpose.
                    guard self.pictureActivity == nil else { continue }
                    let m = await self.measureCamera()
                    self.pictureFaceFound = m?.face != nil
                    let face = m?.face != nil ? m?.brightness : nil
                    if let next = CameraAssist.Exposure.next(level: level, faceBrightness: face, target: self.settings.camera.image.faceTarget) {
                        level = next
                        await self.ptz.setExposureLevel(next)
                    }
                }
            }
        }
    }

    // MARK: Focus on the speaker

    /// Sweeps the camera's manual focus and keeps the sharpest point (on the
    /// face if there is one, else the middle of the picture), then locks it
    /// for the current preset. About 8 seconds, so not while on air.
    func focusOnSpeaker() {
        guard pictureTask == nil else { return }
        guard !ptzStatus.onAir else {
            pictureMessage = "Focus while the camera isn't on air: the picture goes in and out of focus for a few seconds."
            return
        }
        pictureMessage = nil
        pictureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.pictureActivity = nil
                self.pictureTask = nil
            }
            await self.withAnalysis {
                self.pictureActivity = .focusing(progress: 0)
                let face = await self.measureCamera()?.face   // measure the same area throughout
                var sweep = CameraAssist.FocusSweep()
                while let position = sweep.nextPosition, !Task.isCancelled {
                    await self.ptz.setFocus(position)
                    try? await Task.sleep(for: .milliseconds(450))   // let the lens get there
                    guard let m = await self.measureCamera(faces: false, knownFace: face ?? Self.centreArea) else {
                        self.pictureMessage = "Couldn't see the camera picture."
                        return
                    }
                    sweep.record(sharpness: m.sharpness)
                    self.pictureActivity = .focusing(progress: Double(sweep.measured) / Double(CameraAssist.FocusSweep.totalMeasurements))
                }
                guard let best = sweep.best, !Task.isCancelled else { return }
                await self.ptz.setFocus(best)
                let preset = self.ptzStatus.activePreset
                self.update { s in
                    s.camera.image.focusLocked = true
                    if let preset, let i = s.camera.presets.firstIndex(where: { $0.id == preset }) {
                        s.camera.presets[i].focus = best
                    } else {
                        s.camera.image.focus = best
                    }
                }
                let target = face == nil ? "the middle of the picture" : "the face"
                let presetName = preset.flatMap { id in self.settings.camera.presets.first { $0.id == id }?.name }
                self.pictureMessage = "Focused on \(target)" + (presetName.map { " and saved it for \($0)." } ?? ".")
                Log.event("Camera", "Focus sweep: \(String(format: "%.3f", best)) on \(target)")
            }
        }
    }

    /// Where focus is judged without a face: the middle of the picture.
    static let centreArea = CGRect(x: 0.35, y: 0.25, width: 0.3, height: 0.5)

    // MARK: White balance from a white sheet

    /// With a white sheet held up in the middle of the picture, steers the
    /// camera's manual red and blue until the sheet is neutral, then keeps
    /// them (so the camera doesn't drift when coloured slides come up).
    func whiteBalanceFromSheet() {
        guard pictureTask == nil else { return }
        pictureMessage = nil
        pictureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.pictureActivity = nil
                self.pictureTask = nil
            }
            await self.withAnalysis {
                self.pictureActivity = .whiteBalance
                guard let first = await self.measureCamera(faces: false), CameraAssist.WhiteBalance.looksWhite(first.centreRGB) else {
                    self.pictureMessage = "Hold a white sheet of paper in the middle of the picture, filling about a fifth of it, and try again."
                    return
                }
                var red = self.settings.camera.image.red, blue = self.settings.camera.image.blue
                for _ in 0..<40 where !Task.isCancelled {
                    guard let m = await self.measureCamera(faces: false) else { break }
                    let step = CameraAssist.WhiteBalance.next(red: red, blue: blue, centre: m.centreRGB)
                    if step.done {
                        self.update { s in
                            s.camera.image.whiteBalance = .manual
                            s.camera.image.red = red
                            s.camera.image.blue = blue
                        }
                        self.pictureMessage = "White balance set and locked."
                        Log.event("Camera", "White balance from sheet: red \(String(format: "%.3f", red)), blue \(String(format: "%.3f", blue))")
                        return
                    }
                    red = step.red
                    blue = step.blue
                    await self.ptz.setWhiteBalance(red: red, blue: blue)
                    try? await Task.sleep(for: .milliseconds(350))
                }
                self.pictureMessage = "Couldn't get the sheet neutral. Check it's white and evenly lit, or use Auto."
            }
        }
    }

    func cancelPictureAssist() {
        pictureTask?.cancel()
    }
}
