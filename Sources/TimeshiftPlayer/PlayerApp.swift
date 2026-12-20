import SwiftUI
import AppKit
import TimeshiftCore

@main
struct PlayerApp: App {
    @StateObject private var model = PlayerModel()
    @StateObject private var updater = Updater(appName: "Timeshift Player", assetKeyword: "player")

    var body: some Scene {
        WindowGroup("Timeshift Player") {
            PlayerView(model: model)
                .frame(minWidth: 1000, minHeight: 780)
                .onAppear {
                    let player = model
                    updater.busyReason = {
                        player.isPlaying ? "Playback is running. Pause it before updating." : nil
                    }
                    updater.start()
                }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await updater.check(manual: true) } }
                    .disabled(updater.isChecking || updater.isInstalling)
            }
            CommandMenu("Transport") {
                // Shortcuts are handled by a key monitor (changeable in Settings → Shortcuts),
                // so the keys are shown in the titles rather than as menu shortcuts.
                let keys = model.shortcuts
                Button((model.isPlaying ? "Pause" : "Play") + "  (\(keys.display("playPause")))") { model.togglePlay() }
                Button("Back 1 Frame  (\(keys.display("frameBack")))") { model.step(-1) }
                Button("Forward 1 Frame  (\(keys.display("frameForward")))") { model.step(1) }
                Button("Back 10 Seconds  (\(keys.display("back10")))") { model.jump(seconds: -10) }
                Button("Forward 10 Seconds  (\(keys.display("forward10")))") { model.jump(seconds: 10) }
                Divider()
                Button("Previous Marker  (\(keys.display("previousMarker")))") { model.previousMarker() }
                Button("Next Marker  (\(keys.display("nextMarker")))") { model.nextMarker() }
                Button("Add Marker  (\(keys.display("addMarker")))") { model.addMarker(label: "Marker", color: "blue") }
                Divider()
                Button("Go to Time…  (\(keys.display("goTo")))") { model.goToFocusRequest += 1 }
                Button("Go to Start  (\(keys.display("goToStart")))") { model.goToStart() }
                Button("Go to \(model.jumpMinutes) Minutes Behind Live  (\(keys.display("behindLive")))") { model.goBehindLive() }
            }
        }

        Settings {
            PlayerSettingsView(model: model, updater: updater)
        }
    }
}

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    @State private var sidebar = "markers"
    @State private var goToText = ""
    @State private var goToMessage = ""
    @FocusState private var goToFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            topBar
                .onChange(of: model.goToFocusRequest) { _ in goToFocused = true }
                .sheet(item: $model.startChoice) { choice in
                    StartChooser(choice: choice,
                                 onStart: { model.chooseStart($0) },
                                 onCancel: { model.cancelStartChoice() })
                }
            statusLine
            Divider()
            HSplitView {
            VStack(spacing: 12) {
                PreviewView(sink: model.preview)
                    .overlay(CaptionOverlay(caption: model.showPreviewCaptions ? model.activeCaption : nil,
                                            style: model.captionStyle))
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topLeading) {
                        Button {
                            model.showPreviewCaptions.toggle()
                        } label: {
                            Label(model.showPreviewCaptions ? "Preview CC on" : "Preview CC off",
                                  systemImage: model.showPreviewCaptions ? "captions.bubble.fill" : "captions.bubble")
                                .font(.caption.bold())
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color.black.opacity(model.showPreviewCaptions ? 0.6 : 0.35))
                                .foregroundStyle(.white.opacity(model.showPreviewCaptions ? 1 : 0.7))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                        .padding(8)
                        .help("Show or hide captions on this preview only. The program output and key output don't change.")
                    }
                    .overlay(alignment: .topTrailing) {
                        if model.outputActive {
                            Label("ON AIR OUTPUT", systemImage: "dot.radiowaves.left.and.right")
                                .font(.caption.bold())
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color.red.opacity(0.85))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .padding(8)
                        }
                    }

                timeReadout

                TimelineBar(position: model.positionFrame,
                            downloadedStart: model.downloadedStartFrame,
                            downloaded: model.downloadedFrames,
                            recorded: model.recordedFrames,
                            markers: model.markers,
                            label: { model.timecode($0) },
                            onSeek: { model.seek(to: $0) })
                    .frame(height: 34)

                transport

                AudioMonitorBar(model: model)

                if !model.statusText.isEmpty {
                    Text(model.statusText)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .frame(minWidth: 640)

            VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $sidebar) {
                Text("Markers").tag("markers")
                Text("Captions").tag("captions")
                Text("Info").tag("info")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if sidebar == "captions" {
                CaptionPanel(model: model)
            } else if sidebar == "info" {
                InfoPanel(model: model)
            } else {
            MarkerPanel(markers: model.markers,
                        presets: model.presets,
                        nominalFPS: model.currentSession?.nominalFPS ?? 30,
                        session: model.currentSession,
                        canAdd: model.canEdit,
                        canDelete: false,
                        canEdit: { $0.authorID == MachineIdentity.id },
                        addHint: model.canEdit ? "Preset keys or \(model.shortcuts.display("addMarker")) add at the playhead"
                            : (model.playingDownloads ? "Read-only on a downloaded copy"
                               : (model.folderMode ? "Read-only while this recording is in progress" : "")),
                        onAddPreset: { model.addMarker(preset: $0) },
                        onAddCustom: { model.addMarker(label: $0, color: $1) },
                        onEdit: { model.editMarker($0, label: $1, frame: $2) },
                        currentFrame: { model.positionFrame },
                        currentFrameTitle: "Use playhead",
                        referenceFrame: model.currentSession == nil ? nil : model.positionFrame,
                        onDelete: { _ in },   // only the Recorder can delete markers
                        onJump: { model.jump(to: $0) },
                        onCreatePreset: { model.createPreset(label: $0, color: $1) },
                        onDeletePreset: { model.deletePreset($0) })
            }
            }
                .padding()
                .frame(minWidth: 320, idealWidth: 380, maxWidth: 480)
            }
        }
    }

    // MARK: Top bar

    /// Two rows so nothing is cut off: connection and output on top, the recording below.
    private var topBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Menu {
                    if model.recorders.isEmpty { Text("No recorders found") }
                    ForEach(model.recorders) { recorder in
                        Button(recorder.name) { model.connect(to: recorder) }
                    }
                } label: {
                    Label("Recorder", systemImage: "antenna.radiowaves.left.and.right")
                }
                .fixedSize()

                TextField("Address (e.g. 192.168.1.50)", text: $model.manualAddress)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160, idealWidth: 200, maxWidth: 220)
                    .onSubmit { model.connectManual() }
                Button("Connect") { model.connectManual() }
                    .fixedSize()
                Button { model.chooseFolder() } label: { Label("Open Folder…", systemImage: "folder") }
                    .fixedSize()
                    .help("Play recordings straight from a folder, without the Recorder running")
                Button { model.openDownloads() } label: { Label("Downloaded", systemImage: "arrow.down.circle") }
                    .fixedSize()
                    .help("Play recordings this Player has already downloaded. No Recorder or network needed.")

                Spacer(minLength: 10)

                Picker("Output", selection: $model.selectedOutputID) {
                    if model.outputDevices.isEmpty { Text("No DeckLink outputs").tag("") }
                    ForEach(model.outputDevices, id: \.identifier) { device in
                        Text(device.name).tag(device.identifier)
                    }
                }
                .fixedSize()
                .disabled(model.outputActive)

                Button(model.outputActive ? "Stop Output" : "Start Output") { model.toggleOutput() }
                    .buttonStyle(.borderedProminent)
                    .tint(model.outputActive ? .red : .accentColor)
                    .disabled(model.outputDevices.isEmpty)
                    .fixedSize()
            }

            HStack(spacing: 10) {
                Picker("Recording", selection: Binding(get: { model.selectedSessionID ?? "" },
                                                       set: { if !$0.isEmpty { model.openSession($0) } })) {
                    if model.sessions.isEmpty { Text("None").tag("") }
                    ForEach(model.sessions) { session in
                        Text(session.displayTitle + (session.has1080Copy ? "  ·  \(session.fullSizeLabel) + 1080" : "")).tag(session.id)
                    }
                }
                .frame(minWidth: 260, maxWidth: 440)

                if let session = model.currentSession, session.has1080Copy, !model.folderMode {
                    Picker("Size", selection: Binding(get: { model.playingSize }, set: { model.setSize($0) })) {
                        Text(session.fullSizeLabel).tag(PlayerModel.DownloadSize.full)
                        Text("1080").tag(PlayerModel.DownloadSize.hd1080)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("Which copy this Player downloads and plays for this recording. Set the usual choice in Settings → Downloads.")
                } else if model.folderMode, model.playingSize == .hd1080 {
                    Text("1080 copy").font(.caption).foregroundStyle(.secondary).fixedSize()
                }

                if model.waitingForMarkerSessionID != nil {
                    Button("Start Now…") { model.chooseStartInsteadOfWaiting() }
                        .fixedSize()
                        .help("Stop waiting for the start marker and choose where to start downloading")
                }

                Button("Change Start…") { model.changeStart() }
                    .fixedSize()
                    .disabled(model.folderMode || model.currentSession == nil)
                    .help("Choose where this Player starts downloading this recording")

                if model.newerSessionAvailable {
                    Button("New recording started — switch") { model.openNewestSession() }
                        .fixedSize()
                        .tint(.orange)
                }

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var statusLine: some View {
        HStack(spacing: 16) {
            Text(model.connectionStatus)
            Text(model.outputStatus)
            if !model.driverMessage.isEmpty { Text(model.driverMessage) }
            Spacer()
            Button("Show Cache Folder") { model.revealCache() }
                .buttonStyle(.link)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: Readout

    /// Timecode with how far behind live on the right; markers and Go to on their own rows below,
    /// so each line has the full width and nothing wraps.
    private var timeReadout: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.timecode(model.positionFrame))
                        .font(.system(size: 34, weight: .medium, design: .monospaced))
                        .fixedSize()
                    Text(model.wallClockText).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(model.behindLiveText)
                        .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.sessionIsRecording ? Color.primary : Color.secondary)
                    Text("Recorded \(model.timecode(model.recordedFrames))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text("Downloaded \(model.timecode(model.downloadedFrames))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .fixedSize()
            }
            MarkerCountdown(model: model)
            HStack(spacing: 6) {
                Button { model.step(-1) } label: { Label("1 frame", systemImage: "chevron.left") }
                    .fixedSize()
                    .help("Back 1 frame (←)")
                Button { model.step(1) } label: {
                    HStack(spacing: 4) { Text("1 frame"); Image(systemName: "chevron.right") }
                }
                .fixedSize()
                .help("Forward 1 frame (→)")
                TextField("Go to: 1:23:45, 1:23.12 (frames) or 10:15 AM", text: $goToText)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 200, idealWidth: 300, maxWidth: 340)
                    .focused($goToFocused)
                    .onSubmit(goTo)
                Button("Go", action: goTo)
                    .fixedSize()
                    .disabled(goToText.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .disabled(model.currentSession == nil)
            if !goToMessage.isEmpty {
                Text(goToMessage).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func goTo() {
        let text = goToText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if let problem = model.goTo(text) {
            goToMessage = problem
        } else {
            goToMessage = ""
            goToText = ""
            goToFocused = false
        }
    }

    // MARK: Transport

    private var transport: some View {
        HStack(spacing: 10) {
            Button { model.goToStart() } label: { Image(systemName: "backward.end.fill") }
                .help("Go to start (Home)")
            Button { model.jump(seconds: -10) } label: { Label("10s", systemImage: "gobackward.10") }
                .help("Back 10 seconds (Shift-Left)")
            Button { model.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                .help("Back 1 frame (Left)")
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 44)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .help("Play / Pause (Space)")
            Button { model.step(1) } label: { Image(systemName: "forward.frame.fill") }
                .help("Forward 1 frame (Right)")
            Button { model.jump(seconds: 10) } label: { Label("10s", systemImage: "goforward.10") }
                .help("Forward 10 seconds (Shift-Right)")

            Spacer()

            Stepper(value: $model.jumpMinutes, in: 1...240) {
                Text("\(model.jumpMinutes) min")
                    .monospacedDigit()
            }
            .fixedSize()
            Button("Go to \(model.jumpMinutes) min behind live") { model.goBehindLive() }
                .fixedSize()
                .help("Command-L")
        }
        .controlSize(.large)
    }
}

/// Scrub bar: dark = not recorded yet, grey = recorded, blue = downloaded and playable.
struct TimelineBar: View {
    let position: Int
    let downloadedStart: Int
    let downloaded: Int
    let recorded: Int
    let markers: [Marker]
    let label: (Int) -> String
    let onSeek: (Int) -> Void

    @State private var dragFrame: Int?
    @State private var lastSeek = Date.distantPast

    var body: some View {
        GeometryReader { geometry in
            let total = max(1, recorded)
            let width = geometry.size.width
            let x: (Int) -> CGFloat = { CGFloat(min(max(0, $0), total)) / CGFloat(total) * width }
            let shownFrame = dragFrame ?? position
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.25))
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.45))
                    .frame(width: max(0, x(downloaded) - x(downloadedStart)))
                    .offset(x: x(downloadedStart))
                ForEach(markers) { marker in
                    Rectangle()
                        .fill(MarkerColor.color(marker.color))
                        .frame(width: 3)
                        .offset(x: x(marker.frame) - 1.5)
                        .help(marker.label)
                }
                Rectangle().fill(Color.white)
                    .frame(width: 3)
                    .offset(x: x(shownFrame) - 1.5)
                    .shadow(radius: 1)
                if let dragFrame {
                    Text(label(dragFrame))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                        .offset(x: min(max(0, x(dragFrame) - 50), width - 100), y: -26)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fraction = min(max(0, value.location.x / max(1, width)), 1)
                        let frame = Int(fraction * CGFloat(total))
                        dragFrame = frame
                        if Date().timeIntervalSince(lastSeek) > 0.2 {
                            lastSeek = Date()
                            onSeek(frame)
                        }
                    }
                    .onEnded { value in
                        let fraction = min(max(0, value.location.x / max(1, width)), 1)
                        onSeek(Int(fraction * CGFloat(total)))
                        dragFrame = nil
                    }
            )
        }
    }
}

