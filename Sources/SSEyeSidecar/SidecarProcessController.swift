import Darwin
import Foundation

public enum SidecarControllerError: Error, CustomStringConvertible, Sendable, Equatable {
    case alreadyRunning
    case portInUse(host: String, port: UInt16)
    case launch(String)
    case readinessTimeout
    case invalidHandshake(String)
    case exited(Int32)
    case ipcPathExists(String)

    public var description: String {
        switch self {
        case .alreadyRunning: "Sidecar is already running"
        case .portInUse(let host, let port): "Listen address \(host):\(port) is already in use"
        case .launch(let message): "Unable to launch sidecar: \(message)"
        case .readinessTimeout: "Sidecar did not complete its IPC handshake before the deadline"
        case .invalidHandshake(let reason): "Invalid sidecar handshake: \(reason)"
        case .exited(let status): "Sidecar exited before readiness with status \(status)"
        case .ipcPathExists(let path): "IPC socket path already exists: \(path)"
        }
    }
}

public actor SidecarProcessController {
    private var process: Process?
    private var client: UnixSocketClient?
    private var eventTask: Task<Void, Never>?
    private var stopping = false

    public init() {}

    public func start(
        configuration: SidecarConfiguration,
        onMessage: @escaping @Sendable (IPCMessage) async -> Void
    ) async throws -> IPCMessage {
        guard process == nil else { throw SidecarControllerError.alreadyRunning }
        stopping = false
        guard Self.canBind(host: configuration.listenHost, port: configuration.listenPort) else {
            throw SidecarControllerError.portInUse(host: configuration.listenHost, port: configuration.listenPort)
        }
        if FileManager.default.fileExists(atPath: configuration.socketURL.path) {
            throw SidecarControllerError.ipcPathExists(configuration.socketURL.path)
        }
        try FileManager.default.createDirectory(
            at: configuration.socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let child = Process()
        child.executableURL = configuration.executableURL
        var arguments = [
            "-s", configuration.addonURL.path,
            "--mode", "reverse:\(configuration.upstreamURL.absoluteString)",
            "--listen-host", configuration.listenHost,
            "--listen-port", String(configuration.listenPort),
            "--set", "stream_large_bodies=1",
        ]
        if configuration.executableURL.lastPathComponent == "mitmdump" {
            arguments.insert("--quiet", at: 0)
        }
        child.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["SSEYE_IPC_SOCKET"] = configuration.socketURL.path
        environment["SSEYE_IPC_NONCE"] = nonce
        environment["SSEYE_CAPTURE_MODE"] = "reverse"
        environment["SSEYE_LISTEN_ADDRESS"] = "\(configuration.listenHost):\(configuration.listenPort)"
        environment["SSEYE_MITMPROXY_VERSION"] = "12.2.3"
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice

        do {
            try child.run()
        } catch {
            throw SidecarControllerError.launch(error.localizedDescription)
        }
        process = child

        let socketClient = UnixSocketClient(socketURL: configuration.socketURL)
        let stream = socketClient.start(nonce: nonce)
        client = socketClient

        let readyLatch = ReadyLatch()
        eventTask = Task {
            var iterator = stream.makeAsyncIterator()
            do {
                guard let first = try await iterator.next() else {
                    await readyLatch.resolve(.failure(.invalidHandshake("IPC closed before readiness")))
                    return
                }
                await readyLatch.resolve(.success(first))
                while let message = try await iterator.next() {
                    await onMessage(message)
                }
                await self.reportUnexpectedDisconnect(onMessage: onMessage)
            } catch {
                await readyLatch.resolve(.failure(.invalidHandshake(String(describing: error))))
                await self.reportUnexpectedDisconnect(onMessage: onMessage)
            }
        }
        let watchdog = Task {
            let deadline = ContinuousClock.now.advanced(by: configuration.startupTimeout)
            while child.isRunning && ContinuousClock.now < deadline {
                do {
                    try await Task.sleep(for: .milliseconds(10))
                } catch {
                    return
                }
            }
            if child.isRunning {
                await readyLatch.resolve(.failure(.readinessTimeout))
            } else {
                await readyLatch.resolve(.failure(.exited(child.terminationStatus)))
            }
        }
        do {
            let ready = try await readyLatch.wait()
            watchdog.cancel()
            guard ready.type == "ready" else {
                throw SidecarControllerError.invalidHandshake("expected ready, received \(ready.type)")
            }
            guard ready.schemaVersion == 1 else {
                throw SidecarControllerError.invalidHandshake("unsupported schema \(ready.schemaVersion)")
            }
            guard ready.nonce == nonce else {
                throw SidecarControllerError.invalidHandshake("nonce mismatch")
            }
            await onMessage(ready)
            return ready
        } catch {
            watchdog.cancel()
            child.terminate()
            socketClient.stop()
            process = nil
            client = nil
            throw error
        }
    }

    public func stop(shutdownTimeout: Duration = .seconds(2)) async {
        guard let child = process else { return }
        stopping = true
        client?.stop()
        let gracefulDisconnectDeadline = ContinuousClock.now.advanced(by: .milliseconds(100))
        while child.isRunning && ContinuousClock.now < gracefulDisconnectDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if child.isRunning { child.interrupt() }
        let deadline = ContinuousClock.now.advanced(by: shutdownTimeout)
        while child.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if child.isRunning { child.terminate() }
        eventTask?.cancel()
        eventTask = nil
        client = nil
        process = nil
        stopping = false
    }

    public var isRunning: Bool { process?.isRunning == true }

    private func reportUnexpectedDisconnect(
        onMessage: @escaping @Sendable (IPCMessage) async -> Void
    ) async {
        guard !stopping else { return }
        await onMessage(IPCMessage(type: "error", error: "Sidecar IPC disconnected unexpectedly"))
    }

    private static func canBind(host: String, port: UInt16) -> Bool {
        guard host == "127.0.0.1" || host == "localhost" else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

private actor ReadyLatch {
    private var result: Result<IPCMessage, SidecarControllerError>?
    private var continuation: CheckedContinuation<IPCMessage, Error>?

    func wait() async throws -> IPCMessage {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func resolve(_ result: Result<IPCMessage, SidecarControllerError>) {
        guard self.result == nil else { return }
        self.result = result
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result.mapError { $0 as Error })
        }
    }
}
