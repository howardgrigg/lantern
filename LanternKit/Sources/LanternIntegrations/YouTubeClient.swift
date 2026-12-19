import Foundation
import LanternCore

public enum YouTubeError: Error, LocalizedError, Equatable {
    case notConfigured
    case notSignedIn
    case signInExpired
    case quotaExceeded
    case liveStreamingNotEnabled
    case api(Int, String)
    case network(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Add the Google OAuth client ID in Settings › Stream."
        case .notSignedIn: "Sign in to YouTube in Settings › Stream."
        case .signInExpired: "The YouTube sign-in has expired. Sign in again in Settings › Stream."
        case .quotaExceeded: "YouTube's daily API quota is used up. Lantern will stream with the saved stream key; set the title on YouTube by hand."
        case .liveStreamingNotEnabled: "Live streaming isn't enabled on this YouTube channel."
        case .api(let code, let m): "YouTube answered \(code): \(m)"
        case .network(let m): "Couldn't reach YouTube: \(m)"
        case .badResponse(let m): "YouTube's answer couldn't be read: \(m)"
        }
    }

    /// Errors where retrying won't help and the app should fall back to
    /// stream-key-only mode.
    public var shouldFallBack: Bool {
        switch self {
        case .quotaExceeded, .notConfigured, .notSignedIn, .signInExpired, .liveStreamingNotEnabled: true
        default: false
        }
    }
}

/// The persistent stream (one reusable stream key) and a broadcast for each
/// service (plan §4.8).
public struct YouTubeStreamInfo: Sendable, Equatable, Codable {
    public var id: String
    public var streamKey: String
    public var ingestURL: String
    public var backupIngestURL: String
}

/// What YouTube says about the incoming stream (liveStreams.status).
public struct YouTubeStreamHealth: Sendable, Equatable {
    /// "active", "inactive", "ready", "error"…
    public var streamStatus: String
    /// "good", "ok", "bad", "noData".
    public var health: String
    /// YouTube's own description of the most serious issue, if any.
    public var issue: String?

    public init(streamStatus: String, health: String, issue: String? = nil) {
        self.streamStatus = streamStatus
        self.health = health
        self.issue = issue
    }

    public var isReceiving: Bool { streamStatus == "active" && health != "noData" }
    public var summary: String {
        switch health {
        case "good": "YouTube is receiving: good"
        case "ok": "YouTube is receiving: OK"
        case "bad": "YouTube is receiving, but reports problems"
        default: streamStatus == "active" ? "YouTube is waiting for data" : "YouTube isn't receiving anything"
        }
    }
}

public struct YouTubeBroadcast: Sendable, Equatable, Codable {
    public var id: String
    public var title: String
    public var scheduledStart: Date?
    public var lifeCycleStatus: String
    public var privacy: String
    public var watchURL: URL? { URL(string: "https://www.youtube.com/watch?v=\(id)") }
    public var studioURL: URL? { URL(string: "https://studio.youtube.com/video/\(id)/livestreaming") }
}

