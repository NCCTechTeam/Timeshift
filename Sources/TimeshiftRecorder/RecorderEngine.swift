import Foundation
import AppKit
import CoreMedia
import CoreVideo
import DeckLinkBridge
import TimeshiftCore

/// State for one recording in progress. Touched from the capture thread.
private final class ActiveRecording {
    let sessionID: String
    let encoder: HEVCEncoder
    let segmenter: Segmenter
    let framesPerSegment: Int
    var nextFrameIndex = 0
    var droppedFrames = 0

    init(sessionID: String, encoder: HEVCEncoder, segmenter: Segmenter, framesPerSegment: Int) {
        self.sessionID = sessionID
        self.encoder = encoder
        self.segmenter = segmenter
        self.framesPerSegment = framesPerSegment
    }
}

final class RecorderEngine: NSObject, ObservableObject, DLCaptureDelegate {
    // MARK: Published UI state
    @Published var devices: [DLDeviceInfo] = []
    @Published var selectedDeviceID: String = "" {
        didSet { if oldValue != selectedDeviceID { UserDefaults.standard.set(selectedDeviceID, forKey: "inputDevice"); restartCapture() } }
    }
    @Published var driverMessage = ""
    @Published var formatText = "No input"
    @Published var hasSignal = false
    @Published var timecode = "--:--:--:--"
    @Published var audioLevels: [Float] = Array(repeating: -90, count: Timeshift.storedAudioChannels)
    @Published var isRecording = false
    @Published var isStopping = false
    @Published var recordingID: String?
    @Published var elapsedText = "0:00:00"
    @Published var droppedFrames = 0
    @Published var segmentsWritten = 0
    @Published var statusMessage = ""
    @Published var serverStatus = "Starting network sharing…"
    @Published var connectedPlayers = 0
    @Published var freeSpaceText = ""
    @Published var sessions: [SessionInfo] = []
    @Published var markers: [Marker] = []
    @Published var presets: [MarkerPreset] = []
    @Published var markerSession: SessionInfo?
    @Published var preset: EncodingPreset = EncodingPreset(rawValue: UserDefaults.standard.string(forKey: "encodingPreset") ?? "") ?? .qualityHigh {
        didSet { UserDefaults.standard.set(preset.rawValue, forKey: "encodingPreset") }
    }
    @Published var encoderMode = ""
    @Published var averageBitrateText = ""
    @Published private(set) var recordingRoot: URL

    @Published var currentSizeText = ""
    /// Name for the next recording; becomes part of its folder name.
    @Published var recordingName = UserDefaults.standard.string(forKey: "recordingName") ?? "" {
        didSet { UserDefaults.standard.set(recordingName, forKey: "recordingName") }
    }

