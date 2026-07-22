import Foundation
import SSEyeCore
import SSEyeSidecar
import Testing
@testable import SSEyeCapturePipeline

@Test func gatedSlowStreamKeepsMainActorResponsiveAndMemoryBounded() async throws {
    guard let rawDuration = ProcessInfo.processInfo.environment["SSEYE_LONG_STREAM_SECONDS"],
          let durationSeconds = Double(rawDuration), durationSeconds > 0 else {
        return
    }
    let pipeline = CapturePipeline()
    let flow = "slow-stream"
    await pipeline.consume(.init(type: "request_start", flowID: flow, sequence: 1, monotonicNS: 1, provider: "openai"))
    await pipeline.consume(.init(type: "request_body", flowID: flow, sequence: 2, monotonicNS: 2, payloadUTF8: #"{"model":"gpt-slow-test","input":"synthetic"}"#))
    await pipeline.consume(.init(type: "response_headers", flowID: flow, sequence: 3, monotonicNS: 3, statusCode: 200))

    let heartbeat = MainActorHeartbeat()
    let heartbeatTask = Task { @MainActor in
        while !Task.isCancelled {
            heartbeat.count += 1
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    defer { heartbeatTask.cancel() }

    let clock = ContinuousClock()
    let started = clock.now
    var sequence = 4
    while started.duration(to: clock.now) < .seconds(durationSeconds) {
        let payload = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"x\",\"sequence_number\":\(sequence)}\n\n"
        await pipeline.consume(.init(
            type: "response_body_chunk",
            flowID: flow,
            sequence: sequence,
            monotonicNS: UInt64(sequence) * 100_000_000,
            payloadUTF8: payload,
            byteCount: payload.utf8.count
        ))
        sequence += 1
        try await Task.sleep(for: .milliseconds(100))
    }
    let completed = "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":\(sequence),\"total_tokens\":\(sequence + 1)}}}\n\n"
    await pipeline.consume(.init(type: "response_body_chunk", flowID: flow, sequence: sequence, monotonicNS: UInt64(sequence) * 100_000_000, payloadUTF8: completed))
    await pipeline.consume(.init(type: "flow_end", flowID: flow, sequence: sequence + 1, monotonicNS: UInt64(sequence + 1) * 100_000_000))

    let call = try #require((await pipeline.snapshot()).calls.first)
    #expect(call.chunks.count <= 2_000)
    #expect(call.events.count <= 2_000)
    #expect(call.retainedPayloadByteCount <= 4 * 1_048_576)
    #expect(call.completionState == .completed)
    #expect(await heartbeat.count >= Int(durationSeconds * 50))
}

@MainActor
private final class MainActorHeartbeat {
    var count = 0
}
