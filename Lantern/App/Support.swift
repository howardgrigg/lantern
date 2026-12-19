import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Upload speed check for preflight (plan §7.5), using macOS's built-in
/// `networkQuality` tool so there's no server to run.
enum UploadTest {
    /// Upload capacity in Mbps, or nil if it couldn't be measured.
    static func measure() async -> Double? {
        await Task.detached(priority: .utility) { () -> Double? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
            p.arguments = ["-u", "-c", "-M", "15"]   // upload only, JSON, at most 15 s
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let bps = (obj["ul_throughput"] as? NSNumber)?.doubleValue else { return nil }
            return bps / 1_000_000
        }.value
    }
}

enum ImageFile {
    static func writePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}
