import Foundation

public struct LLMCallID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

public enum SourceKind: String, Sendable, Codable, Equatable {
    case providerReported
    case locallyEstimated
    case inferred
}

public enum SourceConfidence: String, Sendable, Codable, Equatable {
    case exact
    case high
    case medium
    case low
}

/// Evidence describing where a normalized value came from.
///
/// `rawEventID` and `chunkSequence` intentionally use stable wire-level identifiers
/// rather than retaining provider or proxy implementation objects.
public struct ValueSource: Sendable, Codable, Equatable {
    public var kind: SourceKind
    public var confidence: SourceConfidence
    public var rawEventID: String?
    public var chunkSequence: UInt64?

    public init(
        kind: SourceKind,
        confidence: SourceConfidence,
        rawEventID: String? = nil,
        chunkSequence: UInt64? = nil
    ) {
        self.kind = kind
        self.confidence = confidence
        self.rawEventID = rawEventID
        self.chunkSequence = chunkSequence
    }

    public static func provider(rawEventID: String? = nil, chunkSequence: UInt64? = nil) -> Self {
        .init(kind: .providerReported, confidence: .exact, rawEventID: rawEventID, chunkSequence: chunkSequence)
    }

    public static func estimated(
        confidence: SourceConfidence,
        rawEventID: String? = nil,
        chunkSequence: UInt64? = nil
    ) -> Self {
        .init(kind: .locallyEstimated, confidence: confidence, rawEventID: rawEventID, chunkSequence: chunkSequence)
    }

    public static func inferred(
        confidence: SourceConfidence,
        rawEventID: String? = nil,
        chunkSequence: UInt64? = nil
    ) -> Self {
        .init(kind: .inferred, confidence: confidence, rawEventID: rawEventID, chunkSequence: chunkSequence)
    }
}

public struct SourcedValue<Value: Sendable & Codable & Equatable>: Sendable, Codable, Equatable {
    public var value: Value
    public var source: ValueSource

    public init(value: Value, source: ValueSource) {
        self.value = value
        self.source = source
    }
}

/// A redacted payload plus its original post-redaction byte size.
public struct RedactedPayload: Sendable, Codable, Equatable {
    public var value: String
    public var byteCount: Int
    public var truncated: Bool

    public init(value: String, byteCount: Int? = nil, truncated: Bool = false) {
        self.value = value
        self.byteCount = byteCount ?? value.utf8.count
        self.truncated = truncated
    }

    public var retainedByteCount: Int { value.utf8.count }
}

public struct CallIdentity: Sendable, Codable, Equatable {
    public var id: LLMCallID
    public var provider: String
    public var api: String
    public var model: String?
    public var adapterVersion: String

    public init(id: LLMCallID, provider: String, api: String, model: String? = nil, adapterVersion: String) {
        self.id = id
        self.provider = provider
        self.api = api
        self.model = model
        self.adapterVersion = adapterVersion
    }
}

public struct RedactedHeader: Sendable, Codable, Equatable {
    public var name: String
    public var value: String
    public var source: ValueSource

    public init(name: String, value: String, source: ValueSource) {
        self.name = name
        self.value = value
        self.source = source
    }
}

public enum ContentKind: String, Sendable, Codable, Equatable {
    case text
    case image
    case toolUse
    case toolResult
    case unknown
}

public struct ContentBlock: Sendable, Codable, Equatable {
    public var kind: ContentKind
    public var value: String
    public var source: ValueSource

    public init(kind: ContentKind, value: String, source: ValueSource) {
        self.kind = kind
        self.value = value
        self.source = source
    }
}

public struct LLMMessage: Sendable, Codable, Equatable {
    public var role: String
    public var content: [ContentBlock]
    public var source: ValueSource

    public init(role: String, content: [ContentBlock], source: ValueSource) {
        self.role = role
        self.content = content
        self.source = source
    }
}

public struct ToolDefinition: Sendable, Codable, Equatable {
    public var name: String
    public var description: String?
    public var redactedSchema: RedactedPayload?
    public var source: ValueSource

    public init(name: String, description: String? = nil, redactedSchema: RedactedPayload? = nil, source: ValueSource) {
        self.name = name
        self.description = description
        self.redactedSchema = redactedSchema
        self.source = source
    }
}

public struct LLMRequest: Sendable, Codable, Equatable {
    public var headers: [RedactedHeader]
    public var system: [ContentBlock]
    public var messages: [LLMMessage]
    public var tools: [ToolDefinition]
    public var redactedRaw: RedactedPayload?

    public init(
        headers: [RedactedHeader] = [],
        system: [ContentBlock] = [],
        messages: [LLMMessage] = [],
        tools: [ToolDefinition] = [],
        redactedRaw: RedactedPayload? = nil
    ) {
        self.headers = headers
        self.system = system
        self.messages = messages
        self.tools = tools
        self.redactedRaw = redactedRaw
    }
}

public struct TransportChunk: Sendable, Codable, Equatable {
    public var sequence: UInt64
    public var monotonicNs: UInt64
    public var byteCount: Int
    public var redactedPreview: RedactedPayload?

    public init(sequence: UInt64, monotonicNs: UInt64, byteCount: Int, redactedPreview: RedactedPayload? = nil) {
        self.sequence = sequence
        self.monotonicNs = monotonicNs
        self.byteCount = byteCount
        self.redactedPreview = redactedPreview
    }
}

public enum NormalizedEventType: String, Sendable, Codable, Equatable {
    case blockStarted
    case textDelta
    case toolCallDelta
    case blockCompleted
    case usageUpdated
    case completed
    case error
    case unknown
}

