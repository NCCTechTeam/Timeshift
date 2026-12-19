import Foundation
import TimeshiftCore

/// Copies a recording's segments from the Recorder to this Mac as they are written,
/// so playback never depends on the network in real time.
final class SegmentMirror {
    let sessionID: String
    /// Where this copy's segment files go: the recording's cache folder, or its "1080" subfolder.
    let folder: URL
    /// The recording's cache folder (session, markers, captions and the download start live here).
    let rootFolder: URL
    /// nil for the full-size recording, "1080" for the smaller copy.
    let rendition: String?
    private let client: RecorderClient
    private let lock = NSLock()
    private var session: SessionInfo
    /// The Recorder's full segment list, from segment 0.
    private var remote: [SegmentInfo] = []
    /// Every segment file on disk, by index.
    private var downloaded: [Int: SegmentInfo] = [:]
    /// The playable run: contiguous downloaded segments starting at `startFrame`.
    private var run: [SegmentInfo] = []
    /// Where this Player starts downloading (and playing). Earlier video is skipped.
    private var startFrame: Int
    /// Where downloading stops (the first frame not wanted), e.g. after an end marker. nil follows the recording to its end.
    private var endFrame: Int?
    private var lastError: String?
    private var task: Task<Void, Never>?

    init(client: RecorderClient, session: SessionInfo, cacheRoot: URL, startFrame: Int, rendition: String? = nil) {
        self.client = client
        self.session = session
        self.sessionID = session.id
        let root = cacheRoot.appendingPathComponent(session.id, isDirectory: true)
        self.rootFolder = root
        self.rendition = rendition
        self.folder = rendition.map { root.appendingPathComponent($0, isDirectory: true) } ?? root
        self.startFrame = max(0, startFrame)
        self.endFrame = SegmentMirror.savedEnd(rootFolder: root)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Mark cache folders so they're recognized as downloaded copies.
        FileManager.default.createFile(atPath: cacheRoot.appendingPathComponent(FolderSource.cacheMarker).path, contents: Data())
        FileManager.default.createFile(atPath: rootFolder.appendingPathComponent(FolderSource.cacheMarker).path, contents: Data())
        loadLocalIndex()
        saveStart()
    }

    deinit { task?.cancel() }

    struct Snapshot {
        var session: SessionInfo
        var localStartFrame: Int = 0
        var localFrames: Int
        var remoteFrames: Int
        var localSegments: Int
        var remoteSegments: Int
        var error: String?
    }

    var snapshot: Snapshot {
        lock.withLock {
            let first = run.first?.startFrame ?? startFrame
            let wanted = remote.filter { isWanted($0) }.count
            // With an end point, the download is complete once it gets there.
            let remoteEnd = remote.last(where: { isWanted($0) })?.endFrame ?? remote.last?.endFrame ?? 0
            return Snapshot(session: session,
                            localStartFrame: max(first, startFrame),
                            localFrames: run.last?.endFrame ?? startFrame,
                            remoteFrames: max(endFrame == nil ? remote.last?.endFrame ?? 0 : remoteEnd, run.last?.endFrame ?? 0),
                            localSegments: run.count,
                            remoteSegments: max(wanted, run.count),
                            error: lastError)
        }
    }

