import CryptoKit
import Foundation
import LanternCore
import Network
import Synchronization

/// OAuth for native apps (RFC 8252) with PKCE (RFC 7636): open the browser,
/// receive the redirect on a one-off 127.0.0.1 port, swap the code for a
/// token. Used for both Lampstand and Google.
public struct PKCE: Sendable {
    public let verifier: String
    public let challenge: String
    public let state: String

    public init() {
        verifier = Self.random(64)
        challenge = Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        state = Self.random(24)
    }

    static func random(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var g = SystemRandomNumberGenerator()
        return String((0..<n).map { _ in chars[Int(g.next(upperBound: UInt64(chars.count)))] })
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public enum OAuthError: Error, LocalizedError, Equatable {
    case listenerFailed
    case cancelled
    case denied(String)
    case stateMismatch
    case timedOut
    case tokenExchange(String)

    public var errorDescription: String? {
        switch self {
        case .listenerFailed: "Couldn't listen for the sign-in reply."
        case .cancelled: "Sign-in was cancelled."
        case .denied(let why): "Sign-in was refused (\(why))."
        case .stateMismatch: "That sign-in reply wasn't for this attempt. Try again."
        case .timedOut: "Sign-in took too long. Try again."
        case .tokenExchange(let why): "Couldn't finish signing in: \(why)"
        }
    }
}

/// Listens on 127.0.0.1 for one redirect, then answers with a small page.
public final class LoopbackRedirect: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Lantern.OAuthLoopback")
    public private(set) var port: UInt16 = 0
    private var continuation: CheckedContinuation<URLComponents, any Error>?
    private let appName: String

    public init(appName: String = "Lantern") throws {
        self.appName = appName
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        do { listener = try NWListener(using: params) } catch { throw OAuthError.listenerFailed }
    }

    public var redirectURI: String { "http://127.0.0.1:\(port)/oauth" }

    /// Starts listening; returns once the port is known.
    public func start() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    self?.port = self?.listener.port?.rawValue ?? 0
                    c.resume()
                case .failed:
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    c.resume(throwing: OAuthError.listenerFailed)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            listener.start(queue: queue)
        }
    }

    /// Waits for the browser to arrive, up to `timeout`.
    public func waitForRedirect(timeout: Duration = .seconds(300)) async throws -> URLComponents {
        try await withThrowingTaskGroup(of: URLComponents.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { c in
                    self.queue.async { self.continuation = c }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw OAuthError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw OAuthError.timedOut }
            return first
        }
    }

    public func stop() {
        listener.cancel()
        queue.async { [self] in
            continuation?.resume(throwing: OAuthError.cancelled)
            continuation = nil
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                  let line = request.split(separator: "\r\n").first else {
                conn.cancel()
                return
            }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let comps = URLComponents(string: "http://127.0.0.1" + parts[1]),
                  comps.path == "/oauth" else {
                self.respond(conn, status: "404 Not Found", body: "Not found")
                return
            }
            let ok = comps.queryItems?.contains { $0.name == "code" } ?? false
            self.respond(conn, status: "200 OK", body: ok
                ? "<h2>\(self.appName) is signed in</h2><p>You can close this tab and go back to \(self.appName).</p>"
                : "<h2>Not signed in</h2><p>You can close this tab and try again in \(self.appName).</p>")
            self.continuation?.resume(returning: comps)
            self.continuation = nil
        }
    }

    private func respond(_ conn: NWConnection, status: String, body: String) {
        let html = "<!doctype html><meta charset=utf-8><title>\(appName)</title><body style=\"font: 16px -apple-system; padding: 3em\">\(body)"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }
}

/// Small helpers shared by the HTTP clients.
/// The browser half of an OAuth authorisation-code flow with PKCE, shared
/// by YouTube and Lampstand: listens on a loopback port, opens the browser at
/// the URL `makeURL` builds, waits for the redirect, checks it's ours and
/// returns the code. The token exchange is up to the caller. Repeated query
/// keys keep the first value rather than trapping.
enum BrowserAuthorization {
    /// `makeURL` gets the PKCE values and the redirect URI and returns the
    /// authorisation URL, or nil if it can't be built.
    static func run(makeURL: (PKCE, String) -> URL?, notConfigured: any Error,
                    open: @escaping @MainActor @Sendable (URL) -> Void) async throws -> (code: String, pkce: PKCE, redirectURI: String) {
        let pkce = PKCE()
        let loopback = try LoopbackRedirect()
        try await loopback.start()
        defer { loopback.stop() }
        guard let url = makeURL(pkce, loopback.redirectURI) else { throw notConfigured }
        await open(url)
        let reply = try await loopback.waitForRedirect()
        let items = Dictionary((reply.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard items["state"] == pkce.state else { throw OAuthError.stateMismatch }
        if let err = items["error"] { throw OAuthError.denied(err) }
        guard let code = items["code"] else { throw OAuthError.denied("no code") }
        return (code, pkce, loopback.redirectURI)
    }
}

enum HTTP {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    static func formBody(_ items: [String: String]) -> Data {
        var c = URLComponents()
        c.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    }
}