/// The Player's monitor row (meters + local mute buttons).
struct AudioMonitorBar: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        MonitorBar(levels: model.monitorLevels, muted: model.monitorMuted,
                   enabled: $model.monitorEnabled, mono: $model.monitorMono, volume: $model.monitorVolume,
                   note: "SDI output always carries all 8 channels.",
                   onToggle: { model.toggleMonitorChannel($0) },
                   onSolo: { model.soloMonitorChannel($0) },
                   onAll: { model.setAllMonitorChannels(on: $0) })
    }
}

/// Asks where this Player should start downloading (and playing) a recording.
struct StartChooser: View {
    enum Mode: Hashable { case beginning, marker, time, live }

    let choice: PlayerModel.StartChoice
    let onStart: (Int) -> Void
    let onCancel: () -> Void
    @State private var mode: Mode = .beginning
    @State private var markerID = ""
    @State private var timeText = ""
    @State private var problem = ""

    private var session: SessionInfo { choice.session }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(choice.changing ? "Change Where This Player Starts" : "Where Should This Player Start?")
                .font(.title3.bold())
            Text(session.displayTitle).foregroundStyle(.secondary)
            Text("Only video from this point on is downloaded. You can change it later with Change Start…")
                .font(.caption).foregroundStyle(.secondary)

