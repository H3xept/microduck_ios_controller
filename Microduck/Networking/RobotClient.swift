import Foundation
import Synchronization

/// An error the app can show as is: English text plus the HTTP status when there was one.
nonisolated struct RobotError: LocalizedError, Sendable {
    let message: String
    var status: Int?
    /// `input_mode` from a rejected control reply, so the UI can still follow the pad mode.
    var inputMode: String?

    var errorDescription: String? { message }

    static func timedOut(_ what: String) -> RobotError { RobotError(message: "\(what) timed out.") }
}

/// HTTP access to the phone console that runs on the robot (`zero_web.py`, port 8091).
///
/// The server authorises a phone by an HttpOnly session cookie that `GET /api/mobile/hello`
/// sets. It also rejects `hello` unless the Host header is the robot's numeric IP, so the
/// client always addresses the robot by IP. The cookie is kept here and sent by hand:
/// the server marks it `SameSite=Strict`, and this keeps it out of shared cookie storage.
nonisolated final class RobotClient: Sendable {
    let host: String
    let port: Int
    let baseURL: URL
    /// The web console makes one random ID per page load; the app makes one per launch.
    let clientID: String
    private let session: URLSession
    private let cookie = Mutex<String?>(nil)

    init(host: String, port: Int = 8091) {
        self.host = host
        self.port = port
        baseURL = URL(string: "http://\(host):\(port)")!
        clientID = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    var hasSession: Bool { cookie.withLock { $0 != nil } }

    /// Opens a session. The reply names the robot's host name, addresses and whether it is
    /// in Wi-Fi setup (hotspot) mode.
    func hello() async throws -> JSON {
        let (json, response) = try await send(path: "/api/mobile/hello", body: nil, timeout: 6)
        if let header = response.value(forHTTPHeaderField: "Set-Cookie"),
           let pair = header.split(separator: ";").first, pair.hasPrefix("microduck_session=") {
            cookie.withLock { $0 = String(pair) }
        }
        return json
    }

    func get(_ path: String, timeout: TimeInterval = 12) async throws -> JSON {
        try await send(path: path, body: nil, timeout: timeout).0
    }

    func post(_ path: String, _ body: JSON, timeout: TimeInterval = 12) async throws -> JSON {
        try await send(path: path, body: body, timeout: timeout).0
    }

    /// A request carrying the session, for streams and the camera WebSocket.
    func authorizedRequest(path: String, timeout: TimeInterval = 15, origin: Bool = false) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: baseURL)!.absoluteURL, timeoutInterval: timeout)
        if let cookie = cookie.withLock({ $0 }) { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        // The camera relay accepts a phone only with Origin equal to http://<Host>.
        if origin { request.setValue("http://\(host):\(port)", forHTTPHeaderField: "Origin") }
        return request
    }

    func url(_ path: String) -> URL { URL(string: path, relativeTo: baseURL)!.absoluteURL }

    func lines(path: String, lastEventID: String? = nil) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var request = authorizedRequest(path: path, timeout: 60)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let lastEventID { request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID") }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RobotError(message: "The robot sent no HTTP reply.") }
        guard http.statusCode == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte); if body.count > 4096 { break } }
            throw Self.failure(status: http.statusCode, json: try? JSON(parsing: body))
        }
        return (bytes, http)
    }

    func data(path: String, timeout: TimeInterval = 12) async throws -> Data {
        let request = authorizedRequest(path: path, timeout: timeout)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.failure(status: status, json: try? JSON(parsing: data)) }
        return data
    }

    func webSocket(path: String) -> URLSessionWebSocketTask {
        session.webSocketTask(with: authorizedRequest(path: path, timeout: 20, origin: true))
    }

    private func send(path: String, body: JSON?, timeout: TimeInterval) async throws -> (JSON, HTTPURLResponse) {
        do {
            return try await sendOnce(path: path, body: body, timeout: timeout)
        } catch let error as RobotError where error.status == 401 && path != "/api/mobile/hello" {
            // The robot forgets sessions when its console restarts. Open a new one and retry once.
            _ = try await hello()
            return try await sendOnce(path: path, body: body, timeout: timeout)
        }
    }

    private func sendOnce(path: String, body: JSON?, timeout: TimeInterval) async throws -> (JSON, HTTPURLResponse) {
        var request = authorizedRequest(path: path, timeout: timeout)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.encoded()
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .timedOut { throw RobotError(message: "The robot did not answer in time.") }
            if error.code == .cancelled { throw CancellationError() }
            throw RobotError(message: "Cannot reach the robot. \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else { throw RobotError(message: "The robot sent no HTTP reply.") }
        let json: JSON
        do {
            json = data.isEmpty ? [:] : try JSON(parsing: data)
        } catch {
            throw RobotError(message: "The robot sent a reply the app cannot read (HTTP \(http.statusCode)).", status: http.statusCode)
        }
        // Same rule as the web console: a 2xx reply can still refuse with accepted=false or an
        // error, except status replies that carry `running`/`online` next to their error text.
        let refused = json["accepted"].bool == false
            || (json["error"].exists && !json["running"].exists && !json["online"].exists)
        if !(200..<300).contains(http.statusCode) || refused {
            if http.statusCode == 401 { cookie.withLock { $0 = nil } }
            throw Self.failure(status: http.statusCode, json: json)
        }
        return (json, http)
    }

    private static func failure(status: Int, json: JSON?) -> RobotError {
        let raw = json?["reason"].text ?? json?["error"].text ?? json?["message"].text
        let message = raw.map(ServerText.english) ?? "The robot answered HTTP \(status)."
        return RobotError(message: message, status: status, inputMode: json?["input_mode"].string)
    }
}
