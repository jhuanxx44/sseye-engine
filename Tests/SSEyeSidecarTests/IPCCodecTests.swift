import Foundation
import Testing
@testable import SSEyeSidecar

@Test func lengthPrefixedRoundTrip() throws {
    let message = IPCMessage(type: "ready", nonce: "synthetic-nonce")
    let frame = try IPCCodec.encode(message)

    #expect(frame.prefix(4) == Data([0, 0, 0, UInt8(frame.count - 4)]))
    #expect(try IPCCodec.decodeFrame(frame) == message)
}

@Test func rejectsOversizedDeclaredFrame() {
    let frame = Data([0, 16, 0, 1])
    #expect(throws: IPCCodecError.messageTooLarge(1_048_577)) {
        try IPCCodec.decodeFrame(frame)
    }
}

@Test func decodesSidecarObservationFieldsAndIgnoresUnknownFields() throws {
    let payload = Data(#"{"schema_version":1,"type":"request_start","flow_id":"flow-1","sequence":1,"monotonic_ns":42,"provider":"openai","method":"POST","url":"https://api.openai.com/v1/responses?api_key=%5BREDACTED%5D","headers":[["Authorization","[REDACTED]"]],"future_field":{"safe":true}}"#.utf8)
    var length = UInt32(payload.count).bigEndian
    var frame = Data(bytes: &length, count: 4)
    frame.append(payload)

    let message = try IPCCodec.decodeFrame(frame)
    #expect(message.provider == "openai")
    #expect(message.method == "POST")
    #expect(message.headers == [["Authorization", "[REDACTED]"]])
}
