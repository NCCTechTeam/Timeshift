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

    let preview = PreviewSink()
    private var markerSync: MarkerSync?
    private var keyMonitor: KeyMonitor?
    private let browser = RecorderBrowser()
    private var client: RecorderClient?
    private var mirror: SegmentMirror?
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
        browser.onChange = { [weak self] found in
            guard let self else { return }
            self.recorders = found
            if self.client == nil, !self.autoConnectAttempted, let first = found.first {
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
                    self.connectionStatus = "Couldn't connect to \(url.host ?? url.absoluteString): \(error.localizedDescription)"
                }
            }
        }
    }

    private func refreshSessions() {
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
        self.mirror = mirror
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
        engine = nil
        mirror = nil
        markerSync = nil
        markers = []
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
        do {
            try engine.startOutput(deviceID: selectedOutputID)
            outputActive = true
            outputStatus = "Playing out on \(engine.outputName)"
            activity.begin("Playing out SDI")
        } catch {
            outputActive = false
            outputStatus = error.localizedDescription
        }
    }

    func stopOutput() {
        engine?.stopOutput()
        outputActive = false
        outputStatus = "Preview only"
        activity.end()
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
        markerSync?.addMarker(label: label, color: color, frame: positionFrame)
        refreshMarkers()
    }

    func addMarker(preset: MarkerPreset) { addMarker(label: preset.label, color: preset.color) }

    func renameMarker(_ marker: Marker, to label: String) {
        markerSync?.rename(marker, to: label)
        refreshMarkers()
    }

    func deleteMarker(_ marker: Marker) {
        markerSync?.delete(marker)
        refreshMarkers()
    }

    func createPreset(label: String, color: String) {
        markerSync?.createPreset(label: label, color: color)
        refreshMarkers()
    }

    func deletePreset(_ preset: MarkerPreset) {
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
        guard let markerSync else { return }
        let snapshot = markerSync.snapshot
        if snapshot.markers != markers { markers = snapshot.markers }
        if snapshot.presets != presets { presets = snapshot.presets }
        if snapshot.unsent != unsentMarkerChanges { unsentMarkerChanges = snapshot.unsent }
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
        guard let engine, let mirror else {
            statusText = client == nil ? "" : "Choose a recording."
            return
        }
        refreshMarkers()
        let snapshot = mirror.snapshot
        positionFrame = engine.displayedFrame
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
        if waitingForMedia { messages.append("Caught up with the recording. Holding the last frame until more arrives.") }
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
