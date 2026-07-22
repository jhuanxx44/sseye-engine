import Foundation
import Testing
@testable import SSEyeCore

@Test func domainTypesRoundTripWithSourceTraceability() throws {
    let source = ValueSource.provider(rawEventID: "evt-1", chunkSequence: 7)
    let call = LLMCall(
        identity: .init(id: .init(rawValue: "call-1"), provider: "openai", api: "responses", model: "gpt-test", adapterVersion: "v1"),
        request: .init(
            headers: [.init(name: "authorization", value: "[REDACTED]", source: source)],
            system: [.init(kind: .text, value: "synthetic", source: source)],
            messages: [.init(role: "user", content: [.init(kind: .text, value: "hello", source: source)], source: source)],
            redactedRaw: .init(value: "{\"safe\":true}")
        ),
        chunks: [.init(sequence: 7, monotonicNs: 100, byteCount: 4, redactedPreview: .init(value: "data"))],
        events: [.init(id: "evt-1", type: .textDelta, delta: .init(value: "hi", source: source), source: source)],
        usage: .init(revision: 1, inputTokens: .init(value: 3, source: source)),
        timeline: .init(sentNs: 1, responseHeadersNs: 2, firstEventNs: 3, firstTextNs: 4, finishNs: 5, eofNs: 6),
        completionState: .completed
    )

    let data = try JSONEncoder().encode(call)
    let decoded = try JSONDecoder().decode(LLMCall.self, from: data)
    #expect(decoded == call)
    #expect(decoded.events.first?.delta?.source.rawEventID == "evt-1")
    #expect(decoded.usage.inputTokens?.source.kind == .providerReported)
}

@Test func reportedEstimatedAndInferredSourcesAreDistinct() {
    #expect(ValueSource.provider() != ValueSource.estimated(confidence: .medium))
    #expect(ValueSource.estimated(confidence: .medium).kind == .locallyEstimated)
    #expect(ValueSource.inferred(confidence: .low).kind == .inferred)
}

@Test func completionStatesCoverTechnicalMVPOutcomes() {
    let states: Set<CompletionState> = [.completed, .providerError, .transportError, .cancelled, .truncated, .unknown]
    #expect(states.count == 6)
}
