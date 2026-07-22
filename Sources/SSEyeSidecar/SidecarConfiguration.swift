import Foundation

public struct SidecarConfiguration: Sendable, Equatable {
    public let executableURL: URL
    public let addonURL: URL
    public let listenHost: String
    public let listenPort: UInt16
    public let upstreamURL: URL
    public let socketURL: URL
    public let startupTimeout: Duration
    public let shutdownTimeout: Duration

    public init(
        executableURL: URL,
        addonURL: URL,
        listenHost: String = "127.0.0.1",
        listenPort: UInt16,
        upstreamURL: URL,
        socketURL: URL,
        startupTimeout: Duration = .seconds(3),
        shutdownTimeout: Duration = .seconds(2)
    ) {
        self.executableURL = executableURL
        self.addonURL = addonURL
        self.listenHost = listenHost
        self.listenPort = listenPort
        self.upstreamURL = upstreamURL
        self.socketURL = socketURL
        self.startupTimeout = startupTimeout
        self.shutdownTimeout = shutdownTimeout
    }
}
