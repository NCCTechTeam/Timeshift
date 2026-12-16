import Foundation

public enum Timeshift {
    /// Bonjour service type the Recorder advertises and the Player browses for.
    public static let serviceType = "_timeshift._tcp"
    public static let defaultPort: UInt16 = 8765
    /// Seconds of video per segment file.
    public static let segmentSeconds = 4
    public static let audioSampleRate = 48_000
    /// Most audio channels a recording can keep (SDI 1-8). The meters always show all of them.
    public static let storedAudioChannels = 8
    /// Audio channels the DeckLink is opened with (it only supports 2, 8 or 16).
    public static let deckLinkAudioChannels = 8
    /// Name of the smaller copy a 4K recording also gets, and of its subfolder in the recording's folder.
    public static let hd1080Rendition = "1080"

    public static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public static let jsonDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Number of audio sample frames from the start of a recording to the start of video frame `frame`.
    public static func audioSampleOffset(forFrame frame: Int, frameDuration: Int64, timeScale: Int64) -> Int {
        Int(Int64(frame) * Int64(audioSampleRate) * frameDuration / timeScale)
    }
}

/// One recording made by the Recorder.
public struct SessionInfo: Codable, Identifiable, Hashable {
    public var id: String
    /// Optional name typed before recording (e.g. "Sunday 9am").
    public var name: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var formatName: String
    public var displayMode: UInt32
    public var width: Int
    public var height: Int
    public var frameDuration: Int64
    public var timeScale: Int64
    public var audioChannels: Int
    /// 16 or 24. Missing in recordings made before v0.4, which are 24-bit.
    public var audioBitsPerSample: Int?
    public var framesPerSegment: Int
    public var videoBitrate: Int
    public var isRecording: Bool
    /// Frames captured so far (can be ahead of `publishedFrames`).
    public var recordedFrames: Int
    /// Frames contained in finished, downloadable segments.
    public var publishedFrames: Int
    public var segmentCount: Int
    public var startTimecode: String?
    /// Extra, smaller copies recorded alongside the full-size video (currently only "1080").
    /// Missing in recordings made before v0.7.
    public var renditions: [String]?
    /// Set when the recording was trimmed to a range (everything outside it deleted).
    /// Players use it to notice the change and drop segments that no longer exist.
    public var trimmedAt: Date?

    public init(id: String, name: String? = nil, startedAt: Date, endedAt: Date? = nil, formatName: String, displayMode: UInt32,
                width: Int, height: Int, frameDuration: Int64, timeScale: Int64, audioChannels: Int,
                framesPerSegment: Int, videoBitrate: Int, isRecording: Bool, recordedFrames: Int = 0,
                publishedFrames: Int = 0, segmentCount: Int = 0, startTimecode: String? = nil,
                audioBitsPerSample: Int? = nil, renditions: [String]? = nil) {
        self.id = id
        self.name = name
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.formatName = formatName
        self.displayMode = displayMode
        self.width = width
        self.height = height
        self.frameDuration = frameDuration
        self.timeScale = timeScale
        self.audioChannels = audioChannels
        self.audioBitsPerSample = audioBitsPerSample
        self.framesPerSegment = framesPerSegment
        self.videoBitrate = videoBitrate
        self.isRecording = isRecording
        self.recordedFrames = recordedFrames
        self.publishedFrames = publishedFrames
        self.segmentCount = segmentCount
        self.startTimecode = startTimecode
        self.renditions = renditions
    }

    /// True if the Recorder also made a 1080 copy of this recording.
    public var has1080Copy: Bool { renditions?.contains(Timeshift.hd1080Rendition) == true }
    /// "4K" for UHD/DCI 4K recordings, otherwise the line count (e.g. "1080p").
    public var fullSizeLabel: String { height >= 2000 ? "4K" : "\(height)p" }

    public var fps: Double { Double(timeScale) / Double(frameDuration) }
    public var nominalFPS: Int { max(1, Int(fps.rounded())) }
    public var publishedDuration: TimeInterval { Double(publishedFrames) / fps }

    public func seconds(forFrame frame: Int) -> TimeInterval { Double(frame) / fps }
    public func frame(forSeconds seconds: TimeInterval) -> Int { Int((seconds * fps).rounded()) }
    /// Wall-clock time at which a frame was captured.
    public func wallClock(forFrame frame: Int) -> Date { startedAt.addingTimeInterval(seconds(forFrame: frame)) }

    public var displayTitle: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let date = formatter.string(from: startedAt)
        let title = (name?.isEmpty == false) ? "\(name!) — \(date)" : date
        return title + (isRecording ? " (recording)" : "")
    }
}

/// One finished segment file (a few seconds of video + audio).
public struct SegmentInfo: Codable, Hashable {
    public var index: Int
    public var startFrame: Int
    public var frameCount: Int
    public var audioSampleCount: Int
    public var fileName: String
    public var byteCount: Int64

    public init(index: Int, startFrame: Int, frameCount: Int, audioSampleCount: Int, fileName: String, byteCount: Int64) {
        self.index = index
        self.startFrame = startFrame
        self.frameCount = frameCount
        self.audioSampleCount = audioSampleCount
        self.fileName = fileName
        self.byteCount = byteCount
    }

    public var endFrame: Int { startFrame + frameCount }

    /// True for names the Recorder writes ("seg_000123.mov"). Anything else, such as a name with
    /// "/" or "..", is refused so a bad list can't make an app read or write outside the folder.
    public var hasSafeFileName: Bool {
        fileName.count <= 64 && fileName.hasPrefix("seg_") && fileName.hasSuffix(".mov")
            && !fileName.contains("/") && !fileName.contains("\\")
    }
}

extension SessionInfo {
    /// A recording's ID is used as its folder name. Refuse anything that could point outside
    /// the recordings or cache folder.
    public var hasSafeID: Bool { Timeshift.isSafeFolderName(id) }
}

extension Timeshift {
    /// One plain folder name: no "/" (so it can't reach another folder), not "." or "..",
    /// and not hidden.
    public static func isSafeFolderName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.hasPrefix(".")
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
}

/// Turns typed times into frame numbers. Colons separate time, a period adds frames:
/// "1:23:45" = 1 h 23 min 45 s, "1:23.12" = 1 min 23 s 12 frames, "0:01:23:12" = full timecode,
/// "90" = 90 s, "10:15 AM" = time of day.
public enum TimeInput {
    public static func frame(from text: String, session: SessionInfo) -> Int? {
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
}

public enum RecordingName {
    /// Makes a typed name safe to use in a folder name.
    public static func sanitized(_ name: String) -> String {
        let blocked = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: blocked).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(60))
    }
}

public enum TimeFormat {
    /// HH:MM:SS:FF using the nominal frame rate (non-drop-frame counting).
    public static func timecode(frame: Int, nominalFPS: Int) -> String {
        let fps = max(1, nominalFPS)
        let f = max(0, frame)
        let frames = f % fps
        let totalSeconds = f / fps
        return String(format: "%02d:%02d:%02d:%02d", totalSeconds / 3600, (totalSeconds / 60) % 60, totalSeconds % 60, frames)
    }

    /// H:MM:SS
    /// Signed timecode: "+00:01:23:12" when `frames` is ahead, "−00:00:10:05" when behind.
    public static func signedTimecode(frames: Int, nominalFPS: Int) -> String {
        if frames == 0 { return " 00:00:00:00" }
        return (frames > 0 ? "+" : "−") + timecode(frame: abs(frames), nominalFPS: nominalFPS)
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }

    public static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm:ss a"
        return formatter.string(from: date)
    }

    public static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
