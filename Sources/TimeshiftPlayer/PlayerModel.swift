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
    /// First frame this Player has (when it downloads from a cue instead of the beginning).
    @Published var downloadedStartFrame = 0

    /// Disk space information for the Info tab.
    struct StorageInfo {
        var freeBytes: Int64?
        var recordingBytes: Int64 = 0
        var allDownloadsBytes: Int64 = 0
        var bytesPerSecond: Double?
        var hoursLeft: Double? {
            guard let freeBytes, let bytesPerSecond, bytesPerSecond > 0 else { return nil }
            return Double(freeBytes) / bytesPerSecond / 3600
        }
    }
    @Published var storage = StorageInfo()

    /// A recording this Player has downloaded (in its cache).
    struct DownloadedRecording: Identifiable {
        let id: String
        let title: String
        let folder: URL
        let bytes: Int64
    }
    @Published var downloads: [DownloadedRecording] = []
    private var lastStorageCheck = Date.distantPast
    private var checkingStorage = false

    /// Set while asking where to start downloading a recording.
    @Published var startChoice: StartChoice?

    struct StartChoice: Identifiable {
        let session: SessionInfo
        let markers: [Marker]
        let changing: Bool       // true for "Change Start…" on the open recording
        var id: String { session.id }
    }
    @Published var recordedFrames = 0
    @Published var sessionIsRecording = false
    @Published var waitingForMedia = false
    @Published var statusText = ""
    @Published var jumpMinutes: Int = UserDefaults.standard.object(forKey: "jumpMinutes") as? Int ?? 5 {
        didSet { UserDefaults.standard.set(jumpMinutes, forKey: "jumpMinutes") }
    }

    // Markers
    @Published var markers: [Marker] = []
    @Published var presets: [MarkerPreset] = MarkerPreset.defaults {
        didSet { shortcuts.setPresets(presets) }
    }
    @Published var unsentMarkerChanges = 0

    // Captions
    @Published var captions: [Caption] = []
    @Published var activeCaption: Caption?
    @Published var unsentCaptionChanges = 0
    /// Captions drawn over the on-screen preview. Only affects this Mac's screen, never the SDI outputs.
    @Published var showPreviewCaptions = UserDefaults.standard.object(forKey: "showPreviewCaptions") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPreviewCaptions, forKey: "showPreviewCaptions") }
    }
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
    private var shortcutMonitor: ShortcutMonitor?
    let shortcuts = ShortcutStore(storageKey: "shortcuts", actions: PlayerModel.shortcutActions)

    static let shortcutActions: [ShortcutStore.Action] = [
        .init("playPause", "Play / pause", section: "Transport", default: KeyCombo(49, "Space")),
        .init("frameBack", "Back 1 frame", section: "Transport", default: KeyCombo(123, "←")),
        .init("frameForward", "Forward 1 frame", section: "Transport", default: KeyCombo(124, "→")),
        .init("back10", "Back 10 seconds", section: "Transport", default: KeyCombo(123, "←", shift: true)),
        .init("forward10", "Forward 10 seconds", section: "Transport", default: KeyCombo(124, "→", shift: true)),
        .init("goToStart", "Go to start", section: "Transport", default: KeyCombo(115, "Home")),
        .init("previousMarker", "Previous marker", section: "Transport", default: KeyCombo(33, "[")),
        .init("nextMarker", "Next marker", section: "Transport", default: KeyCombo(30, "]")),
        .init("goTo", "Go to time…", section: "Transport", default: KeyCombo(5, "G", command: true)),
        .init("behindLive", "Go to minutes behind live", section: "Transport", default: KeyCombo(37, "L", command: true)),
        .init("addMarker", "Add marker", section: "Markers", default: KeyCombo(46, "M", shift: true)),
        .init("monitor", "Audio monitor on / off (hold and press 1–8 to mute a channel)", section: "Audio monitor",
              default: KeyCombo(46, "M")),
    ]
    private let browser = RecorderBrowser()
    private var client: RecorderClient?
    private var mirror: SegmentSource?

    // Playing straight from a recordings folder (no Recorder needed)
    /// Bitfocus Companion control on port 8764.
    @Published var companionControlEnabled = UserDefaults.standard.object(forKey: "companionControl") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(companionControlEnabled, forKey: "companionControl")
            updateControlServer()
        }
    }
    @Published var companionControlStatus = ""

    /// Shares the audio being played with Live Captions on this Mac (port 8762, this Mac only).
    @Published var shareAudioWithLiveCaptions = UserDefaults.standard.object(forKey: "shareAudioWithLiveCaptions") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(shareAudioWithLiveCaptions, forKey: "shareAudioWithLiveCaptions")
            updateCaptionAudio()
        }
    }
    @Published var captionAudioStatus = ""
    let captionAudio = CaptionAudioServer()

    private func updateCaptionAudio() {
        if shareAudioWithLiveCaptions {
            captionAudio.onStatusChange = { [weak self] status in
                DispatchQueue.main.async { self?.captionAudioStatus = status }
            }
            do {
                try captionAudio.start()
            } catch {
                captionAudioStatus = "Couldn't share audio: \(error.localizedDescription)"
            }
        } else {
            captionAudio.stop()
            captionAudioStatus = "Off."
        }
    }
    private lazy var controlServer: PlayerControlServer = {
        let server = PlayerControlServer(model: self)
        server.onStatusChange = { [weak self] status in
            DispatchQueue.main.async {
                if status.hasPrefix("Sharing on port") {
                    self?.companionControlStatus = "Listening on port \(PlayerControlServer.port)."
                } else if status.contains("failed") {
                    self?.companionControlStatus = "Couldn't use port \(PlayerControlServer.port). Another app may be using it."
                }
            }
        }
        return server
    }()

    private func updateControlServer() {
        if companionControlEnabled {
            do {
                try controlServer.start()
            } catch {
                companionControlStatus = "Couldn't start Companion control: \(error.localizedDescription)"
            }
        } else {
            controlServer.stop()
            companionControlStatus = "Off."
        }
    }

    // MARK: Where a new download starts

    /// What the Player does with a recording it hasn't downloaded before.
    enum StartMode: String, CaseIterable, Identifiable {
        case immediately, waitForMarker, ask
        var id: String { rawValue }
        var title: String {
            switch self {
            case .immediately: return "Download right away, from the beginning"
            case .waitForMarker: return "Wait for a marker, then download from just before it"
            case .ask: return "Ask where to start each time"
            }
        }
    }

    @Published var startMode = StartMode(rawValue: UserDefaults.standard.string(forKey: "startMode") ?? "") ?? .ask {
        didSet { UserDefaults.standard.set(startMode.rawValue, forKey: "startMode") }
    }
    /// The marker to wait for (matched by name, ignoring case).
    @Published var startMarkerLabel = UserDefaults.standard.string(forKey: "startMarkerLabel") ?? "Walk-in" {
        didSet { UserDefaults.standard.set(startMarkerLabel, forKey: "startMarkerLabel") }
    }
    /// How far before that marker the download starts.
    @Published var startPrerollSeconds = UserDefaults.standard.object(forKey: "startPrerollSeconds") as? Int ?? 30 {
        didSet { UserDefaults.standard.set(startPrerollSeconds, forKey: "startPrerollSeconds") }
    }
    /// The recording waiting for its start marker (nothing is downloaded until it appears).
    @Published var waitingForMarkerSessionID: String?
    private var checkingMarker = false

    /// Opens a recording this Player hasn't started before, following the start setting.
    private func beginNewDownload(_ session: SessionInfo, client: RecorderClient) {
        switch startMode {
        case .ask:
            askForStart(session, client: client, changing: false)
        case .immediately:
            waitingForMarkerSessionID = nil
            openSession(session, client: client, startFrame: 0)
        case .waitForMarker:
            waitingForMarkerSessionID = session.id
            checkForStartMarker(session, client: client)
        }
    }

    /// Opens the recording once its start marker exists. Called again every few seconds while waiting.
    private func checkForStartMarker(_ session: SessionInfo, client: RecorderClient) {
        guard !checkingMarker else { return }
        checkingMarker = true
        let label = startMarkerLabel.trimmingCharacters(in: .whitespaces)
        let preroll = startPrerollSeconds
        Task {
            let markers = (try? await client.markers(sessionID: session.id)) ?? []
            let found = markers.filter { $0.label.caseInsensitiveCompare(label) == .orderedSame }
                .min { $0.frame < $1.frame }
            await MainActor.run {
                self.checkingMarker = false
                guard self.waitingForMarkerSessionID == session.id, self.client === client,
                      let found else { return }
                self.waitingForMarkerSessionID = nil
                let start = max(0, found.frame - Int((Double(preroll) * session.fps).rounded()))
                self.openSession(session, client: client, startFrame: start)
            }
        }
    }

    /// "Choose Start…" while waiting: stop waiting and pick a start by hand.
    func chooseStartInsteadOfWaiting() {
        guard let id = waitingForMarkerSessionID, let client,
              let session = sessions.first(where: { $0.id == id }) else { return }
        waitingForMarkerSessionID = nil
        askForStart(session, client: client, changing: false)
    }

    var waitingForMarkerText: String? {
        guard let id = waitingForMarkerSessionID, let session = sessions.first(where: { $0.id == id }) else { return nil }
        let before = startPrerollSeconds > 0 ? ", then downloading from \(startPrerollSeconds) s before it" : ""
        return "Waiting for the “\(startMarkerLabel)” marker on \(session.displayTitle)\(before)."
    }

    // MARK: Where a download stops, and cleaning up

    /// Stop downloading a recording at a marker (for example "Sermon end").
    @Published var stopAtEndMarker = UserDefaults.standard.bool(forKey: "stopAtEndMarker") {
        didSet {
            UserDefaults.standard.set(stopAtEndMarker, forKey: "stopAtEndMarker")
            applyEndMarker()
        }
    }
    @Published var endMarkerLabel = UserDefaults.standard.string(forKey: "endMarkerLabel") ?? "Sermon end" {
        didSet { UserDefaults.standard.set(endMarkerLabel, forKey: "endMarkerLabel") }
    }
    /// How long after the end marker the download continues.
    @Published var endPostrollSeconds = UserDefaults.standard.object(forKey: "endPostrollSeconds") as? Int ?? 30 {
        didSet { UserDefaults.standard.set(endPostrollSeconds, forKey: "endPostrollSeconds") }
    }
    /// Automatically delete downloaded video before the download start or after its end.
    @Published var autoDeleteOutsideMarkers = UserDefaults.standard.object(forKey: "autoDeleteOutsideMarkers") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoDeleteOutsideMarkers, forKey: "autoDeleteOutsideMarkers") }
    }
    /// Automatically delete downloaded recordings older than `keepDays`.
    @Published var autoDeleteOldDownloads = UserDefaults.standard.object(forKey: "autoDeleteOldDownloads") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoDeleteOldDownloads, forKey: "autoDeleteOldDownloads") }
    }
    @Published var keepDays = UserDefaults.standard.object(forKey: "keepDays") as? Int ?? 28 {
        didSet { UserDefaults.standard.set(keepDays, forKey: "keepDays") }
    }
    /// What the last clean-up did (shown in Info).
    @Published var cleanupMessage = ""
    private var lastAutoCleanup = Date.distantPast
    private var cleaningUp = false

    /// Sets the open recording's end from the end marker, once it exists (and the download has no end yet).
    private func applyEndMarker() {
        guard stopAtEndMarker, let mirror = mirror as? SegmentMirror, mirror.endPoint == nil,
              let session = currentSession else { return }
        let label = endMarkerLabel.trimmingCharacters(in: .whitespaces)
        let start = mirror.startPoint
        guard let marker = markers.filter({ $0.frame > start && $0.label.caseInsensitiveCompare(label) == .orderedSame })
            .min(by: { $0.frame < $1.frame }) else { return }
        mirror.setEnd(marker.frame + 1 + Int((Double(endPostrollSeconds) * session.fps).rounded()))
        if autoDeleteOutsideMarkers { deleteOutside(mirror) }
    }

    /// Deletes the open recording's downloaded video outside its start and end, off the main thread.
    private func deleteOutside(_ mirror: SegmentMirror) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let freed = mirror.deleteOutsideRange()
            guard freed > 0 else { return }
            DispatchQueue.main.async {
                self?.cleanupMessage = "Deleted \(TimeFormat.bytes(freed)) of video outside this recording's start and end."
                self?.lastStorageCheck = .distantPast
            }
        }
    }

    /// Deletes unused downloaded video: whole recordings older than `keepDays`, and video outside each
    /// recording's start and end. The recording that's open is never deleted. `manual` runs both rules
    /// whatever the automatic settings are.
    func cleanUpDownloads(manual: Bool = false) {
        guard !cleaningUp else { return }
        let deleteOld = manual || autoDeleteOldDownloads
        let deleteOutside = manual || autoDeleteOutsideMarkers
        guard deleteOld || deleteOutside else { return }
        cleaningUp = true
        lastAutoCleanup = Date()
        let cache = cacheRoot
        let openID = selectedSessionID
        let openMirror = mirror as? SegmentMirror
        let cutoff = Date().addingTimeInterval(-Double(max(1, keepDays)) * 86_400)
        let days = keepDays
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            var removedRecordings = 0
            var freed: Int64 = 0
            for (info, folder) in FolderSource.recordings(in: cache) {
                if info.id == openID {
                    if deleteOutside, let openMirror { freed += openMirror.deleteOutsideRange() }
                    continue
                }
                if deleteOld && info.startedAt < cutoff {
                    let size = Self.folderSize(folder)
                    if (try? fm.removeItem(at: folder)) != nil {
                        freed += size
                        removedRecordings += 1
                    }
                } else if deleteOutside {
                    freed += SegmentMirror.deleteOutsideRange(rootFolder: folder)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.cleaningUp = false
                self.lastStorageCheck = .distantPast
                if freed > 0 || manual {
                    var parts: [String] = []
                    if removedRecordings > 0 { parts.append("\(removedRecordings) recording(s) older than \(days) days") }
                    parts.append("\(TimeFormat.bytes(freed)) freed")
                    self.cleanupMessage = "Cleaned up \(TimeFormat.clock(Date())): " + parts.joined(separator: ", ") + "."
                }
            }
        }
    }

    // MARK: Download size (4K or the 1080 copy)

    /// Which copy this Player downloads. "full" is the recording's own size (4K); "1080" the smaller copy.
    enum DownloadSize: String, CaseIterable, Identifiable {
        case full
        case hd1080 = "1080"
        var id: String { rawValue }
        var title: String { self == .full ? "4K (full size)" : "1080 (smaller download)" }
        /// What the Recorder calls this copy (nil for the full size).
        var rendition: String? { self == .full ? nil : Timeshift.hd1080Rendition }
    }

    /// This venue's choice, used for every recording unless one is switched by hand.
    @Published var defaultDownloadSize = DownloadSize(rawValue: UserDefaults.standard.string(forKey: "downloadSize") ?? "") ?? .full {
        didSet {
            guard oldValue != defaultDownloadSize else { return }
            UserDefaults.standard.set(defaultDownloadSize.rawValue, forKey: "downloadSize")
            // Apply it to the open recording too, unless that one was switched by hand.
            if let session = currentSession, !folderMode, savedSize(for: session.id) == nil {
                reopenCurrent()
            }
        }
    }

    /// The copy being played right now (shown next to the recording picker).
    @Published var playingSize: DownloadSize = .full

    /// The copy to use for a recording: its own choice if it was switched by hand, otherwise this
    /// venue's default. Falls back to the full size if the recording has no 1080 copy.
    func downloadSize(for session: SessionInfo) -> DownloadSize {
        let wanted = savedSize(for: session.id) ?? defaultDownloadSize
        return wanted == .hd1080 && !session.has1080Copy ? .full : wanted
    }

    /// Switches the open recording to the other copy (remembered for that recording only).
    func setSize(_ size: DownloadSize) {
        guard let session = currentSession, !folderMode, size != playingSize else { return }
        if size == defaultDownloadSize {
            try? FileManager.default.removeItem(at: sizeURL(session.id))
        } else if let data = try? JSONEncoder().encode(["size": size.rawValue]) {
            try? FileManager.default.createDirectory(at: sizeURL(session.id).deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: sizeURL(session.id), options: .atomic)
        }
        reopenCurrent()
    }

    private func sizeURL(_ id: String) -> URL {
        cacheRoot.appendingPathComponent(id, isDirectory: true).appendingPathComponent("size.json")
    }

    /// The size picked by hand for this recording, if any.
    private func savedSize(for id: String) -> DownloadSize? {
        guard let data = try? Data(contentsOf: sizeURL(id)),
              let value = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return value["size"].flatMap(DownloadSize.init(rawValue:))
    }

    /// Reopens the current recording (for example with the other copy) at the same position.
    private func reopenCurrent() {
        guard let client, let session = currentSession, !folderMode else { return }
        let position = positionFrame
        let wasPlaying = isPlaying
        let start = SegmentMirror.savedStart(cacheRoot: cacheRoot, sessionID: session.id) ?? position
        openSession(session, client: client, startFrame: start)
        if position != start {
            // Not clamped to what's downloaded: the other copy may still be catching up to here.
            positionFrame = position
            engine?.seek(to: position)
        }
        if wasPlaying { togglePlay() }
    }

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
        shortcuts.setPresets(presets)
        shortcutMonitor = ShortcutMonitor(store: shortcuts, chordAction: "monitor",
                                          perform: { [weak self] in self?.performShortcut($0) ?? false },
                                          onChord: { [weak self] channel in self?.toggleMonitorChannel(channel - 1) })
        updateControlServer()
        updateCaptionAudio()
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
        waitingForMarkerSessionID = nil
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
                // The Recorder's presets, for choosing the start marker before anything is open.
                let recorderPresets = try? await client.presets()
                await MainActor.run {
                    if let recorderPresets, !recorderPresets.isEmpty, self.markerSync == nil { self.presets = recorderPresets }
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
                if let waiting = self.waitingForMarkerSessionID,
                   let session = list.first(where: { $0.id == waiting }) {
                    self.checkForStartMarker(session, client: client)
                }
                if let current = self.currentSession, let newest = list.first {
                    self.newerSessionAvailable = newest.startedAt > current.startedAt
                } else if self.selectedSessionID == nil, self.startChoice == nil, self.waitingForMarkerSessionID == nil,
                          let newest = list.first, !self.declinedStart.contains(newest.id) {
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
        // Use the start chosen earlier for this recording, or ask.
        if let saved = SegmentMirror.savedStart(cacheRoot: cacheRoot, sessionID: id) {
            waitingForMarkerSessionID = nil
            openSession(session, client: client, startFrame: saved)
        } else {
            beginNewDownload(session, client: client)
        }
    }

    private func askForStart(_ session: SessionInfo, client: RecorderClient, changing: Bool) {
        guard startChoice?.session.id != session.id else { return }
        Task {
            let markers = (try? await client.markers(sessionID: session.id)) ?? []
            let fresh = (try? await client.session(id: session.id)) ?? session
            await MainActor.run {
                self.startChoice = StartChoice(session: fresh, markers: markers.sorted { $0.frame < $1.frame },
                                               changing: changing)
            }
        }
    }

    /// "Change Start…": pick a new download start for the open recording.
    func changeStart() {
        guard !folderMode, let client, let session = currentSession else { return }
        askForStart(session, client: client, changing: true)
    }

    /// Called by the start chooser.
    func chooseStart(_ frame: Int) {
        guard let choice = startChoice, let client else { return }
        startChoice = nil
        if choice.changing, let mirror = mirror as? SegmentMirror, choice.session.id == selectedSessionID {
            mirror.setStart(frame)
            seek(to: frame)
            if autoDeleteOutsideMarkers { deleteOutside(mirror) }
        } else {
            openSession(choice.session, client: client, startFrame: frame)
        }
    }

    func cancelStartChoice() {
        if let choice = startChoice, !choice.changing { declinedStart.insert(choice.session.id) }
        startChoice = nil
    }

    /// Recordings the user chose not to open, so they aren't offered again automatically.
    private var declinedStart: Set<String> = []

    private func openSession(_ session: SessionInfo, client: RecorderClient, startFrame: Int) {
        let id = session.id
        let restartOutput = outputActive
        closeSession()
        selectedSessionID = id
        newerSessionAvailable = false
        var size = downloadSize(for: session)
        // The 1080 copy plays out in the matching 1080 mode. Without one, use the full size.
        let hdOutput = size == .hd1080 ? session.as1080Output() : nil
        if hdOutput == nil { size = .full }
        let mirror = SegmentMirror(client: client, session: session, cacheRoot: cacheRoot, startFrame: startFrame,
                                   rendition: size.rendition)
        playingSize = size
        mirror.start()
        if autoDeleteOutsideMarkers { deleteOutside(mirror) }
        let engine = PlaybackEngine(session: hdOutput ?? session, mirror: mirror, preview: preview)
        engine.start(at: startFrame)
        let markerSync = MarkerSync(client: client, sessionID: session.id, cacheFolder: mirror.rootFolder)
        markerSync.start()
        self.markerSync = markerSync
        let captionSync = CaptionSync(client: client, sessionID: session.id, cacheFolder: mirror.rootFolder)
        captionSync.start()
        self.captionSync = captionSync
        let monitor = audioMonitor
        let captionAudio = self.captionAudio
        engine.onAudio = { [weak monitor] audio in
            monitor?.push(audio)
            captionAudio.push(audio)
        }
        engine.setCaptionStyle(captionStyle)
        engine.setBurnIn(burnInCaptions)
        engine.setCaptions(captionSync.snapshot.captions)
        self.mirror = mirror
        self.engine = engine
        isPlaying = false
        positionFrame = startFrame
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
        waitingForMarkerSessionID = nil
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
        // Downloaded copies follow the size setting; other folders play the full size when they have it.
        let prefer1080 = playingDownloads && (savedSize(for: id) ?? defaultDownloadSize) == .hd1080
        guard let folder = localFolders[id], let source = FolderSource(folder: folder, prefer1080: prefer1080) else { return }
        let session = source.snapshot.session
        // The 1080 copy plays out in the matching 1080 mode.
        let outputSession = source.isPlaying1080 ? session.as1080Output() : nil
        if source.isPlaying1080 && outputSession == nil {
            connectionStatus = "Can't play this 1080 copy: no 1080 output mode matches \(session.formatName)."
            return
        }
        playingSize = source.isPlaying1080 ? .hd1080 : .full
        let restartOutput = outputActive
        closeSession()
        selectedSessionID = id
        newerSessionAvailable = false
        source.start()
        let engine = PlaybackEngine(session: outputSession ?? session, mirror: source, preview: preview)
        engine.start(at: 0)
        let monitor = audioMonitor
        let captionAudio = self.captionAudio
        engine.onAudio = { [weak monitor] audio in
            monitor?.push(audio)
            captionAudio.push(audio)
        }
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
        return TimeInput.frame(from: text, session: session)
    }

    func goBehindLive() {
        let target = recordedFrames - Int(Double(jumpMinutes) * 60 * fps)
        seek(to: max(0, target))
    }

    func seek(to frame: Int) {
        guard let engine else { return }
        let limit = max(downloadedStartFrame, downloadedFrames - 1)
        let target = min(max(downloadedStartFrame, frame), limit)
        positionFrame = target
        engine.seek(to: target)
    }

    // MARK: Markers

    /// Adds a marker at the playhead, or at `frame` when given (Companion's offset).
    func addMarker(label: String, color: String, frame: Int? = nil) {
        guard canEdit else { return }
        let at = max(0, frame ?? positionFrame)
        if let annotations {
            annotations.addMarker(Marker(frame: at, label: label, color: MarkerColor.normalized(color),
                                         author: MachineIdentity.name, authorID: MachineIdentity.id))
            markers = annotations.markers
            return
        }
        markerSync?.addMarker(label: label, color: color, frame: at)
        refreshMarkers()
    }

    /// A preset by id, by number (1 = first) or by name, like the Recorder's /api/markers/add.
    func preset(matching key: String) -> MarkerPreset? {
        if let byID = presets.first(where: { $0.id == key }) { return byID }
        if let number = Int(key), number >= 1, number <= presets.count { return presets[number - 1] }
        return presets.first { $0.label.caseInsensitiveCompare(key) == .orderedSame }
    }

    func addMarker(preset: MarkerPreset) { addMarker(label: preset.label, color: preset.color) }

    func editMarker(_ marker: Marker, label: String, frame: Int) {
        guard canEdit, marker.authorID == MachineIdentity.id else { return }
        if let annotations {
            annotations.editMarker(id: marker.id, label: label, frame: frame)
            markers = annotations.markers
            return
        }
        markerSync?.edit(marker, label: label, frame: frame)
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
        if snapshot.markers != markers {
            markers = snapshot.markers
            applyEndMarker()
        }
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
        case recordingStart, playhead, timeOfDay, captionsStartMarker
    }

    /// The "Captions start" marker an SRT lines up with: the latest one at or before the playhead,
    /// otherwise the first one. The Recorder adds it where its live captioning begins.
    var captionsStartMarker: Marker? {
        let found = markers.filter { $0.label.caseInsensitiveCompare("Captions start") == .orderedSame }
            .sorted { $0.frame < $1.frame }
        return found.last { $0.frame <= positionFrame } ?? found.first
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
        case .captionsStartMarker:
            guard let marker = captionsStartMarker else { return "This recording has no “Captions start” marker." }
            zeroSeconds = Double(marker.frame) / session.fps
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

    // MARK: Storage

    /// Measures free space and folder sizes every 5 seconds, off the main thread.
    private func refreshStorageIfNeeded() {
        guard !checkingStorage, Date().timeIntervalSince(lastStorageCheck) > 5 else { return }
        checkingStorage = true
        lastStorageCheck = Date()
        let folder = mirror?.folder
        let cache = cacheRoot
        let session = currentSession
        let span = max(0, downloadedFrames - downloadedStartFrame)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var info = StorageInfo()
            let volumeURL = folder ?? cache
            let values = try? volumeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            info.freeBytes = values?.volumeAvailableCapacityForImportantUsage
            if let folder {
                info.recordingBytes = Self.folderSize(folder)
                // The full-size folder also holds the 1080 subfolder; don't count it.
                if folder.lastPathComponent != Timeshift.hd1080Rendition {
                    info.recordingBytes -= Self.folderSize(folder.appendingPathComponent(Timeshift.hd1080Rendition))
                }
            }
            info.allDownloadsBytes = Self.folderSize(cache)
            let found = FolderSource.recordings(in: cache).map {
                DownloadedRecording(id: $0.info.id, title: $0.info.displayTitle.replacingOccurrences(of: " (recording)", with: ""),
                                    folder: $0.folder, bytes: Self.folderSize($0.folder))
            }
            if let session {
                let seconds = Double(span) / session.fps
                if seconds > 10, info.recordingBytes > 0 {
                    info.bytesPerSecond = Double(info.recordingBytes) / seconds
                } else {
                    // Not enough downloaded yet: assume the recording's maximum data rate.
                    info.bytesPerSecond = Double(session.videoBitrate + 48_000 * (session.audioBitsPerSample ?? 24) * session.audioChannels) / 8
                }
            }
            DispatchQueue.main.async {
                self?.storage = info
                self?.downloads = found
                self?.checkingStorage = false
            }
        }
    }

    /// True if this downloaded recording is the one playing right now.
    func isOpen(_ download: DownloadedRecording) -> Bool {
        guard download.id == selectedSessionID else { return false }
        return !folderMode || playingDownloads
    }

    /// Permanently deletes a downloaded copy (the Recorder still has the original).
    func deleteDownload(_ download: DownloadedRecording) {
        if isOpen(download) {
            closeSession()
            selectedSessionID = nil
        }
        declinedStart.insert(download.id)    // don't immediately offer it again
        try? FileManager.default.removeItem(at: download.folder)
        downloads.removeAll { $0.id == download.id }
        if playingDownloads, let root = folderRoot {
            let found = FolderSource.recordings(in: root)
            localFolders = Dictionary(found.map { ($0.info.id, $0.folder) }, uniquingKeysWith: { first, _ in first })
            sessions = found.map(\.info)
        }
        lastStorageCheck = .distantPast      // refresh the numbers right away
    }

    private static func folderSize(_ url: URL) -> Int64 {
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey],
                                                         options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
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

    /// Runs a keyboard shortcut (see Settings → Shortcuts). Returns false if it didn't apply.
    private func performShortcut(_ id: String) -> Bool {
        switch id {
        case "playPause": togglePlay()
        case "frameBack": step(-1)
        case "frameForward": step(1)
        case "back10": jump(seconds: -10)
        case "forward10": jump(seconds: 10)
        case "goToStart": goToStart()
        case "previousMarker": previousMarker()
        case "nextMarker": nextMarker()
        case "goTo": goToFocusRequest += 1
        case "behindLive": goBehindLive()
        case "addMarker": addMarker(label: "Marker", color: "blue")
        case "monitor": monitorEnabled.toggle()
        default:
            guard id.hasPrefix("preset."), let preset = presets.first(where: { "preset.\($0.id)" == id }) else { return false }
            addMarker(preset: preset)
        }
        return true
    }

    // MARK: Periodic update

    private func tick() {
        monitorLevels = audioMonitor.takeLevels()
        refreshStorageIfNeeded()
        // Automatic clean-up: shortly after launch, then every hour.
        if Date().timeIntervalSince(lastAutoCleanup) > 3600 { cleanUpDownloads() }
        guard let engine, let mirror else {
            statusText = client == nil ? "" : (waitingForMarkerText ?? "Choose a recording.")
            return
        }
        refreshMarkers()
        let snapshot = mirror.snapshot
        positionFrame = engine.displayedFrame
        refreshCaptions()
        downloadedFrames = snapshot.localFrames
        downloadedStartFrame = snapshot.localStartFrame
        recordedFrames = max(snapshot.session.recordedFrames, snapshot.remoteFrames)
        sessionIsRecording = snapshot.session.isRecording
        waitingForMedia = engine.isWaitingForMedia && isPlaying
        if outputActive {
            outputStatus = "Playing out on \(engine.outputName)" + (engine.lateFrames > 0 ? "  ·  \(engine.lateFrames) late frames" : "")
        }

        var messages: [String] = []
        if let waiting = waitingForMarkerText { messages.append(waiting) }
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
