import Foundation
import Network

/// The adapter owns NTFS semantics. Paths are absolute within the mounted volume.
/// Calls arrive serially on the share queue; adapters shared with a GUI must also
/// synchronize access with that GUI. No callback occurs after stop completes.
protocol FinderShareVolume: AnyObject {
    var isReadOnly: Bool { get }
    func attributes(at path: String) throws -> FinderShareItem
    func contentsOfDirectory(at path: String) throws -> [FinderShareItem]
    func readFile(at path: String, offset: UInt64, count: Int) throws -> Data
    /// Invoked only after a complete upload. The staging URL is valid for this call.
    func replaceFile(at path: String, stagedURL: URL) throws
    func createDirectory(at path: String) throws
    func removeItem(at path: String) throws
    func moveItem(at path: String, to destination: String, overwrite: Bool) throws
}

struct FinderShareItem {
    let name: String
    let isDirectory: Bool
    let size: UInt64
    let modificationDate: Date

    init(name: String, isDirectory: Bool, size: UInt64, modificationDate: Date) {
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
    }
}

enum FinderShareError: Error, LocalizedError {
    case notFound, forbidden, conflict, unsupported
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notFound: return "The file or directory does not exist."
        case .forbidden: return "The volume does not permit this operation."
        case .conflict: return "The operation conflicts with the current filesystem state."
        case .unsupported: return "This operation is not supported by the volume."
        case .io(let message): return message
        }
    }
}

#if BENCHMARK_TRACE
// Supplied only by the benchmark helper. A probe follows one accepted request.
protocol DAVRequestProbe: AnyObject {
    func mark(_ phase: String)
    func trackEngineCall() -> () -> Void
    func queueMarker(waitNanoseconds: UInt64)
    func staged(bytes: Int, writeNanoseconds: UInt64)
    func response(status: Int)
}
#endif

/// An ephemeral, IPv4 loopback-only DAV class 2 server. The random URL path is a
/// per-session bearer capability. Do not persist it or expose it to other hosts.
/// Unsupported dead properties and recursive PROPFIND return explicit
/// errors. Finder sidecar files are ordinary files on the volume.
final class FinderShare {
    private let volume: FinderShareVolume
    private let stagingDirectory: URL
    private let queue = DispatchQueue(label: "local.desk.finder-share")
    private let token = UUID().uuidString + UUID().uuidString
    private var listener: NWListener?
    private var connections: [UUID: DAVConnection] = [:]
    private var port: UInt16 = 0
    private var stopped = false
    private var startReply: ((Result<URL, Error>) -> Void)?
    /// Bounds total staged data for each upload. There are at most two uploads.
    let maximumUploadBytes: UInt64
    private var uploads = 0
    #if BENCHMARK_TRACE
    var makeRequestProbe: ((String, String, UInt64) -> DAVRequestProbe?)?
    private var activeStagedBytes: UInt64 = 0
    private(set) var peakActiveStagedBytes: UInt64 = 0
    #endif
    private let diagnostics: ((String, Int) -> Void)?
    private struct Lease {
        let path: String
        let token: String
        let recursive: Bool
        let owner: String
        var expiry: Date
    }
    private var leases: [String: Lease] = [:]

    private func activeLeases() -> [Lease] {
        let now = Date()
        leases = leases.filter { $0.value.expiry > now }
        return Array(leases.values)
    }

    private func suppliedToken(_ request: Request) throws -> String? {
        guard let value = request.headers["if"] else { return nil }
        // The supported DAV If form is one positive lock condition. Unknown
        // expressions fail closed rather than silently bypassing a lock.
        let pattern = #"^\s*(?:<[^>]+>\s*)?\(\s*<(opaquelocktoken:[A-Za-z0-9-]+)>\s*\)\s*$"#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(value.startIndex..., in: value)
        guard let match = regex.firstMatch(in: value, range: range),
              let tokenRange = Range(match.range(at: 1), in: value) else {
            throw HTTPFailure.status(412, "Unsupported DAV If condition")
        }
        let token = String(value[tokenRange])
        guard activeLeases().contains(where: { $0.token == token }) else {
            throw HTTPFailure.status(412, "Lock token is absent or expired")
        }
        return token
    }

    private func checkLocks(_ request: Request, paths: [String], includeChildren: Bool = false) throws {
        let supplied = try suppliedToken(request)
        for lease in activeLeases() {
            let affects = paths.contains { path in
                lease.path == path || (lease.recursive && path.hasPrefix(lease.path == "/" ? "/" : lease.path + "/")) ||
                    (includeChildren && lease.path.hasPrefix(path == "/" ? "/" : path + "/"))
            }
            if affects && supplied != lease.token { throw HTTPFailure.status(423, "Resource is locked") }
        }
    }

