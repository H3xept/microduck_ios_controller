import Foundation
import Testing
@testable import Microduck

struct ProtocolTests {
    /// The robot rejects `seq` unless `type(seq) is int`, so a whole number must not serialize as `12.0`.
    @Test func wholeNumbersEncodeAsIntegers() throws {
        let body: JSON = ["seq": 12, "volume": .number(60), "lx": 0.5]
        let text = String(decoding: try body.encoded(), as: UTF8.self)
        #expect(text.contains("\"seq\":12") && !text.contains("12.0"))
        #expect(text.contains("\"volume\":60"))
        #expect(text.contains("\"lx\":0.5"))
    }

    @Test func booleansStayBooleansAfterParsing() throws {
        let json = try JSON(parsing: Data(#"{"accepted":true,"volume":1}"#.utf8))
        #expect(json["accepted"].bool == true)
        #expect(json["volume"].int == 1)
        #expect(json["volume"].bool == nil)
    }

    /// Mirrors the robot's framing: CRLF line ends, keepalive comments, an `event: audio` row
    /// without an id, and a data field split over two lines.
    @Test func eventStreamParserSplitsRows() {
        let raw = ": keepalive\r\n\r\nid: 7\r\ndata: {\"a\":1}\r\n\r\nevent: audio\ndata: x\ndata: y\n\n"
        var parser = EventStreamParser()
        let events = raw.utf8.compactMap { parser.feed($0) }
        #expect(events == [
            ServerEvent(id: "7", event: nil, data: "{\"a\":1}"),
            ServerEvent(id: "7", event: "audio", data: "x\ny"),
        ])
    }

    /// Reply audio arrives as raw 24 kHz PCM16; the replay player needs a valid WAV header.
    @Test func wavHeaderDescribesPCM() {
        let pcm = Data(repeating: 1, count: 480)
        let wav = AIStore.wav(pcm: pcm, rate: 24000)
        #expect(wav.count == 44 + 480)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        let rate = wav.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let size = wav.subdata(in: 40..<44).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        #expect(UInt32(littleEndian: rate) == 24000)
        #expect(UInt32(littleEndian: size) == 480)
    }
}
