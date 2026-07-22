import Foundation
import XCTest
@testable import SSEyeCore

final class AnthropicMessagesAdapterTests: XCTestCase {
    func testRequestContractNormalizesMessagesSystemToolsAndRedactedHeaders() throws {
        let body = try fixtureData("messages-request.json")
        let request = try AnthropicMessagesAdapter.parseRequest(
            redactedBody: body,
            redactedHeaders: ["anthropic-version": "2023-06-01", "x-api-key": "[REDACTED]"]
        )

        XCTAssertEqual(request.system.map(\.value), ["You are a synthetic test assistant."])
        XCTAssertEqual(request.messages.map(\.role), ["user", "assistant"])
        XCTAssertEqual(request.messages[0].content.first?.value, "What is the weather?")
        XCTAssertEqual(request.tools.first?.name, "get_weather")
        XCTAssertEqual(request.headers.first(where: { $0.name == "x-api-key" })?.value, "[REDACTED]")
        XCTAssertEqual(request.redactedRaw?.value, String(decoding: body, as: UTF8.self))
        XCTAssertEqual(request.system.first?.source.kind, .providerReported)
    }

    func testStreamContractNormalizesTextToolCompletionAndUsageRevisions() throws {
        var adapter = AnthropicMessagesAdapter()
        let records = try fixtureRecords("messages-stream.json")
        let events = try records.flatMap { try adapter.normalize($0.event, rawEventID: $0.id, chunkSequence: $0.chunk) }

        XCTAssertEqual(events.map(\.type), [
            .usageUpdated, .blockStarted, .textDelta, .blockCompleted,
            .blockStarted, .toolCallDelta, .toolCallDelta, .blockCompleted,
            .usageUpdated, .completed,
        ])
        XCTAssertEqual(events[2].delta?.value, "Sunny")
        XCTAssertEqual(events[2].source.rawEventID, "a2")
        XCTAssertEqual(events[2].source.chunkSequence, 12)
        XCTAssertEqual(events[7].delta?.value, "{\"city\":\"Paris\"}")

        let firstUsage = events[0].usage
        XCTAssertEqual(firstUsage?.revision, 1)
        XCTAssertEqual(firstUsage?.inputTokens?.value, 12)
        XCTAssertEqual(firstUsage?.outputTokens?.value, 1)
        XCTAssertEqual(firstUsage?.cacheReadTokens?.value, 7)
        XCTAssertEqual(firstUsage?.cacheCreationTokens?.value, 3)

        let revisedUsage = events[8].usage
        XCTAssertEqual(revisedUsage?.revision, 2)
        XCTAssertEqual(revisedUsage?.inputTokens?.value, 12)
        XCTAssertEqual(revisedUsage?.outputTokens?.value, 9)
        XCTAssertEqual(revisedUsage?.cacheReadTokens?.value, 7)
        XCTAssertEqual(revisedUsage?.cacheCreationTokens?.value, 3)
        XCTAssertEqual(adapter.currentUsage, revisedUsage)
    }

    func testPartialJSONIsNotValidatedUntilBlockStop() throws {
        var adapter = AnthropicMessagesAdapter()
        let records = try fixtureRecords("messages-edge-events.json")

        _ = try adapter.normalize(records[0].event, rawEventID: records[0].id, chunkSequence: records[0].chunk)
        let partial = try adapter.normalize(records[1].event, rawEventID: records[1].id, chunkSequence: records[1].chunk)
        XCTAssertEqual(partial.map(\.type), [.toolCallDelta])

        let stopped = try adapter.normalize(records[2].event, rawEventID: records[2].id, chunkSequence: records[2].chunk)
        XCTAssertEqual(stopped.map(\.type), [.error, .blockCompleted])
        XCTAssertEqual(stopped[0].delta?.value, "anthropic.malformed_tool_input")
        XCTAssertNil(stopped[0].redactedRaw)
        XCTAssertFalse(String(describing: stopped).contains("sk-test-redacted"))
    }

