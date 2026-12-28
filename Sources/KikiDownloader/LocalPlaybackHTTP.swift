import Foundation
import Network

enum LocalPlaybackHTTPError: LocalizedError {
    case unavailable

    var errorDescription: String? { "无法启动本地播放服务。" }
}

private final class PlaybackHTTPClient {
    let connection: NWConnection
    var lastPriority: Int64?
    private let lock = NSLock()
    private var stopped = false

    init(_ connection: NWConnection) { self.connection = connection }

    func cancel() {
        lock.lock()
        stopped = true
        lock.unlock()
        connection.cancel()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

final class LocalPlaybackHTTP {
    private let listener: NWListener
    private let stream: PlaybackStream
    private let queue = DispatchQueue(label: "kiki.playback.http")
    private let path = "/" + UUID().uuidString
    private var connections: [UUID: PlaybackHTTPClient] = [:]
    private var stopped = false
    private(set) var url: URL?

    init(stream: PlaybackStream) throws {
        guard stream.size > 0 else { throw LocalPlaybackHTTPError.unavailable }
        self.stream = stream
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(completion: @escaping (Result<URL, Error>) -> Void) {
        var delivered = false
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if delivered {
                if case .failed(let error) = state {
                    self.stream.fail(error)
                    self.stop()
                }
                return
            }
            switch state {
            case .ready:
                delivered = true
                guard let port = self.listener.port,
                      let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(self.path)") else {
                    completion(.failure(LocalPlaybackHTTPError.unavailable))
                    return
                }
                self.url = url
                completion(.success(url))
            case .failed(let error):
                delivered = true
                completion(.failure(error))
            case .cancelled:
                delivered = true
                completion(.failure(LocalPlaybackHTTPError.unavailable))
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped, self.connections.count < 8 else {
                connection.cancel()
                return
            }
            let id = UUID()
            self.connections[id] = PlaybackHTTPClient(connection)
            connection.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.close(id) }
                if case .cancelled = state { self?.close(id) }
            }
            connection.start(queue: self.queue)
            self.receive(connection, id: id, data: Data())
            self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.connections[id] != nil else { return }
                // Only incomplete headers are subject to this timeout.
                if self.pendingHeaders.remove(id) != nil { self.close(id) }
            }
            self.pendingHeaders.insert(id)
        }
        listener.start(queue: queue)
    }

    private var pendingHeaders: Set<UUID> = []

    func stop() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.listener.cancel()
            for connection in self.connections.values { connection.cancel() }
            self.connections.removeAll()
            self.pendingHeaders.removeAll()
        }
    }

    private func close(_ id: UUID) {
        pendingHeaders.remove(id)
        connections.removeValue(forKey: id)?.cancel()
    }

    private func receive(_ connection: NWConnection, id: UUID, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            var data = data
            if let chunk { data.append(chunk) }
            guard error == nil, data.count <= 16_384 else { self.close(id); return }
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                guard !complete else { self.close(id); return }
                self.receive(connection, id: id, data: data)
                return
            }
            self.pendingHeaders.remove(id)
            guard let header = String(data: data[..<end.lowerBound], encoding: .utf8) else {
                self.respond(connection, id: id, status: "400 Bad Request")
                return
            }
            self.watchDisconnect(connection, id: id)
            self.handle(header, connection: connection, id: id)
        }
    }

    private func watchDisconnect(_ connection: NWConnection, id: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            if complete || error != nil { self.close(id) }
            else { self.watchDisconnect(connection, id: id) }
        }
    }

    private func handle(_ header: String, connection: NWConnection, id: UUID) {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, (parts[0] == "GET" || parts[0] == "HEAD"),
              parts[1] == Substring(path), parts[2].hasPrefix("HTTP/1.") else {
            respond(connection, id: id, status: "404 Not Found")
            return
        }
        var rangeValue: String?
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { respond(connection, id: id, status: "400 Bad Request"); return }
            if pair[0].lowercased() == "range" {
                guard rangeValue == nil else { respond(connection, id: id, status: "400 Bad Request"); return }
                rangeValue = pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let size = stream.size
        var start: Int64 = 0
        var end = size - 1
        if let value = rangeValue {
            guard value.hasPrefix("bytes="), !value.contains(",") else {
                respond(connection, id: id, status: "416 Range Not Satisfiable",
                        extra: "Content-Range: bytes */\(size)\r\n")
                return
            }
            let bounds = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 2 else {
                respond(connection, id: id, status: "416 Range Not Satisfiable",
                        extra: "Content-Range: bytes */\(size)\r\n")
                return
            }
            if bounds[0].isEmpty {
                guard let suffix = Int64(bounds[1]), suffix > 0 else {
                    respond(connection, id: id, status: "416 Range Not Satisfiable",
                            extra: "Content-Range: bytes */\(size)\r\n")
                    return
                }
                start = max(0, size - min(size, suffix))
            } else {
                guard let first = Int64(bounds[0]), first >= 0, first < size else {
                    respond(connection, id: id, status: "416 Range Not Satisfiable",
                            extra: "Content-Range: bytes */\(size)\r\n")
                    return
                }
                start = first
                if !bounds[1].isEmpty {
                    guard let last = Int64(bounds[1]), last >= start else {
                        respond(connection, id: id, status: "416 Range Not Satisfiable",
                                extra: "Content-Range: bytes */\(size)\r\n")
                        return
                    }
                    end = min(last, end)
                }
            }
        }
        let partial = rangeValue != nil
        let headers = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\n"
            + "Accept-Ranges: bytes\r\nContent-Type: application/octet-stream\r\n"
            + "Content-Length: \(end - start + 1)\r\n"
            + (partial ? "Content-Range: bytes \(start)-\(end)/\(size)\r\n" : "")
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { self?.close(id); return }
            if parts[0] == "HEAD" { self.close(id) }
            else {
                let probe = rangeValue != nil && (end - start < 1_048_576 || start >= max(0, size - 4_194_304))
                self.sendBody(connection, id: id, offset: start, end: end, probe: probe)
            }
        })
    }

    private func respond(_ connection: NWConnection, id: UUID, status: String, extra: String = "") {
        let header = "HTTP/1.1 \(status)\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] _ in self?.close(id) })
    }

    private func sendBody(_ connection: NWConnection, id: UUID, offset: Int64, end: Int64, probe: Bool) {
        guard let client = connections[id], offset <= end else { close(id); return }
        if client.lastPriority == nil || offset - (client.lastPriority ?? offset) >= 1_048_576 {
            client.lastPriority = offset
            stream.prioritize(at: offset, probeEnd: probe ? end : nil)
        }
        let count = Int(min(64 * 1024, end - offset + 1))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                var buffer = [UInt8](repeating: 0, count: count)
                let read = try buffer.withUnsafeMutableBytes {
                    try stream.read(at: offset, into: $0.baseAddress!, maximum: count,
                                    cancelled: { client.isCancelled }, probeEnd: probe ? end : nil)
                }
                guard read > 0 else { queue.async { self.close(id) }; return }
                connection.send(content: Data(buffer.prefix(read)), completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error != nil { self.close(id) }
                    else { self.sendBody(connection, id: id, offset: offset + Int64(read), end: end, probe: probe) }
                })
            } catch {
                if !client.isCancelled { stream.fail(error) }
                queue.async { self.close(id) }
            }
        }
    }
}
