import Foundation
import TimeshiftCore

/// Keeps track of recordings on disk and serves them over HTTP. Thread-safe.
final class SessionStore {
    let root: URL
    private let lock = NSLock()
    private var sessions: [String: SessionInfo] = [:]
    private var published: [String: [SegmentInfo]] = [:]
    private var finishedOutOfOrder: [String: [Int: SegmentInfo]] = [:]
    private var markerStore: [String: [Marker]] = [:]
    private var presets: [MarkerPreset] = []

    init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadFromDisk()
        loadPresets()
    }

    func folder(for id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    // MARK: Queries

    func allSessions() -> [SessionInfo] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.sorted { $0.startedAt > $1.startedAt }
    }

    func session(_ id: String) -> SessionInfo? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]
    }

    func segments(_ id: String, from index: Int = 0) -> [SegmentInfo] {
        lock.lock(); defer { lock.unlock() }
        let list = published[id] ?? []
        guard index < list.count else { return [] }
        return Array(list[max(0, index)...])
    }

    func segmentURL(_ id: String, index: Int) -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let list = published[id], index >= 0, index < list.count else { return nil }
        return folder(for: id).appendingPathComponent(list[index].fileName)
    }

    // MARK: Mutations

    func create(_ info: SessionInfo) throws {
        try FileManager.default.createDirectory(at: folder(for: info.id), withIntermediateDirectories: true)
        lock.lock()
        sessions[info.id] = info
        published[info.id] = []
        finishedOutOfOrder[info.id] = [:]
        lock.unlock()
        persist(info.id)
    }

    func update(_ id: String, _ change: (inout SessionInfo) -> Void) {
        lock.lock()
        guard var info = sessions[id] else { lock.unlock(); return }
        change(&info)
        sessions[id] = info
        lock.unlock()
        persistSessionOnly(id)
    }

    /// Adds a finished segment. Segments become visible to players only in order.
    func addSegment(_ id: String, _ segment: SegmentInfo) {
        lock.lock()
        var pending = finishedOutOfOrder[id] ?? [:]
        pending[segment.index] = segment
        var list = published[id] ?? []
        while let next = pending.removeValue(forKey: list.count) {
            list.append(next)
        }
        published[id] = list
        finishedOutOfOrder[id] = pending
        if var info = sessions[id] {
            info.segmentCount = list.count
            info.publishedFrames = list.last.map { $0.endFrame } ?? 0
            sessions[id] = info
        }
        lock.unlock()
        persist(id)
    }

    // MARK: Persistence

    private func persist(_ id: String) {
        persistSessionOnly(id)
        lock.lock()
        let list = published[id] ?? []
        lock.unlock()
        if let data = try? Timeshift.jsonEncoder.encode(list) {
            try? data.write(to: folder(for: id).appendingPathComponent("segments.json"), options: .atomic)
        }
    }

    private func persistSessionOnly(_ id: String) {
        lock.lock()
        let info = sessions[id]
        lock.unlock()
        guard let info, let data = try? Timeshift.jsonEncoder.encode(info) else { return }
        try? data.write(to: folder(for: id).appendingPathComponent("session.json"), options: .atomic)
    }

    private func loadFromDisk() {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for folder in folders {
            let sessionURL = folder.appendingPathComponent("session.json")
            guard let data = try? Data(contentsOf: sessionURL),
                  var info = try? Timeshift.jsonDecoder.decode(SessionInfo.self, from: data) else { continue }
            var list: [SegmentInfo] = []
            if let segmentData = try? Data(contentsOf: folder.appendingPathComponent("segments.json")),
               let decoded = try? Timeshift.jsonDecoder.decode([SegmentInfo].self, from: segmentData) {
                // Keep only segments whose files actually exist.
                list = decoded.filter { fm.fileExists(atPath: folder.appendingPathComponent($0.fileName).path) }
            }
            if info.isRecording {
                // The app quit or crashed mid-recording: close the session at its last good segment.
                info.isRecording = false
                info.endedAt = info.endedAt ?? Date()
            }
            info.segmentCount = list.count
            info.publishedFrames = list.last.map { $0.endFrame } ?? 0
            info.recordedFrames = max(info.recordedFrames, info.publishedFrames)
            sessions[info.id] = info
            published[info.id] = list
            if let markerData = try? Data(contentsOf: folder.appendingPathComponent("markers.json")),
               let decoded = try? Timeshift.jsonDecoder.decode([Marker].self, from: markerData) {
                markerStore[info.id] = decoded
            }
            finishedOutOfOrder[info.id] = [:]
            persist(info.id)
        }
    }

    // MARK: Markers

    /// The recording in progress, or the newest one.
    func defaultSessionID() -> String? {
        let all = allSessions()
        return (all.first { $0.isRecording } ?? all.first)?.id
    }

    func markers(_ id: String) -> [Marker] {
        lock.lock(); defer { lock.unlock() }
        return (markerStore[id] ?? []).sorted { $0.frame < $1.frame }
    }

    /// Adds a marker. With no frame, it goes at the live point of a recording in progress.
    @discardableResult
    func addMarker(sessionID: String?, id: String? = nil, label: String, color: String?, frame: Int?,
                   offsetSeconds: Double = 0, author: String) -> Marker? {
        guard let sessionID = sessionID ?? defaultSessionID(), let info = session(sessionID) else { return nil }
        let base = frame ?? (info.isRecording ? info.recordedFrames : info.publishedFrames)
        let target = max(0, base + Int((offsetSeconds * info.fps).rounded()))
        let marker = Marker(id: id ?? UUID().uuidString, frame: target, label: label,
                            color: MarkerColor.normalized(color), author: author)
        lock.lock()
        var list = markerStore[sessionID] ?? []
        list.removeAll { $0.id == marker.id }
        list.append(marker)
        markerStore[sessionID] = list
        lock.unlock()
        persistMarkers(sessionID)
        return marker
    }

    @discardableResult
    func updateMarker(sessionID: String, id: String, label: String?, color: String?, frame: Int?) -> Marker? {
        lock.lock()
        guard var list = markerStore[sessionID], let index = list.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        if let label, !label.isEmpty { list[index].label = label }
        if let color { list[index].color = MarkerColor.normalized(color) }
        if let frame { list[index].frame = max(0, frame) }
        list[index].updatedAt = Date()
        let updated = list[index]
        markerStore[sessionID] = list
        lock.unlock()
        persistMarkers(sessionID)
        return updated
    }

    @discardableResult
    func deleteMarker(sessionID: String, id: String) -> Bool {
        lock.lock()
        let before = markerStore[sessionID]?.count ?? 0
        markerStore[sessionID]?.removeAll { $0.id == id }
        let changed = (markerStore[sessionID]?.count ?? 0) != before
        lock.unlock()
        if changed { persistMarkers(sessionID) }
        return changed
    }

    private func persistMarkers(_ id: String) {
        let list = markers(id)
        if let data = try? Timeshift.jsonEncoder.encode(list) {
            try? data.write(to: folder(for: id).appendingPathComponent("markers.json"), options: .atomic)
        }
    }

    // MARK: Presets (shared by every app)

    func allPresets() -> [MarkerPreset] {
        lock.lock(); defer { lock.unlock() }
        return presets
    }

    func preset(matching key: String) -> MarkerPreset? {
        let all = allPresets()
        if let byID = all.first(where: { $0.id == key }) { return byID }
        if let number = Int(key), number >= 1, number <= all.count { return all[number - 1] }
        return all.first { $0.label.caseInsensitiveCompare(key) == .orderedSame }
    }

    @discardableResult
    func addPreset(id: String? = nil, label: String, color: String?) -> MarkerPreset {
        let preset = MarkerPreset(id: id ?? UUID().uuidString, label: label, color: MarkerColor.normalized(color))
        lock.lock()
        presets.removeAll { $0.id == preset.id }
        presets.append(preset)
        lock.unlock()
        persistPresets()
        return preset
    }

    func deletePreset(id: String) {
        lock.lock()
        presets.removeAll { $0.id == id }
        lock.unlock()
        persistPresets()
    }

    private var presetsURL: URL { root.appendingPathComponent("marker-presets.json") }

    private func loadPresets() {
        if let data = try? Data(contentsOf: presetsURL),
           let decoded = try? Timeshift.jsonDecoder.decode([MarkerPreset].self, from: data) {
            presets = decoded
        } else {
            presets = MarkerPreset.defaults
            persistPresets()
        }
    }

    private func persistPresets() {
        if let data = try? Timeshift.jsonEncoder.encode(allPresets()) {
            try? data.write(to: presetsURL, options: .atomic)
        }
    }

    // MARK: HTTP routes

    /// GET  /api/sessions
    /// GET  /api/sessions/<id>
    /// GET  /api/sessions/<id>/segments?from=N
    /// GET  /api/sessions/<id>/segments/<n>
    /// GET  /api/sessions/<id>/markers
    /// GET or POST /api/markers/add?preset=<name|number|id> | label=<text>[&color=][&frame=][&offset=-5][&session=][&author=][&id=]
    /// GET or POST /api/markers/update?session=&id=[&label=][&color=][&frame=]
    /// GET or POST /api/markers/delete?session=&id=
    /// GET  /api/presets
    /// GET or POST /api/presets/add?label=[&color=][&id=]
    /// GET or POST /api/presets/delete?id=
    func handle(_ request: HTTPRequest) -> HTTPResponse {
        let parts = request.pathComponents
        let q = request.query
        guard parts.count >= 2, parts[0] == "api" else { return .error(404, "Not Found") }

        switch parts[1] {
        case "markers":
            guard parts.count == 3 else { return .error(404, "Not Found") }
            switch parts[2] {
            case "add":
                var label = q["label"]
                var color = q["color"]
                if let key = q["preset"] {
                    guard let preset = preset(matching: key) else { return .error(404, "Unknown preset") }
                    label = label ?? preset.label
                    color = color ?? preset.color
                }
                guard let label, !label.isEmpty else { return .error(400, "Give a label or a preset") }
                guard let marker = addMarker(sessionID: q["session"], id: q["id"], label: label, color: color,
                                             frame: q["frame"].flatMap { Int($0) },
                                             offsetSeconds: q["offset"].flatMap { Double($0) } ?? 0,
                                             author: q["author"] ?? "Companion") else {
                    return .error(404, "No recording")
                }
                return .encode(marker)
            case "update":
                guard let sessionID = q["session"], let id = q["id"],
                      let marker = updateMarker(sessionID: sessionID, id: id, label: q["label"], color: q["color"],
                                                frame: q["frame"].flatMap { Int($0) }) else {
                    return .error(404, "Marker not found")
                }
                return .encode(marker)
            case "delete":
                guard let sessionID = q["session"], let id = q["id"] else { return .error(400, "Bad request") }
                deleteMarker(sessionID: sessionID, id: id)
                return .json(Data("{}".utf8))
            default:
                return .error(404, "Not Found")
            }

        case "presets":
            if parts.count == 2 { return .encode(allPresets()) }
            switch parts[2] {
            case "add":
                guard let label = q["label"], !label.isEmpty else { return .error(400, "Give a label") }
                return .encode(addPreset(id: q["id"], label: label, color: q["color"]))
            case "delete":
                guard let id = q["id"] else { return .error(400, "Bad request") }
                deletePreset(id: id)
                return .json(Data("{}".utf8))
            default:
                return .error(404, "Not Found")
            }

        case "sessions":
            if parts.count == 2 { return .encode(allSessions()) }
            let id = parts[2]
            guard let info = session(id) else { return .error(404, "Not Found") }
            if parts.count == 3 { return .encode(info) }
            if parts[3] == "markers" { return .encode(markers(id)) }
            guard parts[3] == "segments" else { return .error(404, "Not Found") }
            if parts.count == 4 {
                let from = Int(q["from"] ?? "0") ?? 0
                return .encode(segments(id, from: from))
            }
            guard let index = Int(parts[4]), let url = segmentURL(id, index: index) else {
                return .error(404, "Not Found")
            }
            return .file(url, contentType: "video/quicktime")

        default:
            return .error(404, "Not Found")
        }
    }
}
