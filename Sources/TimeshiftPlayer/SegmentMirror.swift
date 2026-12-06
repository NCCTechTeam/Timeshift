import Foundation
import TimeshiftCore

/// Copies a recording's segments from the Recorder to this Mac as they are written,
/// so playback never depends on the network in real time.
final class SegmentMirror {
    let sessionID: String
    let folder: URL
    private let client: RecorderClient
    private let lock = NSLock()
    private var session: SessionInfo
    private var remote: [SegmentInfo] = []
    private var local: [SegmentInfo] = []
    private var lastError: String?
    private var task: Task<Void, Never>?

    init(client: RecorderClient, session: SessionInfo, cacheRoot: URL) {
        self.client = client
        self.session = session
        self.sessionID = session.id
        self.folder = cacheRoot.appendingPathComponent(session.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Mark cache folders so "Open Folder…" never mistakes a partial download for a recording.
        FileManager.default.createFile(atPath: cacheRoot.appendingPathComponent(FolderSource.cacheMarker).path, contents: Data())
        FileManager.default.createFile(atPath: folder.appendingPathComponent(FolderSource.cacheMarker).path, contents: Data())
        loadLocalIndex()
    }

    deinit { task?.cancel() }

    struct Snapshot {
        var session: SessionInfo
        var localFrames: Int
        var remoteFrames: Int
        var localSegments: Int
        var remoteSegments: Int
        var error: String?
    }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(session: session,
                     localFrames: local.last?.endFrame ?? 0,
                     remoteFrames: max(remote.last?.endFrame ?? 0, local.last?.endFrame ?? 0),
                     localSegments: local.count,
                     remoteSegments: max(remote.count, local.count),
                     error: lastError)
        }
    }

    /// The downloaded segment containing `frame`, or the next one after it if `frame` falls in a gap.
    func localSegment(atOrAfter frame: Int) -> SegmentInfo? {
        lock.withLock {
            var low = 0
            var high = local.count - 1
            var result: SegmentInfo?
            while low <= high {
                let mid = (low + high) / 2
                if local[mid].endFrame > frame {
                    result = local[mid]
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
            return result
        }
    }

    func url(for segment: SegmentInfo) -> URL { folder.appendingPathComponent(segment.fileName) }

    func start() {
        guard task == nil else { return }
        task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let stillBehind = await self.syncOnce()
                if !stillBehind {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func setError(_ message: String?) {
        lock.withLock { lastError = message }
    }

    /// One refresh + up to a few downloads. Returns true if more segments are waiting.
    private func syncOnce() async -> Bool {
        do {
            let info = try await client.session(id: sessionID)
            let knownRemote = lock.withLock { remote.count }
            let newSegments = try await client.segments(sessionID: sessionID, from: knownRemote)
            lock.withLock {
                session = info
                if remote.count == knownRemote { remote.append(contentsOf: newSegments) }
                lastError = nil
            }
        } catch {
            setError("Can't reach the recorder (\(error.localizedDescription)). Playing what's already downloaded.")
        }

        for _ in 0..<4 {
            let next: SegmentInfo? = lock.withLock { local.count < remote.count ? remote[local.count] : nil }
            guard let next else { return false }
            let destination = url(for: next)
            let existingSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
            if existingSize != next.byteCount || next.byteCount == 0 {
                do {
                    try await client.download(sessionID: sessionID, segment: next, to: destination)
                } catch {
                    setError("Download failed for segment \(next.index): \(error.localizedDescription)")
                    return false
                }
            }
            lock.withLock { local.append(next) }
            saveLocalIndex()
        }
        return lock.withLock { local.count < remote.count }
    }

    // MARK: Local index (lets a cached recording play even if the Recorder is offline)

    private var indexURL: URL { folder.appendingPathComponent("segments.json") }
    private var sessionURL: URL { folder.appendingPathComponent("session.json") }

    private func loadLocalIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? Timeshift.jsonDecoder.decode([SegmentInfo].self, from: data) else { return }
        let fm = FileManager.default
        var verified: [SegmentInfo] = []
        for segment in list {
            let size = (try? fm.attributesOfItem(atPath: url(for: segment).path)[.size] as? NSNumber)?.int64Value
            guard size == segment.byteCount, segment.index == verified.count else { break }
            verified.append(segment)
        }
        local = verified
        remote = verified
    }

    private func saveLocalIndex() {
        let (list, info) = lock.withLock { (local, session) }
        if let data = try? Timeshift.jsonEncoder.encode(list) { try? data.write(to: indexURL, options: .atomic) }
        if let data = try? Timeshift.jsonEncoder.encode(info) { try? data.write(to: sessionURL, options: .atomic) }
    }
}
