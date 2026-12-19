import Foundation

/// Config files are written atomically (temp file, then rename), keeping the
/// previous version as `<name>.bak` (plan §6.2, §7.3).
public enum AtomicFile {
    public static func backupURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".bak")
    }

    public static func write(_ data: Data, to url: URL, keepBackup: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temp)
        if keepBackup, fm.fileExists(atPath: url.path) {
            let backup = backupURL(for: url)
            try? fm.removeItem(at: backup)
            try? fm.copyItem(at: url, to: backup)
        }
        // rename(2) is atomic on the same volume.
        if rename(temp.path, url.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "rename failed (\(code))"])
        }
    }
}

/// The result of loading a validated JSON file with fallbacks.
public struct LoadResult<Value: Sendable>: Sendable {
    public enum Origin: Sendable, Equatable { case file, backup, defaults }
    public var value: Value
    public var origin: Origin
    /// What was wrong with the copies we skipped, for showing to the user.
    public var problems: [String]
}

public enum ValidatedJSON {
    /// Loads `url`; if it's missing, unreadable or invalid, tries the backup
    /// ("last known good"), then the defaults. Never throws (plan §7.3:
    /// never crash on config).
    public static func load<T: Codable & Sendable>(
        _ type: T.Type, from url: URL, defaults: T, mergeOverDefaults: Bool = false, validate: (T) -> [String]
    ) -> LoadResult<T> {
        var problems: [String] = []
        for (candidate, origin) in [(url, LoadResult<T>.Origin.file), (AtomicFile.backupURL(for: url), .backup)] {
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            do {
                var data = try Data(contentsOf: candidate)
                if mergeOverDefaults { data = try merged(data, over: defaults) }
                let value = try JSONDecoder().decode(T.self, from: data)
                let issues = validate(value)
                if issues.isEmpty { return LoadResult(value: value, origin: origin, problems: problems) }
                problems.append("\(candidate.lastPathComponent): " + issues.prefix(5).joined(separator: "; "))
            } catch {
                problems.append("\(candidate.lastPathComponent): \(Self.describe(error))")
            }
        }
        return LoadResult(value: defaults, origin: .defaults, problems: problems)
    }

    /// Lays the file's JSON over the encoded defaults, so a key added in a
    /// later version (or deleted by hand) takes its default instead of making
    /// the whole file invalid.
    static func merged<T: Encodable>(_ data: Data, over defaults: T) throws -> Data {
        let base = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(defaults))
        let file = try JSONSerialization.jsonObject(with: data)
        return try JSONSerialization.data(withJSONObject: deepMerge(base, file))
    }

    static func deepMerge(_ base: Any, _ over: Any) -> Any {
        guard let b = base as? [String: Any], let o = over as? [String: Any] else { return over }
        var out = b
        for (k, v) in o { out[k] = b[k].map { deepMerge($0, v) } ?? v }
        return out
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case DecodingError.dataCorrupted(let c): "not valid JSON (\(c.debugDescription))"
        case DecodingError.keyNotFound(let key, let c):
            "missing \"\(key.stringValue)\" at \(c.codingPath.map(\.stringValue).joined(separator: "."))"
        case DecodingError.typeMismatch(_, let c), DecodingError.valueNotFound(_, let c):
            "wrong value at \(c.codingPath.map(\.stringValue).joined(separator: ".")): \(c.debugDescription)"
        default: error.localizedDescription
        }
    }
}

public extension SceneDocument {
    static func load(from url: URL) -> LoadResult<SceneDocument> {
        ValidatedJSON.load(SceneDocument.self, from: url, defaults: .standard) { $0.validate().map(\.description) }
    }

    /// Validates, then writes atomically with a backup.
    func save(to url: URL) throws {
        let issues = validate()
        guard issues.isEmpty else { throw SceneSaveError.invalid(issues) }
        try AtomicFile.write(try ValidatedJSON.encode(self), to: url)
    }
}

public enum SceneSaveError: Error, LocalizedError {
    case invalid([ValidationIssue])
    public var errorDescription: String? {
        switch self {
        case .invalid(let issues): "The layout can't be saved: " + issues.map(\.description).joined(separator: "; ")
        }
    }
}
