import Darwin
import Foundation
import SSEyeCore

enum UnixSocketError: Error, CustomStringConvertible, Sendable {
    case create(Int32)
    case connect(Int32)
    case read(Int32)
    case write(Int32)
    case closed
    case insecurePermissions(Int)

    var description: String {
        switch self {
        case .create(let code): "Unable to create IPC socket (errno \(code))"
        case .connect(let code): "Unable to connect to sidecar IPC socket (errno \(code))"
        case .read(let code): "Unable to read sidecar IPC message (errno \(code))"
        case .write(let code): "Unable to write sidecar IPC message (errno \(code))"
        case .closed: "Sidecar IPC connection closed"
        case .insecurePermissions(let mode): "Sidecar IPC socket permissions are \(String(mode, radix: 8)); expected 600"
        }
    }
}

final class UnixSocketClient: @unchecked Sendable {
    private let socketURL: URL
    private let queue = DispatchQueue(label: "io.sseye.sidecar-ipc", qos: .userInitiated)
    private let lock = NSLock()
    private var connectionFD: Int32 = -1
    private var stopped = false

    init(socketURL: URL) {
        self.socketURL = socketURL
    }

    func start(nonce: String) -> AsyncThrowingStream<IPCMessage, Error> {
        let (stream, continuation) = AsyncThrowingStream<IPCMessage, Error>.makeStream()
        queue.async { [self] in
            do {
                let fd = try connectWhenAvailable()
                lock.withLock { connectionFD = fd }
                var noPipe: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout.size(ofValue: noPipe)))
                try write(message: IPCMessage(type: "hello", nonce: nonce))
                while !lock.withLock({ stopped }) {
                    continuation.yield(try readMessage(from: fd))
                }
                continuation.finish()
            } catch {
                if !lock.withLock({ stopped }) {
                    continuation.finish(throwing: error)
                } else {
                    continuation.finish()
                }
            }
            closeConnection()
        }
        return stream
    }

    func stop() {
        lock.withLock { stopped = true }
        closeConnection()
    }

    private func connectWhenAvailable() throws -> Int32 {
        while !lock.withLock({ stopped }) {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw UnixSocketError.create(errno) }
            var address = sockaddr_un()
            let pathBytes = socketURL.path.utf8CString
            guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
                Darwin.close(fd)
                throw UnixSocketError.connect(ENAMETOOLONG)
            }
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                for (index, byte) in pathBytes.enumerated() {
                    buffer[index] = UInt8(bitPattern: byte)
                }
            }
            let addressLength = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, addressLength)
                }
            }
            if result == 0 {
                let attributes = try FileManager.default.attributesOfItem(atPath: socketURL.path)
                let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
                guard permissions == 0o600 else {
                    Darwin.close(fd)
                    throw UnixSocketError.insecurePermissions(permissions)
                }
                return fd
            }
            let code = errno
            Darwin.close(fd)
            if code == ENOENT || code == ECONNREFUSED {
                usleep(10_000)
                continue
            }
            throw UnixSocketError.connect(code)
        }
        throw UnixSocketError.closed
    }

    private func write(message: IPCMessage) throws {
        let data = try IPCCodec.encode(message)
        let fd = lock.withLock { connectionFD }
        guard fd >= 0 else { throw UnixSocketError.closed }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                guard count > 0 else { throw UnixSocketError.write(errno) }
                written += count
            }
        }
    }

    private func readMessage(from fd: Int32) throws -> IPCMessage {
        let header = try readExactly(4, from: fd)
        let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length <= SSEyeCore.maximumIPCMessageBytes else {
            throw IPCCodecError.messageTooLarge(Int(length))
        }
        return try JSONDecoder().decode(IPCMessage.self, from: readExactly(Int(length), from: fd))
    }

    private func readExactly(_ count: Int, from fd: Int32) throws -> Data {
        var result = Data(count: count)
        var offset = 0
        try result.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while offset < count {
                let received = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if received == 0 { throw UnixSocketError.closed }
                guard received > 0 else {
                    if errno == EINTR { continue }
                    throw UnixSocketError.read(errno)
                }
                offset += received
            }
        }
        return result
    }

    private func closeConnection() {
        let fd = lock.withLock { () -> Int32 in
            let current = connectionFD
            connectionFD = -1
            return current
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }
}
