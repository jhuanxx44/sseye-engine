import Foundation
import SSEyeCore
import SSEyeSidecar
import Testing
@testable import SSEyeCapturePipeline

@Test func openAIIPCFlowBuildsCompletedBoundedDomainCall() async throws {
    let pipeline = CapturePipeline()
    let flow = "openai-flow"
    await pipeline.consume(.init(type: "request_start", flowID: flow, sequence: 1, monotonicNS: 10, provider: "openai", method: "POST", url: "https://api.openai.com/v1/responses", headers: [["Authorization", "[REDACTED]"]]))
    await pipeline.consume(.init(type: "request_body", flowID: flow, sequence: 2, monotonicNS: 20, payloadUTF8: #"{"model":"gpt-test","input":"synthetic"}"#))
    await pipeline.consume(.init(type: "response_headers", flowID: flow, sequence: 3, monotonicNS: 30, statusCode: 200))
    let stream = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hello\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":2,\"output_tokens\":1,\"total_tokens\":3}}}\n\n"
    await pipeline.consume(.init(type: "response_body_chunk", flowID: flow, sequence: 4, monotonicNS: 40, payloadUTF8: stream, byteCount: stream.utf8.count))
    await pipeline.consume(.init(type: "flow_end", flowID: flow, sequence: 5, monotonicNS: 50, statusCode: 200))

    let call = try #require((await pipeline.snapshot()).calls.first)
    #expect(call.identity.provider == "openai")
    #expect(call.identity.model == "gpt-test")
    #expect(call.request.headers.first?.value == "[REDACTED]")
    #expect(call.events.contains { $0.type == .textDelta && $0.delta?.value == "hello" })
    #expect(call.usage.totalTokens?.value == 3)
    #expect(call.completionState == .completed)
    #expect(call.timeline.firstTextNs == 40)
    #expect(call.timeline.eofNs == 50)
}

@Test func anthropicCleanEOFMissingMessageStopRemainsUnknownAndPendingEOFIsTruncated() async throws {
    let clean = CapturePipeline()
    await startAnthropic(clean, flow: "clean")
    let cleanEvent = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n"
    await clean.consume(.init(type: "response_body_chunk", flowID: "clean", sequence: 4, monotonicNS: 4, payloadUTF8: cleanEvent))
    await clean.consume(.init(type: "flow_end", flowID: "clean", sequence: 5, monotonicNS: 5))
    #expect((await clean.snapshot()).calls.first?.completionState == .unknown)

    let pending = CapturePipeline()
    await startAnthropic(pending, flow: "pending")
    await pending.consume(.init(type: "response_body_chunk", flowID: "pending", sequence: 4, monotonicNS: 4, payloadUTF8: "data: {\"type\":\"message_stop\"}"))
    await pending.consume(.init(type: "flow_end", flowID: "pending", sequence: 5, monotonicNS: 5))
    #expect((await pending.snapshot()).calls.first?.completionState == .truncated)
    #expect((await pending.snapshot()).calls.first?.events.isEmpty == true)
}

@Test func transportAndHTTPFailuresAreClassifiedAndDropsStayVisible() async throws {
    let pipeline = CapturePipeline()
    await pipeline.consume(.init(type: "request_start", flowID: "failure", sequence: 1, monotonicNS: 1, provider: "openai"))
    await pipeline.consume(.init(type: "response_headers", flowID: "failure", sequence: 2, monotonicNS: 2, droppedSinceLast: 3, statusCode: 429))
    await pipeline.consume(.init(type: "flow_end", flowID: "failure", sequence: 3, monotonicNS: 3))
    let call = try #require((await pipeline.snapshot()).calls.first)
    #expect(call.completionState == .providerError)
    #expect(call.warnings.contains { $0.code == .ipcDroppedMessages && $0.droppedCount == 3 })
}

@Test func verifiedClientDisconnectFlowErrorIsClassifiedAsCancelled() async throws {
    let pipeline = CapturePipeline()
    await pipeline.consume(.init(
        type: "request_start", flowID: "cancelled", sequence: 1,
        monotonicNS: 1, provider: "openai"
    ))
    await pipeline.consume(.init(
        type: "flow_error", flowID: "cancelled", sequence: 2,
        monotonicNS: 2, category: "cancelled", message: "Client disconnected."
    ))
    await pipeline.consume(.init(
        type: "flow_end", flowID: "cancelled", sequence: 3,
        monotonicNS: 3, reason: "cancelled"
    ))

    let call = try #require((await pipeline.snapshot()).calls.first)
    #expect(call.completionState == .cancelled)
    #expect(call.timeline.finishNs == 2)
    #expect(call.timeline.eofNs == 3)
}

@Test func nonCancelledFlowErrorRemainsTransportError() async throws {
    let pipeline = CapturePipeline()
    await pipeline.consume(.init(
        type: "request_start", flowID: "transport", sequence: 1,
        monotonicNS: 1, provider: "openai"
    ))
    await pipeline.consume(.init(
        type: "flow_error", flowID: "transport", sequence: 2,
        monotonicNS: 2, category: "transport", message: "Synthetic transport failure"
    ))
    await pipeline.consume(.init(
        type: "flow_end", flowID: "transport", sequence: 3,
        monotonicNS: 3, reason: "transport_error"
    ))

    #expect((await pipeline.snapshot()).calls.first?.completionState == .transportError)
}

@Test func observationDecodeErrorIsVisibleWithoutFabricatingProviderOrTransportFailure() async throws {
    let pipeline = CapturePipeline()
    await pipeline.consume(.init(
        type: "request_start", flowID: "encoded", sequence: 1,
        monotonicNS: 1, provider: "openai"
    ))
    await pipeline.consume(.init(
        type: "response_headers", flowID: "encoded", sequence: 2,
        monotonicNS: 2, statusCode: 200
    ))
    await pipeline.consume(.init(
        type: "observation_error", flowID: "encoded", sequence: 3,
        monotonicNS: 3, category: "content_encoding",
        message: "Unsupported Content-Encoding for observation: br"
    ))
    await pipeline.consume(.init(
        type: "flow_end", flowID: "encoded", sequence: 4,
        monotonicNS: 4, reason: "response_complete"
    ))

    let call = try #require((await pipeline.snapshot()).calls.first)
    #expect(call.completionState == .unknown)
    #expect(call.events.isEmpty)
    #expect(call.warnings.contains {
        $0.code == .sseError && $0.message.contains("Content-Encoding")
    })
}

private func startAnthropic(_ pipeline: CapturePipeline, flow: String) async {
    await pipeline.consume(.init(type: "request_start", flowID: flow, sequence: 1, monotonicNS: 1, provider: "anthropic", headers: [["x-api-key", "[REDACTED]"]]))
    await pipeline.consume(.init(type: "request_body", flowID: flow, sequence: 2, monotonicNS: 2, payloadUTF8: #"{"model":"claude-test","messages":[]}"#))
    await pipeline.consume(.init(type: "response_headers", flowID: flow, sequence: 3, monotonicNS: 3, statusCode: 200))
}
