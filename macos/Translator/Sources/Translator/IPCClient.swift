import Darwin
import Foundation
import TranslatorCore

/// NDJSON client for the Python backend over a Unix domain socket.
///
/// One background thread owns the socket: it connects (retrying), reads frames, and feeds
/// them back. A serial writer keeps whole requests ordered without holding the state
/// lock during socket I/O. Events
/// reach the main actor in wire order independently of the request continuations.
final class IPCClient: @unchecked Sendable {
    enum ConnectionState: Equatable {
        case idle
        case connecting(attempt: Int)
        case connected
        case failed(String)
    }

    /// Burst shape from the GNOME extension, plus a retry that never gives up: see
    /// `ReconnectPolicy`.
    static let retryLimit = ReconnectPolicy().burstAttempts
    static let retryDelay: TimeInterval = ReconnectPolicy().burstDelay
    private let requestTimeout: TimeInterval

    private let socketPath: String
    private let windowSession: Bool
    private let lock = NSCondition()
    private let writer = DispatchQueue(label: "translator.ipc.write", qos: .userInitiated)
    private var fd: Int32 = -1
    private var handshakeFD: Int32 = -1
    private var activeWrite: (key: String, socket: Int32)?
    private var generation: UInt64 = 0
    private var reader: Thread?
    private var nextId = 1
    private var pending: [String: (Result<Data, Error>) -> Void] = [:]
    private var stopping = false
    private var restartRequested = false
    private let policy: ReconnectPolicy

    var onEvent: (@MainActor (IPCEvent) -> Void)?
    var onStateChange: (@MainActor (ConnectionState) -> Void)?

    init(socketPath: String, policy: ReconnectPolicy = ReconnectPolicy(),
         windowSession: Bool = false, requestTimeout: TimeInterval = 30) {
        self.requestTimeout = requestTimeout
        self.socketPath = socketPath
        self.policy = policy
        self.windowSession = windowSession
    }

