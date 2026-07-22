import Foundation
import Testing
@testable import SSEyeCore

@Suite("Incremental WHATWG SSE parser")
struct SSEParserTests {
    @Test("fixture covers BOM, comments, fields, and multiline data")
    func parsesStandardFixture() throws {
        let input = try Data(contentsOf: fixtureURL("whatwg-standard.sse"))
        let expected = try JSONDecoder().decode(
            [SSEEvent].self,
            from: Data(contentsOf: fixtureURL("whatwg-standard.expected.json"))
        )
        var parser = SSEParser()
        let events = try parser.append(input)

        #expect(events == expected)
        #expect(parser.retryMilliseconds == 1_500)
        #expect(parser.lastEventID == "evt-42")
        #expect(try parser.finish() == .complete)
    }

    @Test("CRLF, LF, and CR are line endings")
    func supportsAllLineEndings() throws {
        let input = Data("data: one\rdata: two\r\nid: x\n\r".utf8)
        let result = try parse([input])
        #expect(result.events == [SSEEvent(event: "message", data: "one\ntwo", lastEventID: "x")])
        #expect(result.termination == .complete)
    }

    @Test("every byte offset split is equivalent to one-shot parsing")
    func everyTwoChunkSplitIsEquivalent() throws {
        let input = try Data(contentsOf: fixtureURL("whatwg-standard.sse"))
        let expected = try parse([input])

        for offset in 0...input.count {
            let actual = try parse([Data(input.prefix(offset)), Data(input.dropFirst(offset))])
            #expect(actual.events == expected.events, "events split at byte offset \(offset)")
            #expect(actual.retry == expected.retry, "retry split at byte offset \(offset)")
            #expect(actual.termination == expected.termination, "termination split at byte offset \(offset)")
        }
    }

    @Test("deterministic random chunking is equivalent")
    func deterministicRandomSplitsAreEquivalent() throws {
        let input = try Data(contentsOf: fixtureURL("whatwg-standard.sse"))
        let expected = try parse([input])
        var generator = LCG(seed: 0x5eed_cafe)

        for iteration in 0..<256 {
            var chunks: [Data] = []
            var offset = 0
            while offset < input.count {
                let remaining = input.count - offset
                let length = min(remaining, Int(generator.next() % 11) + 1)
                chunks.append(input.subdata(in: offset..<(offset + length)))
                offset += length
            }
            let actual = try parse(chunks)
            #expect(actual.events == expected.events, "random partition \(iteration)")
            #expect(actual.retry == expected.retry, "random retry partition \(iteration)")
            #expect(actual.termination == expected.termination, "random EOF partition \(iteration)")
        }
    }

    @Test("a multibyte scalar may span every constituent byte")
    func multibyteScalarAcrossChunks() throws {
        let input = Data("data: A你🙂Z\n\n".utf8)
        let expected = [SSEEvent(event: "message", data: "A你🙂Z", lastEventID: "")]

        for offset in 0...input.count {
            #expect(try parse([Data(input.prefix(offset)), Data(input.dropFirst(offset))]).events == expected)
        }
    }

    @Test("field grammar handles no colon, one optional space, unknown fields, and id rules")
    func parsesFieldGrammar() throws {
        let input = Data("unknown: ignored\nevent\ndata:  leading\nid: valid\nid: invalid\0ignored\nretry: 12x\nretry: 42\n\n".utf8)
        var parser = SSEParser()
        let events = try parser.append(input)

        #expect(events == [SSEEvent(event: "message", data: " leading", lastEventID: "valid")])
        #expect(parser.retryMilliseconds == 42)
    }

    @Test("empty blocks and comment-only blocks do not dispatch")
    func ignoresBlocksWithoutData() throws {
        var parser = SSEParser()
        let events = try parser.append(Data("\n: heartbeat\n\nevent: named\nid: only\n\n".utf8))

        #expect(events.isEmpty)
        #expect(parser.lastEventID == "only")
    }

    @Test("event type is reset even when a block has no data")
    func resetsEventTypeAfterNonDispatchingBlock() throws {
        let result = try parse([Data("event: stale\n\ndata: next\n\n".utf8)])
        #expect(result.events == [SSEEvent(event: "message", data: "next", lastEventID: "")])
    }

    @Test("EOF does not synthesize an event and reports bounded evidence")
    func reportsTruncatedPendingInput() throws {
        let input = try Data(contentsOf: fixtureURL("eof-pending.sse"))
        var parser = SSEParser()
        #expect(try parser.append(input).isEmpty)

        guard case let .truncated(evidence) = try parser.finish() else {
            Issue.record("expected truncated termination")
            return
        }
        #expect(evidence.pendingByteCount == input.count)
        #expect(evidence.hasPendingFields)
        #expect(String(describing: evidence).contains("synthetic pending value") == false)
    }

    @Test("invalid UTF-8 is an explicit terminal error without raw bytes")
    func rejectsInvalidUTF8() throws {
        var parser = SSEParser()
        let bytes = Data([0x64, 0x61, 0x74, 0x61, 0x3a, 0x20, 0xff, 0x0a])

        #expect(throws: SSEParserError.invalidUTF8(byteOffset: 0)) {
            try parser.append(bytes)
        }
        #expect(throws: SSEParserError.parserTerminated) {
            try parser.append(Data("data: ignored\n\n".utf8))
        }
        #expect(String(describing: parser.failure).contains("sk-") == false)
    }

    @Test("line size is bounded across chunks")
    func rejectsOverlongLineAndStopsBuffering() throws {
        var parser = SSEParser(maximumLineBytes: 8)

        _ = try parser.append(Data("data: 12".utf8))
        #expect(throws: SSEParserError.lineTooLong(limit: 8, byteOffset: 0)) {
            try parser.append(Data("3".utf8))
        }
        #expect(parser.bufferedByteCount == 0)
        #expect(throws: SSEParserError.parserTerminated) {
            try parser.append(Data(repeating: 0x61, count: 1_000))
        }
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("many individually valid lines cannot grow a pending event without bound")
    func rejectsOverlargePendingEvent() throws {
        var parser = SSEParser(maximumLineBytes: 16, maximumEventBytes: 20)

        _ = try parser.append(Data("data: a\ndata: b\n".utf8))
        #expect(throws: SSEParserError.eventTooLarge(limit: 20, byteOffset: 20)) {
            try parser.append(Data("data: c\n".utf8))
        }
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("finish validates an incomplete UTF-8 sequence")
    func invalidUTF8AtEOF() throws {
        var parser = SSEParser()
        _ = try parser.append(Data([0x64, 0x61, 0x74, 0x61, 0x3a, 0x20, 0xe4, 0xbd]))

        #expect(throws: SSEParserError.invalidUTF8(byteOffset: 0)) {
            try parser.finish()
        }
    }

    private func parse(_ chunks: [Data]) throws -> (events: [SSEEvent], retry: Int?, termination: SSEStreamTermination) {
        var parser = SSEParser()
        var events: [SSEEvent] = []
        for chunk in chunks {
            events += try parser.append(chunk)
        }
        return (events, parser.retryMilliseconds, try parser.finish())
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "fixtures/sse/\(name)")
    }
}

private struct LCG {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
