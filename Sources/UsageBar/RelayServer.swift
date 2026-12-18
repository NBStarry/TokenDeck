import CryptoKit
import Foundation
import Network

final class RelayServer: @unchecked Sendable {
    static let defaultMaxRequestBytes = 16 * 1024
    static let defaultRequestTimeout: TimeInterval = 5.0
    private static let headerDelimiter = Data("\r\n\r\n".utf8)

    private let settings: RelaySettings
    private let authorizationDigest: SHA256.Digest
    private let snapshotProvider: @Sendable () -> Data?
    private let maxRequestBytes: Int
    private let requestTimeout: TimeInterval
    private let queue = DispatchQueue(label: "app.tokendeck.relay-server", qos: .utility)

    private let stateLock = NSLock()
    private var listener: NWListener?
    private var _boundPort: UInt16?
    private var _listenerStateDescription: String = "not started"
    private var activeSessions: [ObjectIdentifier: ConnectionSession] = [:]

    init(
        settings: RelaySettings,
        maxRequestBytes: Int = RelayServer.defaultMaxRequestBytes,
        requestTimeout: TimeInterval = RelayServer.defaultRequestTimeout,
        snapshotProvider: @escaping @Sendable () -> Data?
    ) {
        self.settings = settings
        self.authorizationDigest = SHA256.hash(data: Data("Bearer \(settings.secret)".utf8))
        self.maxRequestBytes = max(256, maxRequestBytes)
        self.requestTimeout = max(0.05, requestTimeout)
        self.snapshotProvider = snapshotProvider
    }

