import Foundation
import AppKit
import DeckLinkBridge
import TimeshiftCore

final class PlayerModel: ObservableObject {
    // Connection
    @Published var recorders: [DiscoveredRecorder] = []
    @Published var manualAddress: String = UserDefaults.standard.string(forKey: "lastAddress") ?? ""
    @Published var connectedURL: URL?
    @Published var connectionStatus = "Looking for recorders on the network…"
    @Published var sessions: [SessionInfo] = []
    @Published var selectedSessionID: String?
    @Published var newerSessionAvailable = false

    // Output
    @Published var outputDevices: [DLDeviceInfo] = []
    @Published var selectedOutputID: String = UserDefaults.standard.string(forKey: "outputDevice") ?? "" {
        didSet { UserDefaults.standard.set(selectedOutputID, forKey: "outputDevice") }
    }
    @Published var outputActive = false
    @Published var outputStatus = "Preview only"
    @Published var driverMessage = ""

    // Transport
    @Published var isPlaying = false
    @Published var positionFrame = 0
    @Published var downloadedFrames = 0
    @Published var recordedFrames = 0
    @Published var sessionIsRecording = false
    @Published var waitingForMedia = false
    @Published var statusText = ""
    @Published var jumpMinutes: Int = UserDefaults.standard.object(forKey: "jumpMinutes") as? Int ?? 5 {
        didSet { UserDefaults.standard.set(jumpMinutes, forKey: "jumpMinutes") }
    }

    // Markers
    @Published var markers: [Marker] = []
    @Published var presets: [MarkerPreset] = MarkerPreset.defaults
    @Published var unsentMarkerChanges = 0

    // Captions
    @Published var captions: [Caption] = []
    @Published var activeCaption: Caption?
    @Published var unsentCaptionChanges = 0
    @Published var captionStyle = CaptionStyle.load() {
        didSet {
            captionStyle.save()
            engine?.setCaptionStyle(captionStyle)
        }
    }
    @Published var burnInCaptions = UserDefaults.standard.bool(forKey: "burnInCaptions") {
        didSet {
            UserDefaults.standard.set(burnInCaptions, forKey: "burnInCaptions")
            engine?.setBurnIn(burnInCaptions)
        }
    }
    @Published var keyOutputEnabled = UserDefaults.standard.bool(forKey: "keyOutputEnabled") {
        didSet { UserDefaults.standard.set(keyOutputEnabled, forKey: "keyOutputEnabled") }
    }
    @Published var keyDeviceID: String = UserDefaults.standard.string(forKey: "keyDevice") ?? "" {
        didSet { UserDefaults.standard.set(keyDeviceID, forKey: "keyDevice") }
    }
    @Published var keyStatus = ""

