import Foundation
import Network
import TimeshiftCore

/// Shares the audio the Player is playing out with Live Captions on the same Mac, so it can caption
/// the replay. Listens on 127.0.0.1 only (other computers can't connect).
///
/// Stream format, for any app that wants it: on connect the Player sends a 16-byte header,
/// "TSAU", then three little-endian UInt32s: version (1), sample rate (48000) and channel count (8).
/// After that it sends interleaved little-endian Int32 samples (24-bit audio in the top bits) for as
/// long as it plays. Nothing is sent while paused.
final class CaptionAudioServer {
    static let port: UInt16 = 8762

    private let queue = DispatchQueue(label: "timeshift.caption-audio")
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    var onStatusChange: ((String) -> Void)?

    private final class Client {
        let connection: NWConnection
        /// Sends not yet finished. A client that stops reading is skipped instead of piling up audio.
        var pending = 0
        init(_ connection: NWConnection) { self.connection = connection }
    }

    var isRunning: Bool { queue.sync { listener != nil } }

    func start() throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                     port: NWEndpoint.Port(rawValue: Self.port)!)
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onStatusChange?("Sharing audio on port \(Self.port).")
            case .failed(let error):
                self?.onStatusChange?("Couldn't share audio on port \(Self.port): \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        queue.sync { self.listener = listener }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for client in self.clients.values { client.connection.cancel() }
            self.clients.removeAll()
        }
    }

    /// Number of apps (e.g. Live Captions) listening right now.
    var listenerCount: Int { queue.sync { clients.count } }

    /// One frame's audio: interleaved Int32, Timeshift.deckLinkAudioChannels wide. Any thread.
    func push(_ samples: [Int32]) {
        guard !samples.isEmpty else { return }
        queue.async {
            guard !self.clients.isEmpty else { return }
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }   // Apple Silicon is little-endian
            for client in self.clients.values where client.pending < 30 {
                client.pending += 1
                client.connection.send(content: data, completion: .contentProcessed { [weak self, weak client] _ in
                    self?.queue.async { client?.pending -= 1 }
                })
            }
        }
    }

    // MARK: Private (queue)

    private func accept(_ connection: NWConnection) {
        let client = Client(connection)
        let id = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.queue.async { self?.sendHeader(client) }
            case .failed, .cancelled:
                self?.queue.async { self?.clients.removeValue(forKey: id) }
            default:
                break
            }
        }
        clients[id] = client
        connection.start(queue: queue)
        // Watch for the other end closing (it never sends anything).
        receiveUntilClosed(connection, id: id)
    }

    private func sendHeader(_ client: Client) {
        var header = Data("TSAU".utf8)
        for value in [UInt32(1), UInt32(Timeshift.audioSampleRate), UInt32(Timeshift.deckLinkAudioChannels)] {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        client.connection.send(content: header, completion: .contentProcessed { _ in })
    }

    private func receiveUntilClosed(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                connection.cancel()
                self?.queue.async { self?.clients.removeValue(forKey: id) }
            } else {
                self?.receiveUntilClosed(connection, id: id)
            }
        }
    }
}
