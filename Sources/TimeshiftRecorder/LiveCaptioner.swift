import Foundation
import AVFoundation
import CoreMedia
import TimeshiftCore
#if compiler(>=6.2) && canImport(Speech)
import Speech
#endif

/// Turns one SDI audio channel of the recording in progress into the recording's caption track, as people speak.
///
/// Captioning runs beside the recording and never blocks it: the capture thread only copies one channel's
/// samples, and everything else happens on other threads. If the speech engine fails, only captioning stops.
///
/// Timing: the speech engine's clock starts at the first frame whose audio it gets (that frame gets the
/// "Captions start" marker). After that it gets exactly the audio of every recorded frame, so a time in its
/// results maps straight to a frame of the recording.
/// Its callbacks are set before starting and only run on the main thread, so it is safe to hand between threads.
final class LiveCaptioner: @unchecked Sendable {
    static let languages: [(id: String, name: String)] = [
        ("en-US", "English (US)"), ("en-GB", "English (UK)"), ("en-AU", "English (Australia)"),
        ("en-CA", "English (Canada)"), ("es-US", "Spanish (US)"), ("es-MX", "Spanish (Mexico)"),
        ("es-ES", "Spanish (Spain)"), ("fr-FR", "French"), ("de-DE", "German"), ("pt-BR", "Portuguese (Brazil)"),
        ("ko-KR", "Korean"), ("zh-CN", "Chinese (Mandarin)"),
    ]

    /// True when this Mac and this build can caption (macOS 26, built with Xcode 26 or later).
    static var isSupported: Bool {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *) { return true }
        #endif
        return false
    }

    static var unsupportedReason: String {
        #if compiler(>=6.2) && canImport(Speech)
        return "Live captioning needs macOS 26 or later on this Mac. Recording works as usual."
        #else
        return "This copy of the Recorder was built without live captioning (it needs Xcode 26 or later to build)."
        #endif
    }

    /// The recording frame the captions start at (main thread). Use it for the "Captions start" marker.
    var onStarted: ((Int) -> Void)?
    /// How many captions have been added so far (main thread).
    var onCaptionCount: ((Int) -> Void)?
    /// The speech engine stopped with an error (main thread). Captioning is over.
    var onFailed: ((String) -> Void)?

    let sessionID: String
    private let impl: AnyObject?

    init(store: SessionStore, sessionID: String, fps: Double, channel: Int) {
        self.sessionID = sessionID
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *) {
            impl = SpeechCaptionSession(store: store, sessionID: sessionID, fps: fps, channel: channel)
        } else {
            impl = nil
        }
        #else
        impl = nil
        #endif
    }

    /// Loads the speech model (downloading it the first time) and starts listening. Throws if it can't.
    func start(languageID: String, onStatus: @escaping (String) -> Void) async throws {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *), let session = impl as? SpeechCaptionSession {
            session.onStarted = { [weak self] frame in DispatchQueue.main.async { self?.onStarted?(frame) } }
            session.onCaptionCount = { [weak self] count in DispatchQueue.main.async { self?.onCaptionCount?(count) } }
            session.onFailed = { [weak self] message in DispatchQueue.main.async { self?.onFailed?(message) } }
            try await session.start(languageID: languageID, onStatus: { message in
                DispatchQueue.main.async { onStatus(message) }
            })
            return
        }
        #endif
        throw CaptioningError.unsupported
    }

    /// Called on the capture thread for every recorded frame (inside the recording lock), so it must stay quick.
    func push(_ audio: UnsafePointer<Int32>?, sampleFrames: Int, channels: Int, frameIndex: Int) {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *), let session = impl as? SpeechCaptionSession {
            session.push(audio, sampleFrames: sampleFrames, channels: channels, frameIndex: frameIndex)
        }
        #endif
    }

    /// Stops listening, waits for the last words to be written, and returns how many captions were added.
    func stop() async -> Int {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *), let session = impl as? SpeechCaptionSession {
            return await session.stop()
        }
        #endif
        return 0
    }
}

enum CaptioningError: LocalizedError {
    case unsupported, unsupportedLanguage, noAudioFormat

    var errorDescription: String? {
        switch self {
        case .unsupported: return LiveCaptioner.unsupportedReason
        case .unsupportedLanguage: return "That language isn't available for live captioning on this Mac."
        case .noAudioFormat: return "The speech engine couldn't agree on an audio format."
        }
    }
}

