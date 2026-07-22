import Foundation
import Testing
@testable import SSEyeCore

@Test func openAIResponsesRequestParsesInstructionsMessagesToolsAndRedactsHeaders() throws {
    let body = try fixtureData("responses-request.json")
    let adapter = OpenAIResponsesAdapter()
    let request = try adapter.parseRequest(
        body,
        headers: [
            "Authorization": "Bearer sk-test-redacted",
            "Content-Type": "application/json",
            "X-API-Key": "sk-test-redacted"
        ],
        chunkSequence: 4
    )

    #expect(request.system.map(\.value) == ["Answer with synthetic data only."])
    #expect(request.messages.count == 1)
    #expect(request.messages[0].role == "user")
    #expect(request.messages[0].content.map(\.value) == ["What is the weather in Testville?"])
    #expect(request.tools.count == 1)
    #expect(request.tools[0].name == "get_weather")
    #expect(request.tools[0].redactedSchema?.value.contains("required") == true)
    #expect(request.headers.first(where: { $0.name == "Authorization" })?.value == "[REDACTED]")
    #expect(request.headers.first(where: { $0.name == "X-API-Key" })?.value == "[REDACTED]")
    #expect(request.headers.first?.source.chunkSequence == 4)
    #expect(request.redactedRaw?.value.contains("gpt-5-mini-test") == true)
    #expect(request.redactedRaw?.value.contains("sk-test-redacted") == false)
}

@Test func openAIResponsesContractFixtureNormalizesTypedEventsAndReportedUsage() throws {
    let sseEvents = try parseSSEFixture("responses-stream.sse")
    var adapter = OpenAIResponsesAdapter()
    var normalized: [NormalizedEvent] = []
    for (index, event) in sseEvents.enumerated() {
        let output = try adapter.consume(event, chunkSequence: UInt64(index + 20))
        #expect(output.warnings.isEmpty)
        normalized.append(contentsOf: output.events)
    }

    let expected = try JSONDecoder().decode(ContractExpectation.self, from: fixtureData("responses-contract.expected.json"))
    #expect(normalized.map { $0.type.rawValue } == expected.eventTypes)
    #expect(normalized.compactMap { $0.type == .textDelta ? $0.delta?.value : nil }.joined() == expected.text)
    #expect(normalized.last(where: { $0.type == .blockCompleted && $0.blockIndex == 1 })?.delta?.value == expected.functionArguments)

    let usage = try #require(adapter.latestUsage)
    #expect(usage.inputTokens?.value == expected.usage.inputTokens)
    #expect(usage.outputTokens?.value == expected.usage.outputTokens)
    #expect(usage.cacheReadTokens?.value == expected.usage.cachedTokens)
    #expect(usage.totalTokens?.value == expected.usage.totalTokens)
    #expect(usage.inputTokens?.source.kind == .providerReported)
    #expect(normalized.last?.usage == usage)

    for event in normalized {
        #expect(event.source.rawEventID != nil)
        #expect(event.source.chunkSequence != nil)
        #expect(event.redactedRaw != nil)
    }
}

@Test func openAIResponsesFunctionArgumentsAccumulateBeforeDone() throws {
    let sseEvents = try parseSSEFixture("responses-stream.sse")
    var adapter = OpenAIResponsesAdapter()
    for event in sseEvents {
        _ = try adapter.consume(event)
    }
    #expect(adapter.functionCallArguments["call_synthetic"] == "{\"city\":\"Testville\"}")
}

@Test func openAIResponsesUnknownEventIsPreservedRedactedAndWarned() throws {
    let events = try parseSSEFixture("responses-unknown-and-failed.sse")
    var adapter = OpenAIResponsesAdapter()
    let output = try adapter.consume(events[0], chunkSequence: 91)

    #expect(output.events.count == 1)
    #expect(output.events[0].type == .unknown)
    #expect(output.events[0].source.rawEventID == "response.future_event:11")
    #expect(output.events[0].source.chunkSequence == 91)
    #expect(output.events[0].redactedRaw?.value.contains("future_event") == true)
    #expect(output.events[0].redactedRaw?.value.contains("safe") == true)
    #expect(output.events[0].redactedRaw?.value.contains("sk-test-redacted") == false)
    #expect(output.events[0].redactedRaw?.value.contains("[REDACTED]") == true)
    #expect(output.warnings == ["Unsupported OpenAI Responses event type: response.future_event"])
}

