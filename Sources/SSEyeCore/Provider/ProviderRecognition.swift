import Foundation

public enum ProviderKind: String, Sendable, Codable, Equatable {
    case openAI = "openai"
    case anthropic
}

public struct ProviderRecognitionInput: Sendable, Equatable {
    public var host: String
    public var path: String
    public var headers: [String: String]
    public var body: Data?

    public init(host: String, path: String, headers: [String: String] = [:], body: Data? = nil) {
        self.host = host
        self.path = path
        self.headers = headers
        self.body = body
    }
}

public struct ProviderRecognition: Sendable, Codable, Equatable {
    public var provider: ProviderKind
    public var api: String
    public var confidence: SourceConfidence
    public var signals: [String]

    public init(provider: ProviderKind, api: String, confidence: SourceConfidence, signals: [String]) {
        self.provider = provider
        self.api = api
        self.confidence = confidence
        self.signals = signals
    }
}

public enum ProviderRecognizer {
    public static func recognize(_ input: ProviderRecognitionInput) -> ProviderRecognition? {
        let host = input.host.lowercased().split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        let path = input.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? input.path
        let headerNames = Set(input.headers.keys.map { $0.lowercased() })
        let body = input.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

        let candidates: [(ProviderKind, String, String, [String], [String])] = [
            (.openAI, "responses", "api.openai.com", ["/v1/responses"], ["authorization"]),
            (.anthropic, "messages", "api.anthropic.com", ["/v1/messages"], ["x-api-key", "anthropic-version"]),
        ]
        for (provider, api, expectedHost, paths, identifyingHeaders) in candidates {
            var signals: [String] = []
            if host == expectedHost { signals.append("host") }
            if paths.contains(path) { signals.append("path") }
            if identifyingHeaders.contains(where: headerNames.contains) { signals.append("header") }
            if let body, body["model"] is String {
                let hasExpectedShape = provider == .openAI ? body["input"] != nil : body["messages"] != nil
                if hasExpectedShape { signals.append("body_shape") }
            }
            guard signals.contains("path"), signals.count >= 2 else { continue }
            let confidence: SourceConfidence = signals.contains("host") && signals.count >= 3 ? .exact :
                (signals.contains("host") ? .high : .medium)
            return .init(provider: provider, api: api, confidence: confidence, signals: signals)
        }
        return nil
    }
}
