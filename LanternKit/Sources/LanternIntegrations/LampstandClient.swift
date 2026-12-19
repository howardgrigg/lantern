import Foundation
import LanternCore

public enum LampstandError: Error, LocalizedError, Equatable {
    case notConfigured
    case notConnected
    case reconnect(String)
    case http(Int, String)
    case badResponse(String)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Enter Lampstand's address in Settings › Lampstand."
        case .notConnected: "Lantern isn't connected to Lampstand. Connect in Settings › Lampstand."
        case .reconnect(let m): "Lampstand asks to connect again: \(m)"
        case .http(let code, let m): "Lampstand answered \(code): \(m)"
        case .badResponse(let m): "Lampstand's answer couldn't be read: \(m)"
        case .network(let m): "Couldn't reach Lampstand: \(m)"
        }
    }
}

/// Fetches the next service from Lampstand (plan §4.8, §5).
///
/// Lampstand's app API lives under /api/v1 and is connected once per Mac with
/// PKCE, exactly as DeChaff does (Lampstand ADR 0051), so Lantern follows the
/// same pattern: `connect()` opens the browser and keeps the key in the
/// Keychain. A key pasted by hand also works.
///
/// It asks `GET /api/v1/live/next-service?location=…` first (the endpoint in
/// docs/LAMPSTAND_ENDPOINT.md). Until Lampstand has it, a 404 falls back to
/// the existing `GET /api/v1/sermons/sunday/{date}` for the coming Sunday,
/// with a 10 am start.
public actor LampstandClient {
    public struct Config: Sendable, Equatable {
        public var baseURL: String
        public var location: String
        public init(baseURL: String, location: String) {
            self.baseURL = baseURL
            self.location = location
        }
    }

    private var config: Config
    public init(config: Config) { self.config = config }
    public func update(config new: Config) { config = new }

    public static var cacheURL: URL { LanternSettings.defaultFolder.appending(path: "service-cache.json") }

    var base: URL? {
        var s = config.baseURL.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix("/") { s.removeLast() }
        guard FieldValidation.isValidHTTPURL(s) else { return nil }
        return URL(string: s)
    }

    // MARK: Connect (PKCE, loopback)

    public struct Connection: Sendable, Equatable {
        public var name: String
    }

    /// Opens the browser for the person to choose Connect, then stores the key.
    /// `open` is called on the main actor with the URL to show.
    public func connect(deviceName: String, open: @escaping @MainActor @Sendable (URL) -> Void) async throws -> Connection {
        guard let base else { throw LampstandError.notConfigured }
        let (code, pkce, redirectURI) = try await BrowserAuthorization.run(makeURL: { pkce, redirectURI in
            var c = URLComponents(url: base.appending(path: "connect"), resolvingAgainstBaseURL: false)
            c?.queryItems = [
                .init(name: "app", value: "Lantern"), .init(name: "device", value: deviceName),
                .init(name: "redirect_uri", value: redirectURI), .init(name: "state", value: pkce.state),
                .init(name: "code_challenge", value: pkce.challenge), .init(name: "code_challenge_method", value: "S256"),
                // No scope: Lampstand's default ("sermons") covers the Sunday plan
                // fallback; docs/LAMPSTAND_ENDPOINT.md proposes the same ability
                // for live/next-service so existing keys keep working.
            ]
            return c?.url
        }, notConfigured: LampstandError.notConfigured, open: open)

        var req = URLRequest(url: base.appending(path: "api/v1/connect/token"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "code": code, "code_verifier": pkce.verifier, "redirect_uri": redirectURI,
        ])
        let data = try await send(req)
        struct TokenReply: Decodable { let token: String; let name: String? }
        guard let token = try? JSONDecoder().decode(TokenReply.self, from: data) else {
            throw LampstandError.badResponse("no key in the reply")
        }
        Secrets.set(token.token, for: .lampstandToken)
        return Connection(name: token.name ?? "")
    }

    public func disconnect() { Secrets.set(nil, for: .lampstandToken) }

    // MARK: Next service

    public func nextService(now: Date = .now) async throws -> ServiceInfo {
        guard let base else { throw LampstandError.notConfigured }
        guard Secrets.get(.lampstandToken) != nil else { throw LampstandError.notConnected }
        var c = URLComponents(url: base.appending(path: "api/v1/live/next-service"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "location", value: config.location)]
        guard let url = c?.url else { throw LampstandError.notConfigured }
        do {
            let data = try await send(authorised(url))
            do {
                let service = try ServiceInfo.decoder().decode(ServiceInfo.self, from: data)
                cache(service)
                return service
            } catch {
                throw LampstandError.badResponse(error.localizedDescription)
            }
        } catch LampstandError.http(404, _) {
            let service = try await sundayFallback(base: base, now: now)
            cache(service)
            return service
        }
    }

    /// The existing Sunday-plan endpoint, shaped into a ServiceInfo.
    func sundayFallback(base: URL, now: Date) async throws -> ServiceInfo {
        let start = Self.upcomingServiceStart(after: now)
        let day = start.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let data = try await send(authorised(base.appending(path: "api/v1/sermons/sunday/\(day)")))
        struct Sunday: Decodable {
            let date: String?
            let title: String?
            let passage: String?
            let series: String?
            let preacher: String?
            let series_artwork: ServiceInfo.Artwork?   // swiftlint:disable:this identifier_name
            let series_artwork_wide: ServiceInfo.Artwork?   // swiftlint:disable:this identifier_name
        }
        guard let s = try? JSONDecoder().decode(Sunday.self, from: data) else { throw LampstandError.badResponse("Sunday plan") }
        return ServiceInfo(id: "sunday_\(day)_\(config.location)", location: config.location, startsAt: start,
                           title: s.title ?? "Sunday Service", series: s.series, passage: s.passage,
                           preacher: s.preacher.map { .init(name: $0) }, seriesArtwork: s.series_artwork,
                           seriesArtworkWide: s.series_artwork_wide)
    }

    /// Today at 10:00 if that's still ahead (or under three hours ago, so a
    /// relaunch mid-service still gets today), else next Sunday 10:00.
    static func upcomingServiceStart(after now: Date, calendar: Calendar = .current) -> Date {
        if calendar.component(.weekday, from: now) == 1,
           let today10 = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: now),
           now.timeIntervalSince(today10) < 3 * 3600 {
            return today10
        }
        return ServiceInfo.nextSunday10am(after: now, calendar: calendar)
    }

    public static func cached() -> ServiceInfo? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? ServiceInfo.decoder().decode(ServiceInfo.self, from: data)
    }

    private func cache(_ s: ServiceInfo) {
        guard let data = try? ServiceInfo.encoder().encode(s) else { return }
        try? AtomicFile.write(data, to: Self.cacheURL, keepBackup: false)
    }

    // MARK: HTTP

    private func authorised(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = Secrets.get(.lampstandToken) { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return req
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await HTTP.session.data(for: req)
        } catch {
            throw LampstandError.network(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            struct Err: Decodable { let message: String?; let reconnect: Bool? }
            let err = try? JSONDecoder().decode(Err.self, from: data)
            let message = err?.message ?? HTTPURLResponse.localizedString(forStatusCode: code)
            if err?.reconnect == true || code == 401 { throw LampstandError.reconnect(message) }
            throw LampstandError.http(code, message)
        }
        return data
    }
}
