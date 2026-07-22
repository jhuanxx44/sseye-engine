import Foundation

public struct CallRepositoryLimits: Sendable, Codable, Equatable {
    public var maximumCalls: Int
    public var maximumChunksPerCall: Int
    public var maximumEventsPerCall: Int
    public var maximumWarningsPerCall: Int
    public var maximumPayloadBytesPerCall: Int

    public init(
        maximumCalls: Int = 100,
        maximumChunksPerCall: Int = 2_000,
        maximumEventsPerCall: Int = 2_000,
        maximumWarningsPerCall: Int = 100,
        maximumPayloadBytesPerCall: Int = 4 * 1_048_576
    ) {
        precondition(maximumCalls > 0)
        precondition(maximumChunksPerCall >= 0)
        precondition(maximumEventsPerCall >= 0)
        precondition(maximumWarningsPerCall > 0)
        precondition(maximumPayloadBytesPerCall >= 0)
        self.maximumCalls = maximumCalls
        self.maximumChunksPerCall = maximumChunksPerCall
        self.maximumEventsPerCall = maximumEventsPerCall
        self.maximumWarningsPerCall = maximumWarningsPerCall
        self.maximumPayloadBytesPerCall = maximumPayloadBytesPerCall
    }
}

public enum RepositoryWarningCode: String, Sendable, Codable, Equatable {
    case callCapacityExceeded
    case updateForUnknownCall
}

public struct RepositoryWarning: Sendable, Codable, Equatable {
    public var code: RepositoryWarningCode
    public var message: String
    public var callID: LLMCallID?

    public init(code: RepositoryWarningCode, message: String, callID: LLMCallID? = nil) {
        self.code = code
        self.message = message
        self.callID = callID
    }
}

public struct CallQuery: Sendable, Equatable {
    public var provider: String?
    public var model: String?
    public var completionStates: Set<CompletionState>?

    public init(provider: String? = nil, model: String? = nil, completionStates: Set<CompletionState>? = nil) {
        self.provider = provider
        self.model = model
        self.completionStates = completionStates
    }
}

public struct CallRepositorySnapshot: Sendable, Equatable {
    public var calls: [LLMCall]
    public var droppedCallCount: Int
    public var warnings: [RepositoryWarning]

    public init(calls: [LLMCall], droppedCallCount: Int, warnings: [RepositoryWarning]) {
        self.calls = calls
        self.droppedCallCount = droppedCallCount
        self.warnings = warnings
    }
}

