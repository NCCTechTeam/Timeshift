import Foundation
import Network

public struct HTTPRequest {
    public let method: String
    public let path: String
    public let pathComponents: [String]
    public let query: [String: String]
    public let body: Data
    /// The X-Timeshift-Client header, which the Player always sends. A web page can't add it
    /// without the browser asking first (which this server refuses), so it marks app requests.
    public let clientName: String?
}

public enum HTTPResponse {
    case json(Data)
    case file(URL, contentType: String)
    case error(Int, String)

    public static func encode<T: Encodable>(_ value: T) -> HTTPResponse {
        do { return .json(try Timeshift.jsonEncoder.encode(value)) }
        catch { return .error(500, "Encoding failed") }
    }
}

/// A very small HTTP/1.1 server (GET and POST, one request per connection) with Bonjour advertising.
public final class HTTPServer {
    public typealias Handler = (HTTPRequest) -> HTTPResponse

    private let port: UInt16
    private let serviceName: String
    private let serviceType: String?
    private let handler: Handler
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "timeshift.http.listener")
    private let tracker = ConnectionTracker()

    public var onStatusChange: ((String) -> Void)?
    /// Connections open right now.
    public var activeConnections: Int { tracker.openCount }
    /// Computers that made requests recently, busiest first.
    public func recentClients(within seconds: TimeInterval = 10) -> [NetworkClient] { tracker.recentClients(within: seconds) }

    /// Pass a nil `serviceType` to listen without advertising on the network (Bonjour).
    public init(port: UInt16 = Timeshift.defaultPort, serviceName: String,
                serviceType: String? = Timeshift.serviceType, handler: @escaping Handler) {
        self.port = port
        self.serviceName = serviceName
        self.serviceType = serviceType
        self.handler = handler
    }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw URLError(.badURL) }
        let listener = try NWListener(using: parameters, on: nwPort)
        if let serviceType {
            listener.service = NWListener.Service(name: serviceName, type: serviceType)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.onStatusChange?("Sharing on port \(self.port)")
            case .failed(let error): self.onStatusChange?("Network sharing failed: \(error.localizedDescription)")
            case .cancelled: self.onStatusChange?("Network sharing stopped")
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        tracker.opened(id, host: Self.host(of: connection.endpoint))
        let connectionQueue = DispatchQueue(label: "timeshift.http.connection")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed:
                connection.cancel()          // make sure the socket is released
                self?.tracker.closed(id)
            case .cancelled:
                self?.tracker.closed(id)
            default: break
            }
        }
        connection.start(queue: connectionQueue)
        receive(on: connection, buffer: Data())
        // Never let a connection linger: close it if it's still open after 2 minutes
        // (a segment download on a local network takes a second or two).
        connectionQueue.asyncAfter(deadline: .now() + 120) { [weak self] in
            if self?.tracker.isOpen(id) ?? false { connection.cancel() }
        }
    }

    private static func host(of endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, _) = endpoint {
            var text = "\(host)"
            if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
            if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }
            if text == "::1" || text == "127.0.0.1" { return "this Mac" }
            return text
        }
        return "\(endpoint)"
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                let bodyStart = range.upperBound
                let expected = Self.contentLength(in: head)
                guard expected >= 0, expected <= 16 * 1024 * 1024 else {
                    connection.cancel()   // a negative or huge length would otherwise crash or exhaust memory
                    return
                }
                let received = buffer.count - (bodyStart - buffer.startIndex)
                if received >= expected || isComplete || error != nil {
                    let body = Data(buffer[bodyStart..<min(buffer.endIndex, bodyStart + expected)])
                    self.respond(on: connection, head: head, body: body)
                } else {
                    self.receive(on: connection, buffer: buffer)
                }
            } else if isComplete || error != nil || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private static func header(_ name: String, in head: String) -> String? {
        for line in head.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == name {
                return parts[1].trimmingCharacters(in: .whitespaces).removingPercentEncoding
            }
        }
        return nil
    }

    private static func contentLength(in head: String) -> Int {
        for line in head.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? -1
            }
        }
        return 0
    }

    private func respond(on connection: NWConnection, head: String, body: Data) {
        let requestLine = head.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            send(.error(400, "Bad request"), on: connection)
            return
        }
        let method = String(parts[0])
        let target = String(parts[1])
        guard let components = URLComponents(string: "http://localhost" + target) else {
            send(.error(400, "Bad request"), on: connection)
            return
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let path = components.path
        let clientName = Self.header("x-timeshift-client", in: head)
        let request = HTTPRequest(method: method,
                                  path: path,
                                  pathComponents: path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) },
                                  query: query,
                                  body: body,
                                  clientName: clientName)
        tracker.request(ObjectIdentifier(connection), clientName: clientName, path: path)
        let response = (method == "GET" || method == "POST") ? handler(request) : .error(405, "Method not allowed")
        send(response, on: connection)
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        var status = 200
        var reason = "OK"
        var contentType = "application/json"
        var body = Data()
        switch response {
        case .json(let data):
            body = data
        case .file(let url, let type):
            contentType = type
            if let data = try? Data(contentsOf: url, options: .alwaysMapped) {
                body = data
            } else {
                status = 404
                reason = "Not Found"
                contentType = "text/plain"
                body = Data("File not found".utf8)
            }
        case .error(let code, let message):
            status = code
            reason = message
            contentType = "text/plain"
            body = Data(message.utf8)
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        // Send headers and body as one message; split sends can leave the body stuck.
        var payload = Data(header.utf8)
        payload.append(body)
        tracker.sent(ObjectIdentifier(connection), bytes: payload.count)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// A computer talking to the Recorder.
public struct NetworkClient: Identifiable {
    public var id: String { host }
    public let host: String
    public let name: String?
    public let openConnections: Int
    public let requestsPerMinute: Int
    public let megabitsPerSecond: Double
    public let lastRequest: String

    public var displayName: String { name.map { "\($0) (\(host))" } ?? host }
}

/// Counts open connections and who they belong to.
final class ConnectionTracker {
    private struct Open { let host: String }
    private struct Activity {
        var name: String?
        var requests: [Date] = []
        var bytes: [(Date, Int)] = []
        var lastPath = ""
    }

    private let lock = NSLock()
    private var open: [ObjectIdentifier: Open] = [:]
    private var activity: [String: Activity] = [:]

    var openCount: Int { lock.withLock { open.count } }

    func isOpen(_ id: ObjectIdentifier) -> Bool { lock.withLock { open[id] != nil } }

    func opened(_ id: ObjectIdentifier, host: String) {
        lock.withLock { open[id] = Open(host: host) }
    }

    func closed(_ id: ObjectIdentifier) {
        lock.withLock { _ = open.removeValue(forKey: id) }
    }

    func request(_ id: ObjectIdentifier, clientName: String?, path: String) {
        lock.withLock {
            guard let host = open[id]?.host else { return }
            var entry = activity[host] ?? Activity()
            if let clientName, !clientName.isEmpty { entry.name = clientName }
            entry.requests.append(Date())
            entry.lastPath = path
            activity[host] = entry
        }
    }

    func sent(_ id: ObjectIdentifier, bytes: Int) {
        lock.withLock {
            guard let host = open[id]?.host else { return }
            activity[host, default: Activity()].bytes.append((Date(), bytes))
        }
    }

    func recentClients(within seconds: TimeInterval) -> [NetworkClient] {
        lock.withLock {
            let now = Date()
            var result: [NetworkClient] = []
            for (host, var entry) in activity {
                entry.requests.removeAll { now.timeIntervalSince($0) > 60 }
                entry.bytes.removeAll { now.timeIntervalSince($0.0) > 10 }
                activity[host] = entry
                let openHere = open.values.filter { $0.host == host }.count
                guard let last = entry.requests.last, now.timeIntervalSince(last) <= seconds || openHere > 0 else { continue }
                let bytes = entry.bytes.reduce(0) { $0 + $1.1 }
                result.append(NetworkClient(host: host, name: entry.name, openConnections: openHere,
                                            requestsPerMinute: entry.requests.count,
                                            megabitsPerSecond: Double(bytes) * 8 / 10 / 1_000_000,
                                            lastRequest: entry.lastPath))
            }
            return result.sorted { $0.megabitsPerSecond > $1.megabitsPerSecond }
        }
    }
}
