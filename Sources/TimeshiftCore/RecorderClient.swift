import Foundation
import Network

/// HTTP client the Player uses to talk to a Recorder.
public final class RecorderClient {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Lets the Recorder show which computer is connected.
        let name = (Host.current().localizedName ?? "Timeshift Player")
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: " -_.'"))) ?? "Timeshift Player"
        configuration.httpAdditionalHeaders = ["X-Timeshift-Client": name]
        self.session = URLSession(configuration: configuration)
    }

    /// Accepts "host", "host:port" or a full http:// URL.
    public static func url(fromAddress address: String) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return URL(string: trimmed) }
        if trimmed.contains(":") { return URL(string: "http://\(trimmed)") }
        return URL(string: "http://\(trimmed):\(Timeshift.defaultPort)")
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        let (data, response) = try await session.data(from: components.url!)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return try Timeshift.jsonDecoder.decode(T.self, from: data)
    }

    // Recording IDs and segment names become folder and file names on this Mac, so anything that
    // could point outside the cache folder is refused.

    public func sessions() async throws -> [SessionInfo] {
        let list: [SessionInfo] = try await get("api/sessions")
        return list.filter(\.hasSafeID)
    }

    public func session(id: String) async throws -> SessionInfo {
        guard Timeshift.isSafeFolderName(id) else { throw URLError(.badURL) }
        let info: SessionInfo = try await get("api/sessions/\(id)")
        guard info.id == id else { throw URLError(.cannotParseResponse) }
        return info
    }

    /// `rendition` nil is the full-size recording; "1080" is the smaller copy.
    public func segments(sessionID: String, from index: Int, rendition: String? = nil) async throws -> [SegmentInfo] {
        guard Timeshift.isSafeFolderName(sessionID) else { throw URLError(.badURL) }
        var query = [URLQueryItem(name: "from", value: String(index))]
        if let rendition { query.append(URLQueryItem(name: "rendition", value: rendition)) }
        let list: [SegmentInfo] = try await get("api/sessions/\(sessionID)/segments", query: query)
        guard list.allSatisfy(\.hasSafeFileName) else { throw URLError(.cannotParseResponse) }
        return list
    }

    public func markers(sessionID: String) async throws -> [Marker] {
        try await get("api/sessions/\(sessionID)/markers")
    }

    /// Captions, or nil captions if the Recorder's revision still equals `known`.
    public func captions(sessionID: String, known: Int) async throws -> CaptionList {
        try await get("api/sessions/\(sessionID)/captions", query: [URLQueryItem(name: "known", value: String(known))])
    }

    public func presets() async throws -> [MarkerPreset] {
        try await get("api/presets")
    }

    /// Sends a change (e.g. "api/markers/add") with its parameters in the query string.
    public func post(_ path: String, _ parameters: [String: String], body: Data? = nil) async throws {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (_, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
    }

    /// Downloads a segment to `destination` (replacing any existing file).
    public func download(sessionID: String, segment: SegmentInfo, rendition: String? = nil, to destination: URL) async throws {
        var components = URLComponents(url: baseURL.appendingPathComponent("api/sessions/\(sessionID)/segments/\(segment.index)"),
                                       resolvingAgainstBaseURL: false)!
        if let rendition { components.queryItems = [URLQueryItem(name: "rendition", value: rendition)] }
        let url = components.url!
        let (temporary, response) = try await session.download(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            try? FileManager.default.removeItem(at: temporary)
            throw URLError(.badServerResponse)
        }
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: temporary, to: destination)
    }
}

/// A Recorder found on the local network via Bonjour.
public struct DiscoveredRecorder: Identifiable, Hashable {
    public let name: String
    public let endpoint: NWEndpoint
    public var id: String { name }
}

/// Browses for Recorders and resolves them to http:// URLs.
public final class RecorderBrowser {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "timeshift.browser")
    public var onChange: (([DiscoveredRecorder]) -> Void)?

    public init() {}

    public func start() {
        let browser = NWBrowser(for: .bonjour(type: Timeshift.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found: [DiscoveredRecorder] = results.compactMap { result in
                if case let .service(name, _, _, _) = result.endpoint {
                    return DiscoveredRecorder(name: name, endpoint: result.endpoint)
                }
                return nil
            }.sorted { $0.name < $1.name }
            DispatchQueue.main.async { self?.onChange?(found) }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    /// Resolves a Bonjour endpoint to an IPv4 http:// URL.
    public static func resolve(_ recorder: DiscoveredRecorder, completion: @escaping (URL?) -> Void) {
        let parameters = NWParameters.tcp
        if let ipOptions = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let connection = NWConnection(to: recorder.endpoint, using: parameters)
        var finished = false
        let finish: (URL?) -> Void = { url in
            guard !finished else { return }
            finished = true
            connection.cancel()
            DispatchQueue.main.async { completion(url) }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if case let .hostPort(host, port) = connection.currentPath?.remoteEndpoint {
                    var hostString = "\(host)"
                    if let percent = hostString.firstIndex(of: "%") { hostString = String(hostString[..<percent]) }
                    finish(URL(string: "http://\(hostString):\(port.rawValue)"))
                } else {
                    finish(nil)
                }
            case .failed, .cancelled:
                finish(nil)
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "timeshift.resolve"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(nil) }
    }
}
