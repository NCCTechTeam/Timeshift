import Foundation
import TimeshiftCore

/// Where the Player gets its segments: copied from a Recorder (SegmentMirror) or read in place
/// from a recording folder (FolderSource).
protocol SegmentSource: AnyObject {
    var folder: URL { get }
    var snapshot: SegmentMirror.Snapshot { get }
    func localSegment(atOrAfter frame: Int) -> SegmentInfo?
    func url(for segment: SegmentInfo) -> URL
    func start()
    func stop()
}

extension SegmentMirror: SegmentSource {}

/// Plays a recording straight from its folder (the Recorder's own folder, an external drive or a
/// network share). Re-reads the folder every second, so it can follow a recording still in progress.
final class FolderSource: SegmentSource {
    /// Where the segment files being played are: the recording's folder, or its "1080" subfolder.
    let folder: URL
    /// The recording's folder (session.json, markers, captions).
    let rootFolder: URL
    /// True when playing the 1080 copy.
    let isPlaying1080: Bool
    private let lock = NSLock()
    private var session: SessionInfo
    private var segments: [SegmentInfo] = []
    private var timer: DispatchSourceTimer?

    /// Plays the 1080 copy if `prefer1080` is set and it's there, or if it's the only copy in the folder
    /// (a Player that downloaded only 1080).
    init?(folder: URL, prefer1080: Bool = false) {
        guard let info = FolderSource.readSession(in: folder) else { return nil }
        let small = folder.appendingPathComponent(Timeshift.hd1080Rendition, isDirectory: true)
        let fm = FileManager.default
        let hasFull = fm.fileExists(atPath: folder.appendingPathComponent("segments.json").path)
        let hasSmall = fm.fileExists(atPath: small.appendingPathComponent("segments.json").path)
        let use1080 = hasSmall && (prefer1080 || !hasFull)
        isPlaying1080 = use1080
        self.rootFolder = folder
        self.folder = use1080 ? small : folder
        self.session = info
        reload()
    }

    deinit { timer?.cancel() }

    var snapshot: SegmentMirror.Snapshot {
        lock.withLock {
            let end = segments.last?.endFrame ?? 0
            return SegmentMirror.Snapshot(session: session, localStartFrame: segments.first?.startFrame ?? 0,
                                          localFrames: end,
                                          remoteFrames: max(end, session.isRecording ? session.recordedFrames : end),
                                          localSegments: segments.count, remoteSegments: segments.count, error: nil)
        }
    }

    func localSegment(atOrAfter frame: Int) -> SegmentInfo? {
        lock.withLock { segments.first { $0.endFrame > frame } }
    }

    func url(for segment: SegmentInfo) -> URL { folder.appendingPathComponent(segment.fileName) }

    func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "timeshift.folder"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.reload() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func reload() {
        if let info = FolderSource.readSession(in: rootFolder) { lock.withLock { session = info } }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("segments.json")),
              let list = try? Timeshift.jsonDecoder.decode([SegmentInfo].self, from: data) else { return }
        let known = lock.withLock { segments }
        // Only check files we haven't seen yet.
        var verified = list.count >= known.count && Array(list.prefix(known.count)) == known ? known : []
        let fm = FileManager.default
        for segment in list.dropFirst(verified.count) {
            guard fm.fileExists(atPath: folder.appendingPathComponent(segment.fileName).path) else { break }
            verified.append(segment)
        }
        lock.withLock { segments = verified }
    }

    static func readSession(in folder: URL) -> SessionInfo? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")) else { return nil }
        return try? Timeshift.jsonDecoder.decode(SessionInfo.self, from: data)
    }

    static let cacheMarker = ".timeshift-player-cache"

    /// True for the Player's own download cache (or a recording inside it), which may be incomplete.
    static func isPlayerCache(_ folder: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.appendingPathComponent(cacheMarker).path) { return true }
        if folder.lastPathComponent == "Timeshift Player Cache" { return true }
        return folder.deletingLastPathComponent().lastPathComponent == "Timeshift Player Cache"
    }

    /// Recordings in `root`: either `root` itself is a recording, or it contains recording folders.
    static func recordings(in root: URL) -> [(info: SessionInfo, folder: URL)] {
        if let info = readSession(in: root) { return [(info, root)] }
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in readSession(in: folder).map { ($0, folder) } }
            .sorted { $0.info.startedAt > $1.info.startedAt }
    }
}

