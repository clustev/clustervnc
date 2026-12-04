import Foundation
import Synchronization

public enum RFBError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case connectionClosed
    case transport(String)
    case unsupportedVersion(String)
    case unsupportedSecurity([UInt8])
    case passwordRequired
    case fileTransferUnavailable
    case authenticationFailed(String)
    case serverRefused(String)
    case protocolViolation(String)

    public var description: String {
        switch self {
        case .connectionClosed: "connection closed"
        case .transport(let reason): "transport: \(reason)"
        case .unsupportedVersion(let version): "unsupported protocol version \(version)"
        case .unsupportedSecurity(let types): "no supported security type in \(types)"
        case .passwordRequired: "server requires a password"
        case .fileTransferUnavailable: "server does not advertise TightVNC file transfer"
        case .authenticationFailed(let reason): "authentication failed: \(reason)"
        case .serverRefused(let reason): "server refused the connection: \(reason)"
        case .protocolViolation(let reason): "protocol violation: \(reason)"
        }
    }

    public var errorDescription: String? { description }
}

// RFBTransport is the byte stream under one RFB session. receive is called
// by one reader at a time, may wait for up to `expecting` bytes and returns
// nil at end of stream; send never blocks and keeps call order; close fails
// a pending receive.
public struct RFBTrafficCounters: Sendable, Equatable {
    public var receivedBytes: UInt64
    public var sentBytes: UInt64

    public init(receivedBytes: UInt64 = 0, sentBytes: UInt64 = 0) {
        self.receivedBytes = receivedBytes
        self.sentBytes = sentBytes
    }
}

public protocol RFBTransport: Sendable {
    func receive(expecting count: Int) async throws -> Data?
    func send(_ data: Data)
    func close()
    func startTLS() async throws
    func setPersistentReadMode()
    var trafficCounters: RFBTrafficCounters { get }
    // executor, when set, runs the session where receive completes, saving
    // a thread hop per read.
    var executor: (any TaskExecutor)? { get }
}

extension RFBTransport {
    public var executor: (any TaskExecutor)? { nil }
    public var trafficCounters: RFBTrafficCounters { RFBTrafficCounters() }
    public func setPersistentReadMode() {}
    public func startTLS() async throws {
        throw RFBError.transport("this transport cannot upgrade to TLS")
    }
}

final class QueueExecutor: TaskExecutor {
    let queue: DispatchQueue

    init(_ queue: DispatchQueue) {
        self.queue = queue
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}

private struct TCPTransportState: Sendable {
    var started = false
    var closed = false
    var buffered = Data()
    var readTimeout: TimeInterval = 60
    var receivedBytes: UInt64 = 0
    var sentBytes: UInt64 = 0
}

private final class RFBURLSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }
}

public final class RFBTCPTransport: RFBTransport, @unchecked Sendable {
    private static let persistentReadTimeout: TimeInterval = 10 * 365 * 24 * 60 * 60
    private let streamTask: URLSessionStreamTask
    private let session: URLSession
    private let queue = DispatchQueue(label: "rfb.tcp", qos: .userInteractive)
    public let executor: (any TaskExecutor)?
    private let state = Mutex(TCPTransportState())

    public init(host: String, port: UInt16) {
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .userInteractive
        let delegate = RFBURLSessionDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        self.session = session
        streamTask = session.streamTask(withHostName: host, port: Int(port))
        executor = QueueExecutor(queue)
    }

    public var trafficCounters: RFBTrafficCounters {
        state.withLock { RFBTrafficCounters(receivedBytes: $0.receivedBytes, sentBytes: $0.sentBytes) }
    }

    deinit {
        close()
    }

    // URLSessionStreamTask has no separate ready callback. Reading and buffering
    // the first server byte establishes the TCP stream before RFB negotiation.
    public func connect() async throws {
        let shouldStart = state.withLock { value -> Bool in
            guard !value.closed, !value.started else { return false }
            value.started = true
            return true
        }
        guard shouldStart else {
            if state.withLock({ $0.closed }) { throw RFBError.connectionClosed }
            return
        }
        streamTask.resume()
        do {
            try await withTaskCancellationHandler {
                guard let first = try await readFromStream(minimumLength: 1, maximumLength: 1, timeout: 60), !first.isEmpty else {
                    throw RFBError.connectionClosed
                }
                state.withLock { value in
                    if !value.closed {
                        value.buffered.append(first)
                        value.receivedBytes = Self.adding(value.receivedBytes, UInt64(first.count))
                    }
                }
                if state.withLock({ $0.closed }) { throw RFBError.connectionClosed }
            } onCancel: {
                self.close()
            }
        } catch {
            close()
            throw error
        }
    }

    public func receive(expecting count: Int) async throws -> Data? {
        let buffered = state.withLock { value -> Data? in
            guard !value.buffered.isEmpty else { return nil }
            let data = value.buffered
            value.buffered.removeAll(keepingCapacity: true)
            return data
        }
        if let buffered { return buffered }
        guard !state.withLock({ $0.closed }) else { throw RFBError.connectionClosed }
        let timeout = state.withLock { $0.readTimeout }
        let data = try await readFromStream(
            minimumLength: min(max(count, 1), 1 << 20),
            maximumLength: max(count, 1 << 20),
            timeout: timeout
        )
        if let data, !data.isEmpty {
            state.withLock { $0.receivedBytes = Self.adding($0.receivedBytes, UInt64(data.count)) }
        }
        return data
    }

