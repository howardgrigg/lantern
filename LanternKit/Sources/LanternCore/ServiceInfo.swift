import Foundation

/// The next service, as returned by Lampstand's
/// `GET /api/live/next-service?location=city` (plan §5). Every field the
/// operator can see is also editable, so manual overrides use the same type.
public struct ServiceInfo: Codable, Sendable, Equatable {
    public struct Person: Codable, Sendable, Equatable {
        public var name: String
        public var role: String?
        public init(name: String, role: String? = nil) {
            self.name = name
            self.role = role
        }
    }

    /// A picture Lampstand hosts (public address), e.g. the series artwork.
    public struct Artwork: Codable, Sendable, Equatable {
        public var url: String
        public var width: Int?
        public var height: Int?
        public init(url: String, width: Int? = nil, height: Int? = nil) {
            self.url = url
            self.width = width
            self.height = height
        }
    }

    public struct YouTubeOverrides: Codable, Sendable, Equatable {
        public var title: String?
        public var description: String?
        public var privacy: String?
        public init(title: String? = nil, description: String? = nil, privacy: String? = nil) {
            self.title = title
            self.description = description
            self.privacy = privacy
        }
    }

    public var id: String
    public var location: String
    public var startsAt: Date
    public var title: String
    public var series: String?
    /// The series' square artwork.
    public var seriesArtwork: Artwork?
    /// The series' 16:9 artwork (the website banner); becomes the YouTube
    /// thumbnail, else the square one does.
    public var seriesArtworkWide: Artwork?
    public var passage: String?
    public var preacher: Person?
    public var serviceLeader: Person?
    public var team: String?
    public var youtube: YouTubeOverrides?

    public init(id: String, location: String, startsAt: Date, title: String, series: String? = nil, passage: String? = nil,
                preacher: Person? = nil, serviceLeader: Person? = nil, team: String? = nil, youtube: YouTubeOverrides? = nil,
                seriesArtwork: Artwork? = nil, seriesArtworkWide: Artwork? = nil) {
        self.id = id
        self.location = location
        self.startsAt = startsAt
        self.title = title
        self.series = series
        self.seriesArtwork = seriesArtwork
        self.seriesArtworkWide = seriesArtworkWide
        self.passage = passage
        self.preacher = preacher
        self.serviceLeader = serviceLeader
        self.team = team
        self.youtube = youtube
    }

    enum CodingKeys: String, CodingKey {
        case id, location, startsAt = "starts_at", title, series, seriesArtwork = "series_artwork", seriesArtworkWide = "series_artwork_wide", passage, preacher
        case serviceLeader = "service_leader", team, youtube
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(s, strategy: .iso8601) { return date }
            if let date = try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(s)"))
        }
        return d
    }

    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    /// Placeholder for when nothing has been fetched and nothing entered.
    public static func placeholder(now: Date = .now) -> ServiceInfo {
        ServiceInfo(id: "manual", location: "city", startsAt: Self.nextSunday10am(after: now), title: "Sunday Service")
    }

    public static func nextSunday10am(after date: Date, calendar: Calendar = .current) -> Date {
        var c = DateComponents()
        c.weekday = 1
        c.hour = 10
        c.minute = 0
        return calendar.nextDate(after: date, matching: c, matchingPolicy: .nextTime) ?? date
    }
}

/// Fills `{title}`, `{passage}`, `{preacher.name}`, `{series}`, `{date}`,
/// `{countdown}` and friends. Unknown placeholders are left as typed so a
/// mistake in a template is visible rather than silently empty. Separators
/// around an empty value are tidied: "{title} | {passage}" with no passage
/// gives just the title.
public struct TemplateRenderer: Sendable {
    public var service: ServiceInfo
    public var now: Date
    public var timeZone: TimeZone

    public init(service: ServiceInfo, now: Date = .now, timeZone: TimeZone = .current) {
        self.service = service
        self.now = now
        self.timeZone = timeZone
    }

    public func value(for key: String) -> String? {
        switch key {
        case "title": service.title
        case "series": service.series ?? ""
        case "passage": service.passage ?? ""
        case "preacher", "preacher.name": service.preacher?.name ?? ""
        case "preacher.role": service.preacher?.role ?? ""
        case "service_leader", "service_leader.name": service.serviceLeader?.name ?? ""
        case "team": service.team ?? ""
        case "location": service.location
        case "date": service.startsAt.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: timeZone))
        case "date.short": service.startsAt.formatted(Date.FormatStyle(timeZone: timeZone).day().month(.abbreviated).year())
        case "time": service.startsAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone))
        case "countdown": Self.countdown(from: now, to: service.startsAt)
        default: nil
        }
    }

    public func render(_ template: String) -> String {
        var out = ""
        var i = template.startIndex
        while i < template.endIndex {
            let ch = template[i]
            if ch == "{", let close = template[i...].firstIndex(of: "}") {
                let key = String(template[template.index(after: i)..<close])
                if let v = value(for: key) {
                    out += v
                } else {
                    out += template[i...close]
                }
                i = template.index(after: close)
            } else {
                out.append(ch)
                i = template.index(after: i)
            }
        }
        return Self.tidySeparators(out)
    }

    /// "MM:SS" before the start, "H:MM:SS" if an hour or more, and
    /// "Starting now" once it's time.
    public static func countdown(from now: Date, to start: Date) -> String {
        let remaining = Int(start.timeIntervalSince(now).rounded(.up))
        guard remaining > 0 else { return "Starting now" }
        let h = remaining / 3600, m = (remaining % 3600) / 60, s = remaining % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    static func tidySeparators(_ s: String) -> String {
        let seps = [" | ", " · ", " - ", " — ", ", "]
        var lines: [String] = []
        for line in s.components(separatedBy: "\n") {
            var parts: [String] = [line]
            var used: String?
            for sep in seps where line.contains(sep) {
                parts = line.components(separatedBy: sep)
                used = sep
                break
            }
            if let used {
                let kept = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                lines.append(kept.joined(separator: used))
            } else {
                lines.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        // Drop lines that ended up empty, e.g. a "{series}" line with no series.
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