    var boundPort: UInt16? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _boundPort
    }

    var boundAddressDescription: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _listenerStateDescription
    }

    func start() {
        stateLock.lock()
        guard listener == nil else {
            stateLock.unlock()
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let newListener: NWListener?
        if settings.port == 0 {
            newListener = try? NWListener(using: params)
        } else if let rawPort = UInt16(exactly: settings.port),
                  let port = NWEndpoint.Port(rawValue: rawPort) {
            newListener = try? NWListener(using: params, on: port)
        } else {
            newListener = nil
        }
        guard let l = newListener else {
            _listenerStateDescription = "failed to create listener"
            stateLock.unlock()
            return
        }
        listener = l
        _listenerStateDescription = "starting"
        stateLock.unlock()

        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            self.stateLock.lock()
            switch state {
            case .ready:
                self._boundPort = l?.port?.rawValue
                self._listenerStateDescription = "ready:\(l?.port?.rawValue ?? 0)"
            case .waiting(let err):
                self._listenerStateDescription = "waiting:\(err)"
            case .failed(let err):
                self._boundPort = nil
                self._listenerStateDescription = "failed:\(err)"
                if self.listener === l {
                    self.listener = nil
                }
                l?.cancel()
            case .cancelled:
                self._boundPort = nil
                self._listenerStateDescription = "cancelled"
                if self.listener === l {
                    self.listener = nil
                }
            default:
                self._listenerStateDescription = "\(state)"
            }
            self.stateLock.unlock()
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.start(queue: queue)
    }

    func stop() {
        stateLock.lock()
        let current = listener
        listener = nil
        _boundPort = nil
        _listenerStateDescription = "stopped"
        stateLock.unlock()
        current?.cancel()
        queue.async { [weak self] in
            guard let self else { return }
            let sessions = Array(self.activeSessions.values)
            self.activeSessions.removeAll()
            for session in sessions {
                session.cancel()
            }
        }
    }

    static func allowsPeer(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            let b = address.rawValue
            return b[0] == 127 || b[0] == 10
                || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168)
                || (b[0] == 100 && (64...127).contains(b[1]))
        case .ipv6(let address):
            if address.isIPv4Mapped, let v4 = address.asIPv4 {
                return allowsPeer(.ipv4(v4))
            }
            return address.isLoopback || address.isLinkLocal || address.isUniqueLocal
        default:
            return false
        }
    }

    var activeSessionCount: Int { queue.sync { activeSessions.count } }

    private func handle(_ conn: NWConnection) {
        guard activeSessions.count < 32, case .hostPort(let host, _) = conn.endpoint,
              Self.allowsPeer(host) else {
            conn.cancel()
            return
        }
        let session = ConnectionSession(
            connection: conn,
            queue: queue,
            maxBytes: maxRequestBytes,
            timeout: requestTimeout,
            router: { [weak self] req in
                self?.route(req) ?? Self.httpResponse(500, Data("{\"error\":\"server stopped\"}".utf8))
            }
        )
        let key = ObjectIdentifier(session)
        session.onFinished = { [weak self] in
            self?.activeSessions.removeValue(forKey: key)
        }
        activeSessions[key] = session
        session.start()
    }

    private func isAuthorized(_ req: String) -> Bool {
        let headerSection = req.components(separatedBy: "\r\n\r\n").first ?? req
        for line in headerSection.components(separatedBy: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "authorization" {
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                let digest = SHA256.hash(data: Data(value.utf8))
                var difference: UInt8 = 0
                for (a, b) in zip(digest, authorizationDigest) { difference |= a ^ b }
                return difference == 0
            }
        }
        return false
    }

    func route(_ req: String) -> Data {
        let firstLine = req.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : ""
        let rawTarget = parts.count > 1 ? String(parts[1]) : ""
        // 忽略 URL query 参数（例如 /usage?ts=123）
        let path = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? rawTarget
        let authed = isAuthorized(req)
        if method == "GET" && path == "/usage" {
            if !authed {
                return Self.httpResponse(401, Data("{\"error\":\"unauthorized\"}".utf8))
            }
            guard let body = snapshotProvider(), !body.isEmpty else {
                return Self.httpResponse(500, Data("{\"error\":\"snapshot unavailable\"}".utf8))
            }
            return Self.httpResponse(200, body)
        }
        return Self.httpResponse(404, Data("{\"error\":\"not found\"}".utf8))
    }

    fileprivate static func httpResponse(_ code: Int, _ body: Data) -> Data {
        let reason: String
        switch code {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 408: reason = "Request Timeout"
        case 413: reason = "Payload Too Large"
        case 500: reason = "Internal Server Error"
        default: reason = "Error"
        }
        let header = "HTTP/1.1 \(code) \(reason)\r\n"
            + "Content-Type: application/json; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Access-Control-Allow-Origin: *\r\n"
            + "Connection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    /// 单个 TCP 连接的循环读缓冲器：支持分片到达直到 \r\n\r\n，带 16KB 上限与 5s 超时保护。
    private final class ConnectionSession: @unchecked Sendable {
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let maxBytes: Int
        private let timeout: TimeInterval
        private let router: @Sendable (String) -> Data

        private var buffer = Data()
        private var finished = false
        private var timeoutItem: DispatchWorkItem?
        var onFinished: (@Sendable () -> Void)?

        init(
            connection: NWConnection,
            queue: DispatchQueue,
            maxBytes: Int,
            timeout: TimeInterval,
            router: @escaping @Sendable (String) -> Data
        ) {
            self.connection = connection
            self.queue = queue
            self.maxBytes = maxBytes
            self.timeout = timeout
            self.router = router
        }

        func cancel() {
            close(abort: true)
        }

        func start() {
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.finished else { return }
                self.finish(sending: RelayServer.httpResponse(408, Data("{\"error\":\"request timeout\"}".utf8)))
            }
            timeoutItem = item
            queue.asyncAfter(deadline: .now() + timeout, execute: item)

            connection.start(queue: queue)
            receiveNext()
        }

        private func receiveNext() {
            guard !finished else { return }
            let remaining = max(1, (maxBytes + 1) - buffer.count)
            connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
                guard let self, !self.finished else { return }

                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    if self.buffer.count > self.maxBytes {
                        self.finish(sending: RelayServer.httpResponse(413, Data("{\"error\":\"request too large\"}".utf8)))
                        return
                    }
                    if let delimiterRange = self.buffer.range(of: RelayServer.headerDelimiter) {
                        let headerData = self.buffer.subdata(in: 0..<delimiterRange.upperBound)
                        guard let req = String(data: headerData, encoding: .utf8) else {
                            self.finish(sending: RelayServer.httpResponse(400, Data("{\"error\":\"invalid encoding\"}".utf8)))
                            return
                        }
                        self.finish(sending: self.router(req))
                        return
                    }
                }

                if error != nil {
                    self.finish(sending: nil)
                    return
                }

                if isComplete {
                    if !self.buffer.isEmpty, let req = String(data: self.buffer, encoding: .utf8) {
                        self.finish(sending: self.router(req))
                    } else {
                        self.finish(sending: nil)
                    }
                    return
                }

                self.receiveNext()
            }
        }

        private func finish(sending response: Data?) {
            guard !finished else { return }
            finished = true
            timeoutItem?.cancel()
            guard let response else { return close(abort: false) }

            // A client that stops reading must not retain a slot indefinitely.
            let deadline = DispatchWorkItem { [weak self] in self?.close(abort: true) }
            timeoutItem = deadline
            queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
            connection.send(content: response, completion: .contentProcessed { [weak self] _ in
                self?.close(abort: false)
            })
        }

        private func close(abort: Bool) {
            guard let cleanup = onFinished else { return }
            onFinished = nil
            finished = true
            timeoutItem?.cancel()
            if abort { connection.forceCancel() } else { connection.cancel() }
            cleanup()
        }
    }
}
