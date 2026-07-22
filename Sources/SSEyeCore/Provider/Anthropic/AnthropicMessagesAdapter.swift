import Foundation

public enum AnthropicJSONScope: String, Sendable, Equatable {
    case request
    case event
}

/// Parse failures intentionally contain only a stable location, never provider payload text.
public enum AnthropicAdapterError: Error, Sendable, Equatable {
    case malformedJSON(scope: AnthropicJSONScope)
    case schema(eventType: String, field: String)
}

/// Stateful adapter for the Anthropic Messages streaming wire protocol.
///
/// Inputs are named `redacted...` because secret removal is an IPC boundary
/// responsibility. This adapter can then safely preserve the supplied raw JSON for
/// inspection while keeping provider parsing independent of the capture engine.
public struct AnthropicMessagesAdapter: Sendable {
    public static let adapterVersion = "anthropic-messages-v1"

    public private(set) var currentUsage: UsageSnapshot?
    private var blocks: [Int: BlockState] = [:]
    private var usageRevision: UInt64 = 0

    public init() {}

    public static func parseRequest(
        redactedBody: Data,
        redactedHeaders: [String: String] = [:]
    ) throws -> LLMRequest {
        let root: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: redactedBody) as? [String: Any] else {
                throw AnthropicAdapterError.malformedJSON(scope: .request)
            }
            root = value
        } catch let error as AnthropicAdapterError {
            throw error
        } catch {
            throw AnthropicAdapterError.malformedJSON(scope: .request)
        }

        let source = ValueSource.provider(rawEventID: "request-body")
        let system = normalizeContent(root["system"], source: source)
        let messages = (root["messages"] as? [[String: Any]] ?? []).compactMap { message -> LLMMessage? in
            guard let role = message["role"] as? String else { return nil }
            return LLMMessage(role: role, content: normalizeContent(message["content"], source: source), source: source)
        }
        let tools = (root["tools"] as? [[String: Any]] ?? []).compactMap { tool -> ToolDefinition? in
            guard let name = tool["name"] as? String else { return nil }
            let schema: RedactedPayload?
            if let inputSchema = tool["input_schema"], let encoded = canonicalJSON(inputSchema) {
                schema = RedactedPayload(value: encoded)
            } else {
                schema = nil
            }
            return ToolDefinition(
                name: name,
                description: tool["description"] as? String,
                redactedSchema: schema,
                source: source
            )
        }
        let headers = redactedHeaders.keys.sorted().map {
            RedactedHeader(name: $0, value: redactedHeaders[$0] ?? "", source: .provider(rawEventID: "request-headers"))
        }

        return LLMRequest(
            headers: headers,
            system: system,
            messages: messages,
            tools: tools,
            redactedRaw: .init(value: String(decoding: redactedBody, as: UTF8.self))
        )
    }

    public mutating func normalize(
        _ event: SSEEvent,
        rawEventID: String,
        chunkSequence: UInt64
    ) throws -> [NormalizedEvent] {
        let rawEventID = Self.safeEventID(rawEventID)
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: Data(event.data.utf8)) as? [String: Any] else {
                throw AnthropicAdapterError.malformedJSON(scope: .event)
            }
            object = value
        } catch let error as AnthropicAdapterError {
            throw error
        } catch {
            throw AnthropicAdapterError.malformedJSON(scope: .event)
        }

        let type = (object["type"] as? String) ?? event.event
        let source = ValueSource.provider(rawEventID: rawEventID, chunkSequence: chunkSequence)
        let raw = RedactedPayload(value: event.data)

        switch type {
        case "message_start":
            let message = try objectDictionary(object, "message", eventType: type)
            guard let usage = message["usage"] as? [String: Any] else {
                throw AnthropicAdapterError.schema(eventType: type, field: "message.usage")
            }
            return [makeUsageEvent(usage, source: source, raw: raw, id: rawEventID)]

        case "content_block_start":
            let index = try integer(object, "index", eventType: type)
            let contentBlock = try objectDictionary(object, "content_block", eventType: type)
            let blockType = try string(contentBlock, "type", eventType: type, path: "content_block.type")
            let state: BlockState
            let delta: String?
            switch blockType {
            case "text":
                state = .init(kind: .text)
                delta = contentBlock["text"] as? String
            case "tool_use":
                state = .init(kind: .toolUse)
                var identity: [String: Any] = [:]
                if let id = contentBlock["id"] as? String { identity["id"] = id }
                if let name = contentBlock["name"] as? String { identity["name"] = name }
                delta = identity.isEmpty ? nil : Self.canonicalJSON(identity)
            default:
                state = .init(kind: .unknown)
                delta = nil
            }
            blocks[index] = state
            return [makeEvent(
                id: rawEventID,
                type: .blockStarted,
                blockIndex: index,
                delta: delta.map { .init(value: $0, source: source) },
                raw: raw,
                source: source
            )]

        case "content_block_delta":
            let index = try integer(object, "index", eventType: type)
            let deltaObject = try objectDictionary(object, "delta", eventType: type)
            let deltaType = try string(deltaObject, "type", eventType: type, path: "delta.type")
            switch deltaType {
            case "text_delta":
                let text = try string(deltaObject, "text", eventType: type, path: "delta.text")
                return [makeEvent(
                    id: rawEventID, type: .textDelta, blockIndex: index,
                    delta: .init(value: text, source: source), raw: raw, source: source
                )]
            case "input_json_delta":
                let partial = try string(deltaObject, "partial_json", eventType: type, path: "delta.partial_json")
                var state = blocks[index] ?? .init(kind: .toolUse)
                state.partialJSON.append(partial)
                blocks[index] = state
                return [makeEvent(
                    id: rawEventID, type: .toolCallDelta, blockIndex: index,
                    delta: .init(value: partial, source: source), raw: raw, source: source
                )]
            default:
                return [makeEvent(id: rawEventID, type: .unknown, blockIndex: index, raw: raw, source: source)]
            }

        case "content_block_stop":
            let index = try integer(object, "index", eventType: type)
            let state = blocks.removeValue(forKey: index)
            var output: [NormalizedEvent] = []
            var completedDelta: SourcedValue<String>?
            if state?.kind == .toolUse, let partial = state?.partialJSON, !partial.isEmpty {
                if let canonical = canonicalJSONObject(partial) {
                    completedDelta = .init(value: canonical, source: source)
                } else {
                    // Do not attach raw event or buffered input to this diagnostic.
                    let diagnosticSource = ValueSource.inferred(
                        confidence: .high,
                        rawEventID: rawEventID,
                        chunkSequence: chunkSequence
                    )
                    output.append(makeEvent(
                        id: "\(rawEventID):malformed", type: .error, blockIndex: index,
                        delta: .init(value: "anthropic.malformed_tool_input", source: diagnosticSource),
                        raw: nil, source: diagnosticSource
                    ))
                }
            }
            output.append(makeEvent(
                id: rawEventID, type: .blockCompleted, blockIndex: index,
                delta: completedDelta, raw: raw, source: source
            ))
            return output

        case "message_delta":
            guard let usage = object["usage"] as? [String: Any] else {
                throw AnthropicAdapterError.schema(eventType: type, field: "usage")
            }
            return [makeUsageEvent(usage, source: source, raw: raw, id: rawEventID)]

        case "message_stop":
            return [makeEvent(id: rawEventID, type: .completed, raw: raw, source: source)]

        case "error":
            return [makeEvent(id: rawEventID, type: .error, raw: raw, source: source)]

        default:
            return [makeEvent(id: rawEventID, type: .unknown, raw: raw, source: source)]
        }
    }

    private mutating func makeUsageEvent(
        _ object: [String: Any],
        source: ValueSource,
        raw: RedactedPayload,
        id: String
    ) -> NormalizedEvent {
        usageRevision += 1
        let update = UsageSnapshot(
            revision: usageRevision,
            inputTokens: usageValue(object["input_tokens"], source: source),
            outputTokens: usageValue(object["output_tokens"], source: source),
            cacheReadTokens: usageValue(object["cache_read_input_tokens"], source: source),
            cacheCreationTokens: usageValue(object["cache_creation_input_tokens"], source: source)
        )
        let merged = currentUsage?.merging(update) ?? update
        currentUsage = merged
        return makeEvent(id: id, type: .usageUpdated, usage: merged, raw: raw, source: source)
    }
}