    /// The downloaded segment containing `frame`, or the next one after it.
    func localSegment(atOrAfter frame: Int) -> SegmentInfo? {
        lock.withLock {
            var low = 0
            var high = run.count - 1
            var result: SegmentInfo?
            while low <= high {
                let mid = (low + high) / 2
                if run[mid].endFrame > frame {
                    result = run[mid]
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
            return result
        }
    }

    func url(for segment: SegmentInfo) -> URL { folder.appendingPathComponent(segment.fileName) }

    /// Moves the download start. Moving it earlier downloads the earlier part.
    func setStart(_ frame: Int) {
        lock.withLock {
            startFrame = max(0, frame)
            rebuildRun()
        }
        saveStart()
        saveLocalIndex()
    }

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

    /// True for segments between the download start and end (call with the lock held).
    private func isWanted(_ segment: SegmentInfo) -> Bool {
        segment.endFrame > startFrame && segment.startFrame < (endFrame ?? .max)
    }

    /// The download's end point, if one is set.
    var endPoint: Int? { lock.withLock { endFrame } }
    var startPoint: Int { lock.withLock { startFrame } }

    /// Stops downloading at `frame` (nil: follow the recording to its end). Saved for this recording.
    func setEnd(_ frame: Int?) {
        lock.withLock {
            endFrame = frame.map { max(0, $0) }
            rebuildRun()
        }
        SegmentMirror.saveEnd(lock.withLock { endFrame }, rootFolder: rootFolder)
    }

    /// Deletes downloaded segments outside the start and end points. Returns the bytes freed.
    @discardableResult
    func deleteOutsideRange() -> Int64 {
        let unwanted: [SegmentInfo] = lock.withLock {
            let list = downloaded.values.filter { !isWanted($0) }
            for segment in list { downloaded.removeValue(forKey: segment.index) }
            rebuildRun()
            return list
        }
        var freed: Int64 = 0
        for segment in unwanted where (try? FileManager.default.removeItem(at: url(for: segment))) != nil {
            freed += segment.byteCount
        }
        if !unwanted.isEmpty { saveLocalIndex() }
        return freed
    }

    /// The same for a downloaded recording that isn't open: uses its saved start and end points,
    /// in the full-size folder and the 1080 folder. Returns the bytes freed.
    static func deleteOutsideRange(rootFolder: URL) -> Int64 {
        let start = savedStart(rootFolder: rootFolder) ?? 0
        let end = savedEnd(rootFolder: rootFolder) ?? .max
        let fm = FileManager.default
        var freed: Int64 = 0
        for folder in [rootFolder, rootFolder.appendingPathComponent(Timeshift.hd1080Rendition, isDirectory: true)] {
            let indexURL = folder.appendingPathComponent("segments.json")
            guard let data = try? Data(contentsOf: indexURL),
                  let list = try? Timeshift.jsonDecoder.decode([SegmentInfo].self, from: data) else { continue }
            let keep = list.filter { $0.endFrame > start && $0.startFrame < end }
            guard keep.count < list.count else { continue }
            for segment in list where segment.hasSafeFileName && !(segment.endFrame > start && segment.startFrame < end) {
                if (try? fm.removeItem(at: folder.appendingPathComponent(segment.fileName))) != nil { freed += segment.byteCount }
            }
            if let data = try? Timeshift.jsonEncoder.encode(keep) { try? data.write(to: indexURL, options: .atomic) }
        }
        return freed
    }

    /// Recomputes the playable run (call with the lock held).
    private func rebuildRun() {
        let sorted = downloaded.values.sorted { $0.index < $1.index }
        guard let first = sorted.first(where: { $0.endFrame > startFrame }) else {
            run = []
            return
        }
        // If the segment holding the start frame isn't here yet, nothing is playable.
        if let wanted = remote.first(where: { $0.endFrame > startFrame }), wanted.index != first.index {
            run = []
            return
        }
        var list = [first]
        var nextIndex = first.index + 1
        while let next = downloaded[nextIndex], next.startFrame < (endFrame ?? .max) {
            list.append(next)
            nextIndex += 1
        }
        run = list
    }

    /// Deletes downloaded segments the Recorder trimmed away (call with the lock held, after a full list).
    private func dropTrimmedSegments() {
        let kept = Set(remote.map(\.index))
        for (index, segment) in downloaded where !kept.contains(index) {
            try? FileManager.default.removeItem(at: url(for: segment))
            downloaded.removeValue(forKey: index)
        }
    }

    /// The next segment to fetch: the first one at or after the start that isn't on disk yet.
    private func nextToDownload() -> SegmentInfo? {
        lock.withLock {
            remote.first { isWanted($0) && downloaded[$0.index] == nil }
        }
    }

    /// One refresh + up to a few downloads. Returns true if more segments are waiting.
    private func syncOnce() async -> Bool {
        do {
            let info = try await client.session(id: sessionID)
            // A recording trimmed on the Recorder (or since this copy was made): re-read its whole list.
            let trimmed = lock.withLock { () -> Bool in
                let changed = info.trimmedAt != nil && info.trimmedAt != session.trimmedAt
                if changed { remote = [] }
                return changed || (info.trimmedAt != nil && remote.isEmpty)
            }
            // Ask for segments after the last one known (by number: a trimmed list doesn't start at 0).
            let nextIndex = lock.withLock { (remote.last?.index ?? -1) + 1 }
            let newSegments = try await client.segments(sessionID: sessionID, from: nextIndex, rendition: rendition)
            lock.withLock {
                session = info
                if (remote.last?.index ?? -1) + 1 == nextIndex { remote.append(contentsOf: newSegments) }
                lastError = nil
                if trimmed { dropTrimmedSegments() }
                rebuildRun()
            }
            if trimmed { saveLocalIndex() }
        } catch {
            setError("Can't reach the recorder (\(error.localizedDescription)). Playing what's already downloaded.")
        }

        for _ in 0..<4 {
            guard let next = nextToDownload() else { return false }
            let destination = url(for: next)
            let existingSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
            if existingSize != next.byteCount || next.byteCount == 0 {
                do {
                    try await client.download(sessionID: sessionID, segment: next, rendition: rendition, to: destination)
                } catch {
                    setError("Download failed for segment \(next.index): \(error.localizedDescription)")
                    return false
                }
            }
            lock.withLock {
                downloaded[next.index] = next
                rebuildRun()
            }
            saveLocalIndex()
        }
        return nextToDownload() != nil
    }

    // MARK: Local index (lets a downloaded copy play even if the Recorder is offline)

    private var indexURL: URL { folder.appendingPathComponent("segments.json") }
    private var sessionURL: URL { rootFolder.appendingPathComponent("session.json") }
    private var startURL: URL { rootFolder.appendingPathComponent("start.json") }

    /// The download start saved for this recording on this Player, if any.
    static func savedStart(cacheRoot: URL, sessionID: String) -> Int? {
        savedStart(rootFolder: cacheRoot.appendingPathComponent(sessionID, isDirectory: true))
    }

    static func savedStart(rootFolder: URL) -> Int? {
        guard let data = try? Data(contentsOf: rootFolder.appendingPathComponent("start.json")),
              let value = try? JSONDecoder().decode([String: Int].self, from: data) else { return nil }
        return value["startFrame"]
    }

    /// The download end saved for this recording on this Player, if any.
    static func savedEnd(rootFolder: URL) -> Int? {
        guard let data = try? Data(contentsOf: rootFolder.appendingPathComponent("end.json")),
              let value = try? JSONDecoder().decode([String: Int].self, from: data) else { return nil }
        return value["endFrame"]
    }

    private static func saveEnd(_ frame: Int?, rootFolder: URL) {
        let url = rootFolder.appendingPathComponent("end.json")
        guard let frame else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(["endFrame": frame]) { try? data.write(to: url, options: .atomic) }
    }

    private func saveStart() {
        let frame = lock.withLock { startFrame }
        if let data = try? JSONEncoder().encode(["startFrame": frame]) { try? data.write(to: startURL, options: .atomic) }
    }

    private func loadLocalIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? Timeshift.jsonDecoder.decode([SegmentInfo].self, from: data) else { return }
        let fm = FileManager.default
        for segment in list where segment.hasSafeFileName {
            let size = (try? fm.attributesOfItem(atPath: url(for: segment).path)[.size] as? NSNumber)?.int64Value
            if size == segment.byteCount { downloaded[segment.index] = segment }
        }
        // Until the Recorder answers, trust the cached list for the playable run.
        remote = []
        let sorted = downloaded.values.sorted { $0.index < $1.index }
        if let first = sorted.first(where: { $0.endFrame > startFrame }) {
            var list = [first]
            var nextIndex = first.index + 1
            while let next = downloaded[nextIndex], next.startFrame < (endFrame ?? .max) { list.append(next); nextIndex += 1 }
            run = list
        }
    }

    private func saveLocalIndex() {
        let (list, info) = lock.withLock { (downloaded.values.sorted { $0.index < $1.index }, session) }
        if let data = try? Timeshift.jsonEncoder.encode(list) { try? data.write(to: indexURL, options: .atomic) }
        if let data = try? Timeshift.jsonEncoder.encode(info) { try? data.write(to: sessionURL, options: .atomic) }
    }
}