    static func defaultSocketPath() -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return BackendPaths.socketPath(environment: ProcessInfo.processInfo.environment,
                                       applicationSupportDirectory: support)
    }

    // MARK: - Lifecycle

    func start() {
        lock.lock()
        defer { lock.unlock() }
        if reader != nil {
            if stopping { restartRequested = true }
            return
        }
        startReaderLocked()
    }

    private func startReaderLocked() {
        stopping = false
        restartRequested = false
        generation &+= 1
        let current = generation
        let thread = Thread { [weak self] in self?.runLoop(generation: current) }
        thread.name = "translator.ipc"
        thread.qualityOfService = .userInitiated
        reader = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        restartRequested = false
        stopping = true
        if handshakeFD >= 0 { Darwin.shutdown(handshakeFD, SHUT_RDWR) }
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
        fd = -1
        let handlers = pending
        pending.removeAll()
        lock.broadcast()
        lock.unlock()
        for finish in handlers.values {
            finish(.failure(IPCError(code: "disconnected", message: "Client stopped.")))
        }
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0
    }

    // MARK: - Requests

    /// Send a request and decode `result` as `T`.
    func send<T: Decodable>(_ method: String, params: [String: Any] = [:], as type: T.Type) async throws -> T {
        let data = try await sendRaw(method, params: params)
        if T.self == Empty.self { return Empty() as! T }
        return try IPCCoding.decoder.decode(T.self, from: data)
    }

    /// Send a request, ignoring the result payload.
    @discardableResult
    func send(_ method: String, params: [String: Any] = [:]) async throws -> Data {
        try await sendRaw(method, params: params)
    }

    private func sendRaw(_ method: String, params: [String: Any]) async throws -> Data {
        let id = nextRequestId()
        let frame = try IPCFraming.request(id: id, method: method, params: params)
        return try await withCheckedThrowingContinuation { continuation in
            let key = String(id)
            let finish: (Result<Data, Error>) -> Void = { result in
                continuation.resume(with: result)
            }
            lock.lock()
            if fd < 0 {
                lock.unlock()
                finish(.failure(IPCError(code: "disconnected", message: "Backend is not connected.")))
                return
            }
            pending[key] = finish
            writer.async { [weak self] in self?.write(frame, key: key) }
            lock.unlock()
            // Timeout guard so a wedged backend cannot leak continuations.
            DispatchQueue.global().asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let handler = self.pending.removeValue(forKey: key)
                if handler != nil, let write = self.activeWrite, write.key == key {
                    Darwin.shutdown(write.socket, SHUT_RDWR)
                }
                self.lock.unlock()
                handler?(.failure(IPCError(code: "timeout", message: "\(method) timed out.")))
            }
        }
    }

    private func write(_ frame: Data, key: String) {
        lock.lock()
        // A stopped/disconnected/timed-out request cannot be sent on a new socket.
        guard pending[key] != nil, fd >= 0 else { lock.unlock(); return }
        let socket = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        if socket >= 0 { activeWrite = (key, socket) }
        lock.unlock()
        if socket >= 0 {
            let sent = Self.writeAll(socket, frame)
            lock.lock()
            activeWrite = nil
            // A partial frame cannot be retried on this stream. This duplicate
            // continues to identify the original connection after a reconnect.
            if !sent { Darwin.shutdown(socket, SHUT_RDWR) }
            lock.unlock()
            Darwin.close(socket)
            if sent { return }
        }
        lock.lock()
        let failed = pending.removeValue(forKey: key)
        lock.unlock()
        failed?(.failure(IPCError(code: "write_failed", message: "Failed to write to backend.")))
    }

    private func nextRequestId() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let id = nextId
        nextId += 1
        return id
    }

    // MARK: - Socket thread

    private func runLoop(generation: UInt64) {
        var lastState: ConnectionState = .idle
        func publish(_ state: ConnectionState) {
            guard state != lastState else { return }
            lastState = state
            guard let handler = onStateChange else { return }
            DispatchQueue.main.async { [weak self] in
                if self?.isCurrent(generation) == true { handler(state) }
            }
        }
        // A thread that has finished must not leave `reader` set, or `start()` sees a
        // live reader and refuses to revive the client.
        defer {
            lock.lock()
            reader = nil
            if restartRequested { startReaderLocked() }
            lock.unlock()
        }
        var round = 0
        while true {
            lock.lock(); let shouldStop = stopping; lock.unlock()
            if shouldStop { break }

            round += 1
            let wait = policy.delayBeforeRound(round)
            if wait > 0 {
                if waitForStop(wait) { break }
            }

            var socket: Int32 = -1
            for attempt in 1...policy.burstAttempts {
                lock.lock(); let cancelled = stopping; lock.unlock()
                if cancelled { return }
                publish(.connecting(attempt: attempt))
                socket = Self.connect(to: socketPath)
                if socket >= 0 { break }
                if waitForStop(policy.burstDelay) { return }
            }
            guard socket >= 0 else {
                // The backend takes seconds to start, so an expired burst means "not yet",
                // never "never": keep waiting instead of killing the client for good.
                publish(.failed(policy.waitingMessage(socketPath: socketPath)))
                if windowSession { return }
                continue
            }
            lock.lock()
            guard !stopping else { lock.unlock(); Darwin.close(socket); return }
            handshakeFD = socket
            lock.unlock()
            let validation = Self.validateBackend(socket, windowSession: windowSession)
            lock.lock()
            handshakeFD = -1
            let cancelled = stopping
            lock.unlock()
            if cancelled { Darwin.close(socket); return }
            let validated: ValidatedConnection
            switch validation {
            case let .ready(connection): validated = connection
            case .incompatible:
                Darwin.close(socket)
                publish(.failed(BackendCompatibility.failureMessage))
                if windowSession { return }
                continue
            case .unavailable:
                Darwin.close(socket)
                publish(.failed(policy.waitingMessage(socketPath: socketPath)))
                if windowSession { return }
                continue
            }
            round = 0
            lock.lock()
            if stopping {
                lock.unlock()
                Darwin.close(socket)
                return
            }
            fd = socket
            lock.unlock()
            publish(.connected)
            for line in validated.queued { handle(line: line, generation: generation) }

            var framer = validated.framer
            readUntilClosed(socket, framer: &framer, generation: generation)

            lock.lock()
            let wasStopping = stopping
            if fd == socket { fd = -1 }
            lock.unlock()
            Darwin.close(socket)
            failAllPending(IPCError(code: "disconnected", message: "Backend connection closed."))
            emit(IPCEvent(name: IPCEventName.disconnected, payload: Data("{}".utf8)), generation: generation)
            if wasStopping || windowSession { return }
            publish(.idle)
            if waitForStop(policy.burstDelay) { return }
        }
    }

    private func waitForStop(_ delay: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(delay)
        while !stopping && Date() < deadline {
            _ = lock.wait(until: deadline)
        }
        return stopping
    }

    private func readUntilClosed(_ socket: Int32, framer: inout LineFramer, generation: UInt64) {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { buffer in
                Darwin.recv(socket, buffer.baseAddress, buffer.count, 0)
            }
            if count > 0 {
                let data = Data(chunk[0..<count])
                let lines = framer.append(data)
                for line in lines { handle(line: line, generation: generation) }
                continue
            }
            if count == 0 { return }               // peer closed
            if errno == EINTR { continue }
            return
        }
    }

    private func handle(line: Data, generation: UInt64) {
        guard let incoming = try? IPCFraming.parse(line: line) else { return }
        switch incoming {
        case let .response(response):
            lock.lock()
            let handler = pending.removeValue(forKey: response.id)
            lock.unlock()
            guard let handler else { return }
            if response.ok {
                handler(.success(response.result ?? Data("{}".utf8)))
            } else {
                handler(.failure(response.error ?? IPCError(code: "internal", message: "Request failed.")))
            }
        case let .event(event):
            emit(event, generation: generation)
        }
    }

    private func isCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopping && generation == expected
    }

    private func emit(_ event: IPCEvent, generation: UInt64) {
        guard let handler = onEvent else { return }
        DispatchQueue.main.async { [weak self] in
            if self?.isCurrent(generation) == true { handler(event) }
        }
    }

    private func failAllPending(_ error: Error) {
        lock.lock()
        let handlers = pending
        pending.removeAll()
        lock.unlock()
        for handler in handlers.values { handler(.failure(error)) }
    }

    // MARK: - POSIX helpers

    private struct ValidatedConnection {
        let framer: LineFramer
        let queued: [Data]
    }

    private enum Validation {
        case ready(ValidatedConnection)
        case incompatible
        case unavailable
    }

    /// No app request/event is exposed until this listener proves compatibility.
    /// Preserve initial events for legacy clients. A window ignores broadcasts written
    /// before the acknowledgement switched its socket to an isolated session.
    private static func validateBackend(_ socket: Int32, windowSession: Bool) -> Validation {
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        let length = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, length) == 0,
              setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, length) == 0 else {
            return .unavailable
        }
        defer {
            var blocking = timeval(tv_sec: 0, tv_usec: 0)
            _ = setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &blocking, length)
        }
        var params = ["identity_only": true]
        if windowSession { params["window_session"] = true }
        guard let request = try? IPCFraming.request(id: 0, method: IPCMethod.ping, params: params),
              writeAll(socket, request) else { return .unavailable }
        var framer = LineFramer()
        var queued: [Data] = []
        var receivedBytes = 0
        var receivedFrames = 0
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, receivedBytes < 262_144 {
            let count = chunk.withUnsafeMutableBytes { buffer in
                Darwin.recv(socket, buffer.baseAddress, buffer.count, 0)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return .unavailable }
            receivedBytes += count
            guard receivedBytes <= 262_144 else { return .unavailable }
            var accepted = false
            for line in framer.append(Data(chunk.prefix(count))) {
                receivedFrames += 1
                guard receivedFrames < 1024 else { return .unavailable }
                if let incoming = try? IPCFraming.parse(line: line),
                   case let .response(response) = incoming, response.id == "0" {
                    guard response.ok, let data = response.result,
                          let ping = try? IPCCoding.decoder.decode(BackendCompatibility.Ping.self, from: data),
                          ping.isCompatible,
                          !windowSession || ping.capabilities["window_session"] == true
                    else { return .incompatible }
                    accepted = true
                } else if !windowSession || accepted {
                    queued.append(line)
                }
            }
            if accepted { return .ready(ValidatedConnection(framer: framer, queued: queued)) }
        }
        return .unavailable
    }

    private static func connect(to path: String) -> Int32 {
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return -1 }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return -1 }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(socket, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            Darwin.close(socket)
            return -1
        }
        var noSigPipe: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        return socket
    }

    private static func writeAll(_ socket: Int32, _ data: Data) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            while sent < buffer.count {
                let written = Darwin.send(socket, base.advanced(by: sent), buffer.count - sent, 0)
                if written > 0 { sent += written; continue }
                if written < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }
}

/// Placeholder for methods whose result carries no fields.
struct Empty: Codable, Sendable {
    init() {}
}
