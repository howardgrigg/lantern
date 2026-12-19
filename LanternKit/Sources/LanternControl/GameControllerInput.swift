import Foundation
import GameController
import LanternCore

/// Optional USB or Bluetooth game controller for smooth on-air camera moves
/// (plan §4.7). Off unless a controller is connected. Left stick pans and
/// tilts, right stick (vertical) zooms, A/B/X/Y recall the first four
/// presets, and the left shoulder returns to the active preset.
@MainActor
public final class GameControllerInput {
    public struct Handlers {
        public var move: (Double, Double) -> Void
        public var zoom: (Double) -> Void
        public var release: () -> Void
        public var preset: (Int) -> Void
        public var returnToPreset: () -> Void
        public init(move: @escaping (Double, Double) -> Void, zoom: @escaping (Double) -> Void, release: @escaping () -> Void,
                    preset: @escaping (Int) -> Void, returnToPreset: @escaping () -> Void) {
            self.move = move
            self.zoom = zoom
            self.release = release
            self.preset = preset
            self.returnToPreset = returnToPreset
        }
    }

    public private(set) var controllerName: String?
    private var handlers: Handlers?
    private var timer: Timer?
    private var wasMoving = false
    private var observers: [any NSObjectProtocol] = []
    public var enabled = true

    public init() {}

    public func start(_ handlers: Handlers) {
        self.handlers = handlers
        GCController.shouldMonitorBackgroundEvents = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.attach() }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlers?.release()
                self?.attach()
            }
        })
        attach()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func attach() {
        guard let pad = GCController.controllers().first?.extendedGamepad else {
            controllerName = nil
            return
        }
        controllerName = GCController.controllers().first?.vendorName ?? "Game controller"
        let buttons = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY]
        for (i, b) in buttons.enumerated() {
            b.pressedChangedHandler = { [weak self] _, _, pressed in
                if pressed, self?.enabled == true { self?.handlers?.preset(i) }
            }
        }
        pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed, self?.enabled == true { self?.handlers?.returnToPreset() }
        }
    }

    private func poll() {
        guard enabled, let pad = GCController.controllers().first?.extendedGamepad, let handlers else { return }
        let dead = 0.12
        func dz(_ v: Float) -> Double { abs(Double(v)) < dead ? 0 : Double(v) }
        let x = dz(pad.leftThumbstick.xAxis.value), y = dz(pad.leftThumbstick.yAxis.value)
        let z = dz(pad.rightThumbstick.yAxis.value)
        let moving = x != 0 || y != 0 || z != 0
        if moving {
            handlers.move(x, y)
            handlers.zoom(z)
        } else if wasMoving {
            handlers.release()
        }
        wasMoving = moving
    }
}