    // Audio monitoring of the incoming SDI (local only; doesn't affect the recording)
    let audioMonitor = AudioMonitor()
    @Published var monitorMuted: [Bool] = (UserDefaults.standard.array(forKey: "monitorMuted") as? [Bool])
        ?? Array(repeating: false, count: Timeshift.deckLinkAudioChannels) {
        didSet {
            UserDefaults.standard.set(monitorMuted, forKey: "monitorMuted")
            audioMonitor.setMuted(monitorMuted)
        }
    }
    @Published var monitorEnabled = UserDefaults.standard.bool(forKey: "monitorEnabled") {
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
    private(set) var store: SessionStore

    // MARK: Private
    private var capture: DLCapture?
    private var server: HTTPServer?
    private let recordingLock = NSLock()
    private var active: ActiveRecording?
    private var currentFormat: DLVideoFormat?
    private var lastTimecode: String?
    private var uiTimer: Timer?
    private var recordingStartedAt: Date?
    private let activity = ActivityToken()
    private var frameCounter = 0
    private let meterLock = NSLock()
    private var peakLevels = [Int32](repeating: 0, count: Timeshift.storedAudioChannels)
    private var signalPresent = false
    private let statsLock = NSLock()
    private var bytesWritten: Int64 = 0
    private var framesWritten = 0
    private var recordingFPS = 30.0
    private var recordingEncoderMode = ""
    private var keyMonitor: KeyMonitor?
    private var freeBytes: Int64?
    private var lastFreeSpaceCheck = Date.distantPast
    private var checkingFreeSpace = false
    private let authorName = Host.current().localizedName ?? "Recorder"

    override init() {
        let defaultRoot = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Timeshift Recordings", isDirectory: true)
        let savedPath = UserDefaults.standard.string(forKey: "recordingRoot")
        let root = savedPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultRoot
        recordingRoot = root
        store = SessionStore(root: root)
        super.init()
        audioMonitor.setMuted(monitorMuted)
        audioMonitor.setEnabled(monitorEnabled)
        audioMonitor.setMono(monitorMono)
        audioMonitor.volume = Float(monitorVolume)
        sessions = store.allSessions()
        selectedDeviceID = UserDefaults.standard.string(forKey: "inputDevice") ?? ""
        refreshDevices()
        startServer()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        keyMonitor = KeyMonitor { [weak self] characters, _, _ in
            guard let self, self.isRecording else { return false }
            if characters == "m" {
                self.addMarker(label: "Marker", color: "blue")
                return true
            }
            if let number = Int(characters), number >= 1, number <= self.presets.count {
                self.addMarker(preset: self.presets[number - 1])
                return true
            }
            return false
        }
    }

    // MARK: Devices & capture

    func refreshDevices() {
        guard DLDeckLink.isDriverInstalled() else {
            driverMessage = "Blackmagic Desktop Video isn't installed. Install it from blackmagicdesign.com/support."
            devices = []
            return
        }
        driverMessage = "Desktop Video \(DLDeckLink.driverVersion() ?? "")"
        devices = DLDeckLink.devices().filter { $0.supportsCapture }
        if !devices.contains(where: { $0.identifier == selectedDeviceID }) {
            selectedDeviceID = devices.first?.identifier ?? ""
        } else if capture == nil {
            restartCapture()
        }
    }

    private func restartCapture() {
        guard !isRecording else { return }
        capture?.stop()
        capture = nil
        currentFormat = nil
        formatText = "No input"
        hasSignal = false
        guard !selectedDeviceID.isEmpty, let newCapture = DLCapture(deviceIdentifier: selectedDeviceID) else { return }
        newCapture.delegate = self
        do {
            try newCapture.start(withAudioChannels: Timeshift.deckLinkAudioChannels)
            capture = newCapture
            statusMessage = ""
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    // MARK: DLCaptureDelegate (DeckLink thread)

    func captureDidChangeFormat(_ format: DLVideoFormat) {
        recordingLock.lock()
        let changedWhileRecording = active != nil && currentFormat != nil &&
            (currentFormat!.displayMode != format.displayMode)
        currentFormat = format
        recordingLock.unlock()
        DispatchQueue.main.async {
            self.formatText = "\(format.name)  ·  \(format.width)×\(format.height)"
            if changedWhileRecording {
                self.statusMessage = "The input format changed to \(format.name), so recording was stopped. Press Record to start a new recording."
                self.stopRecording()
            }
        }
    }

    func captureDidReportError(_ message: String) {
        DispatchQueue.main.async { self.statusMessage = message }
    }

    func captureDidReceiveFrame(_ pixelBuffer: CVPixelBuffer, hasSignal: Bool, timecode: String?,
                                audio: UnsafePointer<Int32>?, audioSampleFrames: Int, audioChannels: Int) {
        // Keep SDI channels 1-8 as packed 24-bit little-endian. DeckLink delivers 24-bit audio
        // left-justified in 32-bit words, so the low byte is always zero and is dropped.
        let stored = Timeshift.storedAudioChannels
        let sampleFrames = audio == nil ? 0 : audioSampleFrames
        var audioData = Data(count: sampleFrames * stored * 3)
        var peaks = [Int32](repeating: 0, count: stored)
        if let audio, sampleFrames > 0 {
            audioData.withUnsafeMutableBytes { raw in
                let destination = raw.bindMemory(to: UInt8.self)
                for i in 0..<sampleFrames {
                    for c in 0..<stored {
                        let sample = c < audioChannels ? audio[i * audioChannels + c] : 0
                        let bits = UInt32(bitPattern: sample)
                        let offset = (i * stored + c) * 3
                        destination[offset] = UInt8(truncatingIfNeeded: bits >> 8)
                        destination[offset + 1] = UInt8(truncatingIfNeeded: bits >> 16)
                        destination[offset + 2] = UInt8(truncatingIfNeeded: bits >> 24)
                        let magnitude = sample == Int32.min ? Int32.max : abs(sample)
                        if magnitude > peaks[c] { peaks[c] = magnitude }
                    }
                }
            }
        }

        if let audio, sampleFrames > 0, audioChannels == Timeshift.deckLinkAudioChannels {
            audioMonitor.push(Array(UnsafeBufferPointer(start: audio, count: sampleFrames * audioChannels)))
        }

        meterLock.lock()
        for c in 0..<stored where peaks[c] > peakLevels[c] { peakLevels[c] = peaks[c] }
        signalPresent = hasSignal
        lastTimecode = timecode
        meterLock.unlock()

        recordingLock.lock()
        if let active {
            if active.encoder.framesInFlight > 45 {
                // The encoder can't keep up; drop rather than stall the capture card.
                active.droppedFrames += 1
            } else {
                let frame = CapturedFrame(frameIndex: active.nextFrameIndex, audio: audioData,
                                          audioSampleFrames: sampleFrames)
                let forceKey = active.nextFrameIndex % active.framesPerSegment == 0
                active.nextFrameIndex += 1
                active.encoder.encode(pixelBuffer, frame: frame, forceKeyFrame: forceKey)
            }
        }
        recordingLock.unlock()

        frameCounter += 1
        if frameCounter % 2 == 0 { preview.submit(pixelBuffer) }
    }

    // MARK: Recording

    func startRecording() {
        guard !isRecording, !isStopping else { return }
        recordingLock.lock()
        let format = currentFormat
        recordingLock.unlock()
        guard let format else {
            statusMessage = "No input signal. Connect SDI and wait for the format to appear."
            return
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let now = Date()
        let name = RecordingName.sanitized(recordingName)
        var id = formatter.string(from: now) + (name.isEmpty ? "" : " - \(name)")
        if FileManager.default.fileExists(atPath: store.folder(for: id).path) { id += " (2)" }
        let fps = Double(format.timeScale) / Double(format.frameDuration)
        let framesPerSegment = max(1, Int(fps.rounded())) * Timeshift.segmentSeconds
        let bitrate = preset.ceilingBitrate

        meterLock.lock()
        let startTimecode = lastTimecode
        meterLock.unlock()

        let info = SessionInfo(id: id, name: name.isEmpty ? nil : name, startedAt: now, formatName: format.name, displayMode: format.displayMode,
                               width: format.width, height: format.height,
                               frameDuration: format.frameDuration, timeScale: format.timeScale,
                               audioChannels: Timeshift.storedAudioChannels, framesPerSegment: framesPerSegment,
                               videoBitrate: bitrate, isRecording: true, startTimecode: startTimecode)
        do {
            try store.create(info)
            let encoder = try HEVCEncoder(width: format.width, height: format.height,
                                          frameDuration: format.frameDuration, timeScale: format.timeScale,
                                          preset: preset)
            let segmenter = try Segmenter(folder: store.folder(for: id), framesPerSegment: framesPerSegment,
                                          frameDuration: format.frameDuration, timeScale: format.timeScale)
            segmenter.onSegmentFinished = { [weak self] segment in
                guard let self else { return }
                self.store.addSegment(id, segment)
                self.statsLock.withLock {
                    self.bytesWritten += segment.byteCount
                    self.framesWritten += segment.frameCount
                }
                DispatchQueue.main.async { self.segmentsWritten += 1 }
            }
            segmenter.onError = { [weak self] message in
                DispatchQueue.main.async { self?.statusMessage = message }
            }
            encoder.onEncoded = { sampleBuffer, frame in
                segmenter.append(video: sampleBuffer, frame: frame)
            }
            recordingEncoderMode = encoder.modeDescription
            recordingLock.lock()
            active = ActiveRecording(sessionID: id, encoder: encoder, segmenter: segmenter,
                                     framesPerSegment: framesPerSegment)
            recordingLock.unlock()
        } catch {
            statusMessage = error.localizedDescription
            return
        }

        statsLock.withLock {
            bytesWritten = 0
            framesWritten = 0
            recordingFPS = fps
        }
        encoderMode = recordingEncoderMode
        averageBitrateText = ""
        activity.begin("Recording SDI input")
        recordingStartedAt = now
        recordingID = id
        isRecording = true
        segmentsWritten = 0
        droppedFrames = 0
        statusMessage = ""
        sessions = store.allSessions()
    }

    func stopRecording() {
        recordingLock.lock()
        let finished = active
        active = nil
        recordingLock.unlock()
        guard let finished else { return }

        isRecording = false
        isStopping = true
        let id = finished.sessionID
        let frames = finished.nextFrameIndex
        var closed = false   // main thread only

        // Normal path: flush the encoder and write the last segment.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            finished.encoder.finish()
            finished.segmenter.finish {
                guard let self, !closed else { return }
                closed = true
                self.closeSession(id, recordedFrames: frames, message: nil)
            }
        }

        // Safety net: if finishing hangs, keep every segment already written and drop the unfinished one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !closed else { return }
            closed = true
            self.discardUnfinishedSegments(id)
            let kept = self.store.session(id)?.publishedFrames ?? 0
            self.closeSession(id, recordedFrames: kept,
                              message: "Stopping took too long, so the last unfinished segment was discarded. Everything before it was kept.")
        }
    }

    private func closeSession(_ id: String, recordedFrames: Int, message: String?) {
        store.update(id) {
            $0.isRecording = false
            $0.endedAt = Date()
            $0.recordedFrames = recordedFrames
        }
        isStopping = false
        recordingID = nil
        activity.end()
        sessions = store.allSessions()
        if let message { statusMessage = message }
    }

    /// Deletes half-written segment files (they're never shared or played).
    private func discardUnfinishedSegments(_ id: String) {
        let folder = store.folder(for: id)
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasSuffix(".writing.mov") {
            try? fm.removeItem(at: file)
        }
    }

    // MARK: Markers

    /// Adds a marker at the live point of the recording in progress.
    func addMarker(label: String, color: String) {
        recordingLock.lock()
        let target = active.map { ($0.sessionID, $0.nextFrameIndex) }
        recordingLock.unlock()
        guard let target else { return }
        store.addMarker(sessionID: target.0, label: label, color: color, frame: target.1, author: authorName,
                        authorID: MachineIdentity.id)
        refreshMarkers()
    }

    func addMarker(preset: MarkerPreset) { addMarker(label: preset.label, color: preset.color) }

    /// The Recorder can rename its own markers and those added from Companion.
    func canRename(_ marker: Marker) -> Bool {
        marker.authorID == nil || marker.authorID == MachineIdentity.id
    }

    func renameMarker(_ marker: Marker, to label: String) {
        guard let id = markerSession?.id, canRename(marker) else { return }
        store.updateMarker(sessionID: id, id: marker.id, label: label, color: nil, frame: nil)
        refreshMarkers()
    }

    func deleteMarker(_ marker: Marker) {
        guard let id = markerSession?.id else { return }
        store.deleteMarker(sessionID: id, id: marker.id)
        refreshMarkers()
    }

    func createPreset(label: String, color: String) {
        store.addPreset(label: label, color: color)
        refreshMarkers()
    }

    func deletePreset(_ preset: MarkerPreset) {
        store.deletePreset(id: preset.id)
        refreshMarkers()
    }

    /// Shows the markers of the recording in progress (or the newest recording).
    private func refreshMarkers() {
        let id = recordingID ?? store.defaultSessionID()
        let session = id.flatMap { store.session($0) }
        let newMarkers = id.map { store.markers($0) } ?? []
        let newPresets = store.allPresets()
        if session?.id != markerSession?.id || session?.isRecording != markerSession?.isRecording { markerSession = session }
        if newMarkers != markers { markers = newMarkers }
        if newPresets != presets { presets = newPresets }
    }

    /// The free-space query is slow, so run it every few seconds, off the main thread.
    private func refreshFreeSpaceIfNeeded() {
        guard !checkingFreeSpace, Date().timeIntervalSince(lastFreeSpaceCheck) > 5 else { return }
        checkingFreeSpace = true
        lastFreeSpaceCheck = Date()
        let url = recordingRoot
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            let free = values?.volumeAvailableCapacityForImportantUsage
            DispatchQueue.main.async {
                self?.freeBytes = free
                self?.checkingFreeSpace = false
            }
        }
    }

    // MARK: Audio monitor

    func toggleMonitorChannel(_ channel: Int) {
        guard channel >= 0, channel < monitorMuted.count else { return }
        monitorMuted[channel].toggle()
    }

    func soloMonitorChannel(_ channel: Int) {
        guard channel >= 0, channel < monitorMuted.count else { return }
        monitorMuted = MonitorMutes.solo(monitorMuted, channel: channel)
    }

    func setAllMonitorChannels(on: Bool) {
        monitorMuted = Array(repeating: !on, count: monitorMuted.count)
    }

    // MARK: Recording folder

    func chooseRecordingFolder() {
        guard !isRecording, !isStopping else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.directoryURL = recordingRoot
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "recordingRoot")
        recordingRoot = url
        store = SessionStore(root: url)
        sessions = store.allSessions()
        startServer()
    }

