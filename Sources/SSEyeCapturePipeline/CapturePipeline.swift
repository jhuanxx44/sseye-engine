import Foundation
import SSEyeCore
import SSEyeSidecar

public actor CapturePipeline {
    public let repository: InMemoryCallRepository
    private var flows: [String: FlowState] = [:]

    public init(repository: InMemoryCallRepository = .init()) {
        self.repository = repository
    }

    public func consume(_ message: IPCMessage) async {
        guard message.schemaVersion == SSEyeCore.schemaVersion else { return }
        switch message.type {
        case "request_start":
            await startFlow(message)
        case "request_body":
            await receiveRequestBody(message)
        case "response_headers":
            await receiveResponseHeaders(message)
        case "response_body_chunk":
            await receiveResponseChunk(message)
        case "flow_error":
            await receiveFlowError(message)
        case "observation_error":
            await receiveObservationError(message)
        case "flow_end":
            await endFlow(message)
        default:
            break
        }
    }

    public func snapshot(matching query: CallQuery = .init()) async -> CallRepositorySnapshot {
        await repository.snapshot(matching: query)
    }

    public func removeAll() async {
        flows.removeAll(keepingCapacity: false)
        await repository.removeAll()
    }

    private func startFlow(_ message: IPCMessage) async {
        guard let flowID = message.flowID else { return }
        let provider = ProviderKind(rawValue: message.provider ?? "")
        let adapter: AdapterState
        let api: String
        switch provider {
        case .openAI:
            adapter = .openAI(.init())
            api = "responses"
        case .anthropic:
            adapter = .anthropic(.init())
            api = "messages"
        case nil:
            adapter = .unsupported
            api = "unknown"
        }
        let source = ValueSource.provider(chunkSequence: message.sequence.map(UInt64.init))
        let headers = (message.headers ?? []).compactMap { pair -> RedactedHeader? in
            guard pair.count == 2 else { return nil }
            return .init(name: pair[0], value: pair[1], source: source)
        }
        let callID = LLMCallID(rawValue: flowID)
        var call = LLMCall(
            identity: .init(
                id: callID,
                provider: provider?.rawValue ?? "unknown",
                api: api,
                adapterVersion: adapter.version
            ),
            request: .init(headers: headers),
            timeline: .init(sentNs: message.monotonicNS)
        )
        if provider == nil {
            call.warnings.append(.init(code: .providerRecognitionUncertain, message: "Unsupported provider classification"))
        }
        await repository.insert(call)
        flows[flowID] = .init(
            callID: callID,
            adapter: adapter,
            parser: .init(),
            requestHeaders: Dictionary(uniqueKeysWithValues: headers.map { ($0.name, $0.value) })
        )
        await recordDrops(message, callID: callID)
    }

    private func receiveRequestBody(_ message: IPCMessage) async {
        guard let (flowID, state) = state(for: message), let data = payloadData(message) else { return }
        let next = state
        do {
            let request: LLMRequest
            switch state.adapter {
            case let .openAI(adapter):
                request = try adapter.parseRequest(data, headers: state.requestHeaders, chunkSequence: message.sequence.map(UInt64.init))
            case .anthropic:
                request = try AnthropicMessagesAdapter.parseRequest(redactedBody: data, redactedHeaders: state.requestHeaders)
            case .unsupported:
                request = .init(redactedRaw: .init(value: String(decoding: data, as: UTF8.self)))
            }
            let model = Self.model(from: data)
            _ = await repository.update(id: state.callID) { call in
                call.request = request
                call.identity.model = model
            }
        } catch {
            await appendWarning(.providerSchemaError, message: "Request schema could not be normalized", to: state.callID)
        }
        flows[flowID] = next
        await recordDrops(message, callID: state.callID)
    }

    private func receiveResponseHeaders(_ message: IPCMessage) async {
        guard let (flowID, state) = state(for: message) else { return }
        var next = state
        next.evidence.httpStatus = message.statusCode
        flows[flowID] = next
        _ = await repository.update(id: state.callID) { call in
            call.timeline.responseHeadersNs = message.monotonicNS
        }
        await recordDrops(message, callID: state.callID)
    }

    private func receiveResponseChunk(_ message: IPCMessage) async {
        guard let (flowID, state) = state(for: message), let bytes = payloadData(message) else { return }
        var next = state
        let sequence = UInt64(message.sequence ?? 0)
        await repository.appendChunk(
            .init(
                sequence: sequence,
                monotonicNs: message.monotonicNS ?? 0,
                byteCount: message.byteCount ?? bytes.count,
                redactedPreview: .init(
                    value: String(decoding: bytes.prefix(2_048), as: UTF8.self),
                    byteCount: message.byteCount ?? bytes.count,
                    truncated: message.truncated == true || bytes.count > 2_048
                )
            ),
            to: state.callID
        )
        do {
            let sseEvents = try next.parser.append(bytes)
            for (index, sseEvent) in sseEvents.enumerated() {
                let events = try next.normalize(
                    sseEvent,
                    chunkSequence: sequence,
                    fallbackEventID: "\(sseEvent.event):\(sequence):\(index)"
                )
                for event in events {
                    await repository.appendEvent(event, to: state.callID)
                    if let usage = event.usage { await repository.reviseUsage(usage, for: state.callID) }
                    if event.type == .completed { next.evidence.providerFinished = true }
                    if event.type == .error { next.evidence.providerErrored = true }
                    _ = await repository.update(id: state.callID) { call in
                        if call.timeline.firstEventNs == nil { call.timeline.firstEventNs = message.monotonicNS }
                        if event.type == .textDelta, call.timeline.firstTextNs == nil { call.timeline.firstTextNs = message.monotonicNS }
                        if event.type == .completed || event.type == .error { call.timeline.finishNs = message.monotonicNS }
                    }
                }
            }
        } catch is SSEParserError {
            next.evidence.transportErrored = true
            await appendWarning(.sseError, message: "Malformed or oversized SSE stream", to: state.callID)
        } catch {
            next.evidence.providerErrored = true
            await appendWarning(.providerSchemaError, message: "Provider event schema could not be normalized", to: state.callID)
        }
        flows[flowID] = next
        await recordDrops(message, callID: state.callID)
    }

    private func receiveFlowError(_ message: IPCMessage) async {
        guard let (flowID, state) = state(for: message) else { return }
        var next = state
        if message.category == "cancelled" {
            next.evidence.cancelled = true
        } else {
            next.evidence.transportErrored = true
        }
        flows[flowID] = next
        _ = await repository.update(id: state.callID) { call in
            call.timeline.finishNs = message.monotonicNS
        }
        await recordDrops(message, callID: state.callID)
    }

    private func receiveObservationError(_ message: IPCMessage) async {
        guard let (_, state) = state(for: message) else { return }
        await appendWarning(
            .sseError,
            message: message.message ?? "Response body could not be decoded for observation",
            to: state.callID
        )
        await recordDrops(message, callID: state.callID)
    }

    private func endFlow(_ message: IPCMessage) async {
        guard let flowID = message.flowID, var state = flows.removeValue(forKey: flowID) else { return }
        do {
            if case .truncated = try state.parser.finish() { state.evidence.eofHadPendingSSE = true }
        } catch {
            state.evidence.transportErrored = true
            await appendWarning(.sseError, message: "SSE parser failed at EOF", to: state.callID)
        }
        let completion = CompletionResolver.resolve(state.evidence)
        _ = await repository.update(id: state.callID) { call in
            call.completionState = completion
            call.timeline.eofNs = message.monotonicNS
        }
        await recordDrops(message, callID: state.callID)
    }

    private func state(for message: IPCMessage) -> (String, FlowState)? {
        guard let flowID = message.flowID, let state = flows[flowID] else { return nil }
        return (flowID, state)
    }

    private func recordDrops(_ message: IPCMessage, callID: LLMCallID) async {
        guard let dropped = message.droppedSinceLast ?? message.droppedCount, dropped > 0 else { return }
        _ = await repository.update(id: callID) { call in
            call.warnings.append(.init(
                code: .ipcDroppedMessages,
                message: "Sidecar observation queue dropped messages",
                sequence: message.sequence.map(UInt64.init),
                droppedCount: dropped
            ))
        }
    }

    private func appendWarning(_ code: CallWarningCode, message: String, to id: LLMCallID) async {
        _ = await repository.update(id: id) { call in
            call.warnings.append(.init(code: code, message: message))
        }
    }

    private func payloadData(_ message: IPCMessage) -> Data? {
        if let text = message.payloadUTF8 { return Data(text.utf8) }
        if message.payloadEncoding == "base64", let base64 = message.payloadBase64 {
            return Data(base64Encoded: base64)
        }
        return nil
    }

    private static func model(from body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["model"] as? String
    }
}

private struct FlowState: Sendable {
    var callID: LLMCallID
    var adapter: AdapterState
    var parser: SSEParser
    var requestHeaders: [String: String]
    var evidence = CompletionEvidence()

    mutating func normalize(
        _ event: SSEEvent,
        chunkSequence: UInt64,
        fallbackEventID: String
    ) throws -> [NormalizedEvent] {
        switch adapter {
        case var .openAI(value):
            let output = try value.consume(event, chunkSequence: chunkSequence)
            adapter = .openAI(value)
            return output.events
        case var .anthropic(value):
            let output = try value.normalize(
                event,
                rawEventID: event.lastEventID.isEmpty ? fallbackEventID : event.lastEventID,
                chunkSequence: chunkSequence
            )
            adapter = .anthropic(value)
            return output
        case .unsupported:
            return []
        }
    }
}

private enum AdapterState: Sendable {
    case openAI(OpenAIResponsesAdapter)
    case anthropic(AnthropicMessagesAdapter)
    case unsupported

    var version: String {
        switch self {
        case .openAI: OpenAIResponsesAdapter.version
        case .anthropic: AnthropicMessagesAdapter.adapterVersion
        case .unsupported: "unknown"
        }
    }
}