private extension AnthropicMessagesAdapter {
    enum BlockKind: Sendable { case text, toolUse, unknown }

    struct BlockState: Sendable {
        var kind: BlockKind
        var partialJSON = ""
    }

    static func normalizeContent(_ value: Any?, source: ValueSource) -> [ContentBlock] {
        if let text = value as? String {
            return [.init(kind: .text, value: text, source: source)]
        }
        guard let items = value as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            let type = item["type"] as? String ?? "unknown"
            switch type {
            case "text":
                return (item["text"] as? String).map { .init(kind: .text, value: $0, source: source) }
            case "tool_use":
                return canonicalJSON(item).map { .init(kind: .toolUse, value: $0, source: source) }
            case "tool_result":
                return canonicalJSON(item).map { .init(kind: .toolResult, value: $0, source: source) }
            case "image":
                return canonicalJSON(item).map { .init(kind: .image, value: $0, source: source) }
            default:
                return canonicalJSON(item).map { .init(kind: .unknown, value: $0, source: source) }
            }
        }
    }

    static func canonicalJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func safeEventID(_ value: String) -> String {
        let lowered = value.lowercased()
        let looksSensitive = lowered.contains("bearer ")
            || lowered.contains("sk-")
            || lowered.contains("api_key")
            || lowered.contains("apikey")
            || lowered.contains("x-api-key")
        let allowed = value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
        }
        guard !value.isEmpty, value.utf8.count <= 128, allowed, !looksSensitive else {
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in value.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
            return "anthropic-event-\(String(hash, radix: 16))"
        }
        return value
    }

    func canonicalJSONObject(_ value: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any]
        else { return nil }
        return Self.canonicalJSON(object)
    }

    func objectDictionary(
        _ object: [String: Any],
        _ key: String,
        eventType: String
    ) throws -> [String: Any] {
        guard let value = object[key] as? [String: Any] else {
            throw AnthropicAdapterError.schema(eventType: eventType, field: key)
        }
        return value
    }

    func integer(_ object: [String: Any], _ key: String, eventType: String) throws -> Int {
        guard let value = object[key] as? NSNumber else {
            throw AnthropicAdapterError.schema(eventType: eventType, field: key)
        }
        return value.intValue
    }

    func string(
        _ object: [String: Any],
        _ key: String,
        eventType: String,
        path: String
    ) throws -> String {
        guard let value = object[key] as? String else {
            throw AnthropicAdapterError.schema(eventType: eventType, field: path)
        }
        return value
    }

    func usageValue(_ value: Any?, source: ValueSource) -> UsageValue? {
        guard let number = value as? NSNumber else { return nil }
        return .init(value: number.intValue, source: source)
    }

    func makeEvent(
        id: String,
        type: NormalizedEventType,
        blockIndex: Int? = nil,
        delta: SourcedValue<String>? = nil,
        usage: UsageSnapshot? = nil,
        raw: RedactedPayload? = nil,
        source: ValueSource
    ) -> NormalizedEvent {
        .init(
            id: id,
            type: type,
            blockIndex: blockIndex,
            delta: delta,
            usage: usage,
            redactedRaw: raw,
            source: source
        )
    }
}