/// Splits recognized words into caption-sized pieces (about two lines of the Player's lower third).
enum CaptionChunker {
    struct Word {
        let text: String
        let start: Double?
        let end: Double?
    }

    struct Chunk {
        var start: Double
        var end: Double
        var text: String
    }

    static let maxCharacters = 84
    static let minimumSeconds = 1.0

    static func chunks(from words: [Word], fallbackStart: Double, fallbackEnd: Double) -> [Chunk] {
        var result: [Chunk] = []
        var buffer: [Word] = []

        func joined(_ list: [Word]) -> String {
            list.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        func flush() {
            let text = joined(buffer)
            defer { buffer.removeAll() }
            guard !text.isEmpty else { return }
            let start = buffer.compactMap(\.start).first ?? result.last?.end ?? fallbackStart
            let end = buffer.compactMap(\.end).last ?? fallbackEnd
            result.append(Chunk(start: start, end: max(end, start), text: text))
        }

        for word in words {
            let current = joined(buffer)
            if !current.isEmpty && joined(buffer + [word]).count > maxCharacters { flush() }
            buffer.append(word)
            // Prefer to break at the end of a sentence once there's enough to read.
            let text = joined(buffer)
            if let last = text.last, ".?!".contains(last), text.count >= maxCharacters / 3 { flush() }
        }
        flush()

        // Don't leave a single word on its own if it fits with the caption before it.
        if result.count >= 2, let last = result.last, !last.text.contains(" ") {
            let previous = result[result.count - 2]
            if previous.text.count + 1 + last.text.count <= maxCharacters + 12 {
                result[result.count - 2].text = previous.text + " " + last.text
                result[result.count - 2].end = last.end
                result.removeLast()
            }
        }

        // Each caption stays up long enough to read, without running into the next one.
        for i in result.indices {
            let wanted = result[i].start + minimumSeconds
            if result[i].end < wanted { result[i].end = wanted }
            if i + 1 < result.count, result[i].end > result[i + 1].start {
                result[i].end = max(result[i].start + 0.04, result[i + 1].start)
            }
        }
        return result
    }
}

#if compiler(>=6.2) && canImport(Speech)
@available(macOS 26.0, *)
private final class SpeechCaptionSession {
    var onStarted: ((Int) -> Void)?
    var onCaptionCount: ((Int) -> Void)?
    var onFailed: ((String) -> Void)?

