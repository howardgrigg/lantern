import Foundation

/// The live-state journal (plan §7.4): while live, a small file written every
/// few seconds so a relaunch after a crash can offer "Resume stream".
public struct LiveJournal: Codable, Sendable, Equatable {
    public var live: Bool
    public var broadcastID: String?
    public var sceneID: SceneID
    public var recordingPath: String?
    public var wentLiveAt: Date
    public var updatedAt: Date
    public var streamKeyOnly: Bool

    public init(live: Bool, broadcastID: String?, sceneID: SceneID, recordingPath: String?, wentLiveAt: Date,
                updatedAt: Date = .now, streamKeyOnly: Bool) {
        self.live = live
        self.broadcastID = broadcastID
        self.sceneID = sceneID
        self.recordingPath = recordingPath
        self.wentLiveAt = wentLiveAt
        self.updatedAt = updatedAt
        self.streamKeyOnly = streamKeyOnly
    }

    public static var url: URL { LanternSettings.defaultFolder.appending(path: "live-journal.json") }

    public func write(to url: URL = LiveJournal.url) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(self) else { return }
        try? AtomicFile.write(data, to: url, keepBackup: false)
    }

    public static func read(from url: URL = LiveJournal.url) -> LiveJournal? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(LiveJournal.self, from: data)
    }

    public static func clear(at url: URL = LiveJournal.url) {
        try? FileManager.default.removeItem(at: url)
    }

    /// A journal still marked live means we didn't end cleanly. Only offer to
    /// resume if it's recent: a stale journal from last week is ignored.
    public func shouldOfferResume(now: Date = .now) -> Bool {
        live && now.timeIntervalSince(updatedAt) < 30 * 60
    }
}

/// Per-service session report (plan §7.6), saved after End.
public struct SessionReport: Codable, Sendable {
    public struct BitrateSample: Codable, Sendable {
        public var at: Date
        public var kbps: Int
        public init(at: Date, kbps: Int) {
            self.at = at
            self.kbps = kbps
        }
    }

    public var serviceTitle: String
    public var broadcastID: String?
    public var startedAt: Date
    public var endedAt: Date
    public var reconnects: Int
    public var droppedFrames: Int
    public var totalFrames: Int
    public var bitrate: [BitrateSample]
    public var faults: [FaultRecord]
    public var recordingFiles: [String]
    /// Peak memory footprint while live, and times the encoder was rebuilt.
    public var peakMemoryMB: Int?
    public var encoderRestarts: Int?
    /// Integrated loudness of the stream (after levelling), LUFS.
    public var streamLoudnessLUFS: Double?

    public init(serviceTitle: String, broadcastID: String?, startedAt: Date, endedAt: Date, reconnects: Int,
                droppedFrames: Int, totalFrames: Int, bitrate: [BitrateSample], faults: [FaultRecord], recordingFiles: [String]) {
        self.serviceTitle = serviceTitle
        self.broadcastID = broadcastID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.reconnects = reconnects
        self.droppedFrames = droppedFrames
        self.totalFrames = totalFrames
        self.bitrate = bitrate
        self.faults = faults
        self.recordingFiles = recordingFiles
    }

    public var uptime: TimeInterval { endedAt.timeIntervalSince(startedAt) }

    public var summary: String {
        let pct = totalFrames > 0 ? Double(droppedFrames) / Double(totalFrames) * 100 : 0
        var lines = [
            "Lantern session report — \(serviceTitle)",
            "Live \(startedAt.formatted(date: .abbreviated, time: .shortened)) to \(endedAt.formatted(date: .omitted, time: .shortened))",
            "Uptime: \(Duration.seconds(uptime).formatted(.time(pattern: .hourMinuteSecond)))",
            "Reconnects: \(reconnects)",
            String(format: "Dropped frames: %d of %d (%.3f%%)", droppedFrames, totalFrames, pct),
        ]
        if let minKbps = bitrate.map(\.kbps).min(), let maxKbps = bitrate.map(\.kbps).max() {
            lines.append("Bitrate: \(minKbps)–\(maxKbps) kbps")
        }
        if let encoderRestarts, encoderRestarts > 0 { lines.append("Encoder restarts: \(encoderRestarts)") }
        if let peakMemoryMB { lines.append("Peak memory: \(peakMemoryMB) MB") }
        if let streamLoudnessLUFS { lines.append(String(format: "Stream loudness: %.1f LUFS", streamLoudnessLUFS)) }
        lines.append("Faults: \(faults.count)")
        for f in faults {
            let rec = f.recoveryTime.map { String(format: "recovered in %.1f s", $0) } ?? "not recovered"
            lines.append("  • \(f.at.formatted(date: .omitted, time: .standard)) \(f.component): \(f.message) — \(rec)")
        }
        if !recordingFiles.isEmpty {
            lines.append("Recording:")
            lines += recordingFiles.map { "  • \($0)" }
        }
        return lines.joined(separator: "\n")
    }

    public func save(in folder: URL = Log.folder) throws -> URL {
        let stamp = startedAt.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let base = folder.appending(path: "Session \(stamp) \(UUID().uuidString.prefix(4))")
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try e.encode(self).write(to: base.appendingPathExtension("json"))
        let txt = base.appendingPathExtension("txt")
        try Data(summary.utf8).write(to: txt)
        return txt
    }
}

/// One line of the preflight checklist (plan §6, §7.5).
public struct PreflightItem: Sendable, Identifiable, Equatable {
    public enum Status: Sendable, Equatable { case pending, pass, warn, fail }
    public var id: String
    public var title: String
    public var status: Status
    public var detail: String
    /// A hard item blocks Go Live when it fails; a soft one only warns.
    public var hard: Bool

    public init(id: String, title: String, status: Status = .pending, detail: String = "", hard: Bool) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
        self.hard = hard
    }
}

public extension Array where Element == PreflightItem {
    var blocksGoLive: Bool { contains { $0.hard && $0.status == .fail } }
}