    func revealRecordings() {
        NSWorkspace.shared.activateFileViewerSelecting([recordingRoot])
    }

    // MARK: Network

    private func startServer() {
        server?.stop()
        let store = self.store
        let name = Host.current().localizedName ?? "Timeshift Recorder"
        let server = HTTPServer(serviceName: name) { request in store.handle(request) }
        server.onStatusChange = { [weak self] status in
            DispatchQueue.main.async { self?.serverStatus = status }
        }
        do {
            try server.start()
            self.server = server
        } catch {
            serverStatus = "Network sharing failed: \(error.localizedDescription)"
        }
    }

    // MARK: Periodic UI update

    private func tick() {
        refreshMarkers()
        meterLock.lock()
        let peaks = peakLevels
        peakLevels = [Int32](repeating: 0, count: Timeshift.storedAudioChannels)
        let signal = signalPresent
        let tc = lastTimecode
        meterLock.unlock()

        audioLevels = peaks.map { peak in
            peak <= 0 ? -90 : max(-90, 20 * log10(Float(peak) / Float(Int32.max)))
        }
        hasSignal = signal && capture != nil
        timecode = tc ?? "--:--:--:--"
        connectedPlayers = server?.activeConnections ?? 0

        if isRecording, let started = recordingStartedAt {
            elapsedText = TimeFormat.duration(Date().timeIntervalSince(started))
            recordingLock.lock()
            let frames = active?.nextFrameIndex ?? 0
            let dropped = active?.droppedFrames ?? 0
            let id = active?.sessionID
            recordingLock.unlock()
            droppedFrames = dropped
            if let id { store.update(id) { $0.recordedFrames = frames } }
        }

        refreshFreeSpaceIfNeeded()
        if let free = freeBytes {
            // Use the measured rate while recording; otherwise assume the worst case (the ceiling).
            let (bytes, frames, fps) = statsLock.withLock { (bytesWritten, framesWritten, recordingFPS) }
            var bytesPerSecond = Double(preset.ceilingBitrate + 48_000 * 24 * Timeshift.storedAudioChannels) / 8
            var qualifier = "at least"
            if isRecording, frames > 0 {
                bytesPerSecond = Double(bytes) / (Double(frames) / fps)
                qualifier = "about"
                averageBitrateText = String(format: "Average %.0f Mbps (video + audio)", bytesPerSecond * 8 / 1_000_000)
            }
            if isRecording || isStopping || bytes > 0 {
                currentSizeText = (isRecording || isStopping ? "This recording: " : "Last recording: ") + TimeFormat.bytes(bytes)
            }
            let hours = Double(free) / (bytesPerSecond * 3600)
            freeSpaceText = "\(TimeFormat.bytes(free)) free  ·  \(qualifier) \(String(format: "%.1f", hours)) hours of recording"
        }
    }
}
