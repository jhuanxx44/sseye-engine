public struct CompletionEvidence: Sendable, Equatable {
    public var providerFinished: Bool
    public var providerErrored: Bool
    public var transportErrored: Bool
    public var cancelled: Bool
    public var httpStatus: Int?
    public var eofHadPendingSSE: Bool

    public init(
        providerFinished: Bool = false,
        providerErrored: Bool = false,
        transportErrored: Bool = false,
        cancelled: Bool = false,
        httpStatus: Int? = nil,
        eofHadPendingSSE: Bool = false
    ) {
        self.providerFinished = providerFinished
        self.providerErrored = providerErrored
        self.transportErrored = transportErrored
        self.cancelled = cancelled
        self.httpStatus = httpStatus
        self.eofHadPendingSSE = eofHadPendingSSE
    }
}

public enum CompletionResolver {
    public static func resolve(_ evidence: CompletionEvidence) -> CompletionState {
        if evidence.cancelled { return .cancelled }
        if evidence.transportErrored { return .transportError }
        if evidence.providerErrored || (evidence.httpStatus.map { $0 >= 400 } ?? false) {
            return .providerError
        }
        if evidence.providerFinished { return .completed }
        if evidence.eofHadPendingSSE { return .truncated }
        return .unknown
    }
}