            Picker("", selection: $mode) {
                Text("From the beginning").tag(Mode.beginning)
                Text("From a marker").tag(Mode.marker)
                Text("From a time").tag(Mode.time)
                if session.isRecording { Text("From the live point (now)").tag(Mode.live) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            if mode == .marker {
                if choice.markers.isEmpty {
                    Text("This recording has no markers yet.").font(.caption).foregroundStyle(.orange)
                } else {
                    Picker("Marker", selection: $markerID) {
                        ForEach(choice.markers) { marker in
                            Text("\(TimeFormat.timecode(frame: marker.frame, nominalFPS: session.nominalFPS))  \(marker.label)")
                                .tag(marker.id)
                        }
                    }
                }
            }
            if mode == .time {
                TextField("1:23:45, 1:23.12 or 10:15 AM", text: $timeText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            if !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Start", action: start)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 460)
        .onAppear {
            markerID = choice.markers.last?.id ?? ""
        }
    }

    private func start() {
        switch mode {
        case .beginning:
            onStart(0)
        case .marker:
            guard let marker = choice.markers.first(where: { $0.id == markerID }) else {
                problem = "Choose a marker."
                return
            }
            onStart(marker.frame)
        case .time:
            guard let frame = TimeInput.frame(from: timeText, session: session) else {
                problem = "That time isn't valid. Try 1:23:45, 1:23.12 or 10:15 AM."
                return
            }
            onStart(frame)
        case .live:
            onStart(max(session.recordedFrames, session.publishedFrames))
        }
    }
}

/// Next marker counting down (+) and previous marker counting up (−), relative to the playhead.
struct MarkerCountdown: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        let position = model.positionFrame
        let fps = model.currentSession?.nominalFPS ?? 30
        let next = model.markers.first { $0.frame > position }
        let previous = model.markers.last { $0.frame <= position }
        // Side by side, each half of the width; a long marker name is shortened, never the time.
        HStack(spacing: 18) {
            if let next {
                row(marker: next, offset: next.frame - position, fps: fps, title: "Next")
            }
            if let previous {
                row(marker: previous, offset: previous.frame - position, fps: fps, title: "Previous")
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
    }

    private func row(marker: Marker, offset: Int, fps: Int, title: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(MarkerColor.color(marker.color)).frame(width: 9, height: 9)
            Text("\(title): \(marker.label)")
                .lineLimit(1)
                .truncationMode(.tail)
            Text(TimeFormat.signedTimecode(frames: offset, nominalFPS: fps))
                .font(.callout.monospacedDigit().bold())
                .foregroundStyle(offset > 0 ? Color.green : Color.secondary)
                .fixedSize()
                .layoutPriority(1)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.jump(to: marker) }
        .help("\(title) marker: \(marker.label). Click to jump to it.")
    }
}

/// Storage on this Mac: free space, what's downloaded, and how long it can keep going.
struct InfoPanel: View {
    @ObservedObject var model: PlayerModel
    @State private var pendingDelete: PlayerModel.DownloadedRecording?

    var body: some View {
        let info = model.storage
        VStack(alignment: .leading, spacing: 12) {
            Text("Info").font(.headline)
            Form {
                CollapsibleSection("Storage", key: "player.storage") {
                    LabeledContent("Free space") {
                        Text(info.freeBytes.map { TimeFormat.bytes($0) } ?? "—")
                    }
                    LabeledContent(model.folderMode && !model.playingDownloads ? "This recording's folder" : "This recording (downloaded)") {
                        Text(TimeFormat.bytes(info.recordingBytes))
                    }
                    LabeledContent("All downloaded recordings") {
                        Text(TimeFormat.bytes(info.allDownloadsBytes))
                    }
                }
                CollapsibleSection("Estimate", key: "player.estimate") {
                    LabeledContent("Data rate") {
                        Text(info.bytesPerSecond.map { String(format: "%.0f Mbps", $0 * 8 / 1_000_000) } ?? "—")
                    }
                    LabeledContent("Room for about") {
                        Text(info.hoursLeft.map { Self.hoursText($0) } ?? "—")
                            .foregroundStyle((info.hoursLeft ?? 99) < 5 ? Color.orange : Color.primary)
                    }
                    Text("How much more video this Mac can download at this recording's data rate before the drive is full.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                CollapsibleSection("Downloaded recordings", key: "player.downloads") {
                    if model.downloads.isEmpty {
                        Text("Nothing downloaded yet").foregroundStyle(.secondary)
                    }
                    ForEach(model.downloads) { download in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(download.title).lineLimit(1)
                                Text(TimeFormat.bytes(download.bytes) + (model.isOpen(download) ? "  ·  playing now" : ""))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) { pendingDelete = download } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Delete this downloaded copy")
                        }
                    }
                    HStack {
                        Button("Clean Up Now") { model.cleanUpDownloads(manual: true) }
                            .help("Delete recordings older than \(model.keepDays) days and downloaded video outside each recording's start and end")
                        Button("Show in Finder") { model.revealCache() }
                    }
                    if !model.cleanupMessage.isEmpty {
                        Text(model.cleanupMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            Text("Updates every 5 seconds.").font(.caption2).foregroundStyle(.secondary)
        }
        .confirmationDialog("Delete this downloaded copy?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { download in
            Button("Delete \(TimeFormat.bytes(download.bytes))", role: .destructive) {
                model.deleteDownload(download)
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { download in
            Text("\(download.title) will be removed from this Mac permanently (not moved to the Trash). The original stays on the Recorder, so you can download it again."
                 + (model.isOpen(download) ? " It's playing now and will be closed." : ""))
        }
    }

    private static func hoursText(_ hours: Double) -> String {
        if hours >= 100 { return "more than 100 hours" }
        if hours >= 1 { return String(format: "%.1f hours", hours) }
        return String(format: "%.0f minutes", hours * 60)
    }
}