    public func setPersistentReadMode() {
        state.withLock { $0.readTimeout = Self.persistentReadTimeout }
    }

    public func send(_ data: Data) {
        guard !data.isEmpty, !state.withLock({ $0.closed }) else { return }
        queue.async { [weak self] in
            guard let self, !self.state.withLock({ $0.closed }) else { return }
            self.streamTask.write(data, timeout: 60) { [weak self] error in
                guard let self else { return }
                if error != nil {
                    self.close()
                } else {
                    self.state.withLock { $0.sentBytes = Self.adding($0.sentBytes, UInt64(data.count)) }
                }
            }
        }
    }

    private static func adding(_ current: UInt64, _ increment: UInt64) -> UInt64 {
        let (sum, overflow) = current.addingReportingOverflow(increment)
        return overflow ? .max : sum
    }

    public func startTLS() async throws {
        guard state.withLock({ $0.started && !$0.closed }) else { throw RFBError.connectionClosed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [weak self] in
                guard let self, !self.state.withLock({ $0.closed }) else {
                    continuation.resume(throwing: RFBError.connectionClosed)
                    return
                }
                // This operation is queued by URLSession after prior stream IO;
                // the RFB reader then queues subsequent reads on the TLS stream.
                self.streamTask.startSecureConnection()
                continuation.resume()
            }
        }
    }

    public func close() {
        let shouldClose = state.withLock { value -> Bool in
            guard !value.closed else { return false }
            value.closed = true
            value.buffered.removeAll(keepingCapacity: false)
            return true
        }
        guard shouldClose else { return }
        streamTask.cancel()
        session.invalidateAndCancel()
    }

    private func readFromStream(minimumLength: Int, maximumLength: Int, timeout: TimeInterval) async throws -> Data? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
            streamTask.readData(ofMinLength: minimumLength, maxLength: maximumLength, timeout: timeout) { data, atEOF, error in
                if let error {
                    continuation.resume(throwing: RFBError.transport("\(error)"))
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if atEOF {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }
}

// RFBPipe carries a session over any other byte stream: feed server bytes
// with deliver (it suspends while the client is behind), end them with
// finish, and forward `outbound` to the server.
public final class RFBPipe: RFBTransport {
    public let outbound: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let state = Mutex(PipeState())
    private let limit: Int

    private enum Ending {
        case endOfStream
        case failed(RFBError)
    }

    private struct PipeState {
        var chunks: [Data] = []
        var head = 0
        var buffered = 0
        var ending: Ending?
        var reader: CheckedContinuation<Data?, any Error>?
        var writers: [CheckedContinuation<Void, Never>] = []
    }

    public init(bufferLimit: Int = 4 << 20) {
        (outbound, output) = AsyncStream<Data>.makeStream()
        limit = bufferLimit
    }

    public func deliver(_ data: Data) async {
        guard !data.isEmpty else { return }
        await withCheckedContinuation { (writer: CheckedContinuation<Void, Never>) in
            let (reader, blocked) = state.withLock { s -> (CheckedContinuation<Data?, any Error>?, Bool) in
                if s.ending != nil { return (nil, false) }
                if let reader = s.reader {
                    s.reader = nil
                    return (reader, false)
                }
                s.chunks.append(data)
                s.buffered += data.count
                guard s.buffered >= limit else { return (nil, false) }
                s.writers.append(writer)
                return (nil, true)
            }
            reader?.resume(returning: data)
            if !blocked { writer.resume() }
        }
    }

    public func finish(throwing error: RFBError? = nil) {
        end(error.map { .failed($0) } ?? .endOfStream)
    }

    public func receive(expecting count: Int = 1) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let (outcome, writers) = state.withLock { s -> (Result<Data?, any Error>?, [CheckedContinuation<Void, Never>]) in
                if s.head < s.chunks.count {
                    let data = s.chunks[s.head]
                    s.head += 1
                    s.buffered -= data.count
                    if s.head == s.chunks.count {
                        s.chunks.removeAll(keepingCapacity: true)
                        s.head = 0
                    }
                    var writers: [CheckedContinuation<Void, Never>] = []
                    if s.buffered < limit { swap(&writers, &s.writers) }
                    return (.success(data), writers)
                }
                switch s.ending {
                case .endOfStream: return (.success(nil), [])
                case .failed(let error): return (.failure(error), [])
                case nil:
                    s.reader = continuation
                    return (nil, [])
                }
            }
            writers.forEach { $0.resume() }
            if let outcome { continuation.resume(with: outcome) }
        }
    }

    public func send(_ data: Data) {
        output.yield(data)
    }

    public func close() {
        end(.failed(.connectionClosed))
        output.finish()
    }

    private func end(_ ending: Ending) {
        let (reader, writers) = state.withLock { s -> (CheckedContinuation<Data?, any Error>?, [CheckedContinuation<Void, Never>]) in
            guard s.ending == nil else { return (nil, []) }
            s.ending = ending
            if case .failed = ending {
                s.chunks = []
                s.head = 0
                s.buffered = 0
            }
            defer { s.reader = nil; s.writers = [] }
            return (s.reader, s.writers)
        }
        writers.forEach { $0.resume() }
        switch ending {
        case .endOfStream: reader?.resume(returning: nil)
        case .failed(let error): reader?.resume(throwing: error)
        }
    }
}