    private let store: SessionStore
    private let sessionID: String
    private let fps: Double
    private let channel: Int
    private let samplesPerFrame: Int
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Timeshift.audioSampleRate),
                                             channels: 1, interleaved: false)!
    /// Converts and hands audio to the speech engine, in order.
    private let audioQueue = DispatchQueue(label: "timeshift.captions.audio", qos: .userInitiated)

    // Guarded by `lock`.
    private let lock = NSLock()
    private var accepting = false
    private var stopped = false
    private var firstFrame: Int?
    private var captionCount = 0
    /// The newest caption added, so the next one can be kept from overlapping it.
    private var lastCaptionID: String?

    // Set up in start(); the converter and continuation are only used on `audioQueue`.
    private var analyzer: SpeechAnalyzer?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?

    init(store: SessionStore, sessionID: String, fps: Double, channel: Int) {
        self.store = store
        self.sessionID = sessionID
        self.fps = fps > 0 ? fps : 30
        self.channel = channel
        samplesPerFrame = max(1, Int((Double(Timeshift.audioSampleRate) / (fps > 0 ? fps : 30)).rounded()))
    }

    func start(languageID: String, onStatus: @escaping (String) -> Void) async throws {
        onStatus("Preparing the speech model…")
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: languageID)) else {
            throw CaptioningError.unsupportedLanguage
        }
        // Only finished phrases: Players are well behind live, so there's no need for words as they're heard.
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            onStatus("Downloading the speech model (first time only)…")
            try await install.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw CaptioningError.noAudioFormat
        }
        if lock.withLock({ stopped }) { return }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        resultsTask = Task.detached(priority: .utility) { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.handle(result)
                }
            } catch {
                self?.fail(error.localizedDescription)
            }
        }
        try await analyzer.start(inputSequence: stream)

        audioQueue.sync {
            self.converter = converter
            self.targetFormat = format
            self.continuation = continuation
        }
        self.analyzer = analyzer
        let wasStopped = lock.withLock { () -> Bool in
            if !stopped { accepting = true }
            return stopped
        }
        if wasStopped {
            // Stop was pressed while the model was loading.
            continuation.finish()
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            await resultsTask?.value
        }
    }

    /// Capture thread. Copies the chosen channel (or silence, if this frame has no audio) and moves on.
    func push(_ audio: UnsafePointer<Int32>?, sampleFrames: Int, channels: Int, frameIndex: Int) {
        var announceStart = false
        lock.lock()
        guard accepting else { lock.unlock(); return }
        if firstFrame == nil {
            firstFrame = frameIndex
            announceStart = true
        }
        lock.unlock()
        if announceStart { onStarted?(frameIndex) }

        let count = (audio != nil && sampleFrames > 0) ? sampleFrames : samplesPerFrame
        var samples = [Float](repeating: 0, count: count)
        if let audio, sampleFrames > 0, channel >= 0, channel < channels {
            let scale: Float = 1 / 2_147_483_648
            for i in 0..<sampleFrames {
                samples[i] = Float(audio[i * channels + channel]) * scale
            }
        }
        audioQueue.async { [weak self] in self?.feed(samples) }
    }

    /// Audio queue: converts to the speech engine's format and hands it over.
    private func feed(_ samples: [Float]) {
        guard let converter, let targetFormat, let continuation,
              let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = input.floatChannelData?[0] else { return }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { destination.update(from: base, count: samples.count) }
        }
        let capacity = AVAudioFrameCount(Double(samples.count) * targetFormat.sampleRate / sourceFormat.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status != .error, output.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: output))
        }
    }

    /// Results task: each finished phrase becomes one or more captions, timed to when the words were spoken.
    private func handle(_ result: SpeechTranscriber.Result) {
        guard result.isFinal else { return }
        guard let first = lock.withLock({ firstFrame }) else { return }

        var words: [CaptionChunker.Word] = []
        for run in result.text.runs {
            let piece = String(result.text[run.range].characters)
            if let range = run.audioTimeRange {
                words.append(.init(text: piece, start: range.start.seconds, end: range.end.seconds))
            } else {
                words.append(.init(text: piece, start: nil, end: nil))
            }
        }
        let chunks = CaptionChunker.chunks(from: words, fallbackStart: result.range.start.seconds,
                                           fallbackEnd: result.range.end.seconds)
        guard !chunks.isEmpty else { return }

        func frame(_ seconds: Double) -> Int {
            guard seconds.isFinite else { return first }
            return first + max(0, Int((seconds * fps).rounded()))
        }
        var captions = chunks.map { chunk in
            Caption(startFrame: frame(chunk.start), endFrame: frame(chunk.end), text: chunk.text)
        }

        // Keep the previous caption from running into this one. Use the stored copy, so any edit made on a
        // Player in the meantime is kept.
        if let previousID = lock.withLock({ lastCaptionID }),
           var previous = store.captionList(sessionID, known: -1).captions?.first(where: { $0.id == previousID }),
           let firstNew = captions.first, previous.endFrame > firstNew.startFrame {
            previous.endFrame = max(previous.startFrame + 1, firstNew.startFrame)
            previous.updatedAt = Date()
            captions.insert(previous, at: 0)
        }
        store.storeCaptions(sessionID, captions, replace: false)

        let added = chunks.count
        let total = lock.withLock { () -> Int in
            captionCount += added
            lastCaptionID = captions.last?.id
            return captionCount
        }
        onCaptionCount?(total)
    }

    private func fail(_ message: String) {
        let wasRunning = lock.withLock { () -> Bool in
            let running = !stopped
            accepting = false
            return running
        }
        if wasRunning { onFailed?(message) }
    }

    func stop() async -> Int {
        lock.withLock {
            stopped = true
            accepting = false
        }
        // Let the audio already queued reach the speech engine, then end the input.
        let continuation = audioQueue.sync { () -> AsyncStream<AnalyzerInput>.Continuation? in
            let current = self.continuation
            self.continuation = nil
            return current
        }
        if let continuation {
            continuation.finish()
            try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        }
        await resultsTask?.value
        resultsTask = nil
        analyzer = nil
        return lock.withLock { captionCount }
    }
}
#endif