    private func lockXML(_ lease: Lease) -> String {
        let timeout = max(1, Int(lease.expiry.timeIntervalSinceNow))
        return "<D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>\(lease.recursive ? "infinity" : "0")</D:depth><D:owner>\(Self.xml(lease.owner))</D:owner><D:timeout>Second-\(timeout)</D:timeout><D:locktoken><D:href>\(lease.token)</D:href></D:locktoken><D:lockroot><D:href>\(Self.xml(href(lease.path, directory: false)))</D:href></D:lockroot></D:activelock>"
    }

    init(volume: FinderShareVolume, maximumUploadBytes: UInt64 = 16 * 1024 * 1024 * 1024,
         stagingDirectory: URL = FileManager.default.temporaryDirectory, diagnostics: ((String, Int) -> Void)? = nil) {
        self.volume = volume
        self.stagingDirectory = stagingDirectory
        self.maximumUploadBytes = maximumUploadBytes
        self.diagnostics = diagnostics
    }

    /// Completion is delivered on the main queue. A share may be started once.
    func start(completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            guard self.listener == nil, !self.stopped else {
                DispatchQueue.main.async { completion(.failure(FinderShareError.conflict)) }
                return
            }
            self.startReply = completion
            do {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                parameters.requiredInterfaceType = .loopback
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self = self, !self.stopped else { return }
                    switch state {
                    case .ready:
                        guard let port = self.listener?.port else { return }
                        self.port = port.rawValue
                        let url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(self.token)/")!
                        self.replyToStart(.success(url))
                    case .failed(let error):
                        self.replyToStart(.failure(error))
                        self.shutdown()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self = self, !self.stopped else { connection.cancel(); return }
                    guard case .hostPort(let host, _) = connection.endpoint,
                          host == NWEndpoint.Host("127.0.0.1"), self.connections.count < 16 else {
                        connection.cancel()
                        return
                    }
                    let id = UUID()
                    let client = DAVConnection(connection: connection, owner: self, id: id)
                    self.connections[id] = client
                    client.start()
                }
                listener.start(queue: self.queue)
            } catch {
                self.replyToStart(.failure(error))
            }
        }
    }

    /// Call and await completion before closing the backing volume.
    func stop(completion: @escaping () -> Void = {}) {
        queue.async {
            self.shutdown()
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func replyToStart(_ result: Result<URL, Error>) {
        guard let reply = startReply else { return }
        startReply = nil
        DispatchQueue.main.async { reply(result) }
    }

    private func shutdown() {
        stopped = true
        listener?.cancel()
        listener = nil
        for connection in Array(connections.values) { connection.close() }
        connections.removeAll()
        replyToStart(.failure(FinderShareError.conflict))
    }

    private struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let length: UInt64?
        let chunked: Bool
    }

    private enum HTTPFailure: Error {
        case status(Int, String)
    }

    private func path(_ target: String) throws -> String {
        guard target.hasPrefix("/"), !target.contains("#") else { throw HTTPFailure.status(400, "Invalid request path") }
        let raw = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
        var components = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2, components[1] == token else { throw HTTPFailure.status(404, "Not found") }
        components.removeFirst(2)
        if components.last == "" { components.removeLast() }
        var decoded: [String] = []
        for component in components {
            guard !component.isEmpty, let value = component.removingPercentEncoding,
                  value != ".", value != "..", !value.contains("/"), !value.contains("\\"),
                  !value.contains("\0"), !value.contains(where: { $0.isNewline }) else {
                throw HTTPFailure.status(400, "Invalid path component")
            }
            decoded.append(value)
        }
        return "/" + decoded.joined(separator: "/")
    }

    private func parse(_ data: Data) throws -> Request {
        guard let raw = String(data: data, encoding: .utf8) else { throw HTTPFailure.status(400, "Invalid HTTP headers") }
        let lines = raw.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { throw HTTPFailure.status(400, "Invalid HTTP request") }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { throw HTTPFailure.status(400, "Invalid HTTP header") }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, headers[name] == nil else { throw HTTPFailure.status(400, "Repeated HTTP header") }
            headers[name] = value
        }
        guard headers["host"]?.lowercased() == "127.0.0.1:\(port)" else { throw HTTPFailure.status(421, "Loopback host required") }
        let transfer = headers["transfer-encoding"]?.lowercased()
        guard transfer == nil || transfer == "chunked" else { throw HTTPFailure.status(501, "Unsupported transfer encoding") }
        let length = headers["content-length"].flatMap(UInt64.init)
        guard headers["content-length"] == nil || length != nil,
              !(length != nil && transfer != nil) else { throw HTTPFailure.status(400, "Invalid body framing") }
        return Request(method: String(parts[0]), path: try path(String(parts[1])), headers: headers, length: length, chunked: transfer == "chunked")
    }

    private func href(_ path: String, directory: Bool) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: safe)! }.joined(separator: "/")
        return "/\(token)/" + encoded + (directory && !encoded.isEmpty ? "/" : "")
    }

    private static func xml(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
    }

    // All formatting runs on this share’s serial queue.
    private let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    private func checkConditions(_ request: Request, item: FinderShareItem?) throws {
        if let match = request.headers["if-match"] {
            guard item != nil, match == "*" else { throw HTTPFailure.status(412, "Resource changed") }
        }
        if let none = request.headers["if-none-match"], item != nil, none == "*" {
            throw HTTPFailure.status(412, "Resource already exists or changed")
        }

    }

    private func existing(_ path: String) throws -> FinderShareItem? {
        do { return try volume.attributes(at: path) }
        catch FinderShareError.notFound { return nil }
    }

    private final class DAVConnection {
        private let connection: NWConnection
        // Keep the share alive while Network delivers callbacks. close() breaks
        // the ownership cycle by removing this connection from the active set.
        private let owner: FinderShare
        private let id: UUID
        private var buffer = Data()
        private var request: Request?
        private var closed = false
        private var timer: DispatchSourceTimer?
        private var stage: URL?
        private var stageHandle: FileHandle?
        private var uploadSlot = false
        private var received: UInt64 = 0
        #if BENCHMARK_TRACE
        private var firstReceiveNS: UInt64?
        private var probe: DAVRequestProbe?
        private var stagedBytes: UInt64 = 0
        #endif
        private var chunkRemaining: UInt64?
        private var chunkNeedsCRLF = false
        private var bodyFinished = false
        private var headOnly = false
        private var body = Data()

        init(connection: NWConnection, owner: FinderShare, id: UUID) {
            self.connection = connection
            self.owner = owner
            self.id = id
        }

        func start() {
            let timer = DispatchSource.makeTimerSource(queue: owner.queue)
            timer.setEventHandler { [weak self] in self?.close() }
            self.timer = timer
            timer.activate()
            connection.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.close() }
                if case .cancelled = state { self?.close() }
            }
            connection.start(queue: owner.queue)
            receive()
        }

        func close() {
            guard !closed else { return }
            closed = true
            timer?.cancel()
            timer = nil
            try? stageHandle?.close()
            stageHandle = nil
            if let stage = stage { try? FileManager.default.removeItem(at: stage.deletingLastPathComponent()) }
            stage = nil
            if uploadSlot { owner.uploads -= 1; uploadSlot = false }
            connection.cancel()
            owner.connections.removeValue(forKey: id)
            #if BENCHMARK_TRACE
            owner.activeStagedBytes -= stagedBytes
            probe?.mark("connection_closed")
            #endif
        }

        private func armTimeout() {
            // A large transfer can reset this deadline thousands of times.
            timer?.schedule(deadline: .now() + 60)
        }

        private func receive() {
            guard !closed else { return }
            armTimeout()
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
                guard let self = self, !self.closed else { return }
                #if BENCHMARK_TRACE
                if self.firstReceiveNS == nil, let data = data, !data.isEmpty {
                    self.firstReceiveNS = DispatchTime.now().uptimeNanoseconds
                }
                #endif
                if let data = data { self.buffer.append(data) }
                do {
                    if self.request == nil {
                        guard let boundary = self.buffer.range(of: Data("\r\n\r\n".utf8)) else {
                            if self.buffer.count > 65536 { throw HTTPFailure.status(431, "Headers too large") }
                            if complete || error != nil { self.close(); return }
                            self.receive(); return
                        }
                        guard boundary.lowerBound <= 65536 else { throw HTTPFailure.status(431, "Headers too large") }
                        let request = try self.owner.parse(self.buffer.subdata(in: 0..<boundary.lowerBound))
                        self.request = request
                        #if BENCHMARK_TRACE
                        if let arrival = self.firstReceiveNS {
                            self.probe = self.owner.makeRequestProbe?(request.method, request.path, arrival)
                            if let probe = self.probe {
                                probe.mark("headers_parsed")
                                let enqueued = DispatchTime.now().uptimeNanoseconds
                                self.owner.queue.async {
                                    probe.queueMarker(waitNanoseconds: DispatchTime.now().uptimeNanoseconds - enqueued)
                                }
                            }
                        }
                        #endif
                        self.headOnly = request.method == "HEAD"
                        self.buffer = Data(self.buffer.dropFirst(boundary.upperBound))
                        try self.prepare(request)
                        if self.closed || self.bodyFinished { return }
                    }
                    try self.consumeBody()
                    if self.bodyFinished || self.closed { return }
                    if complete || error != nil { self.close(); return }
                    self.receive()
                } catch { self.fail(error) }
            }
        }

        private func prepare(_ request: Request) throws {
            #if BENCHMARK_TRACE
            let finishTracking = probe?.trackEngineCall()
            defer { finishTracking?(); probe?.mark("prepare_returned") }
            #endif
            let methods = ["OPTIONS", "PROPFIND", "GET", "HEAD", "PUT", "MKCOL", "DELETE", "MOVE", "LOCK", "UNLOCK"]
            guard methods.contains(request.method) else { respond(405, "Unsupported method", headers: ["Allow": allowed]); bodyFinished = true; return }
            if ["PUT", "MKCOL", "DELETE", "MOVE", "LOCK", "UNLOCK"].contains(request.method) {
                guard !owner.volume.isReadOnly else { throw HTTPFailure.status(403, "Volume is read-only") }
                guard request.path != "/" || request.method == "LOCK" || request.method == "UNLOCK" else { throw HTTPFailure.status(403, "Cannot replace the volume root") }
                if request.method != "LOCK" && request.method != "UNLOCK" { try owner.checkLocks(request, paths: [request.path], includeChildren: request.method == "DELETE" || request.method == "MOVE") }
            }
            if request.method == "PUT" {
                guard request.length != nil || request.chunked else { throw HTTPFailure.status(411, "Content-Length or chunked transfer required") }
                guard (request.length ?? 0) <= owner.maximumUploadBytes else { throw HTTPFailure.status(413, "Upload exceeds the session staging limit of \(owner.maximumUploadBytes) bytes") }
                guard owner.uploads < 2 else { throw HTTPFailure.status(503, "Two uploads are already active") }
                let item = try owner.existing(request.path)
                try owner.checkConditions(request, item: item)
                guard item?.isDirectory != true else { throw HTTPFailure.status(405, "Cannot PUT a directory") }
                let directory = owner.stagingDirectory.appendingPathComponent("Desk-DAV-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let url = directory.appendingPathComponent("upload")
                stage = url
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw FinderShareError.io("Cannot create upload staging file") }
                stageHandle = try FileHandle(forWritingTo: url)
                owner.uploads += 1
                uploadSlot = true
            } else {
                guard (request.length ?? 0) <= 1024 * 1024 else { throw HTTPFailure.status(413, "Request body exceeds 1 MiB") }
            }
            if let expect = request.headers["expect"] {
                guard expect.lowercased() == "100-continue" else { throw HTTPFailure.status(417, "Unsupported expectation") }
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }
        }

        private func appendBody(_ data: Data) throws {
            let limit = request?.method == "PUT" ? owner.maximumUploadBytes : 1024 * 1024
            guard UInt64(data.count) <= limit - min(received, limit) else { throw HTTPFailure.status(413, "Request exceeds body limit of \(limit) bytes") }
            received += UInt64(data.count)
            if let handle = stageHandle {
                #if BENCHMARK_TRACE
                let start = DispatchTime.now().uptimeNanoseconds
                #endif
                try handle.write(contentsOf: data)
                #if BENCHMARK_TRACE
                probe?.staged(bytes: data.count, writeNanoseconds: DispatchTime.now().uptimeNanoseconds - start)
                stagedBytes += UInt64(data.count)
                owner.activeStagedBytes += UInt64(data.count)
                owner.peakActiveStagedBytes = max(owner.peakActiveStagedBytes, owner.activeStagedBytes)
                #endif
            } else {
                body.append(data)
            }
        }

        private func consumeBody() throws {
            guard let request = request else { return }
            if request.chunked {
                while true {
                    if chunkNeedsCRLF {
                        guard buffer.count >= 2 else { return }
                        guard buffer.prefix(2) == Data("\r\n".utf8) else { throw HTTPFailure.status(400, "Invalid chunk delimiter") }
                        buffer = Data(buffer.dropFirst(2))
                        chunkNeedsCRLF = false
                    }
                    if chunkRemaining == nil {
                        guard let newline = buffer.range(of: Data("\r\n".utf8)) else {
                            if buffer.count > 1024 { throw HTTPFailure.status(400, "Chunk header too large") }
                            return
                        }
                        guard newline.lowerBound <= 1024, let line = String(data: buffer.prefix(newline.lowerBound), encoding: .ascii),
                              let sizePart = line.split(separator: ";", maxSplits: 1).first, let size = UInt64(sizePart, radix: 16) else { throw HTTPFailure.status(400, "Invalid chunk size") }
                        buffer = Data(buffer.dropFirst(newline.upperBound))
                        chunkRemaining = size
                    }
                    guard let remaining = chunkRemaining else { return }
                    if remaining == 0 {
                        // Trailer fields are deliberately unsupported; the empty trailer is valid.
                        guard buffer.count >= 2 else { return }
                        guard buffer.prefix(2) == Data("\r\n".utf8) else { throw HTTPFailure.status(400, "HTTP trailers are unsupported") }
                        buffer = Data(buffer.dropFirst(2))
                        try finishBody(); return
                    }
                    guard !buffer.isEmpty else { return }
                    let count = Int(min(remaining, UInt64(buffer.count)))
                    try appendBody(buffer.prefix(count))
                    buffer = Data(buffer.dropFirst(count))
                    if remaining == UInt64(count) { chunkRemaining = nil; chunkNeedsCRLF = true }
                    else { chunkRemaining = remaining - UInt64(count) }
                }
            } else {
                let remaining = (request.length ?? 0) - received
                let count = Int(min(remaining, UInt64(buffer.count)))
                try appendBody(buffer.prefix(count))
                buffer = Data(buffer.dropFirst(count))
                if received == (request.length ?? 0) { try finishBody() }
            }
        }

        private var allowed: String {
            owner.volume.isReadOnly ? "OPTIONS, PROPFIND, GET, HEAD" : "OPTIONS, PROPFIND, GET, HEAD, PUT, MKCOL, DELETE, MOVE, LOCK, UNLOCK"
        }

        private func finishBody() throws {
            guard let request = request, !bodyFinished else { return }
            bodyFinished = true
            #if BENCHMARK_TRACE
            probe?.mark("body_complete")
            let finishTracking = probe?.trackEngineCall()
            defer { finishTracking?() }
            #endif
            switch request.method {
            case "OPTIONS": respond(200, "", headers: ["DAV": "1, 2", "Allow": allowed, "MS-Author-Via": "DAV"])
            case "PROPFIND": try properties(request)
            case "GET", "HEAD": try download(request)
            case "LOCK": try lock(request)
            case "UNLOCK":
                guard let value = request.headers["lock-token"], value.hasPrefix("<"), value.hasSuffix(">") else { throw HTTPFailure.status(400, "Lock-Token required") }
                let token = String(value.dropFirst().dropLast())
                guard owner.activeLeases().contains(where: { $0.token == token && $0.path == request.path }) else { throw HTTPFailure.status(409, "Lock does not exist on this resource") }
                owner.leases.removeValue(forKey: token)
                respond(204, "")
            case "PUT":
                try owner.checkLocks(request, paths: [request.path])
                try stageHandle?.close()
                stageHandle = nil
                let previous = try owner.existing(request.path)
                try owner.checkConditions(request, item: previous)
                #if BENCHMARK_TRACE
                probe?.mark("replace_begin")
                #endif
                try owner.volume.replaceFile(at: request.path, stagedURL: stage!)
                #if BENCHMARK_TRACE
                probe?.mark("replace_end")
                #endif
                respond(previous == nil ? 201 : 204, "")
            case "MKCOL":
                guard received == 0 else { throw HTTPFailure.status(415, "MKCOL request bodies are unsupported") }
                guard try owner.existing(request.path) == nil else { throw HTTPFailure.status(405, "Resource already exists") }
                try owner.volume.createDirectory(at: request.path)
                respond(201, "")
            case "DELETE":
                let item = try owner.volume.attributes(at: request.path)
                try owner.checkConditions(request, item: item)
                try owner.volume.removeItem(at: request.path)
                owner.leases = owner.leases.filter { $0.value.path != request.path && !$0.value.path.hasPrefix(request.path + "/") }
                respond(204, "")
            case "MOVE":
                guard let destination = request.headers["destination"], let url = URLComponents(string: destination),
                      url.scheme?.lowercased() == "http", url.host == "127.0.0.1", url.port == Int(owner.port),
                      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw HTTPFailure.status(502, "Destination must be on this loopback share") }
                let target = try owner.path(url.percentEncodedPath)
                guard target != "/", target != request.path,
                      !target.hasPrefix(request.path + "/") else { throw HTTPFailure.status(403, "Invalid move destination") }
                let overwrite = request.headers["overwrite"] ?? "T"
                guard overwrite == "T" || overwrite == "F" else { throw HTTPFailure.status(400, "Invalid Overwrite header") }
                let item = try owner.volume.attributes(at: request.path)
                try owner.checkConditions(request, item: item)
                let previous = try owner.existing(target)
                if previous != nil && overwrite == "F" { throw HTTPFailure.status(412, "Destination exists") }
                try owner.checkLocks(request, paths: [request.path, target], includeChildren: true)
                try owner.volume.moveItem(at: request.path, to: target, overwrite: overwrite == "T")
                // Locks remain rooted at their original resources, per RFC 4918 MOVE.
                owner.leases = owner.leases.filter { $0.value.path != request.path && !$0.value.path.hasPrefix(request.path + "/") }
                respond(previous == nil ? 201 : 204, "")
            default: respond(405, "Unsupported method", headers: ["Allow": allowed])
            }
        }

        private func lock(_ request: Request) throws {
            let timeoutHeader = request.headers["timeout"] ?? "Second-600"
            let firstTimeout = timeoutHeader.split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            let seconds: UInt64
            if firstTimeout == "Infinite" { seconds = 3600 }
            else if firstTimeout.hasPrefix("Second-"), let value = UInt64(firstTimeout.dropFirst(7)), value > 0 { seconds = min(value, 3600) }
            else { throw HTTPFailure.status(400, "Invalid Timeout") }
            let expiry = Date().addingTimeInterval(TimeInterval(seconds))
            if body.isEmpty {
                guard let token = try owner.suppliedToken(request), var lease = owner.leases[token], lease.path == request.path else {
                    throw HTTPFailure.status(412, "A matching lock token is required to refresh")
                }
                lease.expiry = expiry
                owner.leases[token] = lease
                respond(200, "<?xml version=\"1.0\"?><D:prop xmlns:D=\"DAV:\"><D:lockdiscovery>\(owner.lockXML(lease))</D:lockdiscovery></D:prop>", headers: ["Content-Type": "application/xml; charset=utf-8", "Lock-Token": "<\(lease.token)>"])
                return
            }
            let parsed = try DAVXML.parse(body)
            guard parsed.root == "lockinfo", parsed.exclusive, parsed.write, !parsed.shared else {
                throw HTTPFailure.status(400, "Only exclusive DAV write locks are supported")
            }
            let depth = request.headers["depth"] ?? "infinity"
            guard depth == "0" || depth == "infinity" else { throw HTTPFailure.status(400, "Lock depth must be 0 or infinity") }
            let recursive = depth == "infinity"
            // Even the current token cannot acquire a second overlapping lease.
            for lease in owner.activeLeases() {
                if lease.path == request.path || (lease.recursive && request.path.hasPrefix(lease.path == "/" ? "/" : lease.path + "/")) || (recursive && lease.path.hasPrefix(request.path == "/" ? "/" : request.path + "/")) {
                    throw HTTPFailure.status(423, "Resource already has an exclusive lock")
                }
            }
            var created = false
            if try owner.existing(request.path) == nil {
                // A lock on an unmapped URL creates a normal empty resource.
                let directory = owner.stagingDirectory.appendingPathComponent("Desk-DAV-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let empty = directory.appendingPathComponent("empty")
                guard FileManager.default.createFile(atPath: empty.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else { throw FinderShareError.io("Cannot stage empty lock resource") }
                try owner.volume.replaceFile(at: request.path, stagedURL: empty)
                created = true
            }
            let lease = Lease(path: request.path, token: "opaquelocktoken:" + UUID().uuidString, recursive: recursive, owner: parsed.owner, expiry: expiry)
            owner.leases[lease.token] = lease
            respond(created ? 201 : 200, "<?xml version=\"1.0\"?><D:prop xmlns:D=\"DAV:\"><D:lockdiscovery>\(owner.lockXML(lease))</D:lockdiscovery></D:prop>", headers: ["Content-Type": "application/xml; charset=utf-8", "Lock-Token": "<\(lease.token)>"])
        }

        private enum Property: String, CaseIterable {
            case displayname, getcontentlength, getcontenttype, getlastmodified
            case lockdiscovery, resourcetype, supportedlock
        }

        private func value(for property: Property, item: FinderShareItem, path: String, leases: [Lease]) -> String {
            switch property {
            case .displayname: return FinderShare.xml(item.name)
            case .getcontentlength: return String(item.isDirectory ? 0 : item.size)
            case .getcontenttype: return item.isDirectory ? "httpd/unix-directory" : "application/octet-stream"
            case .getlastmodified: return owner.httpDateFormatter.string(from: item.modificationDate)
            case .resourcetype: return item.isDirectory ? "<D:collection/>" : ""
            case .supportedlock:
                return "<D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry>"
            case .lockdiscovery:
                return leases.filter { $0.path == path || ($0.recursive && path.hasPrefix($0.path == "/" ? "/" : $0.path + "/")) }
                    .map(owner.lockXML).joined()
            }
        }

        private func properties(_ request: Request) throws {
            let depth = request.headers["depth"] ?? "infinity"
            guard depth == "0" || depth == "1" else {
                respond(403, "<?xml version=\"1.0\"?><D:error xmlns:D=\"DAV:\"><D:propfind-finite-depth/></D:error>", headers: ["Content-Type": "application/xml; charset=utf-8"])
                return
            }
            let query = body.isEmpty ? nil : try DAVXML.parse(body)
            guard query == nil || query?.root == "propfind" else { throw HTTPFailure.status(400, "Expected DAV propfind XML") }
            let item = try owner.volume.attributes(at: request.path)
            var entries = [(request.path, item)]
            if item.isDirectory && depth == "1" {
                for child in try owner.volume.contentsOfDirectory(at: request.path) {
                    guard child.name != ".", child.name != "..", !child.name.isEmpty,
                          !child.name.contains("/"), !child.name.contains("\0") else { continue }
                    entries.append((request.path == "/" ? "/" + child.name : request.path + "/" + child.name, child))
                }
            }
            let namesOnly = query?.propertyNamesOnly == true
            var properties = Property.allCases
            var absent = ""
            if let query = query, !query.allProperties, !namesOnly {
                properties = []
                for name in query.properties {
                    if name.namespace == "DAV:", let property = Property(rawValue: name.name) {
                        properties.append(property)
                    } else {
                        absent += "<P:\(name.name) xmlns:P=\"\(FinderShare.xml(name.namespace))\"/>"
                    }
                }
            }
            let leases = !namesOnly && properties.contains(.lockdiscovery) ? owner.activeLeases() : []
            var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
            for (path, entry) in entries {
                var found = ""
                for property in properties {
                    let contents = namesOnly ? "" : value(for: property, item: entry, path: path, leases: leases)
                    found += "<D:\(property.rawValue)>\(contents)</D:\(property.rawValue)>"
                }
                xml += "<D:response><D:href>\(FinderShare.xml(owner.href(path, directory: entry.isDirectory)))</D:href>"
                if !found.isEmpty { xml += "<D:propstat><D:prop>\(found)</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>" }
                if !absent.isEmpty { xml += "<D:propstat><D:prop>\(absent)</D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>" }
                xml += "</D:response>"
            }
            xml += "</D:multistatus>"
            respond(207, xml, headers: ["Content-Type": "application/xml; charset=utf-8", "DAV": "1, 2"])
        }

        private func download(_ request: Request) throws {
            let item = try owner.volume.attributes(at: request.path)
            guard !item.isDirectory else { throw HTTPFailure.status(405, "Use PROPFIND to list a directory") }
            if let none = request.headers["if-none-match"], none == "*" { respond(304, ""); return }
            try owner.checkConditions(request, item: item)
            var offset: UInt64 = 0
            var length = item.size
            var status = 200
            var headers = ["Content-Type": "application/octet-stream", "Accept-Ranges": "bytes", "Last-Modified": owner.httpDateFormatter.string(from: item.modificationDate)]
            if let range = request.headers["range"], request.headers["if-range"] == nil {
                guard range.hasPrefix("bytes="), !range.contains(",") else { throw HTTPFailure.status(416, "Only a single byte range is supported") }
                let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                guard parts.count == 2, item.size > 0 else { throw HTTPFailure.status(416, "Invalid byte range") }
                if parts[0].isEmpty {
                    guard let suffix = UInt64(parts[1]), suffix > 0 else { throw HTTPFailure.status(416, "Invalid byte range") }
                    length = min(suffix, item.size)
                    offset = item.size - length
                } else {
                    guard let start = UInt64(parts[0]), start < item.size else { throw HTTPFailure.status(416, "Invalid byte range") }
                    let end = parts[1].isEmpty ? item.size - 1 : (UInt64(parts[1]) ?? UInt64.max)
                    guard end >= start, end < item.size else { throw HTTPFailure.status(416, "Invalid byte range") }
                    offset = start
                    length = end - start + 1
                }
                status = 206
                headers["Content-Range"] = "bytes \(offset)-\(offset + length - 1)/\(item.size)"
            }
            sendHeader(status, length: length, headers: headers) { [weak self] in
                guard let self = self else { return }
                if self.headOnly { self.close() }
                else { self.sendFile(request.path, offset: offset, remaining: length) }
            }
        }

        private func sendFile(_ path: String, offset: UInt64, remaining: UInt64) {
            guard !closed else { return }
            guard remaining > 0 else { close(); return }
            #if BENCHMARK_TRACE
            let finishTracking = probe?.trackEngineCall()
            defer { finishTracking?() }
            #endif
            do {
                let bytes = try owner.volume.readFile(at: path, offset: offset, count: Int(min(remaining, 256 * 1024)))
                guard !bytes.isEmpty, UInt64(bytes.count) <= remaining else { close(); return }
                armTimeout()
                connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                    guard let self = self, !self.closed else { return }
                    if error != nil { self.close(); return }
                    self.sendFile(path, offset: offset + UInt64(bytes.count), remaining: remaining - UInt64(bytes.count))
                })
            } catch { close() } // Headers were already sent; truncation signals failure.
        }

        private func fail(_ error: Error) {
            switch error {
            case HTTPFailure.status(let code, let message): respond(code, message)
            case FinderShareError.notFound: respond(404, "Resource not found")
            case FinderShareError.forbidden: respond(403, "Operation is not permitted")
            case FinderShareError.conflict: respond(409, "Filesystem conflict; check the parent directory")
            case FinderShareError.unsupported: respond(501, "Operation is unsupported by this volume")
            default: respond(500, "Filesystem operation failed")
            }
        }

        private func respond(_ status: Int, _ body: String, headers: [String: String] = [:]) {
            guard !closed else { return }
            let bytes = Data(body.utf8)
            var headers = headers
            if headers["Content-Type"] == nil { headers["Content-Type"] = "text/plain; charset=utf-8" }
            sendHeader(status, length: UInt64(bytes.count), headers: headers) { [weak self] in
                guard let self = self, !self.closed else { return }
                if bytes.isEmpty || self.headOnly { self.close(); return }
                self.connection.send(content: bytes, completion: .contentProcessed { [weak self] _ in self?.close() })
            }
        }

        private func sendHeader(_ status: Int, length: UInt64, headers: [String: String], completion: @escaping () -> Void) {
            #if BENCHMARK_TRACE
            probe?.response(status: status)
            probe?.mark("response_begin")
            #endif
            owner.diagnostics?(request?.method ?? "INVALID", status)
            let reason: [Int: String] = [200:"OK", 201:"Created", 204:"No Content", 206:"Partial Content", 207:"Multi-Status", 304:"Not Modified", 400:"Bad Request", 403:"Forbidden", 404:"Not Found", 405:"Method Not Allowed", 409:"Conflict", 411:"Length Required", 412:"Precondition Failed", 413:"Content Too Large", 415:"Unsupported Media Type", 416:"Range Not Satisfiable", 417:"Expectation Failed", 421:"Misdirected Request", 423:"Locked", 431:"Request Header Fields Too Large", 500:"Internal Server Error", 501:"Not Implemented", 502:"Bad Gateway", 503:"Service Unavailable"]
            var header = "HTTP/1.1 \(status) \(reason[status] ?? "Error")\r\nContent-Length: \(length)\r\nConnection: close\r\nDate: \(owner.httpDateFormatter.string(from: Date()))\r\nCache-Control: no-store\r\n"
            for (key, value) in headers { header += "\(key): \(value)\r\n" }
            header += "\r\n"
            armTimeout()
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                guard let self = self, !self.closed else { return }
                if error != nil { self.close() } else {
                    #if BENCHMARK_TRACE
                    self.probe?.mark("response_header_sent")
                    #endif
                    completion()
                }
            })
        }
    }
}

