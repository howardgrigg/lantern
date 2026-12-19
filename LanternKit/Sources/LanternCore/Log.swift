import Foundation
import os

/// Structured logging: `os.Logger` for Console.app, plus a rotating plain-text
/// file in ~/Library/Logs/Lantern/ for post-Sunday review (plan §7.6).
public enum Log {
    public static let subsystem = "nz.co.cityonahill.Lantern"

    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    public static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/Lantern", directoryHint: .isDirectory)
    }

    /// The file sink. Writes happen on a utility queue, never the caller's.
    public static let file = FileLogSink(folder: folder)

    /// Log to both os_log and the file.
    public static func event(_ category: String, _ message: String, level: OSLogType = .default) {
        logger(category).log(level: level, "\(message, privacy: .public)")
        file.write(category: category, message: message)
    }
}

public final class FileLogSink: Sendable {
    private let folder: URL
    private let queue = DispatchQueue(label: "Lantern.FileLog", qos: .utility)
    private let maxBytes: Int
    private let keep: Int
    private nonisolated(unsafe) var handle: FileHandle?
    private nonisolated(unsafe) var written = 0

    public init(folder: URL, maxBytes: Int = 10_000_000, keep: Int = 10) {
        self.folder = folder
        self.maxBytes = maxBytes
        self.keep = keep
    }

    public var currentFile: URL { folder.appending(path: "Lantern.log") }

    public func write(category: String, message: String) {
        let line = "\(Date.now.ISO8601Format(.iso8601.time(includingFractionalSeconds: true))) [\(category)] \(message)\n"
        queue.async { [self] in
            guard let data = line.data(using: .utf8) else { return }
            if handle == nil { open() }
            guard let handle else { return }
            do {
                try handle.write(contentsOf: data)
                written += data.count
                if written > maxBytes { rotate() }
            } catch {
                self.handle = nil
            }
        }
    }

    private func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = currentFile
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        for i in stride(from: keep - 1, through: 1, by: -1) {
            let from = folder.appending(path: "Lantern.\(i).log")
            let to = folder.appending(path: "Lantern.\(i + 1).log")
            try? fm.removeItem(at: to)
            try? fm.moveItem(at: from, to: to)
        }
        try? fm.moveItem(at: currentFile, to: folder.appending(path: "Lantern.1.log"))
        written = 0
    }
}
