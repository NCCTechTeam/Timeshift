import Foundation

public enum Timeshift {
    /// Bonjour service type the Recorder advertises and the Player browses for.
    public static let serviceType = "_timeshift._tcp"
    public static let defaultPort: UInt16 = 8765
    /// Seconds of video per segment file.
    public static let segmentSeconds = 4
    public static let audioSampleRate = 48_000
    /// Audio channels kept in the recording (SDI 1-8).
    public static let storedAudioChannels = 8
    /// Audio channels the DeckLink is opened with (it only supports 2, 8 or 16).
    public static let deckLinkAudioChannels = 8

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
    public var framesPerSegment: Int
    public var videoBitrate: Int
    public var isRecording: Bool
    /// Frames captured so far (can be ahead of `publishedFrames`).
    public var recordedFrames: Int
    /// Frames contained in finished, downloadable segments.
    public var publishedFrames: Int
    public var segmentCount: Int
    public var startTimecode: String?

    public init(id: String, name: String? = nil, startedAt: Date, endedAt: Date? = nil, formatName: String, displayMode: UInt32,
                width: Int, height: Int, frameDuration: Int64, timeScale: Int64, audioChannels: Int,
                framesPerSegment: Int, videoBitrate: Int, isRecording: Bool, recordedFrames: Int = 0,
                publishedFrames: Int = 0, segmentCount: Int = 0, startTimecode: String? = nil) {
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
        self.framesPerSegment = framesPerSegment
        self.videoBitrate = videoBitrate
        self.isRecording = isRecording
        self.recordedFrames = recordedFrames
        self.publishedFrames = publishedFrames
        self.segmentCount = segmentCount
        self.startTimecode = startTimecode
    }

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
