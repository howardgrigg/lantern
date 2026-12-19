// M0 spike 1: NDI receive from the camera, showing frame rate and size.
//
//   swift run spike-ndi                 # list sources for 5 s
//   swift run spike-ndi "CAMERA (PTZ)"  # receive for 30 s and report fps
//
// Needs the NDI runtime (NDI Tools) installed.
import Foundation
import LanternCore
import LanternSources

let args = CommandLine.arguments.dropFirst()
do {
    let runtime = try NDIRuntime.load()
    print("NDI runtime \(runtime.versionString) at \(runtime.path)")
} catch {
    print("✗ \(error.localizedDescription)")
    exit(1)
}

guard let name = args.first else {
    print("Looking for NDI sources for 5 s…")
    let names = try await NDIFinder.discover(seconds: 5)
    if names.isEmpty { print("No sources found.") }
    for n in names { print("  • \(n)") }
    exit(0)
}

let source = NDISource(config: .init(sourceName: name))
let reporter = HealthReporter { state, detail in print("[\(Date.now.formatted(date: .omitted, time: .standard))] \(state) \(detail ?? "")") }
do {
    try await source.start(reporter: reporter)
} catch {
    print("✗ \(error.localizedDescription)")
    exit(1)
}
var last = 0
for second in 1...30 {
    try await Task.sleep(for: .seconds(1))
    let s = source.currentStats
    print(String(format: "%2ds  %dx%d  %d fps  signal=%@", second, s.width, s.height, s.framesReceived - last, "\(source.signal)"))
    last = s.framesReceived
}
await source.stop()