    func testUnknownAndProviderErrorPreserveOnlySuppliedRedactedRaw() throws {
        var adapter = AnthropicMessagesAdapter()
        let records = try fixtureRecords("messages-edge-events.json")
        let unknown = try adapter.normalize(records[3].event, rawEventID: records[3].id, chunkSequence: records[3].chunk)
        let error = try adapter.normalize(records[4].event, rawEventID: records[4].id, chunkSequence: records[4].chunk)

        XCTAssertEqual(unknown.single?.type, .unknown)
        XCTAssertTrue(unknown.single?.redactedRaw?.value.contains("safe-redacted-value") == true)
        XCTAssertEqual(error.single?.type, .error)
        XCTAssertTrue(error.single?.redactedRaw?.value.contains("Synthetic overload") == true)
    }

    func testMalformedEventJSONReturnsTypedErrorWithoutPayload() {
        var adapter = AnthropicMessagesAdapter()
        let secret = "sk-test-redacted-malformed"
        let event = SSEEvent(event: "message_start", data: "{\"secret\":\"(secret)", lastEventID: "")

        XCTAssertThrowsError(try adapter.normalize(event, rawEventID: "bad", chunkSequence: 99)) { error in
            XCTAssertEqual(error as? AnthropicAdapterError, .malformedJSON(scope: .event))
            XCTAssertFalse(String(describing: error).contains(secret))
        }
    }

    func testSchemaErrorIsTypedAndDoesNotEchoRawData() {
        var adapter = AnthropicMessagesAdapter()
        let secret = "sk-test-redacted-schema"
        let event = SSEEvent(
            event: "content_block_delta",
            data: "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text_secret\":\"(secret)\"}}",
            lastEventID: ""
        )

        XCTAssertThrowsError(try adapter.normalize(event, rawEventID: "bad-schema", chunkSequence: 100)) { error in
            XCTAssertEqual(
                error as? AnthropicAdapterError,
                .schema(eventType: "content_block_delta", field: "delta.text")
            )
            XCTAssertFalse(String(describing: error).contains(secret))
        }
    }

    func testCredentialShapedEventIDIsReplacedButRemainsStable() throws {
        var adapter = AnthropicMessagesAdapter()
        let secretID = "Bearer sk-test-redacted-event-id"
        let event = SSEEvent(event: "future_event", data: "{\"type\":\"future_event\"}", lastEventID: "")

        let first = try adapter.normalize(event, rawEventID: secretID, chunkSequence: 1).single
        let second = try adapter.normalize(event, rawEventID: secretID, chunkSequence: 2).single

        XCTAssertEqual(first?.source.rawEventID, second?.source.rawEventID)
        XCTAssertTrue(first?.source.rawEventID?.hasPrefix("anthropic-event-") == true)
        XCTAssertFalse(String(describing: first).contains(secretID))
    }
}

private struct FixtureRecord: Decodable {
    let id: String
    let chunk: UInt64
    let eventName: String
    let data: AnyJSON

    enum CodingKeys: String, CodingKey {
        case id, chunk, data
        case eventName = "event"
    }

    var event: SSEEvent {
        let bytes = try! JSONSerialization.data(withJSONObject: data.foundationValue, options: [.sortedKeys])
        return SSEEvent(event: eventName, data: String(decoding: bytes, as: UTF8.self), lastEventID: "")
    }
}

private indirect enum AnyJSON: Decodable {
    case object([String: AnyJSON])
    case array([AnyJSON])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode([String: AnyJSON].self) { self = .object(value) }
        else if let value = try? container.decode([AnyJSON].self) { self = .array(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else { self = .number(try container.decode(Double.self)) }
    }

    var foundationValue: Any {
        switch self {
        case let .object(value): value.mapValues(\.foundationValue)
        case let .array(value): value.map(\.foundationValue)
        case let .string(value): value
        case let .number(value): value
        case let .bool(value): value
        case .null: NSNull()
        }
    }
}

private extension AnthropicMessagesAdapterTests {
    func fixtureData(_ name: String) throws -> Data {
        let testFile = URL(fileURLWithPath: #filePath)
        let root = testFile.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("fixtures/anthropic/\(name)"))
    }

    func fixtureRecords(_ name: String) throws -> [FixtureRecord] {
        try JSONDecoder().decode([FixtureRecord].self, from: fixtureData(name))
    }
}

private extension Array {
    var single: Element? { count == 1 ? first : nil }
}
