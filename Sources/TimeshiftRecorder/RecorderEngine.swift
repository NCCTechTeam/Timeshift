import Foundation
import AppKit
import UniformTypeIdentifiers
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
    let audioChannels: Int
    let audioBytesPerSample: Int
    /// The smaller 1080 copy (nil if it's off, or the input isn't bigger than 1080).
    let small: SmallCopy?
    var nextFrameIndex = 0
    var droppedFrames = 0

    struct SmallCopy {
        let downscaler: Downscaler
        let encoder: HEVCEncoder
        let segmenter: Segmenter
    }

    init(sessionID: String, encoder: HEVCEncoder, segmenter: Segmenter, small: SmallCopy?, framesPerSegment: Int,
         audioChannels: Int, audioBytesPerSample: Int) {
        self.sessionID = sessionID
        self.encoder = encoder
        self.segmenter = segmenter
        self.small = small
        self.framesPerSegment = framesPerSegment
        self.audioChannels = audioChannels
        self.audioBytesPerSample = audioBytesPerSample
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
    @Published var networkClients: [NetworkClient] = []
    @Published var freeSpaceText = ""
    @Published var sessions: [SessionInfo] = []
    @Published var markers: [Marker] = []
    @Published var presets: [MarkerPreset] = [] {
        didSet { shortcuts.setPresets(presets) }
    }
    /// Bumped by the "export latest recording" shortcut; the window asks to confirm and exports.
    @Published var exportLatestRequest = 0
    let shortcuts = ShortcutStore(storageKey: "shortcuts", actions: RecorderEngine.shortcutActions)

    static let shortcutActions: [ShortcutStore.Action] = [
        .init("addMarker", "Add marker (while recording)", section: "Markers", default: KeyCombo(46, "M", shift: true)),
        .init("monitor", "Audio monitor on / off (hold and press 1–8 to mute a channel)", section: "Audio monitor",
              default: KeyCombo(46, "M")),
        .init("exportLatest", "Export the latest recording", section: "Recordings", default: KeyCombo(14, "E", shift: true)),
    ]
    @Published var markerSession: SessionInfo?
    @Published var preset: EncodingPreset = EncodingPreset(rawValue: UserDefaults.standard.string(forKey: "encodingPreset") ?? "") ?? .qualityHigh {
        didSet { UserDefaults.standard.set(preset.rawValue, forKey: "encodingPreset") }
    }
    /// SDI channels to record, starting from channel 1: 2, 4 or 8.
    @Published var audioChannelCount: Int = RecorderEngine.savedChoice("audioChannelCount", allowed: [2, 4, 8], default: 8) {
        didSet { UserDefaults.standard.set(audioChannelCount, forKey: "audioChannelCount") }
    }
    /// 16 or 24.
    @Published var audioBitDepth: Int = RecorderEngine.savedChoice("audioBitDepth", allowed: [16, 24], default: 24) {
        didSet { UserDefaults.standard.set(audioBitDepth, forKey: "audioBitDepth") }
    }
    /// Also record a 1080 copy of 4K input, for Players that download the smaller size.
    @Published var record1080Copy: Bool = UserDefaults.standard.object(forKey: "record1080Copy") as? Bool ?? true {
        didSet { UserDefaults.standard.set(record1080Copy, forKey: "record1080Copy") }
    }
    /// Data-rate ceiling for the 1080 copy: a third of the 4K ceiling, at least 8 Mbps.
    var smallCopyCeiling: Int { max(8_000_000, preset.ceilingBitrate / 3) }
    /// After each recording stops, keep only what's between two markers (deleting the rest).
    @Published var autoTrimEnabled = UserDefaults.standard.bool(forKey: "autoTrimEnabled") {
        didSet { UserDefaults.standard.set(autoTrimEnabled, forKey: "autoTrimEnabled") }
    }
    @Published var autoTrimStartLabel = UserDefaults.standard.string(forKey: "autoTrimStartLabel") ?? "Sermon start" {
        didSet { UserDefaults.standard.set(autoTrimStartLabel, forKey: "autoTrimStartLabel") }
    }
    @Published var autoTrimEndLabel = UserDefaults.standard.string(forKey: "autoTrimEndLabel") ?? "Sermon end" {
        didSet { UserDefaults.standard.set(autoTrimEndLabel, forKey: "autoTrimEndLabel") }
    }
    /// Data rate of the recorded audio, in bits per second.
    var audioBitrate: Int { Timeshift.audioSampleRate * audioBitDepth * audioChannelCount }

    private static func savedChoice(_ key: String, allowed: [Int], default fallback: Int) -> Int {
        let saved = UserDefaults.standard.object(forKey: key) as? Int
        return saved.flatMap { allowed.contains($0) ? $0 : nil } ?? fallback
    }

    @Published var encoderMode = ""
    @Published var averageBitrateText = ""
    @Published private(set) var recordingRoot: URL

    @Published var currentSizeText = ""
    /// Name for the next recording; becomes part of its folder name.
    @Published var recordingName = UserDefaults.standard.string(forKey: "recordingName") ?? "" {
        didSet { UserDefaults.standard.set(recordingName, forKey: "recordingName") }
    }

    // Live captioning of the recording in progress (see LiveCaptioner.swift)
    /// The SDI channel the speech is on, 1–8.
    @Published var captionChannel: Int = RecorderEngine.savedChoice("captionChannel", allowed: Array(1...8), default: 1) {
        didSet { UserDefaults.standard.set(captionChannel, forKey: "captionChannel") }
    }
    @Published var captionLanguage: String = UserDefaults.standard.string(forKey: "captionLanguage") ?? "en-US" {
        didSet { UserDefaults.standard.set(captionLanguage, forKey: "captionLanguage") }
    }
    /// True from Start Captioning until it's stopped, including while the speech model loads.
    @Published var isCaptioning = false
    @Published var captionStatus = ""
    /// Captions added by the current (or last) captioning run.
    @Published var liveCaptionCount = 0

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
    /// Live captioning of the recording in progress. Guarded by `recordingLock`, like `active`.
    private var captioner: LiveCaptioner?
    /// Copies frames off the capture card before encoding (used only on the capture thread).
    private let frameCopier = FrameCopier()
    private var currentFormat: DLVideoFormat?
    /// Height of the current input (0 with no input), for the free-space estimate.
    private var formatHeight: Int { recordingLock.withLock { currentFormat?.height ?? 0 } }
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
    private var shortcutMonitor: ShortcutMonitor?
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
        shortcuts.setPresets(presets)
        shortcutMonitor = ShortcutMonitor(store: shortcuts, chordAction: "monitor",
                                          perform: { [weak self] in self?.performShortcut($0) ?? false },
                                          onChord: { [weak self] channel in self?.toggleMonitorChannel(channel - 1) })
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
        // Meters always show SDI channels 1-8, whatever the recording keeps.
        let metered = Timeshift.storedAudioChannels
        let sampleFrames = audio == nil ? 0 : audioSampleFrames
        var peaks = [Int32](repeating: 0, count: metered)
        if let audio, sampleFrames > 0 {
            for i in 0..<sampleFrames {
                for c in 0..<min(metered, audioChannels) {
                    let sample = audio[i * audioChannels + c]
                    let magnitude = sample == Int32.min ? Int32.max : abs(sample)
                    if magnitude > peaks[c] { peaks[c] = magnitude }
                }
            }
        }

        if let audio, sampleFrames > 0, audioChannels == Timeshift.deckLinkAudioChannels {
            audioMonitor.push(Array(UnsafeBufferPointer(start: audio, count: sampleFrames * audioChannels)))
        }

        meterLock.lock()
        for c in 0..<metered where peaks[c] > peakLevels[c] { peakLevels[c] = peaks[c] }
        signalPresent = hasSignal
        lastTimecode = timecode
        meterLock.unlock()

        recordingLock.lock()
        if let active {
            // The card reuses its buffers, so the encoder must get a copy the app owns.
            // Encoding the card's buffer directly caused ghosting when the encoder fell behind.
            let ownedFrame = active.encoder.framesInFlight > 45 ? nil : frameCopier.copy(pixelBuffer)
            if let pixelBuffer = ownedFrame {
                let audioData = Self.packAudio(audio, sampleFrames: sampleFrames, sourceChannels: audioChannels,
                                               channels: active.audioChannels, bytesPerSample: active.audioBytesPerSample)
                let frame = CapturedFrame(frameIndex: active.nextFrameIndex, audio: audioData,
                                          audioSampleFrames: audioData.isEmpty ? 0 : sampleFrames)
                let forceKey = active.nextFrameIndex % active.framesPerSegment == 0
                // Captioning hears exactly the frames that are recorded, so its timing matches the recording.
                captioner?.push(audio, sampleFrames: sampleFrames, channels: audioChannels,
                                frameIndex: active.nextFrameIndex)
                active.nextFrameIndex += 1
                if let small = active.small {
                    Downscaler.tagRec709IfUntagged(pixelBuffer)
                    // The 1080 copy drops frames on its own if it falls behind; the 4K copy is unaffected.
                    if small.downscaler.framesPending < 8 && small.encoder.framesInFlight < 45 {
                        small.downscaler.scale(pixelBuffer) { scaled in
                            if let scaled {
                                small.encoder.encode(scaled, frame: frame, forceKeyFrame: forceKey)
                            } else {
                                small.segmenter.append(video: nil, frame: frame)
                            }
                        }
                    } else {
                        // Skip the picture but keep the audio, so the copy's sound has no gap.
                        small.segmenter.append(video: nil, frame: frame)
                    }
                }
                active.encoder.encode(pixelBuffer, frame: frame, forceKeyFrame: forceKey)
            } else {
                // The encoder can't keep up (or no buffer was free); drop rather than stall the capture card.
                active.droppedFrames += 1
            }
        }
        recordingLock.unlock()

        frameCounter += 1
        if frameCounter % 2 == 0 { preview.submit(pixelBuffer) }
    }

    /// Packs the first `channels` SDI channels as little-endian 16- or 24-bit PCM. DeckLink delivers
    /// 24-bit audio left-justified in 32-bit words, so the low bytes are dropped.
    private static func packAudio(_ audio: UnsafePointer<Int32>?, sampleFrames: Int, sourceChannels: Int,
                                  channels: Int, bytesPerSample: Int) -> Data {
        guard let audio, sampleFrames > 0, sourceChannels > 0 else { return Data() }
        var data = Data(count: sampleFrames * channels * bytesPerSample)
        data.withUnsafeMutableBytes { raw in
            let destination = raw.bindMemory(to: UInt8.self)
            var offset = 0
            for i in 0..<sampleFrames {
                for c in 0..<channels {
                    let sample = c < sourceChannels ? audio[i * sourceChannels + c] : 0
                    let bits = UInt32(bitPattern: sample)
                    if bytesPerSample == 3 {
                        destination[offset] = UInt8(truncatingIfNeeded: bits >> 8)
                        destination[offset + 1] = UInt8(truncatingIfNeeded: bits >> 16)
                        destination[offset + 2] = UInt8(truncatingIfNeeded: bits >> 24)
                    } else {
                        destination[offset] = UInt8(truncatingIfNeeded: bits >> 16)
                        destination[offset + 1] = UInt8(truncatingIfNeeded: bits >> 24)
                    }
                    offset += bytesPerSample
                }
            }
        }
        return data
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
        let channels = audioChannelCount
        let bitDepth = audioBitDepth
        let wantsSmallCopy = record1080Copy && format.height > 1080

        meterLock.lock()
        let startTimecode = lastTimecode
        meterLock.unlock()

        let info = SessionInfo(id: id, name: name.isEmpty ? nil : name, startedAt: now, formatName: format.name, displayMode: format.displayMode,
                               width: format.width, height: format.height,
                               frameDuration: format.frameDuration, timeScale: format.timeScale,
                               audioChannels: channels, framesPerSegment: framesPerSegment,
                               videoBitrate: bitrate, isRecording: true, startTimecode: startTimecode,
                               audioBitsPerSample: bitDepth,
                               renditions: wantsSmallCopy ? [Timeshift.hd1080Rendition] : nil)
        var smallCopyProblem: String?
        do {
            try store.create(info)
            let encoder = try HEVCEncoder(width: format.width, height: format.height,
                                          frameDuration: format.frameDuration, timeScale: format.timeScale,
                                          preset: preset)
            let segmenter = try Segmenter(folder: store.folder(for: id), framesPerSegment: framesPerSegment,
                                          frameDuration: format.frameDuration, timeScale: format.timeScale,
                                          audioChannels: channels, audioBitsPerSample: bitDepth)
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
            var small: ActiveRecording.SmallCopy?
            if wantsSmallCopy {
                do {
                    small = try makeSmallCopy(id: id, format: format, framesPerSegment: framesPerSegment,
                                              channels: channels, bitDepth: bitDepth)
                } catch {
                    smallCopyProblem = "Recording 4K only: couldn't start the 1080 copy (\(error.localizedDescription))."
                }
                if small == nil {
                    store.update(id) { $0.renditions = nil }
                    smallCopyProblem = smallCopyProblem ?? "Recording 4K only: couldn't start the 1080 copy."
                }
            }
            recordingEncoderMode = encoder.modeDescription
                + (small.map { "  ·  1080 copy: \($0.encoder.modeDescription)" } ?? "")
            recordingLock.lock()
            active = ActiveRecording(sessionID: id, encoder: encoder, segmenter: segmenter, small: small,
                                     framesPerSegment: framesPerSegment,
                                     audioChannels: channels, audioBytesPerSample: bitDepth / 8)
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
        addRecordingMarker("Recording started", sessionID: id, frame: 0)
        segmentsWritten = 0
        droppedFrames = 0
        statusMessage = smallCopyProblem ?? ""
        sessions = store.allSessions()
    }

    /// Sets up the downscaler, encoder and segment writer for the 1080 copy (in the "1080" subfolder).
    private func makeSmallCopy(id: String, format: DLVideoFormat, framesPerSegment: Int,
                               channels: Int, bitDepth: Int) throws -> ActiveRecording.SmallCopy? {
        guard let downscaler = Downscaler(sourceWidth: format.width, sourceHeight: format.height) else { return nil }
        let folder = store.folder(for: id, rendition: Timeshift.hd1080Rendition)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = try HEVCEncoder(width: downscaler.width, height: downscaler.height,
                                      frameDuration: format.frameDuration, timeScale: format.timeScale,
                                      preset: preset, ceilingBitrate: smallCopyCeiling)
        let segmenter = try Segmenter(folder: folder, framesPerSegment: framesPerSegment,
                                      frameDuration: format.frameDuration, timeScale: format.timeScale,
                                      audioChannels: channels, audioBitsPerSample: bitDepth)
        segmenter.onSegmentFinished = { [weak self] segment in
            guard let self else { return }
            self.store.addSegment(id, segment, rendition: Timeshift.hd1080Rendition)
            self.statsLock.withLock { self.bytesWritten += segment.byteCount }
        }
        segmenter.onError = { [weak self] message in
            DispatchQueue.main.async { self?.statusMessage = "1080 copy: \(message)" }
        }
        encoder.onEncoded = { sampleBuffer, frame in
            segmenter.append(video: sampleBuffer, frame: frame)
        }
        return ActiveRecording.SmallCopy(downscaler: downscaler, encoder: encoder, segmenter: segmenter)
    }

    func stopRecording() {
        stopCaptioning()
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
            if let small = finished.small {
                small.downscaler.drain()
                small.encoder.finish()
            }
            let group = DispatchGroup()
            group.enter()
            finished.segmenter.finish { group.leave() }
            if let small = finished.small {
                group.enter()
                small.segmenter.finish { group.leave() }
            }
            group.notify(queue: .main) {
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
        addRecordingMarker("Recording ended", sessionID: id, frame: max(0, recordedFrames - 1))
        isStopping = false
        recordingID = nil
        activity.end()
        sessions = store.allSessions()
        if let message { statusMessage = message }
        if autoTrimEnabled { autoTrim(id) }
    }

    // MARK: Live captioning

    /// Starts captioning the recording in progress. Returns a message if it can't start.
    @discardableResult
    func startCaptioning() -> String? {
        guard LiveCaptioner.isSupported else {
            captionStatus = LiveCaptioner.unsupportedReason
            return captionStatus
        }
        guard !isCaptioning else { return nil }
        guard isRecording, let id = recordingID, let session = store.session(id) else {
            captionStatus = "Start recording first. Captions are added to the recording in progress."
            return captionStatus
        }
        let channel = captionChannel
        let captioner = LiveCaptioner(store: store, sessionID: id, fps: session.fps, channel: channel - 1)
        captioner.onStarted = { [weak self, weak captioner] frame in
            guard let self, let captioner, self.isCurrentCaptioner(captioner) else { return }
            // The first frame the speech engine hears: line an SRT's 00:00:00 up with this marker.
            self.addRecordingMarker("Captions start", sessionID: id, frame: frame)
            self.captionStatus = "Captioning SDI channel \(channel)"
        }
        captioner.onCaptionCount = { [weak self, weak captioner] count in
            guard let self, let captioner, self.isCurrentCaptioner(captioner) else { return }
            self.liveCaptionCount = count
        }
        captioner.onFailed = { [weak self, weak captioner] message in
            guard let self, let captioner, self.isCurrentCaptioner(captioner) else { return }
            self.finishCaptioning(captioner, message: "Captioning stopped: \(message)")
        }
        recordingLock.withLock { self.captioner = captioner }
        isCaptioning = true
        liveCaptionCount = 0
        captionStatus = "Starting…"
        let language = captionLanguage
        Task { @MainActor [weak self] in
            do {
                try await captioner.start(languageID: language) { message in
                    guard let self, self.isCurrentCaptioner(captioner) else { return }
                    self.captionStatus = message
                }
            } catch {
                guard let self, self.isCurrentCaptioner(captioner) else { return }
                self.finishCaptioning(captioner, message: "Couldn't start captioning: \(error.localizedDescription)")
            }
        }
        return nil
    }

    func stopCaptioning() {
        let current = recordingLock.withLock { () -> LiveCaptioner? in
            let running = captioner
            captioner = nil
            return running
        }
        guard let current else { return }
        finishCaptioning(current, message: nil)
    }

    func toggleCaptioning() {
        if isCaptioning { stopCaptioning() } else { startCaptioning() }
    }

    private func isCurrentCaptioner(_ candidate: LiveCaptioner) -> Bool {
        recordingLock.withLock { captioner === candidate }
    }

    /// Stops a captioning run and waits (off the main thread) for its last words to be written.
    private func finishCaptioning(_ finished: LiveCaptioner, message: String?) {
        recordingLock.withLock { if captioner === finished { captioner = nil } }
        isCaptioning = false
        captionStatus = message ?? "Finishing the last captions…"
        Task { @MainActor [weak self] in
            let count = await finished.stop()
            guard let self, !self.isCaptioning else { return }
            self.liveCaptionCount = count
            if message == nil {
                self.captionStatus = count == 1 ? "Stopped. 1 caption added." : "Stopped. \(count) captions added."
            }
        }
    }

    /// Companion: /api/captioning/start, /stop or /toggle. Returns a problem to report, or nil if it worked.
    func captioningAction(_ action: String) -> String? {
        switch action {
        case "start":
            return startCaptioning()
        case "stop":
            stopCaptioning()
            return nil
        case "toggle":
            if isCaptioning {
                stopCaptioning()
                return nil
            }
            return startCaptioning()
        default:
            return "Unknown action"
        }
    }

    // MARK: Trimming

    /// The first marker named `label` (ignoring case) at or after `frame`.
    func marker(named label: String, in id: String, atOrAfter frame: Int = 0) -> Marker? {
        let name = label.trimmingCharacters(in: .whitespaces)
        return store.markers(id).filter { $0.frame >= frame && $0.label.caseInsensitiveCompare(name) == .orderedSame }
            .min { $0.frame < $1.frame }
    }

    /// Keeps `startFrame..<endFrame` of a finished recording and deletes the rest. Returns a message for the UI.
    @discardableResult
    func trim(_ id: String, startFrame: Int, endFrame: Int) -> String {
        let title = store.session(id)?.displayTitle ?? id
        do {
            let result = try store.trim(id, startFrame: startFrame, endFrame: endFrame)
            let kept = store.session(id).map { TimeFormat.duration(Double(result.keptFrames) / $0.fps) } ?? ""
            sessions = store.allSessions()
            refreshMarkers()
            statusMessage = "Trimmed \(title): kept \(kept), freed \(TimeFormat.bytes(result.freedBytes))."
        } catch {
            statusMessage = "Couldn't trim \(title): \(error.localizedDescription)"
        }
        return statusMessage
    }

    /// The automatic trim after a recording stops. Skipped (nothing deleted) unless both markers exist in order.
    private func autoTrim(_ id: String) {
        let startLabel = autoTrimStartLabel, endLabel = autoTrimEndLabel
        guard let start = marker(named: startLabel, in: id) else {
            statusMessage = "Automatic trim skipped: this recording has no “\(startLabel)” marker. Nothing was deleted."
            return
        }
        guard let end = marker(named: endLabel, in: id, atOrAfter: start.frame + 1) else {
            statusMessage = "Automatic trim skipped: no “\(endLabel)” marker after “\(startLabel)”. Nothing was deleted."
            return
        }
        trim(id, startFrame: start.frame, endFrame: end.frame + 1)
    }

    /// Deletes half-written segment files (they're never shared or played).
    private func discardUnfinishedSegments(_ id: String) {
        let fm = FileManager.default
        for folder in [store.folder(for: id), store.folder(for: id, rendition: Timeshift.hd1080Rendition)] {
            guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.lastPathComponent.hasSuffix(".writing.mov") {
                try? fm.removeItem(at: file)
            }
        }
    }

    /// Runs a keyboard shortcut (see Settings → Shortcuts). Returns false if it didn't apply.
    private func performShortcut(_ id: String) -> Bool {
        switch id {
        case "monitor":
            monitorEnabled.toggle()
        case "exportLatest":
            exportLatestRequest += 1
        case "addMarker":
            guard isRecording else { return false }
            addMarker(label: "Marker", color: "blue")
        default:
            // Preset markers, while recording.
            guard isRecording, id.hasPrefix("preset."),
                  let preset = presets.first(where: { "preset.\($0.id)" == id }) else { return false }
            addMarker(preset: preset)
        }
        return true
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

    /// The automatic dark gray markers at the first and last frame of every recording.
    private func addRecordingMarker(_ label: String, sessionID: String, frame: Int) {
        store.addMarker(sessionID: sessionID, label: label, color: "gray", frame: frame, author: authorName,
                        authorID: MachineIdentity.id)
        refreshMarkers()
    }

    /// The Recorder can rename its own markers and those added from Companion.
    func canRename(_ marker: Marker) -> Bool {
        marker.authorID == nil || marker.authorID == MachineIdentity.id
    }

    /// The live point of the recording in progress (for "Use live point" when editing a marker).
    func liveFrame() -> Int? {
        recordingLock.lock(); defer { recordingLock.unlock() }
        return active?.nextFrameIndex
    }

    func editMarker(_ marker: Marker, label: String, frame: Int) {
        guard let id = markerSession?.id, canRename(marker) else { return }
        store.updateMarker(sessionID: id, id: marker.id, label: label, color: nil, frame: frame)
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

    /// Saves the marker presets to a file (backup, or to move them to another Recorder).
    func exportPresets() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Timeshift Marker Presets.json"
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Timeshift.jsonEncoder.encode(store.allPresets()) else { return }
        do {
            try data.write(to: url, options: .atomic)
            statusMessage = "Saved \(store.allPresets().count) marker presets to \(url.lastPathComponent)."
        } catch {
            statusMessage = "Couldn't save the presets: \(error.localizedDescription)"
        }
    }

    /// Adds presets from a file. Presets with a name that already exists are skipped.
    func importPresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url),
              let imported = try? Timeshift.jsonDecoder.decode([MarkerPreset].self, from: data) else {
            statusMessage = "That file doesn't contain Timeshift marker presets."
            return
        }
        let existing = Set(store.allPresets().map { $0.label.lowercased() })
        var added = 0
        for preset in imported where !existing.contains(preset.label.lowercased()) {
            store.addPreset(label: preset.label, color: preset.color)
            added += 1
        }
        refreshMarkers()
        statusMessage = "Imported \(added) marker preset(s)" + (added < imported.count ? " (skipped ones you already have)." : ".")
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
        let server = HTTPServer(serviceName: name) { [weak self] request in
            // Read-only status for Companion button feedback.
            if request.pathComponents == ["api", "status"] {
                let status: ControlStatus? = DispatchQueue.main.sync { self?.controlStatus() }
                return status.map { HTTPResponse.encode($0) } ?? .error(503, "Not available")
            }
            // Start or stop live captioning (Companion). Like other changes, it needs the X-Timeshift-Client
            // header, so a web page open on some computer on the network can't do it.
            if request.pathComponents.count == 3, request.pathComponents[0] == "api",
               request.pathComponents[1] == "captioning" {
                guard !(request.clientName ?? "").isEmpty else {
                    return .error(403, "Send the X-Timeshift-Client header")
                }
                let action = request.pathComponents[2]
                let outcome: (problem: String?, status: ControlStatus)? = DispatchQueue.main.sync {
                    guard let self else { return nil }
                    let problem = self.captioningAction(action)
                    return (problem, self.controlStatus())
                }
                guard let outcome else { return .error(503, "Not available") }
                if let problem = outcome.problem {
                    return .error(problem == "Unknown action" ? 404 : 409, problem)
                }
                return HTTPResponse.encode(outcome.status)
            }
            return store.handle(request)
        }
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

    /// What GET /api/status returns.
    struct ControlStatus: Encodable {
        let app = "Timeshift Recorder"
        let version: String
        let recording: Bool
        let stopping: Bool
        let name: String?
        let elapsed: String
        let elapsedSeconds: Int
        let hasSignal: Bool
        let input: String
        let droppedFrames: Int
        let segments: Int
        let currentSize: String
        let freeSpace: String
        let playersConnected: Int
        /// Live captioning is on (including while the speech model loads).
        let captioning: Bool
        /// False on Macs that can't caption (before macOS 26).
        let captioningAvailable: Bool
        let captionStatus: String
        let captionsAdded: Int
    }

    func controlStatus() -> ControlStatus {
        let elapsed = isRecording ? recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0 : 0
        let name = RecordingName.sanitized(recordingName)
        return ControlStatus(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                             recording: isRecording, stopping: isStopping,
                             name: name.isEmpty ? nil : name,
                             elapsed: isRecording ? TimeFormat.duration(elapsed) : "0:00:00",
                             elapsedSeconds: Int(elapsed),
                             hasSignal: hasSignal, input: formatText, droppedFrames: droppedFrames,
                             segments: segmentsWritten, currentSize: currentSizeText, freeSpace: freeSpaceText,
                             playersConnected: networkClients.count,
                             captioning: isCaptioning, captioningAvailable: LiveCaptioner.isSupported,
                             captionStatus: captionStatus, captionsAdded: liveCaptionCount)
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
        networkClients = server?.recentClients() ?? []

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
            let smallCopyRate = record1080Copy && hasSignal && formatHeight > 1080 ? smallCopyCeiling + audioBitrate : 0
            var bytesPerSecond = Double(preset.ceilingBitrate + audioBitrate + smallCopyRate) / 8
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
