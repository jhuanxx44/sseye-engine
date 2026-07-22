import Foundation

/// A provider-independent event produced after an SSE block is closed by an empty line.
public struct SSEEvent: Codable, Equatable, Sendable {
    public let event: String
    public let data: String
    public let lastEventID: String

    public init(event: String, data: String, lastEventID: String) {
        self.event = event
        self.data = data
        self.lastEventID = lastEventID
    }

    private enum CodingKeys: String, CodingKey {
        case event
        case data
        case lastEventID = "last_event_id"
    }
}

/// Non-sensitive evidence that the transport ended between SSE event boundaries.
public struct SSETruncationEvidence: Equatable, Sendable {
    public let pendingByteCount: Int
    public let hasPendingFields: Bool

    public init(pendingByteCount: Int, hasPendingFields: Bool) {
        self.pendingByteCount = pendingByteCount
        self.hasPendingFields = hasPendingFields
    }
}

public enum SSEStreamTermination: Equatable, Sendable {
    case complete
    case truncated(SSETruncationEvidence)
}

public enum SSEParserError: Error, Equatable, Sendable {
    case invalidUTF8(byteOffset: Int)
    case lineTooLong(limit: Int, byteOffset: Int)
    case eventTooLarge(limit: Int, byteOffset: Int)
    case parserTerminated
}
