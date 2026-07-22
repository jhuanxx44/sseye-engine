import Testing
@testable import SSEyeCore

@Test func ipcLimitsAreVersioned() {
    #expect(SSEyeCore.schemaVersion == 1)
    #expect(SSEyeCore.maximumIPCMessageBytes == 1_048_576)
}