@Test func openAIResponsesFailedEventMapsToProviderErrorWithoutDroppingRaw() throws {
    let events = try parseSSEFixture("responses-unknown-and-failed.sse")
    var adapter = OpenAIResponsesAdapter()
    let output = try adapter.consume(events[1], chunkSequence: 92)

    #expect(output.events.count == 1)
    #expect(output.events[0].type == .error)
    #expect(output.events[0].redactedRaw?.value.contains("synthetic_error") == true)
    #expect(output.events[0].source.chunkSequence == 92)
}

@Test func openAIResponsesUnknownTypeAndEventIDCannotLeakCredentials() throws {
    let event = SSEEvent(
        event: "message",
        data: "{\"type\":\"response.future.sk-test-secret123\",\"event_id\":\"Bearer sk-test-eventsecret\"}",
        lastEventID: ""
    )
    var adapter = OpenAIResponsesAdapter()
    let output = try adapter.consume(event)

    let rendered = String(describing: output)
    #expect(rendered.contains("sk-test-secret123") == false)
    #expect(rendered.contains("sk-test-eventsecret") == false)
    #expect(output.events[0].source.rawEventID?.contains("[REDACTED]") == true)
    #expect(output.warnings[0].contains("[REDACTED]") == true)
    #expect(output.events[0].redactedRaw?.value.contains("sk-test") == false)
}

@Test func openAIResponsesMalformedJSONReturnsTypedSecretFreeError() {
    let event = SSEEvent(
        event: "message",
        data: "{\"type\":\"response.output_text.delta\",\"authorization\":\"Bearer sk-test-redacted\"",
        lastEventID: ""
    )
    var adapter = OpenAIResponsesAdapter()

    do {
        _ = try adapter.consume(event)
        Issue.record("Expected malformed JSON to fail")
    } catch let error as OpenAIResponsesAdapterError {
        #expect(error == .malformedJSON(eventType: nil))
        #expect(String(describing: error).contains("sk-test-redacted") == false)
    } catch {
        Issue.record("Unexpected error type: \(type(of: error))")
    }
}

@Test func openAIResponsesInvalidKnownEventFieldReturnsTypedSchemaError() {
    let event = SSEEvent(
        event: "message",
        data: "{\"type\":\"response.output_text.delta\",\"delta\":42}",
        lastEventID: "evt-invalid"
    )
    var adapter = OpenAIResponsesAdapter()

    #expect(throws: OpenAIResponsesAdapterError.invalidField(eventType: "response.output_text.delta", field: "delta")) {
        try adapter.consume(event)
    }
}

private struct ContractExpectation: Decodable {
    struct Usage: Decodable {
        let inputTokens: Int
        let cachedTokens: Int
        let outputTokens: Int
        let totalTokens: Int

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case cachedTokens = "cached_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
        }
    }

    let eventTypes: [String]
    let text: String
    let functionArguments: String
    let usage: Usage

    enum CodingKeys: String, CodingKey {
        case eventTypes = "event_types"
        case text
        case functionArguments = "function_arguments"
        case usage
    }
}

private func fixtureData(_ name: String) throws -> Data {
    try Data(contentsOf: fixtureURL(name))
}

private func parseSSEFixture(_ name: String) throws -> [SSEEvent] {
    var parser = SSEParser()
    let events = try parser.append(fixtureData(name))
    #expect(try parser.finish() == .complete)
    return events
}

private func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // OpenAI
        .deletingLastPathComponent() // Provider
        .deletingLastPathComponent() // SSEyeCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // repository root
        .appendingPathComponent("fixtures/openai")
        .appendingPathComponent(name)
}