public struct NormalizedEvent: Sendable, Codable, Equatable {
    public var id: String
    public var type: NormalizedEventType
    public var blockIndex: Int?
    public var delta: SourcedValue<String>?
    public var usage: UsageSnapshot?
    public var redactedRaw: RedactedPayload?
    public var source: ValueSource

    public init(
        id: String,
        type: NormalizedEventType,
        blockIndex: Int? = nil,
        delta: SourcedValue<String>? = nil,
        usage: UsageSnapshot? = nil,
        redactedRaw: RedactedPayload? = nil,
        source: ValueSource
    ) {
        self.id = id
        self.type = type
        self.blockIndex = blockIndex
        self.delta = delta
        self.usage = usage
        self.redactedRaw = redactedRaw
        self.source = source
    }
}

public typealias UsageValue = SourcedValue<Int>

public struct UsageSnapshot: Sendable, Codable, Equatable {
    public var revision: UInt64
    public var inputTokens: UsageValue?
    public var outputTokens: UsageValue?
    public var cacheReadTokens: UsageValue?
    public var cacheCreationTokens: UsageValue?
    public var totalTokens: UsageValue?

    public init(
        revision: UInt64 = 0,
        inputTokens: UsageValue? = nil,
        outputTokens: UsageValue? = nil,
        cacheReadTokens: UsageValue? = nil,
        cacheCreationTokens: UsageValue? = nil,
        totalTokens: UsageValue? = nil
    ) {
        self.revision = revision
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.totalTokens = totalTokens
    }

    /// Applies a newer incremental provider snapshot without erasing fields the
    /// provider omitted from that revision.
    public func merging(_ revision: UsageSnapshot) -> UsageSnapshot {
        .init(
            revision: revision.revision,
            inputTokens: revision.inputTokens ?? inputTokens,
            outputTokens: revision.outputTokens ?? outputTokens,
            cacheReadTokens: revision.cacheReadTokens ?? cacheReadTokens,
            cacheCreationTokens: revision.cacheCreationTokens ?? cacheCreationTokens,
            totalTokens: revision.totalTokens ?? totalTokens
        )
    }
}

public struct CallTimeline: Sendable, Codable, Equatable {
    public var sentNs: UInt64?
    public var responseHeadersNs: UInt64?
    public var firstEventNs: UInt64?
    public var firstTextNs: UInt64?
    public var finishNs: UInt64?
    public var eofNs: UInt64?

    public init(
        sentNs: UInt64? = nil,
        responseHeadersNs: UInt64? = nil,
        firstEventNs: UInt64? = nil,
        firstTextNs: UInt64? = nil,
        finishNs: UInt64? = nil,
        eofNs: UInt64? = nil
    ) {
        self.sentNs = sentNs
        self.responseHeadersNs = responseHeadersNs
        self.firstEventNs = firstEventNs
        self.firstTextNs = firstTextNs
        self.finishNs = finishNs
        self.eofNs = eofNs
    }
}

public enum CompletionState: String, Sendable, Codable, Equatable, Hashable {
    case completed
    case providerError = "provider_error"
    case transportError = "transport_error"
    case cancelled
    case truncated
    case unknown
}

public enum CallWarningCode: String, Sendable, Codable, Equatable {
    case sequenceGap
    case sequenceOutOfOrder
    case chunkCapacityExceeded
    case eventCapacityExceeded
    case payloadTruncated
    case staleUsageRevision
    case unknownCall
    case providerRecognitionUncertain
    case providerSchemaError
    case sseError
    case ipcDroppedMessages
}

public struct CallWarning: Sendable, Codable, Equatable {
    public var code: CallWarningCode
    public var message: String
    public var sequence: UInt64?
    public var droppedCount: Int

    public init(code: CallWarningCode, message: String, sequence: UInt64? = nil, droppedCount: Int = 0) {
        self.code = code
        self.message = message
        self.sequence = sequence
        self.droppedCount = droppedCount
    }
}

public struct LLMCall: Sendable, Codable, Equatable {
    public var identity: CallIdentity
    public var request: LLMRequest
    public var chunks: [TransportChunk]
    public var events: [NormalizedEvent]
    public var usage: UsageSnapshot
    public var timeline: CallTimeline
    public var completionState: CompletionState
    public var warnings: [CallWarning]

    public init(
        identity: CallIdentity,
        request: LLMRequest = .init(),
        chunks: [TransportChunk] = [],
        events: [NormalizedEvent] = [],
        usage: UsageSnapshot = .init(),
        timeline: CallTimeline = .init(),
        completionState: CompletionState = .unknown,
        warnings: [CallWarning] = []
    ) {
        self.identity = identity
        self.request = request
        self.chunks = chunks
        self.events = events
        self.usage = usage
        self.timeline = timeline
        self.completionState = completionState
        self.warnings = warnings
    }

    public var retainedPayloadByteCount: Int {
        let headerBytes = request.headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count }
        let systemBytes = request.system.reduce(0) { $0 + $1.value.utf8.count }
        let messageBytes = request.messages.reduce(0) { result, message in
            result + message.role.utf8.count + message.content.reduce(0) { $0 + $1.value.utf8.count }
        }
        let requestBytes = request.redactedRaw?.retainedByteCount ?? 0
        let toolBytes = request.tools.reduce(0) {
            $0 + $1.name.utf8.count + ($1.description?.utf8.count ?? 0) + ($1.redactedSchema?.retainedByteCount ?? 0)
        }
        let chunkBytes = chunks.reduce(0) { $0 + ($1.redactedPreview?.retainedByteCount ?? 0) }
        let eventBytes = events.reduce(0) {
            $0 + ($1.delta?.value.utf8.count ?? 0) + ($1.redactedRaw?.retainedByteCount ?? 0)
        }
        return headerBytes + systemBytes + messageBytes + requestBytes + toolBytes + chunkBytes + eventBytes
    }
}