    // Audio monitoring (local only; SDI always carries all 8 channels)
    let audioMonitor = AudioMonitor()
    @Published var monitorLevels: [Float] = Array(repeating: -90, count: Timeshift.deckLinkAudioChannels)
    @Published var monitorMuted: [Bool] = (UserDefaults.standard.array(forKey: "monitorMuted") as? [Bool])
        ?? Array(repeating: false, count: Timeshift.deckLinkAudioChannels) {
        didSet {
            UserDefaults.standard.set(monitorMuted, forKey: "monitorMuted")
            audioMonitor.setMuted(monitorMuted)
        }
    }
    @Published var monitorEnabled = UserDefaults.standard.object(forKey: "monitorEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(monitorEnabled, forKey: "monitorEnabled")
            audioMonitor.setEnabled(monitorEnabled)
        }
    }
    @Published var monitorMono = UserDefaults.standard.bool(forKey: "monitorMono") {
        didSet {
            UserDefaults.standard.set(monitorMono, forKey: "monitorMono")
            audioMonitor.setMono(monitorMono)
        }
    }
    @Published var monitorVolume: Double = UserDefaults.standard.object(forKey: "monitorVolume") as? Double ?? 0.8 {
        didSet {
            UserDefaults.standard.set(monitorVolume, forKey: "monitorVolume")
            audioMonitor.volume = Float(monitorVolume)
        }
    }

    let preview = PreviewSink()
    private var captionSync: CaptionSync?
    private var markerSync: MarkerSync?
    private var keyMonitor: KeyMonitor?
    private let browser = RecorderBrowser()
    private var client: RecorderClient?
    private var mirror: SegmentSource?

    // Playing straight from a recordings folder (no Recorder needed)
    @Published var folderMode = false
    /// Playing the Player's own downloaded copies (the cache).
    @Published var playingDownloads = false
    @Published var folderRoot: URL?
    private var localFolders: [String: URL] = [:]
    private var annotations: FolderAnnotations?
    /// Editing works through the Recorder, or in folder mode while that recording isn't in progress.
    var canEdit: Bool {
        guard currentSession != nil else { return false }
        guard folderMode else { return true }
        // Downloaded copies are refreshed from the Recorder on the next connection, so edits there would be lost.
        if playingDownloads { return false }
        return !(mirror?.snapshot.session.isRecording ?? true)
    }
    private var engine: PlaybackEngine?
    private var uiTimer: Timer?
    private var sessionTimer: Timer?
    private let activity = ActivityToken()
    private var autoConnectAttempted = false

    let cacheRoot: URL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Timeshift Player Cache", isDirectory: true)

    var currentSession: SessionInfo? { sessions.first { $0.id == selectedSessionID } }

    init() {
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        audioMonitor.setMuted(monitorMuted)
        audioMonitor.setEnabled(monitorEnabled)
        audioMonitor.setMono(monitorMono)
        audioMonitor.volume = Float(monitorVolume)
        browser.onChange = { [weak self] found in
            guard let self else { return }
            self.recorders = found
            if self.client == nil, !self.folderMode, !self.autoConnectAttempted, let first = found.first {
                self.autoConnectAttempted = true
                self.connect(to: first)
            }
        }
        browser.start()
        refreshOutputDevices()
        if let url = RecorderClient.url(fromAddress: manualAddress) {
            autoConnectAttempted = true
            connect(url: url)
        }
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refreshSessions() }
        keyMonitor = KeyMonitor { [weak self] characters, keyCode, flags in
            self?.handleKey(characters, keyCode: keyCode, shift: flags.contains(.shift)) ?? false
        }
    }

    // MARK: Connection

    func connect(to recorder: DiscoveredRecorder) {
        connectionStatus = "Connecting to \(recorder.name)…"
        RecorderBrowser.resolve(recorder) { [weak self] url in
            guard let self else { return }
            if let url {
                self.connect(url: url)
            } else {
                self.connectionStatus = "Couldn't reach \(recorder.name)."
            }
        }
    }

    func connectManual() {
        guard let url = RecorderClient.url(fromAddress: manualAddress) else {
            connectionStatus = "Enter an address like 192.168.1.50 or recorder.local:8765"
            return
        }
        connect(url: url)
    }

    func connect(url: URL) {
        let client = RecorderClient(baseURL: url)
        if folderMode {
            folderMode = false
            playingDownloads = false
            folderRoot = nil
            localFolders = [:]
            closeSession()
            selectedSessionID = nil
            sessions = []
        }
        connectionStatus = "Connecting to \(url.host ?? url.absoluteString)…"
        Task {
            do {
                let list = try await client.sessions()
                await MainActor.run {
                    self.client = client
                    self.connectedURL = url
                    if let host = url.host, let port = url.port {
                        self.manualAddress = "\(host):\(port)"
                        UserDefaults.standard.set(self.manualAddress, forKey: "lastAddress")
                    }
                    self.connectionStatus = "Connected to \(url.host ?? "recorder")"
                    self.sessions = list
                    if self.selectedSessionID == nil || !list.contains(where: { $0.id == self.selectedSessionID }) {
                        if let newest = list.first { self.openSession(newest.id) }
                    }
                }
            } catch {
                await MainActor.run {
                    self.connectionStatus = "Couldn't connect to \(url.host ?? url.absoluteString). To play something already downloaded, click Downloaded."
                }
            }
        }
    }

    private func refreshSessions() {
        if folderMode, let root = folderRoot {
            let found = FolderSource.recordings(in: root)
            localFolders = Dictionary(found.map { ($0.info.id, $0.folder) }, uniquingKeysWith: { first, _ in first })
            sessions = found.map(\.info)
            if let current = currentSession, let newest = sessions.first {
                newerSessionAvailable = newest.startedAt > current.startedAt
            }
            return
        }
        guard let client else { return }
        Task {
            guard let list = try? await client.sessions() else { return }
            await MainActor.run {
                self.sessions = list
                if let current = self.currentSession, let newest = list.first {
                    self.newerSessionAvailable = newest.startedAt > current.startedAt
                } else if self.selectedSessionID == nil, let newest = list.first {
                    self.openSession(newest.id)
                }
            }
        }
    }

    // MARK: Sessions

    func openSession(_ id: String) {
        if folderMode {
            openLocalSession(id)
            return
        }
        guard let client, let session = sessions.first(where: { $0.id == id }) else { return }
        let restartOutput = outputActive
        closeSession()
        selectedSessionID = id
        newerSessionAvailable = false
        let mirror = SegmentMirror(client: client, session: session, cacheRoot: cacheRoot)
        mirror.start()
        let engine = PlaybackEngine(session: session, mirror: mirror, preview: preview)
        engine.start(at: 0)
        let markerSync = MarkerSync(client: client, sessionID: session.id, cacheFolder: mirror.folder)
        markerSync.start()
        self.markerSync = markerSync
        let captionSync = CaptionSync(client: client, sessionID: session.id, cacheFolder: mirror.folder)
        captionSync.start()
        self.captionSync = captionSync
        let monitor = audioMonitor
        engine.onAudio = { [weak monitor] audio in monitor?.push(audio) }
        engine.setCaptionStyle(captionStyle)
        engine.setBurnIn(burnInCaptions)
        engine.setCaptions(captionSync.snapshot.captions)
        self.mirror = mirror
        self.engine = engine
        isPlaying = false
        positionFrame = 0
        if restartOutput { startOutput() }
    }

    // MARK: Folder playback

    /// Lets the user pick the Recorder's recordings folder (or one recording's folder).
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Play From This Folder"
        panel.message = "Choose the Timeshift Recordings folder, or a single recording's folder."
        panel.directoryURL = folderRoot ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Timeshift Recordings")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openFolder(url)
    }

    /// Plays recordings this Player has already downloaded, with no Recorder needed.
    func openDownloads() {
        openFolder(cacheRoot)
    }

    func openFolder(_ url: URL) {
        let found = FolderSource.recordings(in: url)
        guard !found.isEmpty else {
            connectionStatus = "No Timeshift recordings in \(url.lastPathComponent)."
            return
        }
        closeSession()
        client = nil
        connectedURL = nil
        folderMode = true
        folderRoot = url
        UserDefaults.standard.set(url.path, forKey: "lastFolder")
        localFolders = Dictionary(found.map { ($0.info.id, $0.folder) }, uniquingKeysWith: { first, _ in first })
        sessions = found.map(\.info)
        playingDownloads = FolderSource.isPlayerCache(url)
        connectionStatus = playingDownloads ? "Playing downloaded copies (no Recorder needed)"
                                            : "Playing from folder: \(url.lastPathComponent)"
        if let newest = sessions.first { openLocalSession(newest.id) }
    }

    private func openLocalSession(_ id: String) {
        guard let folder = localFolders[id], let source = FolderSource(folder: folder) else { return }
        let session = source.snapshot.session
        let restartOutput = outputActive
        closeSession()
        selectedSessionID = id
        newerSessionAvailable = false
        source.start()
        let engine = PlaybackEngine(session: session, mirror: source, preview: preview)
        engine.start(at: 0)
        let monitor = audioMonitor
        engine.onAudio = { [weak monitor] audio in monitor?.push(audio) }
        engine.setCaptionStyle(captionStyle)
        engine.setBurnIn(burnInCaptions)
        let annotations = FolderAnnotations(folder: folder)
        _ = annotations.reload()
        markers = annotations.markers
        captions = annotations.captions
        presets = annotations.presets
        engine.setCaptions(captions)
        self.annotations = annotations
        mirror = source
        self.engine = engine
        isPlaying = false
        positionFrame = 0
        if restartOutput { startOutput() }
    }

    func openNewestSession() {
        if let newest = sessions.first { openSession(newest.id) }
    }

    private func closeSession() {
        engine?.shutdown()
        mirror?.stop()
        markerSync?.stop()
        captionSync?.stop()
        engine = nil
        mirror = nil
        markerSync = nil
        captionSync = nil
        annotations = nil
        markers = []
        captions = []
        activeCaption = nil
        outputActive = false
        preview.clear()
        activity.end()
    }

    func revealCache() {
        NSWorkspace.shared.activateFileViewerSelecting([cacheRoot])
    }

    // MARK: Output

    func refreshOutputDevices() {
        guard DLDeckLink.isDriverInstalled() else {
            driverMessage = "Blackmagic Desktop Video isn't installed, so only the on-screen preview is available."
            outputDevices = []
            return
        }
        driverMessage = ""
        outputDevices = DLDeckLink.devices().filter { $0.supportsPlayback }
        if !outputDevices.contains(where: { $0.identifier == selectedOutputID }) {
            selectedOutputID = outputDevices.first?.identifier ?? ""
        }
    }

    func toggleOutput() {
        outputActive ? stopOutput() : startOutput()
    }

    func startOutput() {
        guard let engine else {
            outputStatus = "Choose a recording first."
            return
        }
        guard !selectedOutputID.isEmpty else {
            outputStatus = "No output device selected."
            return
        }
        if keyOutputEnabled && keyDeviceID.isEmpty {
            keyStatus = "Choose a device for the caption key + fill."
        }
        do {
            try engine.startOutput(deviceID: selectedOutputID,
                                   keyDeviceID: keyOutputEnabled && !keyDeviceID.isEmpty ? keyDeviceID : nil)
            outputActive = true
            outputStatus = "Playing out on \(engine.outputName)"
            keyStatus = engine.keyOutputDescription
            activity.begin("Playing out SDI")
        } catch {
            outputActive = false
            outputStatus = error.localizedDescription
            keyStatus = ""
        }
    }

    func stopOutput() {
        engine?.stopOutput()
        outputActive = false
        outputStatus = "Preview only"
        keyStatus = ""
        activity.end()
    }

    /// Turning the caption key on or off while playing out restarts the output.
    func setKeyOutput(_ enabled: Bool) {
        keyOutputEnabled = enabled
        if outputActive {
            stopOutput()
            startOutput()
        }
    }

    var keyCapableDevices: [DLDeviceInfo] {
        outputDevices.filter { $0.identifier != selectedOutputID }
    }

    // MARK: Transport

    private var fps: Double { currentSession?.fps ?? 30 }

    func togglePlay() {
        guard let engine else { return }
        isPlaying.toggle()
        engine.setPlaying(isPlaying)
    }

    func step(_ frames: Int) {
        guard let engine else { return }
        isPlaying = false
        engine.step(by: frames)
    }

    func jump(seconds: Double) {
        seek(to: positionFrame + Int((seconds * fps).rounded()))
    }

    func goToStart() { seek(to: 0) }

    /// Bumped to move keyboard focus to the Go To field (⌘G).
    @Published var goToFocusRequest = 0

    /// Jumps to a typed time. Accepts timecode (01:02:03:15), H:M:S, M:S, seconds, or a time of
    /// day such as "10:15 AM". Returns an error message, or nil on success.
    @discardableResult
    func goTo(_ text: String) -> String? {
        guard let frame = frame(fromTyped: text) else {
            return "Type a time like 1:23:45 (h:m:s) or 1:23 (m:s), add frames after a period like 1:23.12, or type a time of day like 10:15 AM."
        }
        if frame >= downloadedFrames, downloadedFrames > 0 {
            seek(to: frame)
            return "That's past what's recorded so far, so it went to the latest frame."
        }
        seek(to: frame)
        return nil
    }

    func frame(fromTyped text: String) -> Int? {
        guard let session = currentSession else { return nil }
        var input = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !input.isEmpty else { return nil }

        // Time of day ("10:15 am", "2:30:15pm").
        let isPM = input.hasSuffix("pm") || input.hasSuffix("p")
        let isAM = input.hasSuffix("am") || input.hasSuffix("a")
        if isAM || isPM {
            input = input.trimmingCharacters(in: CharacterSet(charactersIn: "apm ").union(.whitespaces))
            let parts = input.split(separator: ":").compactMap { Int($0) }
            guard (1...3).contains(parts.count), parts[0] >= 1, parts[0] <= 12 else { return nil }
            let hour = parts[0] % 12 + (isPM ? 12 : 0)
            let minute = parts.count > 1 ? parts[1] : 0
            let second = parts.count > 2 ? parts[2] : 0
            guard let date = Calendar.current.date(bySettingHour: hour, minute: minute, second: second,
                                                   of: session.startedAt) else { return nil }
            return max(0, session.frame(forSeconds: date.timeIntervalSince(session.startedAt)))
        }

        // Colons are time, a period means frames:
        //   1:23:45      -> 1 h 23 min 45 s
        //   1:23         -> 1 min 23 s
        //   90           -> 90 s
        //   1:23.12      -> 1 min 23 s 12 frames
        //   1:23:45.12   -> 1 h 23 min 45 s 12 frames
        //   0:01:23:12   -> full timecode: 1 min 23 s 12 frames
        let fps = session.nominalFPS
        var frames = 0
        var clock = input
        var framesGiven = false
        if let dot = input.lastIndex(where: { $0 == "." || $0 == ";" }) {
            guard let f = Int(input[input.index(after: dot)...]) else { return nil }
            frames = f
            framesGiven = true
            clock = String(input[..<dot])
        }
        let pieces = clock.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let numbers = pieces.compactMap { Int($0) }
        guard !pieces.isEmpty, numbers.count == pieces.count, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        var h = 0, m = 0, sec = 0
        switch (numbers.count, framesGiven) {
        case (1, _):
            sec = numbers[0]
        case (2, _):
            m = numbers[0]; sec = numbers[1]
        case (3, _):
            h = numbers[0]; m = numbers[1]; sec = numbers[2]
        case (4, false):
            h = numbers[0]; m = numbers[1]; sec = numbers[2]; frames = numbers[3]
        default:
            return nil
        }
        guard frames < fps else { return nil }
        return (h * 3600 + m * 60 + sec) * fps + frames
    }

    func goBehindLive() {
        let target = recordedFrames - Int(Double(jumpMinutes) * 60 * fps)
        seek(to: max(0, target))
    }

    func seek(to frame: Int) {
        guard let engine else { return }
        let limit = max(0, downloadedFrames - 1)
        let target = min(max(0, frame), limit)
        positionFrame = target
        engine.seek(to: target)
    }

    // MARK: Markers

    func addMarker(label: String, color: String) {
        guard canEdit else { return }
        if let annotations {
            annotations.addMarker(Marker(frame: positionFrame, label: label, color: MarkerColor.normalized(color),
                                         author: MachineIdentity.name, authorID: MachineIdentity.id))
            markers = annotations.markers
            return
        }
        markerSync?.addMarker(label: label, color: color, frame: positionFrame)
        refreshMarkers()
    }

    func addMarker(preset: MarkerPreset) { addMarker(label: preset.label, color: preset.color) }

    func renameMarker(_ marker: Marker, to label: String) {
        guard canEdit, marker.authorID == MachineIdentity.id else { return }
        if let annotations {
            annotations.renameMarker(id: marker.id, to: label)
            markers = annotations.markers
            return
        }
        markerSync?.rename(marker, to: label)
        refreshMarkers()
    }

    func createPreset(label: String, color: String) {
        if let annotations {
            annotations.addPreset(MarkerPreset(label: label, color: MarkerColor.normalized(color)))
            presets = annotations.presets
            return
        }
        markerSync?.createPreset(label: label, color: color)
        refreshMarkers()
    }

    func deletePreset(_ preset: MarkerPreset) {
        if let annotations {
            annotations.deletePreset(id: preset.id)
            presets = annotations.presets
            return
        }
        markerSync?.deletePreset(preset)
        refreshMarkers()
    }

    func jump(to marker: Marker) { seek(to: marker.frame) }

    func previousMarker() {
        // A little slack so repeated presses step back past the marker we're sitting on.
        if let marker = markers.last(where: { $0.frame < positionFrame - 5 }) { jump(to: marker) }
    }

    func nextMarker() {
        if let marker = markers.first(where: { $0.frame > positionFrame + 1 }) { jump(to: marker) }
    }

    private func refreshMarkers() {
        guard let markerSync else { return }   // folder mode refreshes in refreshCaptions
        let snapshot = markerSync.snapshot
        if snapshot.markers != markers { markers = snapshot.markers }
        if snapshot.presets != presets { presets = snapshot.presets }
        if snapshot.unsent != unsentMarkerChanges { unsentMarkerChanges = snapshot.unsent }
    }

    // MARK: Captions

    private var captionFrames: Int { Int((3 * fps).rounded()) }

    func addCaption(_ text: String) {
        let start = positionFrame
        storeCaption(Caption(startFrame: start, endFrame: start + captionFrames, text: text))
        refreshCaptions()
    }

    func updateCaption(_ caption: Caption, text: String) {
        var updated = caption
        updated.text = text
        storeCaption(updated)
        refreshCaptions()
    }

    func setCaptionStart(_ caption: Caption) {
        var updated = caption
        updated.startFrame = positionFrame
        if updated.endFrame <= updated.startFrame { updated.endFrame = updated.startFrame + captionFrames }
        storeCaption(updated)
        refreshCaptions()
    }

    func setCaptionEnd(_ caption: Caption) {
        var updated = caption
        updated.endFrame = max(caption.startFrame + 1, positionFrame)
        storeCaption(updated)
        refreshCaptions()
    }

    func deleteCaption(_ caption: Caption) {
        removeCaption(caption)
        refreshCaptions()
    }

    /// Moves every caption earlier (negative) or later.
    func shiftCaptions(seconds: Double) {
        let delta = Int((seconds * fps).rounded())
        let shifted = captions.map { caption -> Caption in
            var moved = caption
            moved.startFrame = max(0, caption.startFrame + delta)
            moved.endFrame = max(moved.startFrame + 1, caption.endFrame + delta)
            return moved
        }
        replaceCaptions(shifted)
        refreshCaptions()
    }

    enum SRTAnchor: Hashable {
        case recordingStart, playhead, timeOfDay
    }

    /// Imports an SRT. Its 00:00:00 is placed at the anchor, then moved by `offsetSeconds`.
    func importSRT(from url: URL, anchor: SRTAnchor, timeOfDay: Date, offsetSeconds: Double, replace: Bool) -> String {
        guard let session = currentSession else { return "Choose a recording first." }
        guard let data = try? Data(contentsOf: url) else { return "Couldn't read that file." }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let entries = SRT.parse(text)
        guard !entries.isEmpty else { return "No captions found in that file." }

        var zeroSeconds: Double
        switch anchor {
        case .recordingStart:
            zeroSeconds = 0
        case .playhead:
            zeroSeconds = Double(positionFrame) / session.fps
        case .timeOfDay:
            // Use the chosen time on the day the recording started.
            let calendar = Calendar.current
            let parts = calendar.dateComponents([.hour, .minute, .second], from: timeOfDay)
            let anchorDate = calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0,
                                           second: parts.second ?? 0, of: session.startedAt) ?? session.startedAt
            zeroSeconds = anchorDate.timeIntervalSince(session.startedAt)
        }
        zeroSeconds += offsetSeconds

        let imported = entries.compactMap { entry -> Caption? in
            let start = Int(((entry.start + zeroSeconds) * session.fps).rounded())
            let end = Int(((entry.end + zeroSeconds) * session.fps).rounded())
            guard end > 0 else { return nil }
            return Caption(startFrame: max(0, start), endFrame: max(1, end), text: entry.text)
        }
        if replace {
            replaceCaptions(imported)
        } else {
            replaceCaptions(captions + imported)
        }
        refreshCaptions()
        return "Imported \(imported.count) captions."
    }

    func exportSRT(to url: URL) -> String {
        guard let session = currentSession else { return "" }
        do {
            try SRT.write(captions, fps: session.fps).write(to: url, atomically: true, encoding: .utf8)
            return "Exported \(captions.count) captions."
        } catch {
            return "Export failed: \(error.localizedDescription)"
        }
    }

    private func storeCaption(_ caption: Caption) {
        guard canEdit else { return }
        if let annotations {
            var updated = caption
            updated.updatedAt = Date()
            annotations.upsertCaption(updated)
            captions = annotations.captions
            engine?.setCaptions(captions)
        } else {
            captionSync?.upsert(caption)
        }
    }

    private func removeCaption(_ caption: Caption) {
        guard canEdit else { return }
        if let annotations {
            annotations.deleteCaption(id: caption.id)
            captions = annotations.captions
            engine?.setCaptions(captions)
        } else {
            captionSync?.delete(caption)
        }
    }

    private func replaceCaptions(_ list: [Caption]) {
        guard canEdit else { return }
        if let annotations {
            annotations.replaceCaptions(list)
            captions = annotations.captions
            engine?.setCaptions(captions)
        } else {
            captionSync?.replaceAll(list)
        }
    }

    private func refreshCaptions() {
        if let annotations {
            if annotations.reload() {
                markers = annotations.markers
                captions = annotations.captions
                presets = annotations.presets
                engine?.setCaptions(captions)
            }
            let active = CaptionTrack.active(in: captions, at: positionFrame)
            if active != activeCaption { activeCaption = active }
            return
        }
        guard let captionSync else { return }
        let snapshot = captionSync.snapshot
        if snapshot.captions != captions {
            captions = snapshot.captions
            engine?.setCaptions(snapshot.captions)
        }
        if snapshot.unsent != unsentCaptionChanges { unsentCaptionChanges = snapshot.unsent }
        let active = CaptionTrack.active(in: captions, at: positionFrame)
        if active != activeCaption { activeCaption = active }
    }

    // MARK: Audio monitor

    func toggleMonitorChannel(_ channel: Int) {
        guard channel >= 0, channel < monitorMuted.count else { return }
        monitorMuted[channel].toggle()
    }

    /// Hear only this channel (or everything again if it's already the only one on).
    func soloMonitorChannel(_ channel: Int) {
        guard channel >= 0, channel < monitorMuted.count else { return }
        monitorMuted = MonitorMutes.solo(monitorMuted, channel: channel)
    }

    func setAllMonitorChannels(on: Bool) {
        monitorMuted = Array(repeating: !on, count: monitorMuted.count)
    }

    // MARK: Keyboard

    private func handleKey(_ characters: String, keyCode: UInt16, shift: Bool) -> Bool {
        switch keyCode {
        case 49: togglePlay(); return true                                // space
        case 123: shift ? jump(seconds: -10) : step(-1); return true      // left arrow
        case 124: shift ? jump(seconds: 10) : step(1); return true        // right arrow
        case 115: goToStart(); return true                                // home
        default: break
        }
        switch characters {
        case "[": previousMarker(); return true
        case "]": nextMarker(); return true
        case "m": addMarker(label: "Marker", color: "blue"); return true
        default: break
        }
        if let number = Int(characters), number >= 1, number <= presets.count {
            addMarker(preset: presets[number - 1])
            return true
        }
        return false
    }

    // MARK: Periodic update

    private func tick() {
        monitorLevels = audioMonitor.takeLevels()
        guard let engine, let mirror else {
            statusText = client == nil ? "" : "Choose a recording."
            return
        }
        refreshMarkers()
        let snapshot = mirror.snapshot
        positionFrame = engine.displayedFrame
        refreshCaptions()
        downloadedFrames = snapshot.localFrames
        recordedFrames = max(snapshot.session.recordedFrames, snapshot.remoteFrames)
        sessionIsRecording = snapshot.session.isRecording
        waitingForMedia = engine.isWaitingForMedia && isPlaying
        if outputActive {
            outputStatus = "Playing out on \(engine.outputName)" + (engine.lateFrames > 0 ? "  ·  \(engine.lateFrames) late frames" : "")
        }

        var messages: [String] = []
        if let error = snapshot.error { messages.append(error) }
        if let error = engine.readerError { messages.append(error) }
        if playingDownloads, !snapshot.session.isRecording, snapshot.localFrames < snapshot.session.publishedFrames {
            messages.append("This downloaded copy is incomplete (\(timecode(snapshot.localFrames)) of \(timecode(snapshot.session.publishedFrames))). Connect to the Recorder and open this recording to finish downloading.")
        }
        if waitingForMedia { messages.append("Caught up with the recording. Holding the last frame until more arrives.") }
        if unsentCaptionChanges > 0 {
            messages.append("\(unsentCaptionChanges) caption change(s) waiting to reach the recorder.")
        }
        if unsentMarkerChanges > 0 {
            messages.append("\(unsentMarkerChanges) marker change(s) waiting to reach the recorder.")
        }
        let behindDownload = snapshot.remoteSegments - snapshot.localSegments
        if behindDownload > 2 { messages.append("Downloading \(behindDownload) segments from the recorder…") }
        statusText = messages.joined(separator: "  ")
    }

    // MARK: Display helpers

    func timecode(_ frame: Int) -> String {
        TimeFormat.timecode(frame: frame, nominalFPS: currentSession?.nominalFPS ?? 30)
    }

    var behindLiveText: String {
        guard sessionIsRecording else { return "Recording finished" }
        let seconds = Double(max(0, recordedFrames - positionFrame)) / fps
        return "\(TimeFormat.duration(seconds)) behind live"
    }

    var wallClockText: String {
        guard let session = currentSession else { return "" }
        return "Recorded at " + TimeFormat.clock(session.wallClock(forFrame: positionFrame))
    }
}
