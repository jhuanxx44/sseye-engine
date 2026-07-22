import Foundation
import SSEyeCore

public struct IPCMessage: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let type: String
    public let flowID: String?
    public let sequence: Int?
    public let monotonicNS: UInt64?
    public let payloadUTF8: String?
    public let payloadBase64: String?
    public let payloadEncoding: String?
    public let byteCount: Int?
    public let truncated: Bool?
    public let nonce: String?
    public let mitmproxyVersion: String?
    public let addonVersion: String?
    public let mode: String?
    public let listenAddress: String?
    public let droppedCount: Int?
    public let droppedSinceLast: Int?
    public let provider: String?
    public let method: String?
    public let url: String?
    public let headers: [[String]]?
    public let statusCode: Int?
    public let reason: String?
    public let category: String?
    public let message: String?
    public let error: String?

    public init(
        schemaVersion: Int = SSEyeCore.schemaVersion,
        type: String,
        flowID: String? = nil,
        sequence: Int? = nil,
        monotonicNS: UInt64? = nil,
        payloadUTF8: String? = nil,
        payloadBase64: String? = nil,
        payloadEncoding: String? = nil,
        byteCount: Int? = nil,
        truncated: Bool? = nil,
        nonce: String? = nil,
        mitmproxyVersion: String? = nil,
        addonVersion: String? = nil,
        mode: String? = nil,
        listenAddress: String? = nil,
        droppedCount: Int? = nil,
        droppedSinceLast: Int? = nil,
        provider: String? = nil,
        method: String? = nil,
        url: String? = nil,
        headers: [[String]]? = nil,
        statusCode: Int? = nil,
        reason: String? = nil,
        category: String? = nil,
        message: String? = nil,
        error: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.type = type
        self.flowID = flowID
        self.sequence = sequence
        self.monotonicNS = monotonicNS
        self.payloadUTF8 = payloadUTF8
        self.payloadBase64 = payloadBase64
        self.payloadEncoding = payloadEncoding
        self.byteCount = byteCount
        self.truncated = truncated
        self.nonce = nonce
        self.mitmproxyVersion = mitmproxyVersion
        self.addonVersion = addonVersion
        self.mode = mode
        self.listenAddress = listenAddress
        self.droppedCount = droppedCount
        self.droppedSinceLast = droppedSinceLast
        self.provider = provider
        self.method = method
        self.url = url
        self.headers = headers
        self.statusCode = statusCode
        self.reason = reason
        self.category = category
        self.message = message
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case type
        case flowID = "flow_id"
        case sequence
        case monotonicNS = "monotonic_ns"
        case payloadUTF8 = "payload_utf8"
        case payloadBase64 = "payload_base64"
        case payloadEncoding = "payload_encoding"
        case byteCount = "byte_count"
        case truncated
        case nonce
        case mitmproxyVersion = "mitmproxy_version"
        case addonVersion = "addon_version"
        case mode
        case listenAddress = "listen_address"
        case droppedCount = "dropped_total"
        case droppedSinceLast = "dropped_since_last"
        case provider, method, url, headers
        case statusCode = "status_code"
        case reason, category, message
        case error
    }
}

public enum IPCCodecError: Error, Equatable, Sendable {
    case messageTooLarge(Int)
    case invalidFrame
}

public enum IPCCodec {
    public static func encode(_ message: IPCMessage) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        guard payload.count <= SSEyeCore.maximumIPCMessageBytes else {
            throw IPCCodecError.messageTooLarge(payload.count)
        }
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        frame.append(payload)
        return frame
    }

    public static func decodeFrame(_ frame: Data) throws -> IPCMessage {
        guard frame.count >= 4 else { throw IPCCodecError.invalidFrame }
        let length = frame.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length <= SSEyeCore.maximumIPCMessageBytes,
              frame.count == Int(length) + 4 else {
            if length > SSEyeCore.maximumIPCMessageBytes {
                throw IPCCodecError.messageTooLarge(Int(length))
            }
            throw IPCCodecError.invalidFrame
        }
        return try JSONDecoder().decode(IPCMessage.self, from: frame.dropFirst(4))
    }
}
