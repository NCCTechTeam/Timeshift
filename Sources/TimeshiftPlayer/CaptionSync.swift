import Foundation
import TimeshiftCore

/// Keeps a Player's copy of a recording's captions in step with the Recorder.
/// Edits show immediately and are queued; if the Recorder can't be reached they're sent later.
final class CaptionSync {
    private enum Change {
        case replace([Caption])
        case upsert([Caption])
        case delete(String)
    }

    let sessionID: String
    private let client: RecorderClient
    private let lock = NSLock()
    private var captions: [Caption] = []
    private var revision = -1
    private var pending: [Change] = []
    private var syncing = false
    private var task: Task<Void, Never>?
    private let cacheURL: URL

    init(client: RecorderClient, sessionID: String, cacheFolder: URL) {
        self.client = client
        self.sessionID = sessionID
        self.cacheURL = cacheFolder.appendingPathComponent("captions.json")
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? Timeshift.jsonDecoder.decode([Caption].self, from: data) {
            captions = cached
        }
    }

    deinit { task?.cancel() }

    /// Sorted by start time.
    var snapshot: (captions: [Caption], unsent: Int) {
        lock.withLock { (captions, pending.count) }
    }

    func start() {
        guard task == nil else { return }
        task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.syncOnce()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    // MARK: Edits (main thread)

    func replaceAll(_ newCaptions: [Caption]) {
        lock.withLock {
            captions = newCaptions.sorted { $0.startFrame < $1.startFrame }
            pending.append(.replace(captions))
        }
        kick()
    }

    func upsert(_ caption: Caption) {
        var updated = caption
        updated.updatedAt = Date()
        lock.withLock {
            if let index = captions.firstIndex(where: { $0.id == updated.id }) {
                captions[index] = updated
            } else {
                captions.append(updated)
            }
            captions.sort { $0.startFrame < $1.startFrame }
            pending.append(.upsert([updated]))
        }
        kick()
    }

    func delete(_ caption: Caption) {
        lock.withLock {
            captions.removeAll { $0.id == caption.id }
            pending.append(.delete(caption.id))
        }
        kick()
    }

    private func kick() {
        Task.detached(priority: .userInitiated) { [weak self] in await self?.syncOnce() }
    }

    // MARK: Sync

    private func syncOnce() async {
        let busy = lock.withLock { () -> Bool in
            if syncing { return true }
            syncing = true
            return false
        }
        if busy { return }
        defer { lock.withLock { syncing = false } }

        while let next = lock.withLock({ pending.first }) {
            do {
                switch next {
                case .replace(let list):
                    try await client.post("api/captions/replace", ["session": sessionID],
                                          body: try Timeshift.jsonEncoder.encode(list))
                case .upsert(let list):
                    try await client.post("api/captions/upsert", ["session": sessionID],
                                          body: try Timeshift.jsonEncoder.encode(list))
                case .delete(let id):
                    try await client.post("api/captions/delete", ["session": sessionID, "id": id])
                }
                lock.withLock { if !pending.isEmpty { pending.removeFirst() } }
            } catch {
                return
            }
        }

        let known = lock.withLock { revision }
        guard let list = try? await client.captions(sessionID: sessionID, known: known) else { return }
        guard let fresh = list.captions else { return }   // unchanged
        lock.withLock {
            if pending.isEmpty {
                captions = fresh.sorted { $0.startFrame < $1.startFrame }
                revision = list.revision
            }
        }
        if let data = try? Timeshift.jsonEncoder.encode(fresh) { try? data.write(to: cacheURL, options: .atomic) }
    }
}
