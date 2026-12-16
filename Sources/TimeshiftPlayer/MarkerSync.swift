import Foundation
import TimeshiftCore

/// Keeps a Player's copy of a recording's markers and the shared presets in step with the Recorder.
/// Changes are shown immediately and queued; if the Recorder can't be reached they're sent later.
final class MarkerSync {
    private struct PendingChange {
        let path: String
        let parameters: [String: String]
    }

    let sessionID: String
    private let client: RecorderClient
    private let author: String
    private let lock = NSLock()
    private var markers: [Marker] = []
    private var presets: [MarkerPreset] = MarkerPreset.defaults
    private var pending: [PendingChange] = []
    private var task: Task<Void, Never>?
    private let cacheURL: URL

    init(client: RecorderClient, sessionID: String, cacheFolder: URL) {
        self.client = client
        self.sessionID = sessionID
        self.author = Host.current().localizedName ?? "Player"
        self.cacheURL = cacheFolder.appendingPathComponent("markers.json")
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? Timeshift.jsonDecoder.decode([Marker].self, from: data) {
            markers = cached
        }
    }

    deinit { task?.cancel() }

    var snapshot: (markers: [Marker], presets: [MarkerPreset], unsent: Int) {
        lock.withLock { (markers.sorted { $0.frame < $1.frame }, presets, pending.count) }
    }

    func start() {
        guard task == nil else { return }
        task = Task.detached(priority: .utility) { [weak self] in
            var count = 0
            while !Task.isCancelled {
                guard let self else { return }
                await self.syncOnce(includePresets: count % 5 == 0)
                count += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    // MARK: Changes (main thread)

    func addMarker(label: String, color: String, frame: Int) {
        let marker = Marker(frame: frame, label: label, color: MarkerColor.normalized(color), author: author,
                            authorID: MachineIdentity.id)
        lock.withLock {
            markers.append(marker)
            pending.append(PendingChange(path: "api/markers/add", parameters: [
                "session": sessionID, "id": marker.id, "label": label, "color": marker.color,
                "frame": String(frame), "author": author, "authorID": MachineIdentity.id,
            ]))
        }
        kick()
    }

    func edit(_ marker: Marker, label: String, frame: Int) {
        guard marker.authorID == MachineIdentity.id else { return }
        lock.withLock {
            if let index = markers.firstIndex(where: { $0.id == marker.id }) {
                markers[index].label = label
                markers[index].frame = max(0, frame)
            }
            pending.append(PendingChange(path: "api/markers/update",
                                         parameters: ["session": sessionID, "id": marker.id, "label": label,
                                                      "frame": String(max(0, frame)), "authorID": MachineIdentity.id]))
        }
        kick()
    }

    func createPreset(label: String, color: String) {
        let preset = MarkerPreset(label: label, color: MarkerColor.normalized(color))
        lock.withLock {
            presets.append(preset)
            pending.append(PendingChange(path: "api/presets/add",
                                         parameters: ["id": preset.id, "label": label, "color": preset.color]))
        }
        kick()
    }

    func deletePreset(_ preset: MarkerPreset) {
        lock.withLock {
            presets.removeAll { $0.id == preset.id }
            pending.append(PendingChange(path: "api/presets/delete", parameters: ["id": preset.id]))
        }
        kick()
    }

    private func kick() {
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.syncOnce(includePresets: false)
        }
    }

    // MARK: Sync

    private var syncing = false

    private func syncOnce(includePresets: Bool) async {
        let alreadySyncing = lock.withLock { () -> Bool in
            if syncing { return true }
            syncing = true
            return false
        }
        if alreadySyncing { return }
        defer { lock.withLock { syncing = false } }

        // Send queued changes in order; stop at the first failure and keep the rest for later.
        while let next = lock.withLock({ pending.first }) {
            do {
                try await client.post(next.path, next.parameters)
                lock.withLock { if !pending.isEmpty { pending.removeFirst() } }
            } catch {
                return
            }
        }

        // Only replace the local copy once everything local has reached the Recorder.
        if let fresh = try? await client.markers(sessionID: sessionID) {
            lock.withLock { if pending.isEmpty { markers = fresh } }
            if let data = try? Timeshift.jsonEncoder.encode(fresh) { try? data.write(to: cacheURL, options: .atomic) }
        }
        if includePresets, let fresh = try? await client.presets() {
            lock.withLock { if pending.isEmpty { presets = fresh } }
        }
    }
}