/// YouTube Data API v3 for live: OAuth 2.0 for an installed app (loopback
/// redirect + PKCE), the refresh token in the Keychain.
///
/// Broadcasts are created with `enableAutoStart = true` and
/// `enableAutoStop = false` (plan §4.8): if auto-stop were on, a network
/// blip or an app restart could end the broadcast, and an ended broadcast
/// can't be resumed. End is explicit: `complete(broadcastID:)`.
public actor YouTubeClient {
    static let authURL = "https://accounts.google.com/o/oauth2/v2/auth"
    static let tokenURL = "https://oauth2.googleapis.com/token"
    static let api = "https://www.googleapis.com/youtube/v3"
    static let scope = "https://www.googleapis.com/auth/youtube"
    /// The title of our reusable liveStream, so we find it again.
    public static let streamTitle = "Lantern (reusable)"

    private var clientID: String
    private var accessToken: String?
    private var accessExpiry: Date = .distantPast

    public init(clientID: String) { self.clientID = clientID }
    public func update(clientID new: String) {
        if new != clientID { accessToken = nil }
        clientID = new
    }

    public var isSignedIn: Bool { Secrets.get(.youtubeRefreshToken) != nil }

    // MARK: Sign in

    public func signIn(open: @escaping @MainActor @Sendable (URL) -> Void) async throws {
        guard !clientID.isEmpty else { throw YouTubeError.notConfigured }
        let clientID = clientID
        let (code, pkce, redirectURI) = try await BrowserAuthorization.run(makeURL: { pkce, redirectURI in
            var c = URLComponents(string: Self.authURL)
            c?.queryItems = [
                .init(name: "client_id", value: clientID), .init(name: "redirect_uri", value: redirectURI),
                .init(name: "response_type", value: "code"), .init(name: "scope", value: Self.scope),
                .init(name: "state", value: pkce.state), .init(name: "code_challenge", value: pkce.challenge),
                .init(name: "code_challenge_method", value: "S256"), .init(name: "access_type", value: "offline"),
                .init(name: "prompt", value: "consent"),
            ]
            return c?.url
        }, notConfigured: YouTubeError.notConfigured, open: open)

        var form = ["code": code, "client_id": clientID, "code_verifier": pkce.verifier,
                    "redirect_uri": redirectURI, "grant_type": "authorization_code"]
        if let secret = Secrets.get(.googleClientSecret), !secret.isEmpty { form["client_secret"] = secret }
        let token = try await tokenRequest(form)
        guard let refresh = token.refresh_token else { throw OAuthError.tokenExchange("Google didn't return a refresh token") }
        Secrets.set(refresh, for: .youtubeRefreshToken)
        accessToken = token.access_token
        accessExpiry = .now.addingTimeInterval(Double(token.expires_in ?? 3600) - 60)
    }

    public func signOut() {
        Secrets.set(nil, for: .youtubeRefreshToken)
        accessToken = nil
    }

    struct TokenReply: Decodable {
        let access_token: String
        let expires_in: Int?
        let refresh_token: String?
    }

    private func tokenRequest(_ form: [String: String]) async throws -> TokenReply {
        var req = URLRequest(url: URL(string: Self.tokenURL) ?? URL(fileURLWithPath: "/"))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = HTTP.formBody(form)
        let (data, code) = try await raw(req)
        guard (200..<300).contains(code) else {
            struct E: Decodable { let error: String?; let error_description: String? }
            let e = try? JSONDecoder().decode(E.self, from: data)
            if e?.error == "invalid_grant" { throw YouTubeError.signInExpired }
            throw OAuthError.tokenExchange(e?.error_description ?? e?.error ?? "HTTP \(code)")
        }
        guard let t = try? JSONDecoder().decode(TokenReply.self, from: data) else { throw YouTubeError.badResponse("token") }
        return t
    }

    private func token() async throws -> String {
        if let accessToken, accessExpiry > .now { return accessToken }
        guard !clientID.isEmpty else { throw YouTubeError.notConfigured }
        guard let refresh = Secrets.get(.youtubeRefreshToken) else { throw YouTubeError.notSignedIn }
        var form = ["refresh_token": refresh, "client_id": clientID, "grant_type": "refresh_token"]
        if let secret = Secrets.get(.googleClientSecret), !secret.isEmpty { form["client_secret"] = secret }
        let t = try await tokenRequest(form)
        accessToken = t.access_token
        accessExpiry = .now.addingTimeInterval(Double(t.expires_in ?? 3600) - 60)
        return t.access_token
    }

    // MARK: Stream (reusable key, created once)

    public func persistentStream() async throws -> YouTubeStreamInfo {
        let list = try await call("GET", "liveStreams", query: ["part": "id,snippet,cdn,contentDetails", "mine": "true", "maxResults": "50"])
        if let items = list["items"] as? [[String: Any]] {
            for item in items {
                let snippet = item["snippet"] as? [String: Any]
                if snippet?["title"] as? String == Self.streamTitle, let info = Self.streamInfo(item) { return info }
            }
        }
        let body: [String: Any] = [
            "snippet": ["title": Self.streamTitle, "description": "Reusable stream key used by Lantern every week."],
            "cdn": ["ingestionType": "rtmp", "frameRate": "variable", "resolution": "variable"],
            "contentDetails": ["isReusable": true],
        ]
        let created = try await call("POST", "liveStreams", query: ["part": "id,snippet,cdn,contentDetails"], body: body)
        guard let info = Self.streamInfo(created) else { throw YouTubeError.badResponse("liveStream") }
        return info
    }

    static func streamInfo(_ item: [String: Any]) -> YouTubeStreamInfo? {
        guard let id = item["id"] as? String, let cdn = item["cdn"] as? [String: Any],
              let ingest = cdn["ingestionInfo"] as? [String: Any], let key = ingest["streamName"] as? String else { return nil }
        // Prefer the RTMPS addresses.
        let primary = ingest["rtmpsIngestionAddress"] as? String ?? ingest["ingestionAddress"] as? String ?? ""
        let backup = ingest["rtmpsBackupIngestionAddress"] as? String ?? ingest["backupIngestionAddress"] as? String ?? ""
        return YouTubeStreamInfo(id: id, streamKey: key, ingestURL: primary, backupIngestURL: backup)
    }

    // MARK: Broadcasts

    /// Finds this service's broadcast (by the id we created last time, or
    /// the same title on the same day), or creates one, and binds it to the
    /// stream. Safe to call repeatedly: it never makes a duplicate.
    public func prepareBroadcast(title: String, description: String, scheduledStart: Date, privacy: YouTubePrivacy,
                                 streamID: String, knownID: String? = nil) async throws -> YouTubeBroadcast {
        if let knownID, let b = try await broadcast(id: knownID), ["created", "ready", "testing", "live", "testStarting", "liveStarting"].contains(b.lifeCycleStatus) {
            if b.title != title || b.privacy != privacy.rawValue {
                try await update(broadcastID: b.id, title: title, description: description, scheduledStart: scheduledStart, privacy: privacy)
            }
            if b.lifeCycleStatus != "live" { _ = try await bind(broadcastID: b.id, streamID: streamID) }
            return try await broadcast(id: b.id) ?? b
        }
        let upcoming = try await call("GET", "liveBroadcasts", query: [
            "part": "id,snippet,status,contentDetails", "broadcastStatus": "upcoming", "broadcastType": "all", "maxResults": "25",
        ])
        let cal = Calendar.current
        for item in (upcoming["items"] as? [[String: Any]]) ?? [] {
            guard let b = Self.broadcast(item), b.title == title,
                  let start = b.scheduledStart, cal.isDate(start, inSameDayAs: scheduledStart) else { continue }
            let boundStream = (item["contentDetails"] as? [String: Any])?["boundStreamId"] as? String
            if boundStream != streamID { _ = try await bind(broadcastID: b.id, streamID: streamID) }
            return b
        }

        let body: [String: Any] = [
            "snippet": ["title": String(title.prefix(100)), "description": String(description.prefix(5000)),
                        "scheduledStartTime": scheduledStart.ISO8601Format()],
            "status": ["privacyStatus": privacy.rawValue, "selfDeclaredMadeForKids": false],
            "contentDetails": ["enableAutoStart": true, "enableAutoStop": false, "enableDvr": true,
                               "latencyPreference": "normal", "monitorStream": ["enableMonitorStream": false]],
        ]
        let created = try await call("POST", "liveBroadcasts", query: ["part": "id,snippet,status,contentDetails"], body: body)
        guard let b = Self.broadcast(created) else { throw YouTubeError.badResponse("liveBroadcast") }
        _ = try await bind(broadcastID: b.id, streamID: streamID)
        return b
    }

    /// Change the title, description, start time and privacy of a broadcast.
    public func update(broadcastID: String, title: String, description: String, scheduledStart: Date, privacy: YouTubePrivacy) async throws {
        let body: [String: Any] = [
            "id": broadcastID,
            "snippet": ["title": String(title.prefix(100)), "description": String(description.prefix(5000)),
                        "scheduledStartTime": scheduledStart.ISO8601Format()],
            "status": ["privacyStatus": privacy.rawValue, "selfDeclaredMadeForKids": false],
        ]
        _ = try await call("PUT", "liveBroadcasts", query: ["part": "id,snippet,status"], body: body)
    }

    /// Is YouTube actually receiving our stream? (1 quota unit per call.)
    public func streamHealth(streamID: String) async throws -> YouTubeStreamHealth {
        let r = try await call("GET", "liveStreams", query: ["part": "status", "id": streamID])
        guard let item = (r["items"] as? [[String: Any]])?.first, let status = item["status"] as? [String: Any] else {
            throw YouTubeError.badResponse("liveStreams.status")
        }
        let health = status["healthStatus"] as? [String: Any] ?? [:]
        let issues = (health["configurationIssues"] as? [[String: Any]]) ?? []
        let worst = issues.first { $0["severity"] as? String == "error" } ?? issues.first
        return YouTubeStreamHealth(streamStatus: status["streamStatus"] as? String ?? "",
                                   health: health["status"] as? String ?? "noData",
                                   issue: worst?["reason"] as? String ?? worst?["description"] as? String)
    }

    public func bind(broadcastID: String, streamID: String) async throws -> [String: Any] {
        try await call("POST", "liveBroadcasts/bind", query: ["id": broadcastID, "streamId": streamID, "part": "id,contentDetails"])
    }

    public func broadcast(id: String) async throws -> YouTubeBroadcast? {
        let r = try await call("GET", "liveBroadcasts", query: ["part": "id,snippet,status", "id": id])
        return ((r["items"] as? [[String: Any]]) ?? []).first.flatMap(Self.broadcast)
    }

    /// End the broadcast on YouTube (after we stop sending).
    public func complete(broadcastID: String) async throws {
        _ = try await call("POST", "liveBroadcasts/transition", query: ["broadcastStatus": "complete", "id": broadcastID, "part": "status"])
    }

    static func broadcast(_ item: [String: Any]) -> YouTubeBroadcast? {
        guard let id = item["id"] as? String else { return nil }
        let snippet = item["snippet"] as? [String: Any] ?? [:]
        let status = item["status"] as? [String: Any] ?? [:]
        let start = (snippet["scheduledStartTime"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
        return YouTubeBroadcast(id: id, title: snippet["title"] as? String ?? "", scheduledStart: start,
                                lifeCycleStatus: status["lifeCycleStatus"] as? String ?? "", privacy: status["privacyStatus"] as? String ?? "")
    }

    // MARK: Thumbnail

    /// Makes a 16:9 thumbnail from square series artwork (see
    /// `YouTubeThumbnail`) and sets it on the broadcast. YouTube only allows
    /// custom thumbnails on verified channels; otherwise this throws `.api(403…)`.
    public func setThumbnail(broadcastID: String, artworkURL: URL) async throws {
        let artwork: Data
        do {
            let (data, response) = try await HTTP.session.data(from: artworkURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw YouTubeError.badResponse("series artwork") }
            artwork = data
        } catch let e as YouTubeError {
            throw e
        } catch {
            throw YouTubeError.network(error.localizedDescription)
        }
        guard let jpeg = YouTubeThumbnail.make(from: artwork) else { throw YouTubeError.badResponse("series artwork isn't a picture") }
        var c = URLComponents(string: "https://www.googleapis.com/upload/youtube/v3/thumbnails/set")
        c?.queryItems = [URLQueryItem(name: "videoId", value: broadcastID)]
        guard let url = c?.url else { throw YouTubeError.badResponse("URL") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        req.httpBody = jpeg
        _ = try await send(req, path: "thumbnails/set")
    }

    // MARK: HTTP

    private func call(_ method: String, _ path: String, query: [String: String], body: [String: Any]? = nil) async throws -> [String: Any] {
        var c = URLComponents(string: "\(Self.api)/\(path)")
        c?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = c?.url else { throw YouTubeError.badResponse("URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await send(req, path: path)
    }

    /// Sends an authorised request (refreshing the token once on a 401) and
    /// returns the JSON reply.
    private func send(_ request: URLRequest, path: String) async throws -> [String: Any] {
        var req = request
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var (data, code) = try await raw(req)
        if code == 401 {
            // Access token expired early: refresh once and retry.
            accessToken = nil
            req.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
            (data, code) = try await raw(req)
        }
        guard (200..<300).contains(code) else { throw Self.apiError(code, data) }
        if data.isEmpty { return [:] }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw YouTubeError.badResponse(path) }
        return obj
    }

    static func apiError(_ code: Int, _ data: Data) -> YouTubeError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let err = obj?["error"] as? [String: Any]
        let message = err?["message"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: code)
        let reasons = ((err?["errors"] as? [[String: Any]]) ?? []).compactMap { $0["reason"] as? String }
        if reasons.contains(where: { $0 == "quotaExceeded" || $0 == "rateLimitExceeded" || $0 == "dailyLimitExceeded" }) {
            return .quotaExceeded
        }
        if reasons.contains("liveStreamingNotEnabled") { return .liveStreamingNotEnabled }
        if code == 401 { return .signInExpired }
        return .api(code, message)
    }

    private func raw(_ req: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await HTTP.session.data(for: req)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw YouTubeError.network(error.localizedDescription)
        }
    }
}
