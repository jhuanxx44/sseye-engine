import Foundation
import Darwin
import Testing
@testable import SSEyeSidecar

@Test func startsAndStopsWithoutOrphanSocketTenTimes() async throws {
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Fixtures/fake_sidecar.py")
    let root = URL(fileURLWithPath: "/tmp/se-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    for index in 0..<10 {
        let socket = root.appending(path: "ipc-\(index).sock")
        let controller = SidecarProcessController()
        let configuration = SidecarConfiguration(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            addonURL: fixture,
            listenPort: UInt16(47_000 + index),
            upstreamURL: URL(string: "http://127.0.0.1:48000")!,
            socketURL: socket
        )

        let ready = try await controller.start(configuration: configuration) { _ in }
        #expect(ready.type == "ready")
        #expect(ready.mitmproxyVersion == "12.2.3")
        let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
        #expect((attributes[FileAttributeKey.posixPermissions] as? NSNumber)?.intValue == 0o600)
        await controller.stop()
        #expect(await controller.isRunning == false)
        #expect(FileManager.default.fileExists(atPath: socket.path) == false)
    }
}

@Test func reportsPortConflictBeforeLaunching() async throws {
    let port: UInt16 = 47_200
    let listener = try occupyLoopbackPort(port)
    defer { Darwin.close(listener) }
    let configuration = testConfiguration(
        script: "fake_sidecar.py",
        port: port,
        socketName: "port-conflict.sock"
    )
    let controller = SidecarProcessController()

    do {
        _ = try await controller.start(configuration: configuration) { _ in }
        Issue.record("Expected a port conflict")
    } catch let error as SidecarControllerError {
        #expect(error.description.contains("already in use"))
    }
}

@Test func reportsChildExitBeforeReadiness() async throws {
    let configuration = testConfiguration(
        script: "crashing_sidecar.py",
        port: 47_201,
        socketName: "crash.sock"
    )
    let controller = SidecarProcessController()

    do {
        _ = try await controller.start(configuration: configuration) { _ in }
        Issue.record("Expected sidecar startup failure")
    } catch let error as SidecarControllerError {
        #expect(error == .exited(23))
    }
}

@Test func reportsUnexpectedIPCDisconnectAfterReadinessAndLeavesNoSocket() async throws {
    let socketName = "runtime-crash-\(UUID().uuidString.prefix(8)).sock"
    let configuration = testConfiguration(
        script: "runtime_crashing_sidecar.py",
        port: 47_202,
        socketName: socketName
    )
    let controller = SidecarProcessController()
    let errorMessage = ErrorMessageLatch()

    _ = try await controller.start(configuration: configuration) { message in
        if message.type == "error" {
            await errorMessage.resolve(message.error)
        }
    }

    let reported = await errorMessage.wait()
    #expect(reported == "Sidecar IPC disconnected unexpectedly")
    try await Task.sleep(for: .milliseconds(50))
    #expect(await controller.isRunning == false)
    #expect(FileManager.default.fileExists(atPath: configuration.socketURL.path) == false)
    await controller.stop()
}

@Test func realMitmdumpStartsAndStopsTenTimesWhenConfigured() async throws {
    guard let executablePath = ProcessInfo.processInfo.environment["SSEYE_REAL_MITMDUMP"] else {
        return
    }
    let addon = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "sidecar/addon/sseye_addon.py")
    let root = URL(fileURLWithPath: "/tmp/se-real-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    for index in 0..<10 {
        let socket = root.appending(path: "ipc-\(index).sock")
        let controller = SidecarProcessController()
        let configuration = SidecarConfiguration(
            executableURL: URL(fileURLWithPath: executablePath),
            addonURL: addon,
            listenPort: UInt16(47_500 + index),
            upstreamURL: URL(string: "http://127.0.0.1:48000")!,
            socketURL: socket,
            startupTimeout: .seconds(5)
        )
        let ready = try await controller.start(configuration: configuration) { _ in }
        #expect(ready.mitmproxyVersion == "12.2.3")
        #expect(ready.addonVersion != nil)
        await controller.stop()
        #expect(await controller.isRunning == false)
        #expect(FileManager.default.fileExists(atPath: socket.path) == false)
    }
}

private func testConfiguration(script: String, port: UInt16, socketName: String) -> SidecarConfiguration {
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Fixtures/\(script)")
    return SidecarConfiguration(
        executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
        addonURL: fixture,
        listenPort: port,
        upstreamURL: URL(string: "http://127.0.0.1:48000")!,
        socketURL: URL(fileURLWithPath: "/tmp/\(socketName)")
    )
}

private func occupyLoopbackPort(_ port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == 0, Darwin.listen(fd, 1) == 0 else {
        Darwin.close(fd)
        throw CocoaError(.fileWriteUnknown)
    }
    return fd
}

private actor ErrorMessageLatch {
    private var value: String??
    private var continuation: CheckedContinuation<String?, Never>?

    func wait() async -> String? {
        if let value { return value }
        return await withCheckedContinuation { continuation = $0 }
    }

    func resolve(_ value: String?) {
        guard self.value == nil else { return }
        self.value = value
        continuation?.resume(returning: value)
        continuation = nil
    }
}
