import Foundation
@testable import LanternControl
import LanternCore
import Testing

@Suite struct VISCATests {
    @Test func panTiltBytes() {
        #expect(VISCA.panTilt(pan: 1, tilt: 0) == [0x81, 0x01, 0x06, 0x01, 0x18, 0x01, 0x02, 0x03, 0xFF])
        #expect(VISCA.panTilt(pan: -0.5, tilt: 1) == [0x81, 0x01, 0x06, 0x01, 0x0C, 0x14, 0x01, 0x01, 0xFF])
        #expect(VISCA.panTilt(pan: 0, tilt: -1) == [0x81, 0x01, 0x06, 0x01, 0x01, 0x14, 0x03, 0x02, 0xFF])
        #expect(VISCA.stop == [0x81, 0x01, 0x06, 0x01, 0x01, 0x01, 0x03, 0x03, 0xFF])
    }

    @Test func zoomAndPresets() {
        #expect(VISCA.zoom(1) == [0x81, 0x01, 0x04, 0x07, 0x27, 0xFF])
        #expect(VISCA.zoom(-1) == [0x81, 0x01, 0x04, 0x07, 0x37, 0xFF])
        #expect(VISCA.zoom(0) == [0x81, 0x01, 0x04, 0x07, 0x00, 0xFF])
        #expect(VISCA.recallPreset(2) == [0x81, 0x01, 0x04, 0x3F, 0x02, 0x02, 0xFF])
        #expect(VISCA.storePreset(1) == [0x81, 0x01, 0x04, 0x3F, 0x01, 0x01, 0xFF])
    }

    @Test func ipFraming() {
        let f = VISCA.ipFrame([0x81, 0x01, 0x04, 0x07, 0x00, 0xFF], sequence: 0x0102_0304)
        #expect(f == [0x01, 0x00, 0x00, 0x06, 0x01, 0x02, 0x03, 0x04, 0x81, 0x01, 0x04, 0x07, 0x00, 0xFF])
    }

    @Test func replies() {
        #expect(VISCA.parseReply([0x90, 0x41, 0xFF]) == .ack)
        #expect(VISCA.parseReply([0x90, 0x51, 0xFF]) == .completion)
        #expect(VISCA.parseReply([0x90, 0x60, 0x02, 0xFF]) == .error(0x02))
        #expect(VISCA.parseReply([0x01, 0x11, 0x00, 0x03, 0, 0, 0, 1, 0x90, 0x41, 0xFF]) == .ack)
    }

    @Test func speedCurveIsFineNearCentre() {
        #expect(PTZControl.curve(0.1) < 0.02)
        #expect(PTZControl.curve(1) == 1)
        #expect(PTZControl.curve(-0.5) == -0.25)
    }
}

@Suite struct MIDITests {
    @Test func parsesNoteOnProgramAndCC() {
        // MIDI 1.0 channel voice in UMP: type 2, group 0.
        let noteOn: UInt32 = 0x2090_3C64       // ch1 note 60 vel 100
        let noteOff: UInt32 = 0x2080_3C00
        let zeroVel: UInt32 = 0x2090_3C00
        let program: UInt32 = 0x20C1_0500      // ch2 program 5
        let cc: UInt32 = 0x20B2_107F           // ch3 CC16 127
        let events = MIDIParser.events(fromUMP: [noteOn, noteOff, zeroVel, program, cc])
        #expect(events.count == 3)
        #expect(events[0].0 == MIDITrigger(channel: 1, type: .note, number: 60))
        #expect(events[1].0 == MIDITrigger(channel: 2, type: .programChange, number: 5))
        #expect(events[2].0 == MIDITrigger(channel: 3, type: .controlChange, number: 16))
        #expect(events[2].1 == 127)
    }

