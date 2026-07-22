import Foundation

/// Incrementally parses a UTF-8 `text/event-stream` independently of network chunk boundaries.
public struct SSEParser: Sendable {
    public static let defaultMaximumLineBytes = 64 * 1_024
    public static let defaultMaximumEventBytes = 1_048_576

    public private(set) var lastEventID = ""
    public private(set) var retryMilliseconds: Int?
    public private(set) var failure: SSEParserError?

    public var bufferedByteCount: Int { isTerminated ? 0 : pendingByteCount }

    private let maximumLineBytes: Int
    private let maximumEventBytes: Int
    private var lineBytes: [UInt8] = []
    private var lineStartOffset = 0
    private var nextByteOffset = 0
    private var shouldSkipLF = false
    private var hasDecodedFirstLine = false
    private var isTerminated = false

    private var eventType = ""
    private var dataLines: [String] = []
    private var hasDataField = false
    private var pendingByteCount = 0
    private var hasPendingFieldLines = false

    public init(
        maximumLineBytes: Int = SSEParser.defaultMaximumLineBytes,
        maximumEventBytes: Int = SSEParser.defaultMaximumEventBytes
    ) {
        self.maximumLineBytes = max(1, maximumLineBytes)
        self.maximumEventBytes = max(1, maximumEventBytes)
        lineBytes.reserveCapacity(min(self.maximumLineBytes, 4_096))
    }

    /// Consumes one content-decoded network chunk and returns only events completed by this chunk.
    /// HTTP gzip/brotli decoding belongs to the transport layer before this API.
    public mutating func append(_ chunk: Data) throws -> [SSEEvent] {
        guard !isTerminated else { throw SSEParserError.parserTerminated }

        var events: [SSEEvent] = []
        for byte in chunk {
            nextByteOffset += 1

            if shouldSkipLF {
                shouldSkipLF = false
                if byte == 0x0a {
                    if pendingByteCount > 0 {
                        pendingByteCount += 1
                        if pendingByteCount > maximumEventBytes {
                            let error = SSEParserError.eventTooLarge(limit: maximumEventBytes, byteOffset: nextByteOffset - 1)
                            fail(with: error)
                            throw error
                        }
                    }
                    lineStartOffset = nextByteOffset
                    continue
                }
            }

            pendingByteCount += 1
            if pendingByteCount > maximumEventBytes {
                let error = SSEParserError.eventTooLarge(limit: maximumEventBytes, byteOffset: nextByteOffset - 1)
                fail(with: error)
                throw error
            }
            switch byte {
            case 0x0d:
                try processBufferedLine(into: &events)
                shouldSkipLF = true
                lineStartOffset = nextByteOffset
            case 0x0a:
                try processBufferedLine(into: &events)
                lineStartOffset = nextByteOffset
            default:
                lineBytes.append(byte)
                if lineBytes.count > maximumLineBytes {
                    let error = SSEParserError.lineTooLong(limit: maximumLineBytes, byteOffset: lineStartOffset)
                    fail(with: error)
                    throw error
                }
            }
        }
        return events
    }

    /// Ends parsing without dispatching a block that was not closed by an empty line.
    public mutating func finish() throws -> SSEStreamTermination {
        guard !isTerminated else { throw SSEParserError.parserTerminated }

        if !lineBytes.isEmpty, String(bytes: lineBytes, encoding: .utf8) == nil {
            let error = SSEParserError.invalidUTF8(byteOffset: lineStartOffset)
            fail(with: error)
            throw error
        }

        let hasPendingFields = hasPendingFieldLines || !lineBytes.isEmpty
        isTerminated = true
        lineBytes.removeAll(keepingCapacity: false)
        if pendingByteCount == 0 {
            return .complete
        }
        return .truncated(
            SSETruncationEvidence(
                pendingByteCount: pendingByteCount,
                hasPendingFields: hasPendingFields
            )
        )
    }

    private mutating func processBufferedLine(into events: inout [SSEEvent]) throws {
        guard var line = String(bytes: lineBytes, encoding: .utf8) else {
            let error = SSEParserError.invalidUTF8(byteOffset: lineStartOffset)
            fail(with: error)
            throw error
        }
        lineBytes.removeAll(keepingCapacity: true)

        if !hasDecodedFirstLine {
            hasDecodedFirstLine = true
            if line.hasPrefix("\u{feff}") {
                line.removeFirst()
            }
        }

        if line.isEmpty {
            dispatch(into: &events)
            pendingByteCount = 0
            hasPendingFieldLines = false
            return
        }
        if line.first == ":" { return }

        hasPendingFieldLines = true
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }

        switch field {
        case "event":
            eventType = String(value)
        case "data":
            hasDataField = true
            dataLines.append(String(value))
        case "id":
            if !value.contains("\0") { lastEventID = String(value) }
        case "retry":
            if !value.isEmpty,
               value.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
               let parsed = Int(value) {
                retryMilliseconds = parsed
            }
        default:
            break
        }
    }

    private mutating func dispatch(into events: inout [SSEEvent]) {
        if hasDataField {
            events.append(
                SSEEvent(
                    event: eventType.isEmpty ? "message" : eventType,
                    data: dataLines.joined(separator: "\n"),
                    lastEventID: lastEventID
                )
            )
        }
        eventType = ""
        dataLines.removeAll(keepingCapacity: true)
        hasDataField = false
    }

    private mutating func fail(with error: SSEParserError) {
        failure = error
        isTerminated = true
        lineBytes.removeAll(keepingCapacity: false)
        dataLines.removeAll(keepingCapacity: false)
        eventType.removeAll(keepingCapacity: false)
        pendingByteCount = 0
        hasDataField = false
        hasPendingFieldLines = false
    }
}
