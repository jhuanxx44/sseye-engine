import Foundation
import SSEyeCore
import SSEyeSidecar
import Testing
@testable import SSEyeCapturePipeline

@Suite("Six-category secret corpus")
struct SecretCorpusTests {
    private static let originals = [
        "corpus-auth-21a9",
        "corpus-xkey-32b8",
        "corpus-cookie-43c7",
        "corpus-signature-54d6",
        "corpus-nested-65e5",
        "corpus-error-76f4",
    ]

    @Test("redacted IPC remains redacted through domain, Request/Raw presentation, and errors")
    func corpusCrossesSwiftPipelineWithoutPlaintext() async throws {
        // The shell harness supplies an artifact produced by fake or verified real
        // mitmdump. A plain `swift test` remains hermetic and the integration test
        // is run explicitly by scripts/tests/test-security-corpus.sh.
        guard let artifactPath = ProcessInfo.processInfo.environment["SSEYE_SECRET_CORPUS_ARTIFACT"] else {
            return
        }
        let artifactData = try Data(contentsOf: URL(fileURLWithPath: artifactPath))
        let artifact = try JSONDecoder().decode(CorpusArtifact.self, from: artifactData)
        #expect(Set(artifact.corpusCategories) == Set([
            "authorization_bearer", "x_api_key", "cookie", "signed_query",
            "nested_json_credential", "error_log_credential",
        ]))
        #expect(artifact.clientPayloadPreserved)

        let ipcSerialized = try JSONEncoder().encode(artifact.messages)
        assertNoOriginals(in: ipcSerialized, boundary: "IPC")
        assertNoOriginals(in: Data(artifact.redactedDevelopmentLog.utf8), boundary: "log")
        #expect(String(decoding: ipcSerialized, as: UTF8.self).contains(artifact.redactionMarker))
        #expect(artifact.redactedDevelopmentLog.contains(artifact.redactionMarker))

        let pipeline = CapturePipeline()
        for message in artifact.messages {
            await pipeline.consume(message)
        }
        let calls = (await pipeline.snapshot()).calls
        #expect(calls.count == 2)
        let domainSerialized = try JSONEncoder().encode(calls)
        assertNoOriginals(in: domainSerialized, boundary: "domain")
        #expect(String(decoding: domainSerialized, as: UTF8.self).contains(artifact.redactionMarker))

        // RequestDetailView and RawDetailView currently render these exact domain
        // fields directly with Text/RedactedPayloadView. This projection is kept
        // deliberately field-for-field with those production views; an actual App
        // accessibility smoke supplies the independent rendered-view evidence.
        let uiRenderedStrings = calls.flatMap(Self.requestAndRawPresentationStrings)
        let rendered = uiRenderedStrings.joined(separator: "\n")
        assertNoOriginals(in: Data(rendered.utf8), boundary: "Request/Raw UI input")
        #expect(rendered.contains(artifact.redactionMarker))

        let errorDescriptions = artifact.messages
            .filter { $0.type == "flow_error" || $0.type == "error" }
            .flatMap { [$0.message, $0.error, $0.reason, $0.category].compactMap { $0 } }
            + calls.flatMap { call in
                [String(describing: call.completionState)] + call.warnings.map(String.init(describing:))
            }
        let errors = errorDescriptions.joined(separator: "\n")
        assertNoOriginals(in: Data(errors.utf8), boundary: "error descriptions")
        #expect(errors.contains(artifact.redactionMarker))
        #expect(calls.contains { $0.completionState == .transportError })
    }

    private static func requestAndRawPresentationStrings(_ call: LLMCall) -> [String] {
        var result: [String] = []
        result += call.request.headers.flatMap { [$0.name, $0.value] }
        result += call.request.system.flatMap { [$0.kind.rawValue, $0.value] }
        result += call.request.messages.flatMap { message in
            [message.role] + message.content.flatMap { [$0.kind.rawValue, $0.value] }
        }
        result += call.request.tools.flatMap { tool in
            [tool.name, tool.description, tool.redactedSchema?.value].compactMap { $0 }
        }
        if let requestRaw = call.request.redactedRaw?.value { result.append(requestRaw) }
        result += call.events.compactMap { $0.redactedRaw?.value }
        return result
    }

    private func assertNoOriginals(in data: Data, boundary: String) {
        let text = String(decoding: data, as: UTF8.self)
        for original in Self.originals {
            #expect(!text.contains(original), "\(boundary) leaked corpus credential category")
        }
    }
}

private struct CorpusArtifact: Decodable {
    let corpusCategories: [String]
    let redactionMarker: String
    let messages: [IPCMessage]
    let redactedDevelopmentLog: String
    let clientPayloadPreserved: Bool

    enum CodingKeys: String, CodingKey {
        case corpusCategories = "corpus_categories"
        case redactionMarker = "redaction_marker"
        case messages
        case redactedDevelopmentLog = "redacted_development_log"
        case clientPayloadPreserved = "client_payload_preserved"
    }
}
