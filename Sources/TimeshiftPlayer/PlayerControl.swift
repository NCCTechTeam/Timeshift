import Foundation
import SwiftUI
import AppKit
import TimeshiftCore

/// Lets Bitfocus Companion (or anything that can send HTTP) control the Player.
/// Listens on port 8764 and isn't advertised on the network.
///
///   GET          /api/status                            no header needed
///   GET or POST  /api/transport/play | pause | toggle
///   GET or POST  /api/transport/next-marker | previous-marker
///   GET or POST  /api/transport/marker?name=Sermon%20start
///   GET or POST  /api/transport/goto?time=1:23:45
///   GET or POST  /api/transport/jump?seconds=-10
///   GET or POST  /api/transport/behind-live[?minutes=5]
///   GET or POST  /api/transport/start
///   GET or POST  /api/captions/burn-in/on | off | toggle
///   GET or POST  /api/captions/key/on | off | toggle
///   GET or POST  /api/markers/add?preset=<name|number|id> | label=<text>[&color=red][&offset=-5]
///   GET          /api/presets                           no header needed
///
/// Every action needs the header X-Timeshift-Client (any value), so a web page can't press
/// buttons on the Player. Each action answers with the same status as /api/status.
final class PlayerControlServer {
    static let port: UInt16 = 8764

    private var server: HTTPServer?
    private weak var model: PlayerModel?
    var onStatusChange: ((String) -> Void)?

    init(model: PlayerModel) {
        self.model = model
    }

    var isRunning: Bool { server != nil }

    func start() throws {
        guard server == nil else { return }
        let server = HTTPServer(port: Self.port, serviceName: "Timeshift Player", serviceType: nil) { [weak self] request in
            self?.handle(request) ?? .error(503, "Not available")
        }
        server.onStatusChange = { [weak self] status in self?.onStatusChange?(status) }
        try server.start()
        self.server = server
    }

    func stop() {
        server?.stop()
        server = nil
    }

    // Runs on a network thread; everything touching the Player happens on the main thread.
    private func handle(_ request: HTTPRequest) -> HTTPResponse {
        let parts = request.pathComponents
        guard parts.count >= 2, parts[0] == "api" else { return .error(404, "Not Found") }
        if parts == ["api", "status"] {
            return onMain { .encode($0.controlStatus()) }
        }
        if parts == ["api", "presets"] {
            return onMain { .encode($0.presets) }
        }
        guard !(request.clientName ?? "").isEmpty else {
            return .error(403, "Add the header X-Timeshift-Client (any name) to control the Player")
        }
        let action = parts.dropFirst().joined(separator: "/")
        let q = request.query
        return onMain { model in
            if let problem = Self.perform(action, query: q, on: model) {
                // Say which path arrived, so a mistyped URL is easy to spot in Companion.
                if case .error(404, "Unknown action") = problem {
                    return .error(404, "Unknown action: \(request.path)")
                }
                return problem
            }
            return .encode(model.controlStatus())
        }
    }

    /// Carries out an action. Returns an error response, or nil when it worked.
    private static func perform(_ action: String, query q: [String: String], on model: PlayerModel) -> HTTPResponse? {
        if action.hasPrefix("captions/") {
            switch action {
            case "captions/burn-in/on": model.burnInCaptions = true
            case "captions/burn-in/off": model.burnInCaptions = false
            case "captions/burn-in/toggle": model.burnInCaptions.toggle()
            case "captions/key/on": model.setKeyOutput(true)
            case "captions/key/off": model.setKeyOutput(false)
            case "captions/key/toggle": model.setKeyOutput(!model.keyOutputEnabled)
            default: return .error(404, "Unknown action")
            }
            return nil
        }

        if action == "markers/add" {
            guard model.currentSession != nil else { return .error(409, "No recording is open on the Player") }
            guard model.canEdit else { return .error(409, "Markers can't be added to this recording on the Player") }
            var label = q["label"]
            var color = q["color"]
            if let key = q["preset"], !key.isEmpty {
                guard let preset = model.preset(matching: key) else { return .error(404, "Unknown preset \(key)") }
                label = (label?.isEmpty ?? true) ? preset.label : label
                color = color ?? preset.color
            }
            guard let label, !label.isEmpty else { return .error(400, "Give a label or a preset, like preset=Sermon%20start") }
            let offset = q["offset"].flatMap(Double.init) ?? 0
            let frame = model.positionFrame + Int((offset * (model.currentSession?.fps ?? 30)).rounded())
            model.addMarker(label: label, color: color ?? "blue", frame: frame)
            return nil
        }

        guard action.hasPrefix("transport/") else { return .error(404, "Unknown action") }
        guard model.currentSession != nil else { return .error(409, "No recording is open on the Player") }
        switch action {
        case "transport/play": if !model.isPlaying { model.togglePlay() }
        case "transport/pause": if model.isPlaying { model.togglePlay() }
        case "transport/toggle": model.togglePlay()
        case "transport/next-marker": model.nextMarker()
        case "transport/previous-marker": model.previousMarker()
        case "transport/start": model.goToStart()
        case "transport/marker":
            guard let name = q["name"], !name.isEmpty else { return .error(400, "Give the marker's name, like name=Sermon%20start") }
            let matches = model.markers.filter { $0.label.caseInsensitiveCompare(name) == .orderedSame }
            // The next one with that name after the playhead, otherwise the latest one before it.
            guard let marker = matches.first(where: { $0.frame > model.positionFrame + 1 }) ?? matches.last else {
                return .error(404, "No marker named \(name)")
            }
            model.jump(to: marker)
        case "transport/goto":
            guard let time = q["time"], model.frame(fromTyped: time) != nil else {
                return .error(400, "Give a time like time=1:23:45, time=1:23.12 or time=10:15%20AM")
            }
            model.goTo(time)
        case "transport/jump":
            guard let seconds = q["seconds"].flatMap(Double.init) else { return .error(400, "Give seconds, like seconds=-10") }
            model.jump(seconds: seconds)
        case "transport/behind-live":
            if let minutes = q["minutes"].flatMap(Int.init), minutes > 0 { model.jumpMinutes = minutes }
            model.goBehindLive()
        default:
            return .error(404, "Unknown action")
        }
        return nil
    }