/// Bounded, process-local storage for the technical MVP.
///
/// The actor performs no file I/O. Values returned by query methods are snapshots,
/// so callers cannot mutate repository state outside actor isolation.
public actor InMemoryCallRepository {
    public let limits: CallRepositoryLimits

    private var callsByID: [LLMCallID: LLMCall] = [:]
    private var insertionOrder: [LLMCallID] = []
    private var lastObservedSequence: [LLMCallID: UInt64] = [:]
    private var droppedCallCount = 0
    private var repositoryWarnings: [RepositoryWarning] = []

    public init(limits: CallRepositoryLimits = .init()) {
        self.limits = limits
    }

    public func insert(_ newCall: LLMCall) {
        let id = newCall.identity.id
        let call = bounded(newCall)
        if callsByID[id] != nil {
            callsByID[id] = call
            lastObservedSequence[id] = call.chunks.map(\.sequence).max()
            return
        }

        while insertionOrder.count >= limits.maximumCalls, let oldest = insertionOrder.first {
            insertionOrder.removeFirst()
            callsByID.removeValue(forKey: oldest)
            lastObservedSequence.removeValue(forKey: oldest)
            droppedCallCount += 1
            appendRepositoryWarning(
                .init(code: .callCapacityExceeded, message: "Dropped oldest call because the in-memory call capacity was reached", callID: oldest)
            )
        }
        callsByID[id] = call
        insertionOrder.append(id)
        lastObservedSequence[id] = call.chunks.map(\.sequence).max()
    }

    @discardableResult
    public func update(id: LLMCallID, _ mutation: @Sendable (inout LLMCall) -> Void) -> Bool {
        guard var call = callsByID[id] else {
            recordUnknownCall(id)
            return false
        }
        mutation(&call)
        // Identity is the repository key and cannot be changed by an update.
        call.identity.id = id
        callsByID[id] = bounded(call)
        lastObservedSequence[id] = call.chunks.map(\.sequence).max()
        return true
    }

    public func appendChunk(_ newChunk: TransportChunk, to id: LLMCallID) {
        guard var call = callsByID[id] else {
            recordUnknownCall(id)
            return
        }

        if let previous = lastObservedSequence[id] {
            if newChunk.sequence > previous + 1 {
                appendCallWarning(
                    .init(
                        code: .sequenceGap,
                        message: "Expected sequence \(previous + 1), received \(newChunk.sequence)",
                        sequence: newChunk.sequence,
                        droppedCount: Int(newChunk.sequence - previous - 1)
                    ),
                    to: &call
                )
            } else if newChunk.sequence <= previous {
                appendCallWarning(
                    .init(code: .sequenceOutOfOrder, message: "Received non-increasing chunk sequence", sequence: newChunk.sequence),
                    to: &call
                )
            }
            lastObservedSequence[id] = max(previous, newChunk.sequence)
        } else {
            lastObservedSequence[id] = newChunk.sequence
        }

        call.chunks.append(newChunk)
        if call.chunks.count > limits.maximumChunksPerCall {
            let overflow = call.chunks.count - limits.maximumChunksPerCall
            call.chunks.removeFirst(overflow)
            appendCallWarning(
                .init(code: .chunkCapacityExceeded, message: "Dropped oldest retained chunks", droppedCount: overflow),
                to: &call
            )
        }
        callsByID[id] = boundedPayload(call)
    }

    public func appendEvent(_ newEvent: NormalizedEvent, to id: LLMCallID) {
        guard var call = callsByID[id] else {
            recordUnknownCall(id)
            return
        }
        call.events.append(newEvent)
        if let usage = newEvent.usage, usage.revision >= call.usage.revision {
            call.usage = call.usage.merging(usage)
        }
        if call.events.count > limits.maximumEventsPerCall {
            let overflow = call.events.count - limits.maximumEventsPerCall
            call.events.removeFirst(overflow)
            appendCallWarning(
                .init(code: .eventCapacityExceeded, message: "Dropped oldest retained normalized events", droppedCount: overflow),
                to: &call
            )
        }
        callsByID[id] = boundedPayload(call)
    }

    public func reviseUsage(_ usage: UsageSnapshot, for id: LLMCallID) {
        guard var call = callsByID[id] else {
            recordUnknownCall(id)
            return
        }
        guard usage.revision >= call.usage.revision else {
            appendCallWarning(
                .init(code: .staleUsageRevision, message: "Ignored an older usage revision"),
                to: &call
            )
            callsByID[id] = call
            return
        }
        call.usage = call.usage.merging(usage)
        callsByID[id] = call
    }

    public func call(id: LLMCallID) -> LLMCall? {
        callsByID[id]
    }

    public func snapshot(matching query: CallQuery = .init()) -> CallRepositorySnapshot {
        let calls = insertionOrder.compactMap { callsByID[$0] }.filter { call in
            if let provider = query.provider, call.identity.provider != provider { return false }
            if let model = query.model, call.identity.model != model { return false }
            if let states = query.completionStates, !states.contains(call.completionState) { return false }
            return true
        }
        return .init(calls: calls, droppedCallCount: droppedCallCount, warnings: repositoryWarnings)
    }

    public func removeAll() {
        callsByID.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
        lastObservedSequence.removeAll(keepingCapacity: false)
        droppedCallCount = 0
        repositoryWarnings.removeAll(keepingCapacity: false)
    }

    private func bounded(_ input: LLMCall) -> LLMCall {
        var call = input
        if call.chunks.count > limits.maximumChunksPerCall {
            let overflow = call.chunks.count - limits.maximumChunksPerCall
            call.chunks.removeFirst(overflow)
            appendCallWarning(.init(code: .chunkCapacityExceeded, message: "Dropped oldest retained chunks", droppedCount: overflow), to: &call)
        }
        if call.events.count > limits.maximumEventsPerCall {
            let overflow = call.events.count - limits.maximumEventsPerCall
            call.events.removeFirst(overflow)
            appendCallWarning(.init(code: .eventCapacityExceeded, message: "Dropped oldest retained normalized events", droppedCount: overflow), to: &call)
        }
        return boundedPayload(call)
    }

    private func boundedPayload(_ input: LLMCall) -> LLMCall {
        var call = input
        var remaining = limits.maximumPayloadBytesPerCall
        var didTruncate = false

        for index in call.request.headers.indices {
            call.request.headers[index].name = limit(call.request.headers[index].name, remaining: &remaining, didTruncate: &didTruncate)
            call.request.headers[index].value = limit(call.request.headers[index].value, remaining: &remaining, didTruncate: &didTruncate)
        }
        for index in call.request.system.indices {
            call.request.system[index].value = limit(call.request.system[index].value, remaining: &remaining, didTruncate: &didTruncate)
        }
        for messageIndex in call.request.messages.indices {
            call.request.messages[messageIndex].role = limit(call.request.messages[messageIndex].role, remaining: &remaining, didTruncate: &didTruncate)
            for contentIndex in call.request.messages[messageIndex].content.indices {
                call.request.messages[messageIndex].content[contentIndex].value = limit(
                    call.request.messages[messageIndex].content[contentIndex].value,
                    remaining: &remaining,
                    didTruncate: &didTruncate
                )
            }
        }
        call.request.redactedRaw = limit(call.request.redactedRaw, remaining: &remaining, didTruncate: &didTruncate)
        for index in call.request.tools.indices {
            call.request.tools[index].name = limit(call.request.tools[index].name, remaining: &remaining, didTruncate: &didTruncate)
            if let description = call.request.tools[index].description {
                call.request.tools[index].description = limit(description, remaining: &remaining, didTruncate: &didTruncate)
            }
            call.request.tools[index].redactedSchema = limit(call.request.tools[index].redactedSchema, remaining: &remaining, didTruncate: &didTruncate)
        }
        for index in call.chunks.indices {
            call.chunks[index].redactedPreview = limit(call.chunks[index].redactedPreview, remaining: &remaining, didTruncate: &didTruncate)
        }
        for index in call.events.indices {
            if var delta = call.events[index].delta {
                delta.value = limit(delta.value, remaining: &remaining, didTruncate: &didTruncate)
                call.events[index].delta = delta
            }
            call.events[index].redactedRaw = limit(call.events[index].redactedRaw, remaining: &remaining, didTruncate: &didTruncate)
        }
        if didTruncate {
            appendCallWarning(.init(code: .payloadTruncated, message: "Redacted payload was truncated to the per-call byte budget"), to: &call)
        }
        return call
    }

    private func limit(_ payload: RedactedPayload?, remaining: inout Int, didTruncate: inout Bool) -> RedactedPayload? {
        guard var payload else { return nil }
        let retainedBytes = payload.value.utf8.count
        guard retainedBytes > remaining else {
            remaining -= retainedBytes
            return payload
        }
        payload.value = utf8Prefix(payload.value, maximumBytes: remaining)
        payload.truncated = true
        remaining -= payload.value.utf8.count
        didTruncate = true
        return payload
    }

    private func limit(_ value: String, remaining: inout Int, didTruncate: inout Bool) -> String {
        let retainedBytes = value.utf8.count
        guard retainedBytes > remaining else {
            remaining -= retainedBytes
            return value
        }
        let result = utf8Prefix(value, maximumBytes: remaining)
        remaining -= result.utf8.count
        didTruncate = true
        return result
    }

    private func utf8Prefix(_ value: String, maximumBytes: Int) -> String {
        guard maximumBytes > 0 else { return "" }
        var result = ""
        result.reserveCapacity(min(value.utf8.count, maximumBytes))
        var used = 0
        for character in value {
            let bytes = String(character).utf8.count
            guard used + bytes <= maximumBytes else { break }
            result.append(character)
            used += bytes
        }
        return result
    }

    private func appendCallWarning(_ warning: CallWarning, to call: inout LLMCall) {
        if let index = call.warnings.firstIndex(where: { $0.code == warning.code && $0.sequence == warning.sequence }) {
            call.warnings[index].droppedCount += warning.droppedCount
            call.warnings[index].message = warning.message
        } else {
            call.warnings.append(warning)
        }
        if call.warnings.count > limits.maximumWarningsPerCall {
            call.warnings.removeFirst(call.warnings.count - limits.maximumWarningsPerCall)
        }
    }

    private func appendRepositoryWarning(_ warning: RepositoryWarning) {
        repositoryWarnings.append(warning)
        if repositoryWarnings.count > limits.maximumCalls {
            repositoryWarnings.removeFirst(repositoryWarnings.count - limits.maximumCalls)
        }
    }

    private func recordUnknownCall(_ id: LLMCallID) {
        appendRepositoryWarning(
            .init(code: .updateForUnknownCall, message: "Ignored repository update for unknown call", callID: id)
        )
    }
}
