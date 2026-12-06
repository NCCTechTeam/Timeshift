import Foundation
import Network

public struct HTTPRequest {
    public let method: String
    public let path: String
    public let pathComponents: [String]
    public let query: [String: String]
    public let body: Data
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

/// A very small HTTP/1.1 server (GET only, one request per connection) with Bonjour advertising.
public final class HTTPServer {
    public typealias Handler = (HTTPRequest) -> HTTPResponse

    private let port: UInt16
    private let serviceName: String
    private let handler: Handler
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "timeshift.http.listener")
    private let connectionCount = ManagedCounter()

    public var onStatusChange: ((String) -> Void)?
    public var activeConnections: Int { connectionCount.value }

    public init(port: UInt16 = Timeshift.defaultPort, serviceName: String, handler: @escaping Handler) {
        self.port = port
        self.serviceName = serviceName
        self.handler = handler
    }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw URLError(.badURL) }
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.service = NWListener.Service(name: serviceName, type: Timeshift.serviceType)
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
        connectionCount.increment()
        let connectionQueue = DispatchQueue(label: "timeshift.http.connection")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connectionCount.decrement()
            default: break
            }
        }
        connection.start(queue: connectionQueue)
        receive(on: connection, buffer: Data())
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
                let received = buffer.count - (bodyStart - buffer.startIndex)
                if received >= expected || isComplete || error != nil {
                    let body = Data(buffer[bodyStart..<min(buffer.endIndex, bodyStart + expected)])
                    self.respond(on: connection, head: head, body: body)
                } else if expected > 16 * 1024 * 1024 {
                    connection.cancel()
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

    private static func contentLength(in head: String) -> Int {
        for line in head.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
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
        let request = HTTPRequest(method: method,
                                  path: path,
                                  pathComponents: path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) },
                                  query: query,
                                  body: body)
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
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

final class ManagedCounter {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
    func decrement() { lock.lock(); count = max(0, count - 1); lock.unlock() }
}