    private func onMain(_ work: @escaping (PlayerModel) -> HTTPResponse) -> HTTPResponse {
        DispatchQueue.main.sync {
            guard let model else { return .error(503, "Not available") }
            return work(model)
        }
    }
}

/// What the Player reports to Companion, for button text and feedback.
struct PlayerControlStatus: Encodable {
    struct MarkerInfo: Encodable {
        let label: String
        let color: String
        let timecode: String
        /// Seconds from the playhead: positive ahead, negative behind.
        let seconds: Int
        /// The same as text, like "+0:01:23" or "-0:00:12".
        let countdown: String
    }

    let app = "Timeshift Player"
    let version: String
    let recording: String?
    let recordingInProgress: Bool
    let playing: Bool
    let outputActive: Bool
    let timecode: String
    let positionSeconds: Int
    let behindLiveSeconds: Int?
    let behindLive: String?
    let nextMarker: MarkerInfo?
    let previousMarker: MarkerInfo?
    let burnInCaptions: Bool
    let keyOutput: Bool
    let caption: String?
}

extension PlayerModel {
    func controlStatus() -> PlayerControlStatus {
        let session = currentSession
        let fps = session?.fps ?? 30
        let position = positionFrame

        func info(_ marker: Marker?) -> PlayerControlStatus.MarkerInfo? {
            guard let marker else { return nil }
            let seconds = Int((Double(marker.frame - position) / fps).rounded())
            let text = (seconds < 0 ? "-" : "+") + TimeFormat.duration(Double(abs(seconds)))
            return .init(label: marker.label, color: marker.color, timecode: timecode(marker.frame),
                         seconds: seconds, countdown: text)
        }

        let behind = session != nil && sessionIsRecording
            ? Int(Double(max(0, recordedFrames - position)) / fps) : nil
        return PlayerControlStatus(
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            recording: session?.displayTitle,
            recordingInProgress: session != nil && sessionIsRecording,
            playing: isPlaying,
            outputActive: outputActive,
            timecode: timecode(position),
            positionSeconds: Int(Double(position) / fps),
            behindLiveSeconds: behind,
            behindLive: behind.map { TimeFormat.duration(Double($0)) },
            nextMarker: info(markers.first { $0.frame > position + 1 }),
            previousMarker: info(markers.last { $0.frame <= position + 1 }),
            burnInCaptions: burnInCaptions,
            keyOutput: keyOutputEnabled,
            caption: activeCaption?.text)
    }
}

