import SwiftUI
import AppKit
import TimeshiftCore

@main
struct PlayerApp: App {
    @StateObject private var model = PlayerModel()

    var body: some Scene {
        WindowGroup("Timeshift Player") {
            PlayerView(model: model)
                .frame(minWidth: 1000, minHeight: 780)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Transport") {
                // Single-key shortcuts (Space, arrows, Home, [ ], M, 1-9) are handled by a key
                // monitor so they don't fire while typing in a text field.
                Button(model.isPlaying ? "Pause  (Space)" : "Play  (Space)") { model.togglePlay() }
                Button("Back 1 Frame  (←)") { model.step(-1) }
                Button("Forward 1 Frame  (→)") { model.step(1) }
                Button("Back 10 Seconds  (⇧←)") { model.jump(seconds: -10) }
                Button("Forward 10 Seconds  (⇧→)") { model.jump(seconds: 10) }
                Divider()
                Button("Previous Marker  ([)") { model.previousMarker() }
                Button("Next Marker  (])") { model.nextMarker() }
                Button("Add Marker  (M)") { model.addMarker(label: "Marker", color: "blue") }
                Divider()
                Button("Go to Time…") { model.goToFocusRequest += 1 }
                    .keyboardShortcut("g", modifiers: [.command])
                Button("Go to Start  (Home)") { model.goToStart() }
                Button("Go to \(model.jumpMinutes) Minutes Behind Live") { model.goBehindLive() }
                    .keyboardShortcut("l", modifiers: [.command])
            }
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
            statusLine
            Divider()
            HSplitView {
            VStack(spacing: 12) {
                PreviewView(sink: model.preview)
                    .overlay(CaptionOverlay(caption: model.activeCaption, style: model.captionStyle))
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if sidebar == "captions" {
                CaptionPanel(model: model)
            } else {
            MarkerPanel(markers: model.markers,
                        presets: model.presets,
                        nominalFPS: model.currentSession?.nominalFPS ?? 30,
                        session: model.currentSession,
                        canAdd: model.canEdit,
                        canDelete: false,
                        canRename: { $0.authorID == MachineIdentity.id },
                        addHint: model.canEdit ? "Keys 1–9 or M add at the playhead"
                            : (model.playingDownloads ? "Read-only on a downloaded copy"
                               : (model.folderMode ? "Read-only while this recording is in progress" : "")),
                        onAddPreset: { model.addMarker(preset: $0) },
                        onAddCustom: { model.addMarker(label: $0, color: $1) },
                        onRename: { model.renameMarker($0, to: $1) },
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

    private var topBar: some View {
        HStack(spacing: 14) {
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
                .frame(width: 200)
                .onSubmit { model.connectManual() }
            Button("Connect") { model.connectManual() }
            Button { model.chooseFolder() } label: { Label("Open Folder…", systemImage: "folder") }
                .help("Play recordings straight from a folder, without the Recorder running")
            Button { model.openDownloads() } label: { Label("Downloaded", systemImage: "arrow.down.circle") }
                .help("Play recordings this Player has already downloaded. No Recorder or network needed.")

            Picker("Recording", selection: Binding(get: { model.selectedSessionID ?? "" },
                                                   set: { if !$0.isEmpty { model.openSession($0) } })) {
                if model.sessions.isEmpty { Text("None").tag("") }
                ForEach(model.sessions) { session in
                    Text(session.displayTitle).tag(session.id)
                }
            }
            .frame(maxWidth: 300)

            if model.newerSessionAvailable {
                Button("New recording started — switch") { model.openNewestSession() }
                    .tint(.orange)
            }

            Spacer()

            Picker("Output", selection: $model.selectedOutputID) {
                if model.outputDevices.isEmpty { Text("No DeckLink outputs").tag("") }
                ForEach(model.outputDevices, id: \.identifier) { device in
                    Text(device.name).tag(device.identifier)
                }
            }
            .frame(maxWidth: 260)
            .disabled(model.outputActive)

            Button(model.outputActive ? "Stop Output" : "Start Output") { model.toggleOutput() }
                .buttonStyle(.borderedProminent)
                .tint(model.outputActive ? .red : .accentColor)
                .disabled(model.outputDevices.isEmpty)
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 4)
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

    private var timeReadout: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.timecode(model.positionFrame))
                    .font(.system(size: 34, weight: .medium, design: .monospaced))
                Text(model.wallClockText).font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Button { model.step(-1) } label: { Label("1 frame", systemImage: "chevron.left") }
                        .help("Back 1 frame (←)")
                    Button { model.step(1) } label: {
                        HStack(spacing: 4) { Text("1 frame"); Image(systemName: "chevron.right") }
                    }
                    .help("Forward 1 frame (→)")
                    TextField("Go to: 1:23:45, 1:23.12 (frames) or 10:15 AM", text: $goToText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                        .focused($goToFocused)
                        .onSubmit(goTo)
                    Button("Go", action: goTo)
                        .disabled(goToText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .controlSize(.small)
                .disabled(model.currentSession == nil)
                if !goToMessage.isEmpty {
                    Text(goToMessage).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(model.behindLiveText)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .foregroundStyle(model.sessionIsRecording ? Color.primary : Color.secondary)
                Text("Recorded \(model.timecode(model.recordedFrames))  ·  Downloaded \(model.timecode(model.downloadedFrames))")
                    .font(.caption).foregroundStyle(.secondary)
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
                .help("Command-L")
        }
        .controlSize(.large)
    }
}

/// Scrub bar: dark = not recorded yet, grey = recorded, blue = downloaded and playable.
struct TimelineBar: View {
    let position: Int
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
                    .frame(width: x(downloaded))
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