/// A recording folder's markers, captions and presets. Edits are written straight back to the
/// folder (only allowed while that recording isn't in progress).
final class FolderAnnotations {
    private let folder: URL
    private var markerDate: Date?
    private var captionDate: Date?
    private var presetDate: Date?
    private(set) var markers: [Marker] = []
    private(set) var captions: [Caption] = []
    private(set) var presets: [MarkerPreset] = MarkerPreset.defaults

    init(folder: URL) { self.folder = folder }

    private var markersURL: URL { folder.appendingPathComponent("markers.json") }
    private var captionsURL: URL { folder.appendingPathComponent("captions.json") }
    /// Presets are shared by every recording in the Recorder's folder.
    private var presetsURL: URL { folder.deletingLastPathComponent().appendingPathComponent("marker-presets.json") }

    /// Re-reads anything that changed on disk. Returns true if anything changed.
    func reload() -> Bool {
        var changed = false
        if let (data, date) = read(markersURL, since: markerDate),
           let list = try? Timeshift.jsonDecoder.decode([Marker].self, from: data) {
            markers = list.sorted { $0.frame < $1.frame }
            markerDate = date
            changed = true
        }
        if let (data, date) = read(captionsURL, since: captionDate),
           let list = try? Timeshift.jsonDecoder.decode([Caption].self, from: data) {
            captions = list.sorted { $0.startFrame < $1.startFrame }
            captionDate = date
            changed = true
        }
        if let (data, date) = read(presetsURL, since: presetDate),
           let list = try? Timeshift.jsonDecoder.decode([MarkerPreset].self, from: data) {
            presets = list
            presetDate = date
            changed = true
        }
        return changed
    }

    // MARK: Edits

    func addMarker(_ marker: Marker) {
        _ = reload()
        markers.append(marker)
        markers.sort { $0.frame < $1.frame }
        markerDate = write(markers, to: markersURL)
    }

    func editMarker(id: String, label: String, frame: Int) {
        _ = reload()
        guard let index = markers.firstIndex(where: { $0.id == id }) else { return }
        markers[index].label = label
        markers[index].frame = max(0, frame)
        markers[index].updatedAt = Date()
        markers.sort { $0.frame < $1.frame }
        markerDate = write(markers, to: markersURL)
    }

    func upsertCaption(_ caption: Caption) {
        _ = reload()
        if let index = captions.firstIndex(where: { $0.id == caption.id }) {
            captions[index] = caption
        } else {
            captions.append(caption)
        }
        captions.sort { $0.startFrame < $1.startFrame }
        captionDate = write(captions, to: captionsURL)
    }

    func deleteCaption(id: String) {
        _ = reload()
        captions.removeAll { $0.id == id }
        captionDate = write(captions, to: captionsURL)
    }

    func replaceCaptions(_ list: [Caption]) {
        captions = list.sorted { $0.startFrame < $1.startFrame }
        captionDate = write(captions, to: captionsURL)
    }

    func addPreset(_ preset: MarkerPreset) {
        _ = reload()
        presets.append(preset)
        presetDate = write(presets, to: presetsURL)
    }

    func deletePreset(id: String) {
        _ = reload()
        presets.removeAll { $0.id == id }
        presetDate = write(presets, to: presetsURL)
    }

    // MARK: Files

    private func read(_ url: URL, since: Date?) -> (Data, Date)? {
        guard let date = modificationDate(url), date != since, let data = try? Data(contentsOf: url) else { return nil }
        return (data, date)
    }

    /// Writes atomically and returns the new modification date (so it isn't re-read as a change).
    private func write<T: Encodable>(_ value: T, to url: URL) -> Date? {
        guard let data = try? Timeshift.jsonEncoder.encode(value) else { return nil }
        try? data.write(to: url, options: .atomic)
        return modificationDate(url)
    }

    private func modificationDate(_ url: URL) -> Date? {
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