/// The Player's Settings window.
struct PlayerSettingsView: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var updater: Updater

    var body: some View {
        TabView {
            ShortcutsSettingsView(store: model.shortcuts, sections: ["Transport", "Markers", "Audio monitor"],
                                  note: "Hold the audio monitor key and press 1–8 to mute or unmute that channel.")
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            ShortcutsSettingsView(store: model.shortcuts, sections: [ShortcutStore.presetSection],
                                  note: "Each preset marker can have its own key. The presets come from the Recorder.")
                .tabItem { Label("Presets", systemImage: "bookmark") }
            downloadsTab
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
            companionTab
                .tabItem { Label("Companion", systemImage: "network") }
            UpdateSettingsView(updater: updater)
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        .frame(width: 560, height: 640)
    }

    private var downloadsTab: some View {
        VStack(spacing: 0) {
            Form {
                Section("When a new recording appears") {
                    Picker("Start", selection: $model.startMode) {
                        ForEach(PlayerModel.StartMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    if model.startMode == .waitForMarker {
                        Picker("Marker", selection: $model.startMarkerLabel) {
                            ForEach(startMarkerChoices, id: \.self) { label in
                                Text(label).tag(label)
                            }
                        }
                        Stepper(value: $model.startPrerollSeconds, in: 0...600, step: 5) {
                            LabeledContent("Start before the marker") {
                                Text(model.startPrerollSeconds == 0 ? "At the marker" : "\(model.startPrerollSeconds) s")
                            }
                        }
                        Text("Nothing downloads until someone adds this marker on the Recorder, a Player or Companion. If a recording has it more than once, the first one is used. Click Start Now… on the Player to stop waiting.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Text("Recordings this Player has already started keep their start. Change it with Change Start….")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Where downloads stop") {
                    Toggle("Stop downloading at a marker", isOn: $model.stopAtEndMarker)
                    if model.stopAtEndMarker {
                        Picker("Marker", selection: $model.endMarkerLabel) {
                            ForEach(markerChoices(including: model.endMarkerLabel), id: \.self) { label in
                                Text(label).tag(label)
                            }
                        }
                        Stepper(value: $model.endPostrollSeconds, in: 0...600, step: 5) {
                            LabeledContent("Keep after the marker") {
                                Text(model.endPostrollSeconds == 0 ? "Stop at the marker" : "\(model.endPostrollSeconds) s")
                            }
                        }
                        Text("Once this marker is added after the download's start, nothing past it (plus the time above) is downloaded. Until then, the download follows the recording.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section("Deleting unused video") {
                    Toggle("Delete downloaded video before the start and after the end", isOn: $model.autoDeleteOutsideMarkers)
                    Toggle("Delete downloaded recordings older than", isOn: $model.autoDeleteOldDownloads)
                    Stepper(value: $model.keepDays, in: 1...365) {
                        LabeledContent("Keep for") { Text("\(model.keepDays) days") }
                    }
                    .disabled(!model.autoDeleteOldDownloads)
                    Text("Runs on its own every hour, and with Clean Up Now in Info. The recording that's open is never deleted. Deleted video stays on the Recorder, so it can be downloaded again.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Download size for this venue") {
                    Picker("Download", selection: $model.defaultDownloadSize) {
                        ForEach(PlayerModel.DownloadSize.allCases) { size in
                            Text(size.title).tag(size)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    Text("New recordings download at this size automatically. 1080 is about a third of the data, for venues with slower connections or smaller drives. A 1080 copy plays out as 1080 at the recording's frame rate (1080p29.97 for 2160p29.97), so the switcher input it feeds must accept 1080.")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("Recordings without a 1080 copy (1080 input, or made with the copy turned off on the Recorder) always download at full size. To use the other size for one recording, use the Size switch next to the recording list.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Spacer(minLength: 0)
        }
    }

    /// The Recorder's preset markers, plus the saved choice if it isn't one of them.
    private var startMarkerChoices: [String] { markerChoices(including: model.startMarkerLabel) }

    private func markerChoices(including saved: String) -> [String] {
        var labels: [String] = []
        for label in model.presets.map(\.label) + [saved]
        where !labels.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
            labels.append(label)
        }
        return labels
    }

    private var companionTab: some View {
        VStack(spacing: 0) {
            Form {
                Section("Companion control") {
                    Toggle("Let Bitfocus Companion control playback (port \(String(PlayerControlServer.port)))",
                           isOn: $model.companionControlEnabled)
                    if !model.companionControlStatus.isEmpty {
                        Text(model.companionControlStatus).font(.callout).foregroundStyle(.secondary)
                    }
                    Text("Actions need the header X-Timeshift-Client. /api/status works without it. See the README for the list of actions.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Live Captions") {
                    Toggle("Let Live Captions on this Mac hear what the Player plays", isOn: $model.shareAudioWithLiveCaptions)
                    if !model.captionAudioStatus.isEmpty {
                        Text(model.captionAudioStatus).font(.callout).foregroundStyle(.secondary)
                    }
                    Text("In Live Captions, choose the input “Timeshift Player (this Mac)” and the channel to caption. It hears exactly what's going out, while playing. Only apps on this Mac can connect (port \(String(CaptionAudioServer.port))).")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Companion module") {
                    if let module = CompanionModule.bundled {
                        LabeledContent("Timeshift module") {
                            Button("Save Companion Module…") { CompanionModule.save(module) }
                        }
                        Text("Saves \(module.lastPathComponent). In Companion, go to Modules, choose Import module package, and pick this file. Then add a Timeshift connection with this Player's address.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("This copy of the Player doesn't include the Companion module. It's in the Timeshift releases on GitHub.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            Spacer(minLength: 0)
        }
    }
}

/// The Bitfocus Companion module package bundled inside the Player.
enum CompanionModule {
    static var bundled: URL? {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Companion", isDirectory: true),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
        return files.filter { $0.pathExtension == "tgz" }.sorted { $0.lastPathComponent > $1.lastPathComponent }.first
    }

    /// Asks where to save the package, then copies it there.
    static func save(_ module: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = module.lastPathComponent
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.message = "Save the Timeshift module for Bitfocus Companion"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.copyItem(at: module, to: destination)
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't save the Companion module"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