/// A bounded XML boundary parser. External entities and DTDs are rejected.
private final class DAVXML: NSObject, XMLParserDelegate {
    struct Property { let namespace: String; let name: String }
    var root = ""
    var properties: [Property] = []
    var propertyNamesOnly = false
    var allProperties = false
    var exclusive = false
    var shared = false
    var write = false
    var owner = ""
    private var stack: [String] = []
    private var nodes = 0
    private var invalid = false

    static func parse(_ data: Data) throws -> DAVXML {
        guard let text = String(data: data, encoding: .utf8), !text.uppercased().contains("<!DOCTYPE"), !text.uppercased().contains("<!ENTITY") else { throw FinderShareError.unsupported }
        let delegate = DAVXML()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.invalid else { throw FinderShareError.unsupported }
        return delegate
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        nodes += 1
        guard stack.count < 32, nodes <= 10000 else { invalid = true; parser.abortParsing(); return }
        if stack.isEmpty {
            guard namespaceURI == "DAV:" else { invalid = true; parser.abortParsing(); return }
            root = elementName
        }
        if root == "propfind", stack == ["propfind", "prop"] { properties.append(Property(namespace: namespaceURI ?? "", name: elementName)) }
        if namespaceURI == "DAV:" {
            if stack == ["propfind"], elementName == "allprop" { allProperties = true }
            if stack == ["propfind"], elementName == "propname" { propertyNamesOnly = true }
            if stack == ["lockinfo", "lockscope"], elementName == "exclusive" { exclusive = true }
            if stack == ["lockinfo", "lockscope"], elementName == "shared" { shared = true }
            if stack == ["lockinfo", "locktype"], elementName == "write" { write = true }
        }
        stack.append(elementName)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if stack.count >= 2, stack[0] == "lockinfo", stack[1] == "owner" { owner += string }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) { if !stack.isEmpty { stack.removeLast() } }
}
