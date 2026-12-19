// M0 spike 3: ScreenCaptureKit capture of display 2 while Proclaim runs.
//
//   swift run spike-screen               # first non-main display
//   swift run spike-screen "DELL U2720Q" # by name
//
// Reports frames per second and saves a still to /tmp/lantern-slide.png.
import CoreGraphics
import Foundation
import ImageIO
import LanternCore
import LanternSources
import UniformTypeIdentifiers

let displays = await ScreenSource.displays()
for d in displays { print("  • \(d.label)\(d.isMain ? " (main)" : "")") }
if !ScreenSource.hasPermission {
    print("Screen Recording permission is needed; asking…")
    ScreenSource.requestPermission()
}
let name = CommandLine.arguments.dropFirst().first ?? ""
let source = ScreenSource(config: .init(displayName: name, fps: 25))
do {
    try await source.start(reporter: HealthReporter { s, d in print("\(s) \(d ?? "")") })
} catch {
    print("✗ \(error.localizedDescription)")
    exit(1)
}
for second in 1...20 {
    try await Task.sleep(for: .seconds(1))
    print("\(second)s signal=\(source.signal) last frame \(String(format: "%.2f", source.mailbox.secondsSinceLastFrame ?? -1)) s ago")
}
if let f = source.latestFrame(), let img = PixelBuffers.image(from: f.pixelBuffer),
   let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "/tmp/lantern-slide.png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
    print("Saved /tmp/lantern-slide.png")
}
await source.stop()
