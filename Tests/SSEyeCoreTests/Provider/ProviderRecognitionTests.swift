import Foundation
import Testing
@testable import SSEyeCore

@Test func providerRecognitionRequiresMultipleSignals() {
    #expect(ProviderRecognizer.recognize(.init(host: "api.openai.com", path: "/unrelated")) == nil)
    #expect(ProviderRecognizer.recognize(.init(host: "example.com", path: "/v1/responses")) == nil)

    let body = Data(#"{"model":"gpt-test","input":"synthetic"}"#.utf8)
    let match = ProviderRecognizer.recognize(.init(
        host: "api.openai.com:443",
        path: "/v1/responses?signature=%5BREDACTED%5D",
        headers: ["Authorization": "[REDACTED]"],
        body: body
    ))
    #expect(match?.provider == .openAI)
    #expect(match?.confidence == .exact)
    #expect(match?.signals == ["host", "path", "header", "body_shape"])
}

@Test func anthropicRecognitionUsesVersionOrKeyAndBodyShape() {
    let body = Data(#"{"model":"claude-test","messages":[]}"#.utf8)
    let match = ProviderRecognizer.recognize(.init(
        host: "api.anthropic.com",
        path: "/v1/messages",
        headers: ["anthropic-version": "2023-06-01"],
        body: body
    ))
    #expect(match?.provider == .anthropic)
    #expect(match?.api == "messages")
    #expect(match?.confidence == .exact)
}

@Test(arguments: [
    (CompletionEvidence(cancelled: true), CompletionState.cancelled),
    (CompletionEvidence(transportErrored: true), CompletionState.transportError),
    (CompletionEvidence(providerErrored: true), CompletionState.providerError),
    (CompletionEvidence(httpStatus: 429), CompletionState.providerError),
    (CompletionEvidence(providerFinished: true), CompletionState.completed),
    (CompletionEvidence(eofHadPendingSSE: true), CompletionState.truncated),
    (CompletionEvidence(), CompletionState.unknown),
])
func completionResolutionIsEvidenceDriven(input: CompletionEvidence, expected: CompletionState) {
    #expect(CompletionResolver.resolve(input) == expected)
}
