import Foundation

public enum OpenAIResponsesAdapterError: Error, Equatable, Sendable {
    case malformedJSON(eventType: String?)
    case missingEventType
    case invalidField(eventType: String, field: String)
    case invalidRequest
}

public struct OpenAIResponsesAdapterOutput: Equatable, Sendable {
    public var events: [NormalizedEvent]
    public var warnings: [String]

    public init(events: [NormalizedEvent] = [], warnings: [String] = []) {
        self.events = events
        self.warnings = warnings
    }
}

/// Maps OpenAI Responses API request and typed SSE payloads into the provider-independent domain.
///
/// The adapter deliberately accepts `SSEEvent` instead of network bytes: network chunks, SSE
/// records, and provider events remain separate layers. It does not support Chat Completions.
public struct OpenAIResponsesAdapter: Sendable {
    public static let version = "openai-responses-v1"

    public private(set) var latestUsage: UsageSnapshot?
    public private(set) var functionCallArguments: [String: String] = [:]

    private var generatedEventNumber: UInt64 = 0
    private var usageRevision: UInt64 = 0

    public init() {}

    public func parseRequest(
        _ body: Data,
        headers: [String: String] = [:],
        chunkSequence: UInt64? = nil
    ) throws -> LLMRequest {
        guard let object = try? JSONSerialization.jsonObject(with: body),
              let request = object as? [String: Any] else {
            throw OpenAIResponsesAdapterError.invalidRequest
        }

        let source = ValueSource.provider(chunkSequence: chunkSequence)
        let system = parseSystem(request["instructions"], source: source)
        let messages = parseInput(request["input"], source: source)
        let tools = parseTools(request["tools"], source: source)
        let redactedHeaders = headers
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { name, value in
                RedactedHeader(name: name, value: OpenAIRawRedactor.header(name: name, value: value), source: source)
            }

        guard let raw = OpenAIRawRedactor.payload(from: request) else {
            throw OpenAIResponsesAdapterError.invalidRequest
        }
        return LLMRequest(
            headers: redactedHeaders,
            system: system,
            messages: messages,
            tools: tools,
            redactedRaw: raw
        )
    }

    public mutating func consume(
        _ sseEvent: SSEEvent,
        chunkSequence: UInt64? = nil
    ) throws -> OpenAIResponsesAdapterOutput {
        guard let data = sseEvent.data.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            throw OpenAIResponsesAdapterError.malformedJSON(eventType: sseEvent.event == "message" ? nil : sseEvent.event)
        }
        guard let type = json["type"] as? String, !type.isEmpty else {
            throw OpenAIResponsesAdapterError.missingEventType
        }

        let safeType = OpenAIRawRedactor.string(type)
        let eventID = rawEventID(json: json, sseEvent: sseEvent, type: safeType)
        let source = ValueSource.provider(rawEventID: eventID, chunkSequence: chunkSequence)
        guard let raw = OpenAIRawRedactor.payload(from: json) else {
            throw OpenAIResponsesAdapterError.malformedJSON(eventType: type)
        }

        func normalized(
            _ normalizedType: NormalizedEventType,
            blockIndex: Int? = nil,
            delta: String? = nil,
            usage: UsageSnapshot? = nil,
            suffix: String? = nil
        ) -> NormalizedEvent {
            NormalizedEvent(
                id: suffix.map { "\(eventID):\($0)" } ?? eventID,
                type: normalizedType,
                blockIndex: blockIndex,
                delta: delta.map { SourcedValue(value: $0, source: source) },
                usage: usage,
                redactedRaw: raw,
                source: source
            )
        }

