import Foundation
import Testing
@testable import SSEyeCore

private func makeCall(
    id: String,
    provider: String = "openai",
    raw: String = "{}"
) -> LLMCall {
    LLMCall(
        identity: .init(
            id: .init(rawValue: id),
            provider: provider,
            api: "responses",
            model: "gpt-test",
            adapterVersion: "test-v1"
        ),
        request: .init(redactedRaw: .init(value: raw))
    )
}

@Test func repositoryEvictsOldestCallsAndKeepsIdentityStable() async {
    let repository = InMemoryCallRepository(
        limits: .init(maximumCalls: 2, maximumChunksPerCall: 4, maximumEventsPerCall: 4, maximumPayloadBytesPerCall: 128)
    )
    await repository.insert(makeCall(id: "one"))
    await repository.insert(makeCall(id: "two"))
    await repository.insert(makeCall(id: "three"))

    let snapshot = await repository.snapshot()
    #expect(snapshot.calls.map(\.identity.id.rawValue) == ["two", "three"])
    #expect(snapshot.droppedCallCount == 1)
    #expect(snapshot.warnings.contains { $0.code == .callCapacityExceeded })

    let replacement = makeCall(id: "two", provider: "anthropic")
    await repository.insert(replacement)
    let replaced = await repository.call(id: replacement.identity.id)
    #expect(replaced?.identity.id == replacement.identity.id)
    #expect(replaced?.identity.provider == "anthropic")
    #expect((await repository.snapshot()).calls.count == 2)
}

@Test func repositoryBoundsChunksEventsAndPayloadWithWarnings() async {
    let repository = InMemoryCallRepository(
        limits: .init(maximumCalls: 2, maximumChunksPerCall: 2, maximumEventsPerCall: 1, maximumPayloadBytesPerCall: 12)
    )
    let id = LLMCallID(rawValue: "bounded")
    await repository.insert(makeCall(id: id.rawValue, raw: "123456"))

    for sequence in 0..<3 {
        await repository.appendChunk(
            .init(sequence: UInt64(sequence), monotonicNs: UInt64(sequence), byteCount: 8, redactedPreview: .init(value: "abcdefgh")),
            to: id
        )
    }
    await repository.appendEvent(.init(id: "e1", type: .textDelta, redactedRaw: .init(value: "raw-one"), source: .provider()), to: id)
    await repository.appendEvent(.init(id: "e2", type: .completed, redactedRaw: .init(value: "raw-two"), source: .provider()), to: id)

    let call = await repository.call(id: id)
    #expect(call?.chunks.map(\.sequence) == [1, 2])
    #expect(call?.events.map(\.id) == ["e2"])
    #expect(call?.retainedPayloadByteCount ?? .max <= 12)
    #expect(call?.warnings.contains { $0.code == .chunkCapacityExceeded } == true)
    #expect(call?.warnings.contains { $0.code == .eventCapacityExceeded } == true)
    #expect(call?.warnings.contains { $0.code == .payloadTruncated } == true)
}

@Test func sequenceGapAndUsageRevisionRemainObservable() async {
    let repository = InMemoryCallRepository()
    let id = LLMCallID(rawValue: "sequence")
    await repository.insert(makeCall(id: id.rawValue))
    await repository.appendChunk(.init(sequence: 4, monotonicNs: 10, byteCount: 1), to: id)
    await repository.appendChunk(.init(sequence: 6, monotonicNs: 20, byteCount: 1), to: id)

    let firstUsage = UsageSnapshot(
        revision: 1,
        inputTokens: .init(value: 10, source: .provider()),
        outputTokens: .init(value: 2, source: .provider())
    )
    let revisedUsage = UsageSnapshot(
        revision: 2,
        outputTokens: .init(value: 5, source: .provider())
    )
    await repository.reviseUsage(firstUsage, for: id)
    await repository.reviseUsage(revisedUsage, for: id)
    await repository.reviseUsage(firstUsage, for: id)

    let call = await repository.call(id: id)
    #expect(call?.warnings.contains { $0.code == .sequenceGap && $0.sequence == 6 } == true)
    #expect(call?.usage.revision == 2)
    #expect(call?.usage.inputTokens?.value == 10)
    #expect(call?.usage.outputTokens?.value == 5)
    #expect(call?.warnings.contains { $0.code == .staleUsageRevision } == true)
}

@Test func concurrentAppendsAreSerializedAndBounded() async {
    let repository = InMemoryCallRepository(
        limits: .init(maximumCalls: 1, maximumChunksPerCall: 25, maximumEventsPerCall: 10, maximumPayloadBytesPerCall: 1_024)
    )
    let id = LLMCallID(rawValue: "concurrent")
    await repository.insert(makeCall(id: id.rawValue))

    await withTaskGroup(of: Void.self) { group in
        for sequence in 0..<100 {
            group.addTask {
                await repository.appendChunk(
                    .init(sequence: UInt64(sequence), monotonicNs: UInt64(sequence), byteCount: 1),
                    to: id
                )
            }
        }
    }

    let call = await repository.call(id: id)
    #expect(call?.identity.id == id)
    #expect(call?.chunks.count == 25)
    #expect(Set(call?.chunks.map(\.sequence) ?? []).count == 25)
}

@Test func repositoryIsMemoryOnlyAndSupportsQueries() async throws {
    let temporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

    let before = try FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path)
    let repository = InMemoryCallRepository()
    var completed = makeCall(id: "completed", provider: "anthropic")
    completed.completionState = .completed
    await repository.insert(completed)
    await repository.insert(makeCall(id: "open"))

    let result = await repository.snapshot(matching: .init(provider: "anthropic", completionStates: [.completed]))
    #expect(result.calls.map(\.identity.id.rawValue) == ["completed"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path) == before)
}