    @Test func mappingLookup() {
        let mappings = [
            MIDIMapping(trigger: MIDITrigger(channel: 1, type: .note, number: 60), action: .scene(.band)),
            MIDIMapping(trigger: MIDITrigger(channel: 1, type: .controlChange, number: 20), action: .transition(.fade)),
        ]
        let e = MIDIEvent(trigger: MIDITrigger(channel: 1, type: .note, number: 60), value: 100, sourceName: "x", at: .now)
        #expect(MIDIParser.action(for: e, in: mappings) == .scene(.band))
        let low = MIDIEvent(trigger: MIDITrigger(channel: 1, type: .controlChange, number: 20), value: 10, sourceName: "x", at: .now)
        #expect(MIDIParser.action(for: low, in: mappings) == nil)
    }
}

@Suite struct CameraAssistTests {
    /// A pretend camera: brightness rises with the exposure level.
    func faceBrightness(level: Double, scene: Double) -> Double { min(1, max(0, scene + (level - 0.5) * 0.8)) }

    @Test func exposureSettlesOnTheTargetSlowly() {
        var level = 0.5
        var steps = 0
        let scene = 0.3   // a dim face
        while let next = CameraAssist.Exposure.next(level: level, faceBrightness: faceBrightness(level: level, scene: scene), target: 0.5) {
            #expect(abs(next - level) <= CameraAssist.Exposure.maxStep + 1e-9)
            level = next
            steps += 1
            if steps > 200 { break }
        }
        #expect(abs(faceBrightness(level: level, scene: scene) - 0.5) <= CameraAssist.Exposure.deadBand)
        #expect(steps > 5)   // gently, not in one jump
    }

    @Test func exposureHoldsWithoutAFace() {
        #expect(CameraAssist.Exposure.next(level: 0.5, faceBrightness: nil, target: 0.5) == nil)
        #expect(CameraAssist.Exposure.next(level: 0.5, faceBrightness: 0.51, target: 0.5) == nil)
    }

    @Test func whiteBalanceNeutralisesAWarmSheet() {
        // Pretend camera: the gains scale red and blue; the room light is warm.
        var red = 0.5, blue = 0.5
        func sheet() -> SIMD3<Double> { SIMD3(0.6 * (red / 0.5) * 1.3, 0.6, 0.6 * (blue / 0.5) * 0.75) }
        var done = false
        for _ in 0..<60 where !done {
            let s = CameraAssist.WhiteBalance.next(red: red, blue: blue, centre: sheet())
            red = s.red
            blue = s.blue
            done = s.done
        }
        #expect(done)
        let c = sheet()
        #expect(abs(c.x / c.y - 1) < 0.03 && abs(c.z / c.y - 1) < 0.03)
        #expect(red < 0.5 && blue > 0.5)
        #expect(!CameraAssist.WhiteBalance.looksWhite(SIMD3(0.05, 0.05, 0.05)))
        #expect(!CameraAssist.WhiteBalance.looksWhite(SIMD3(0.6, 0.2, 0.1)))
    }

    @Test func focusSweepFindsTheSharpestPoint() {
        let truth = 0.63
        var sweep = CameraAssist.FocusSweep()
        while let p = sweep.nextPosition {
            sweep.record(sharpness: exp(-pow((p - truth) / 0.08, 2)))
        }
        #expect(sweep.isFinished)
        #expect(abs((sweep.best ?? 0) - truth) < 0.02)
        #expect(sweep.measured <= CameraAssist.FocusSweep.totalMeasurements)
    }
}

@Suite struct VISCAPictureTests {
    @Test func pictureCommandBytes() {
        #expect(VISCA.brightness(1) == [0x81, 0x01, 0x04, 0x4D, 0x00, 0x00, 0x01, 0x0F, 0xFF])
        #expect(VISCA.whiteBalanceMode(.manual) == [0x81, 0x01, 0x04, 0x35, 0x05, 0xFF])
        #expect(VISCA.redGain(1) == [0x81, 0x01, 0x04, 0x43, 0x00, 0x00, 0x0F, 0x0F, 0xFF])
        #expect(VISCA.focusPosition(0) == [0x81, 0x01, 0x04, 0x48, 0x01, 0x00, 0x00, 0x00, 0xFF])
        #expect(VISCA.focusPosition(1) == [0x81, 0x01, 0x04, 0x48, 0x0F, 0x00, 0x00, 0x00, 0xFF])
    }
}
