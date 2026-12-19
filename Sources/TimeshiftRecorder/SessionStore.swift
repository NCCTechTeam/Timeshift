import Foundation
import TimeshiftCore

/// Keeps track of recordings on disk and serves them over HTTP. Thread-safe.
final class SessionStore {
    let root: URL
    private let lock = NSLock()
    private var sessions: [String: SessionInfo] = [:]
    /// Segment lists, keyed by `listKey` (the recording ID, plus "|1080" for the 1080 copy).
    private var published: [String: [SegmentInfo]] = [:]
    private var finishedOutOfOrder: [String: [Int: SegmentInfo]] = [:]
    private var markerStore: [String: [Marker]] = [:]
    private var captionStore: [String: [Caption]] = [:]
    private var captionRevision: [String: Int] = [:]
    /// Last-seen modification dates of markers.json / captions.json, to notice edits made
    /// by a Player in folder mode.
    private var annotationDates: [String: (markers: Date?, captions: Date?)] = [:]
    private var presets: [MarkerPreset] = []

    init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadFromDisk()
        loadPresets()
    }

    func folder(for id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// Where a copy's segments live: the recording's folder for the full size, a subfolder for others.
    func folder(for id: String, rendition: String?) -> URL {
        guard let rendition else { return folder(for: id) }
        return folder(for: id).appendingPathComponent(rendition, isDirectory: true)
    }

    private func listKey(_ id: String, _ rendition: String?) -> String {
        rendition.map { "\(id)|\($0)" } ?? id
    }

    /// Copies a client may ask for. Anything else is refused.
    static func isKnownRendition(_ rendition: String) -> Bool { rendition == Timeshift.hd1080Rendition }

    // MARK: Queries

    func allSessions() -> [SessionInfo] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.sorted { $0.startedAt > $1.startedAt }
    }

    func session(_ id: String) -> SessionInfo? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]
    }

    func segments(_ id: String, from index: Int = 0, rendition: String? = nil) -> [SegmentInfo] {
        lock.lock(); defer { lock.unlock() }
        // By segment number: a trimmed recording's list doesn't start at 0.
        return (published[listKey(id, rendition)] ?? []).filter { $0.index >= index }
    }

    func segmentURL(_ id: String, index: Int, rendition: String? = nil) -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let segment = published[listKey(id, rendition)]?.first(where: { $0.index == index }) else { return nil }
        return folder(for: id, rendition: rendition).appendingPathComponent(segment.fileName)
    }

    // MARK: Mutations

    func create(_ info: SessionInfo) throws {
        try FileManager.default.createDirectory(at: folder(for: info.id), withIntermediateDirectories: true)
        lock.lock()
        sessions[info.id] = info
        published[info.id] = []
        finishedOutOfOrder[info.id] = [:]
        for rendition in info.renditions ?? [] {
            published[listKey(info.id, rendition)] = []
            finishedOutOfOrder[listKey(info.id, rendition)] = [:]
        }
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
    /// `rendition` is nil for the full-size recording, "1080" for the smaller copy.
    func addSegment(_ id: String, _ segment: SegmentInfo, rendition: String? = nil) {
        let key = listKey(id, rendition)
        lock.lock()
        var pending = finishedOutOfOrder[key] ?? [:]
        pending[segment.index] = segment
        var list = published[key] ?? []
        while let next = pending.removeValue(forKey: list.count) {
            list.append(next)
        }
        published[key] = list
        finishedOutOfOrder[key] = pending
        if let rendition {
            lock.unlock()
            persistList(id, rendition: rendition)
            return
        }
        if var info = sessions[id] {
            info.segmentCount = list.count
            info.publishedFrames = list.last.map { $0.endFrame } ?? 0
            sessions[id] = info
        }
        lock.unlock()
        persist(id)
    }

    // MARK: Trimming

    struct TrimResult {
        let keptFrames: Int
        let freedBytes: Int64
    }

    enum TrimError: LocalizedError {
        case notFound, recording, nothingLeft
        var errorDescription: String? {
            switch self {
            case .notFound: return "That recording no longer exists."
            case .recording: return "A recording can only be trimmed after it has stopped."
            case .nothingLeft: return "Nothing would be left between those points."
            }
        }
    }

    /// Deletes every segment file outside `startFrame..<endFrame` (4K and 1080 copies). Segments that
    /// hold either end are kept whole, so up to one segment more is kept on each side. Frame numbers,
    /// markers and captions stay as they were.
    func trim(_ id: String, startFrame: Int, endFrame: Int) throws -> TrimResult {
        guard let info = session(id) else { throw TrimError.notFound }
        guard !info.isRecording else { throw TrimError.recording }
        let keeps: (SegmentInfo) -> Bool = { $0.endFrame > startFrame && $0.startFrame < endFrame }
        let renditions = (info.renditions ?? []).filter(Self.isKnownRendition)
        let lists: [String?] = [nil] + renditions.map { Optional($0) }

        lock.lock()
        let mainKept = (published[id] ?? []).filter(keeps)
        lock.unlock()
        guard !mainKept.isEmpty else { throw TrimError.nothingLeft }

        let fm = FileManager.default
        var freed: Int64 = 0
        for rendition in lists {
            let key = listKey(id, rendition)
            lock.lock()
            let all = published[key] ?? []
            let kept = all.filter(keeps)
            published[key] = kept
            lock.unlock()
            let directory = folder(for: id, rendition: rendition)
            for segment in all where !keeps(segment) {
                let url = directory.appendingPathComponent(segment.fileName)
                if (try? fm.removeItem(at: url)) != nil { freed += segment.byteCount }
            }
            persistList(id, rendition: rendition)
        }
        update(id) {
            $0.segmentCount = mainKept.count
            $0.publishedFrames = mainKept.last!.endFrame
            $0.recordedFrames = mainKept.last!.endFrame
            $0.trimmedAt = Date()
        }
        let keptFrames = mainKept.reduce(0) { $0 + $1.frameCount }
        return TrimResult(keptFrames: keptFrames, freedBytes: freed)
    }

    // MARK: Persistence

    private func persist(_ id: String) {
        persistSessionOnly(id)
        persistList(id, rendition: nil)
    }

    private func persistList(_ id: String, rendition: String?) {
        lock.lock()
        let list = published[listKey(id, rendition)] ?? []
        lock.unlock()
        if let data = try? Timeshift.jsonEncoder.encode(list) {
            try? data.write(to: folder(for: id, rendition: rendition).appendingPathComponent("segments.json"), options: .atomic)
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
            let list = Self.loadSegmentList(in: folder)
            for rendition in info.renditions ?? [] where Self.isKnownRendition(rendition) {
                let subfolder = folder.appendingPathComponent(rendition, isDirectory: true)
                published[listKey(info.id, rendition)] = Self.loadSegmentList(in: subfolder)
                finishedOutOfOrder[listKey(info.id, rendition)] = [:]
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
            if let captionData = try? Data(contentsOf: folder.appendingPathComponent("captions.json")),
               let decoded = try? Timeshift.jsonDecoder.decode([Caption].self, from: captionData) {
                captionStore[info.id] = decoded
                captionRevision[info.id] = 1
            }
            if let markerData = try? Data(contentsOf: folder.appendingPathComponent("markers.json")),
               let decoded = try? Timeshift.jsonDecoder.decode([Marker].self, from: markerData) {
                markerStore[info.id] = decoded
            }
            finishedOutOfOrder[info.id] = [:]
            persist(info.id)
            for rendition in info.renditions ?? [] where Self.isKnownRendition(rendition) {
                persistList(info.id, rendition: rendition)
            }
        }
    }

    /// A folder's segments.json, keeping only segments whose files exist. Also deletes
    /// unfinished segments left by a crash or forced quit.
    private static func loadSegmentList(in folder: URL) -> [SegmentInfo] {
        let fm = FileManager.default
        var list: [SegmentInfo] = []
        if let segmentData = try? Data(contentsOf: folder.appendingPathComponent("segments.json")),
           let decoded = try? Timeshift.jsonDecoder.decode([SegmentInfo].self, from: segmentData) {
            list = decoded.filter { $0.hasSafeFileName && fm.fileExists(atPath: folder.appendingPathComponent($0.fileName).path) }
        }
        if let leftovers = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for file in leftovers where file.lastPathComponent.hasSuffix(".writing.mov") {
                try? fm.removeItem(at: file)
            }
        }
        return list
    }

    // MARK: Markers

    /// The recording in progress, or the newest one.
    func defaultSessionID() -> String? {
        let all = allSessions()
        return (all.first { $0.isRecording } ?? all.first)?.id
    }

    func markers(_ id: String) -> [Marker] {
        refreshFromDisk(id)
        lock.lock(); defer { lock.unlock() }
        return (markerStore[id] ?? []).sorted { $0.frame < $1.frame }
    }

    /// Adds a marker. With no frame, it goes at the live point of a recording in progress.
    @discardableResult
    func addMarker(sessionID: String?, id: String? = nil, label: String, color: String?, frame: Int?,
                   offsetSeconds: Double = 0, author: String, authorID: String? = nil) -> Marker? {
        guard let sessionID = sessionID ?? defaultSessionID(), let info = session(sessionID) else { return nil }
        refreshFromDisk(sessionID)
        let base = frame ?? (info.isRecording ? info.recordedFrames : info.publishedFrames)
        let target = max(0, base + Int((offsetSeconds * info.fps).rounded()))
        let marker = Marker(id: id ?? UUID().uuidString, frame: target, label: label,
                            color: MarkerColor.normalized(color), author: author, authorID: authorID)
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
        refreshFromDisk(sessionID)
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
        refreshFromDisk(sessionID)
        lock.lock()
        let before = markerStore[sessionID]?.count ?? 0
        markerStore[sessionID]?.removeAll { $0.id == id }
        let changed = (markerStore[sessionID]?.count ?? 0) != before
        lock.unlock()
        if changed { persistMarkers(sessionID) }
        return changed
    }

    private func persistMarkers(_ id: String) {
        lock.lock()
        let list = (markerStore[id] ?? []).sorted { $0.frame < $1.frame }
        lock.unlock()
        let url = folder(for: id).appendingPathComponent("markers.json")
        if let data = try? Timeshift.jsonEncoder.encode(list) {
            try? data.write(to: url, options: .atomic)
        }
        let date = Self.modificationDate(url)
        lock.withLock { annotationDates[id] = (date, annotationDates[id]?.captions) }
    }

    /// Picks up markers/captions changed on disk by someone else (a Player in folder mode).
    private func refreshFromDisk(_ id: String) {
        let folder = folder(for: id)
        let markersURL = folder.appendingPathComponent("markers.json")
        let captionsURL = folder.appendingPathComponent("captions.json")
        let markerDate = Self.modificationDate(markersURL)
        let captionDate = Self.modificationDate(captionsURL)
        let known = lock.withLock { annotationDates[id] }
        if let known, known.markers == markerDate, known.captions == captionDate { return }

        var newMarkers: [Marker]?
        var newCaptions: [Caption]?
        if markerDate != known?.markers, let data = try? Data(contentsOf: markersURL) {
            newMarkers = try? Timeshift.jsonDecoder.decode([Marker].self, from: data)
        }
        if captionDate != known?.captions, let data = try? Data(contentsOf: captionsURL) {
            newCaptions = try? Timeshift.jsonDecoder.decode([Caption].self, from: data)
        }
        lock.withLock {
            if let newMarkers { markerStore[id] = newMarkers }
            if let newCaptions {
                captionStore[id] = newCaptions
                captionRevision[id] = (captionRevision[id] ?? 0) + 1
            }
            annotationDates[id] = (markerDate, captionDate)
        }
    }

    private static func modificationDate(_ url: URL) -> Date? {
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    // MARK: Captions

    func captionList(_ id: String, known: Int) -> CaptionList {
        refreshFromDisk(id)
        lock.lock(); defer { lock.unlock() }
        let revision = captionRevision[id] ?? 0
        if known == revision { return CaptionList(revision: revision, captions: nil) }
        return CaptionList(revision: revision, captions: (captionStore[id] ?? []).sorted { $0.startFrame < $1.startFrame })
    }

    /// Replaces all captions (SRT import) or adds/updates the given ones.
    func storeCaptions(_ id: String, _ captions: [Caption], replace: Bool) {
        refreshFromDisk(id)
        lock.lock()
        if replace {
            captionStore[id] = captions
        } else {
            var list = captionStore[id] ?? []
            for caption in captions {
                if let index = list.firstIndex(where: { $0.id == caption.id }) { list[index] = caption } else { list.append(caption) }
            }
            captionStore[id] = list
        }
        captionRevision[id] = (captionRevision[id] ?? 0) + 1
        lock.unlock()
        persistCaptions(id)
    }

    func deleteCaption(_ id: String, captionID: String) {
        refreshFromDisk(id)
        lock.lock()
        captionStore[id]?.removeAll { $0.id == captionID }
        captionRevision[id] = (captionRevision[id] ?? 0) + 1
        lock.unlock()
        persistCaptions(id)
    }

    private func persistCaptions(_ id: String) {
        lock.lock()
        let list = (captionStore[id] ?? []).sorted { $0.startFrame < $1.startFrame }
        lock.unlock()
        let url = folder(for: id).appendingPathComponent("captions.json")
        if let data = try? Timeshift.jsonEncoder.encode(list) {
            try? data.write(to: url, options: .atomic)
        }
        let date = Self.modificationDate(url)
        lock.withLock { annotationDates[id] = (annotationDates[id]?.markers, date) }
    }

    // MARK: Presets (shared by every app)

    func allPresets() -> [MarkerPreset] {
        reloadPresetsIfChanged()
        lock.lock(); defer { lock.unlock() }
        return presets
    }

    private var presetDate: Date?

    private func reloadPresetsIfChanged() {
        let date = Self.modificationDate(presetsURL)
        guard date != lock.withLock({ presetDate }) else { return }
        if let data = try? Data(contentsOf: presetsURL),
           let decoded = try? Timeshift.jsonDecoder.decode([MarkerPreset].self, from: data) {
            lock.withLock {
                presets = decoded
                presetDate = date
            }
        }
    }

    func preset(matching key: String) -> MarkerPreset? {
        let all = allPresets()
        if let byID = all.first(where: { $0.id == key }) { return byID }
        if let number = Int(key), number >= 1, number <= all.count { return all[number - 1] }
        return all.first { $0.label.caseInsensitiveCompare(key) == .orderedSame }
    }

    @discardableResult
    func addPreset(id: String? = nil, label: String, color: String?) -> MarkerPreset {
        reloadPresetsIfChanged()
        let preset = MarkerPreset(id: id ?? UUID().uuidString, label: label, color: MarkerColor.normalized(color))
        lock.lock()
        presets.removeAll { $0.id == preset.id }
        presets.append(preset)
        lock.unlock()
        persistPresets()
        return preset
    }

    func deletePreset(id: String) {
        reloadPresetsIfChanged()
        lock.lock()
        presets.removeAll { $0.id == id }
        lock.unlock()
        persistPresets()
    }

    private var presetsURL: URL { root.appendingPathComponent("marker-presets.json") }

    private func loadPresets() {
        if let data = try? Data(contentsOf: presetsURL),
           var decoded = try? Timeshift.jsonDecoder.decode([MarkerPreset].self, from: data) {
            // One-time change requested for the default presets: "Baptism" becomes "Worship".
            let migrationKey = "presetsRenamedBaptismToWorship"
            if !UserDefaults.standard.bool(forKey: migrationKey) {
                UserDefaults.standard.set(true, forKey: migrationKey)
                if let index = decoded.firstIndex(where: { $0.label == "Baptism" }),
                   !decoded.contains(where: { $0.label == "Worship" }) {
                    decoded[index].label = "Worship"
                    presets = decoded
                    persistPresets()
                }
            }
            presets = decoded
            // One-time addition in v0.8: a "Sermon end" preset, unless one with that name already exists.
            // Added at the end so existing presets keep their numbers (keys 1–9 and Companion use them).
            let sermonEndKey = "presetsAddedSermonEnd"
            if !UserDefaults.standard.bool(forKey: sermonEndKey) {
                UserDefaults.standard.set(true, forKey: sermonEndKey)
                if !presets.contains(where: { $0.label.caseInsensitiveCompare("Sermon end") == .orderedSame }) {
                    presets.append(MarkerPreset(label: "Sermon end", color: "blue"))
                    persistPresets()
                }
            }
        } else {
            presets = MarkerPreset.defaults
            persistPresets()
        }
    }

    private func persistPresets() {
        let list = lock.withLock { presets }
        if let data = try? Timeshift.jsonEncoder.encode(list) {
            try? data.write(to: presetsURL, options: .atomic)
        }
        let date = Self.modificationDate(presetsURL)
        lock.withLock { presetDate = date }
    }

    // MARK: HTTP routes

    /// GET  /api/sessions
    /// GET  /api/sessions/<id>
    /// GET  /api/sessions/<id>/segments?from=N[&rendition=1080]
    /// GET  /api/sessions/<id>/segments/<n>[?rendition=1080]
    /// GET  /api/sessions/<id>/markers
    /// GET or POST /api/markers/add?preset=<name|number|id> | label=<text>[&color=][&frame=][&offset=-5][&session=][&author=][&id=]
    /// GET or POST /api/markers/update?session=&id=[&label=][&color=][&frame=]
    /// GET  /api/sessions/<id>/captions?known=<revision>
    /// POST /api/captions/replace?session=   (JSON body: [Caption])
    /// POST /api/captions/upsert?session=    (JSON body: [Caption])
    /// GET or POST /api/captions/delete?session=&id=
    /// GET  /api/presets
    /// GET or POST /api/presets/add?label=[&color=][&id=]
    /// GET or POST /api/presets/delete?id=
    func handle(_ request: HTTPRequest) -> HTTPResponse {
        let parts = request.pathComponents
        let q = request.query
        guard parts.count >= 2, parts[0] == "api" else { return .error(404, "Not Found") }

        // Changes other than adding a marker (which Companion does) must come from a Timeshift app.
        // This stops a web page open on some computer on the network from changing things.
        let isAppRequest = !(request.clientName ?? "").isEmpty
        let addsMarker = parts.count == 3 && parts[1] == "markers" && parts[2] == "add"
        let changesSomething = parts.count == 3 && ["markers", "captions", "presets"].contains(parts[1])
        if changesSomething && !addsMarker && !isAppRequest {
            return .error(403, "Only Timeshift apps can make this change")
        }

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
                                             author: q["author"] ?? "Companion",
                                             authorID: q["authorID"]) else {
                    return .error(404, "No recording")
                }
                return .encode(marker)
            case "update":
                guard let sessionID = q["session"], session(sessionID) != nil else { return .error(404, "No such recording") }
                // Only the Mac that added a marker can rename it.
                if let id = q["id"],
                   let existing = markers(sessionID).first(where: { $0.id == id }),
                   existing.authorID == nil || existing.authorID != q["authorID"] {
                    return .error(403, "Only the computer that added this marker can rename it")
                }
                guard let id = q["id"],
                      let marker = updateMarker(sessionID: sessionID, id: id, label: q["label"], color: q["color"],
                                                frame: q["frame"].flatMap { Int($0) }) else {
                    return .error(404, "Marker not found")
                }
                return .encode(marker)
            case "delete":
                // Markers can only be deleted on the Recorder itself.
                return .error(403, "Markers can only be deleted on the Recorder")
            default:
                return .error(404, "Not Found")
            }

        case "captions":
            guard parts.count == 3, let sessionID = q["session"], session(sessionID) != nil else {
                return .error(404, "No such recording")
            }
            switch parts[2] {
            case "replace", "upsert":
                guard let captions = try? Timeshift.jsonDecoder.decode([Caption].self, from: request.body) else {
                    return .error(400, "Expected a JSON list of captions")
                }
                storeCaptions(sessionID, captions, replace: parts[2] == "replace")
                return .encode(captionList(sessionID, known: -1))
            case "delete":
                guard let id = q["id"] else { return .error(400, "Bad request") }
                deleteCaption(sessionID, captionID: id)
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
            if parts[3] == "captions" { return .encode(captionList(id, known: Int(q["known"] ?? "-1") ?? -1)) }
            guard parts[3] == "segments" else { return .error(404, "Not Found") }
            // Which copy: the full size (no rendition) or the 1080 copy.
            let rendition = q["rendition"].flatMap { $0.isEmpty ? nil : $0 }
            if let rendition, !(Self.isKnownRendition(rendition) && info.renditions?.contains(rendition) == true) {
                return .error(404, "This recording has no \(rendition) copy")
            }
            if parts.count == 4 {
                let from = Int(q["from"] ?? "0") ?? 0
                return .encode(segments(id, from: from, rendition: rendition))
            }
            guard let index = Int(parts[4]), let url = segmentURL(id, index: index, rendition: rendition) else {
                return .error(404, "Not Found")
            }
            return .file(url, contentType: "video/quicktime")

        default:
            return .error(404, "Not Found")
        }
    }
}