        let outputIndex = integer(json["output_index"])
        switch type {
        case "response.created":
            return .init(events: [normalized(.blockStarted)])

        case "response.output_item.added":
            if let item = json["item"] as? [String: Any], item["type"] as? String == "function_call" {
                let key = functionCallKey(json: json, item: item)
                functionCallArguments[key] = item["arguments"] as? String ?? ""
            }
            return .init(events: [normalized(.blockStarted, blockIndex: outputIndex)])

        case "response.content_part.added":
            return .init(events: [normalized(.blockStarted, blockIndex: integer(json["content_index"]) ?? outputIndex)])

        case "response.output_text.delta":
            guard let delta = json["delta"] as? String else {
                throw OpenAIResponsesAdapterError.invalidField(eventType: type, field: "delta")
            }
            return .init(events: [normalized(.textDelta, blockIndex: outputIndex, delta: delta)])

        case "response.function_call_arguments.delta":
            guard let delta = json["delta"] as? String else {
                throw OpenAIResponsesAdapterError.invalidField(eventType: type, field: "delta")
            }
            let key = functionCallKey(json: json, item: nil)
            functionCallArguments[key, default: ""] += delta
            return .init(events: [normalized(.toolCallDelta, blockIndex: outputIndex, delta: delta)])

        case "response.output_item.done":
            let item = json["item"] as? [String: Any]
            var arguments: String?
            if item?["type"] as? String == "function_call" {
                let key = functionCallKey(json: json, item: item)
                arguments = (item?["arguments"] as? String) ?? functionCallArguments[key]
                if let arguments { functionCallArguments[key] = arguments }
            }
            return .init(events: [normalized(.blockCompleted, blockIndex: outputIndex, delta: arguments)])

        case "response.completed":
            let usage = parseUsage(json: json, source: source)
            if let usage {
                latestUsage = latestUsage?.merging(usage) ?? usage
            }
            var events: [NormalizedEvent] = []
            if let latestUsage {
                events.append(normalized(.usageUpdated, usage: latestUsage, suffix: "usage"))
            }
            events.append(normalized(.completed, usage: latestUsage, suffix: "completed"))
            return .init(events: events)

        case "response.failed":
            return .init(events: [normalized(.error)])

        default:
            return .init(
                events: [normalized(.unknown)],
                warnings: ["Unsupported OpenAI Responses event type: \(safeType)"]
            )
        }
    }

    private mutating func rawEventID(json: [String: Any], sseEvent: SSEEvent, type: String) -> String {
        if let id = json["event_id"] as? String, !id.isEmpty { return OpenAIRawRedactor.string(id) }
        if !sseEvent.lastEventID.isEmpty { return OpenAIRawRedactor.string(sseEvent.lastEventID) }
        generatedEventNumber += 1
        if let sequence = integer(json["sequence_number"]) { return "\(type):\(sequence)" }
        return "\(type):generated-\(generatedEventNumber)"
    }

    private mutating func parseUsage(json: [String: Any], source: ValueSource) -> UsageSnapshot? {
        guard let response = json["response"] as? [String: Any],
              let usage = response["usage"] as? [String: Any] else { return nil }
        usageRevision += 1
        let inputDetails = usage["input_tokens_details"] as? [String: Any]
        return UsageSnapshot(
            revision: usageRevision,
            inputTokens: usageValue(usage["input_tokens"], source: source),
            outputTokens: usageValue(usage["output_tokens"], source: source),
            cacheReadTokens: usageValue(inputDetails?["cached_tokens"], source: source),
            totalTokens: usageValue(usage["total_tokens"], source: source)
        )
    }

    private func usageValue(_ value: Any?, source: ValueSource) -> UsageValue? {
        integer(value).map { UsageValue(value: $0, source: source) }
    }

    private func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    private func functionCallKey(json: [String: Any], item: [String: Any]?) -> String {
        (json["item_id"] as? String)
            ?? (item?["id"] as? String)
            ?? (item?["call_id"] as? String)
            ?? "output:\(integer(json["output_index"]) ?? -1)"
    }

    private func parseSystem(_ value: Any?, source: ValueSource) -> [ContentBlock] {
        if let text = value as? String { return [.init(kind: .text, value: text, source: source)] }
        guard let parts = value as? [[String: Any]] else { return [] }
        return parts.compactMap { part in
            guard let text = part["text"] as? String else { return nil }
            return ContentBlock(kind: .text, value: text, source: source)
        }
    }

    private func parseInput(_ value: Any?, source: ValueSource) -> [LLMMessage] {
        if let text = value as? String {
            return [.init(role: "user", content: [.init(kind: .text, value: text, source: source)], source: source)]
        }
        guard let items = value as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let role = item["role"] as? String else { return nil }
            let blocks: [ContentBlock]
            if let text = item["content"] as? String {
                blocks = [.init(kind: .text, value: text, source: source)]
            } else if let content = item["content"] as? [[String: Any]] {
                blocks = content.compactMap { part in
                    if let text = part["text"] as? String {
                        return .init(kind: .text, value: text, source: source)
                    }
                    if let url = part["image_url"] as? String {
                        return .init(kind: .image, value: OpenAIRawRedactor.string(url), source: source)
                    }
                    return nil
                }
            } else {
                blocks = []
            }
            return LLMMessage(role: role, content: blocks, source: source)
        }
    }

    private func parseTools(_ value: Any?, source: ValueSource) -> [ToolDefinition] {
        guard let tools = value as? [[String: Any]] else { return [] }
        return tools.compactMap { tool in
            guard tool["type"] as? String == "function", let name = tool["name"] as? String else { return nil }
            let schema = tool["parameters"].flatMap(OpenAIRawRedactor.payload(from:))
            return .init(name: name, description: tool["description"] as? String, redactedSchema: schema, source: source)
        }
    }
}

private enum OpenAIRawRedactor {
    private static let sensitiveKeys: Set<String> = [
        "authorization", "proxy-authorization", "x-api-key", "api_key", "apikey",
        "cookie", "set-cookie", "access_token", "refresh_token", "id_token",
        "client_secret", "password", "signature", "x-amz-signature"
    ]

    static func header(name: String, value: String) -> String {
        sensitiveKeys.contains(name.lowercased()) ? "[REDACTED]" : string(value)
    }

    static func payload(from value: Any) -> RedactedPayload? {
        let sanitized = sanitize(value)
        guard JSONSerialization.isValidJSONObject(sanitized),
              let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return RedactedPayload(value: text)
    }

    static func string(_ value: String) -> String {
        var result = value
        result = replacing(pattern: "(?i)Bearer\\s+[A-Za-z0-9._~+/=-]+", in: result, with: "Bearer [REDACTED]")
        result = replacing(pattern: "(?i)\\bsk-[A-Za-z0-9_-]{8,}\\b", in: result, with: "[REDACTED]")
        result = replacing(
            pattern: "(?i)([?&](?:api[_-]?key|token|signature|x-amz-signature)=)[^&#\\s]+",
            in: result,
            with: "$1[REDACTED]"
        )
        return result
    }

    private static func sanitize(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return Dictionary(uniqueKeysWithValues: dictionary.map { key, nested in
                (key, sensitiveKeys.contains(key.lowercased()) ? "[REDACTED]" : sanitize(nested))
            })
        }
        if let array = value as? [Any] { return array.map(sanitize) }
        if let value = value as? String { return string(value) }
        return value
    }

    private static func replacing(pattern: String, in value: String, with replacement: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return value }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.stringByReplacingMatches(in: value, range: range, withTemplate: replacement)
    }
}
