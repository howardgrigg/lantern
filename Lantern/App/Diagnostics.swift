import Darwin
import Foundation
import LanternCore
import MetricKit

/// Crash and hang diagnostics (plan §7.4) and the memory watermark (§7.3,
/// §7.6). MetricKit hands over crash, hang and CPU-exception reports on the
/// next launch; they're saved as JSON next to the logs so a post-Sunday
/// review has them without needing Xcode.
final class Diagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = Diagnostics()

    static var folder: URL { Log.folder.appending(path: "Diagnostics") }

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            let crashes = p.crashDiagnostics?.count ?? 0
            let hangs = p.hangDiagnostics?.count ?? 0
            save(p.jsonRepresentation(), name: "diagnostic")
            Log.event("Diagnostics", "MetricKit report: \(crashes) crash(es), \(hangs) hang(s) since \(p.timeStampBegin.formatted())")
        }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads { save(p.jsonRepresentation(), name: "metrics") }
    }

    private func save(_ data: Data, name: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "-")
        try? data.write(to: Self.folder.appending(path: "\(stamp) \(name).json"))
        // Keep the folder small: the newest 30 reports.
        if let files = try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.creationDateKey]), files.count > 30 {
            let sorted = files.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for old in sorted.prefix(files.count - 30) { try? fm.removeItem(at: old) }
        }
    }

    /// The process's memory footprint in MB (what Activity Monitor shows).
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }
}

/// Memory watermark: a baseline once Lantern has settled, a log line every
/// 10 minutes, and a warning if it grows by more than 1 GB (a leak worth
/// acting on: everything that should grow, like the recording's index, is
/// tens of MB per service).
struct MemoryWatermark {
    private(set) var baselineMB: Double?
    private(set) var peakMB: Double = 0
    private var warned = false

    static let settleSeconds = 300
    static let warnGrowthMB = 1024.0

    /// Called once a second. Returns a warning message the first time
    /// growth crosses the threshold.
    mutating func sample(second: Int) -> String? {
        guard second % 10 == 0 else { return nil }
        let mb = Diagnostics.footprintMB()
        guard mb > 0 else { return nil }
        peakMB = max(peakMB, mb)
        if baselineMB == nil, second >= Self.settleSeconds { baselineMB = mb }
        if second % 600 == 0 {
            Log.event("Memory", String(format: "%.0f MB (baseline %@, peak %.0f MB)", mb, baselineMB.map { String(format: "%.0f MB", $0) } ?? "not set yet", peakMB))
        }
        guard let base = baselineMB, !warned, mb > base + Self.warnGrowthMB else { return nil }
        warned = true
        Log.event("Memory", String(format: "Memory grew from %.0f to %.0f MB", base, mb), level: .error)
        return String(format: "Lantern is using a lot of memory (%.1f GB). It's still working; after the service, quit and reopen it, and let whoever looks after Lantern know.", mb / 1024)
    }
}
