import Foundation

/// One server-sent event.
nonisolated struct ServerEvent: Sendable, Equatable {
    var id: String?
    var event: String?
    var data: String
}

/// Incremental `text/event-stream` parser. Feed it raw bytes; it returns finished events.
/// A blank line ends an event; comment lines (`: keepalive`) are skipped.
nonisolated struct EventStreamParser: Sendable {
    private var line = [UInt8]()
    private var dataLines = [String]()
    private var id: String?
    private var event: String?

    mutating func feed(_ byte: UInt8) -> ServerEvent? {
        guard byte == UInt8(ascii: "\n") else {
            line.append(byte)
            return nil
        }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty { return dispatch() }
        let text = String(decoding: line, as: UTF8.self)
        if text.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            value = text[text.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(text)
            value = ""
        }
        switch field {
        case "data": dataLines.append(String(value))
        case "id": id = String(value)
        case "event": event = String(value)
        default: break
        }
        return nil
    }

    private mutating func dispatch() -> ServerEvent? {
        defer { dataLines.removeAll(); event = nil }
        guard !dataLines.isEmpty else { return nil }
        return ServerEvent(id: id, event: event, data: dataLines.joined(separator: "\n"))
    }
}

extension RobotClient {
    /// Streams events from an SSE endpoint until the server closes it or the task is cancelled.
    nonisolated func events(path: String, lastEventID: String? = nil) -> AsyncThrowingStream<ServerEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, _) = try await lines(path: path, lastEventID: lastEventID)
                    var parser = EventStreamParser()
                    for try await byte in bytes {
                        if let event = parser.feed(byte) { continuation.yield(event) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
