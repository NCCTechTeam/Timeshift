import Foundation
import SwiftUI
import AppKit
import IOKit

/// Identifies this Mac (the same for the Recorder and the Player on one computer).
public enum MachineIdentity {
    public static let id: String = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        if service != 0,
           let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String {
            return value
        }
        // Fallback: a random ID kept for this app.
        if let saved = UserDefaults.standard.string(forKey: "machineID") { return saved }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: "machineID")
        return made
    }()

    public static let name: String = Host.current().localizedName ?? "Mac"
}

/// A cue marker on a recording. Stored by the Recorder and shared with every Player.
public struct Marker: Codable, Identifiable, Hashable {
    public var id: String
    public var frame: Int
    public var label: String
    public var color: String
    public var author: String
    /// The Mac that added the marker (nil for markers from Companion). Only that Mac can rename it.
    public var authorID: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, frame: Int, label: String, color: String, author: String,
                authorID: String? = nil, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.frame = frame
        self.label = label
        self.color = color
        self.author = author
        self.authorID = authorID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// A one-click marker button.
public struct MarkerPreset: Codable, Identifiable, Hashable {
    public var id: String
    public var label: String
    public var color: String

    public init(id: String = UUID().uuidString, label: String, color: String) {
        self.id = id
        self.label = label
        self.color = color
    }

    public static let defaults: [MarkerPreset] = [
        MarkerPreset(label: "Walk-in", color: "green"),
        MarkerPreset(label: "Song", color: "purple"),
        MarkerPreset(label: "Announcements", color: "yellow"),
        MarkerPreset(label: "Sermon start", color: "blue"),
        MarkerPreset(label: "Baptism", color: "orange"),
        MarkerPreset(label: "Issue", color: "red"),
    ]
}

public enum MarkerColor {
    public static let all = ["red", "orange", "yellow", "green", "blue", "purple"]

    public static func color(_ name: String) -> Color {
        switch name.lowercased() {
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "purple": return .purple
        default: return .blue
        }
    }

    public static func normalized(_ name: String?) -> String {
        guard let name = name?.lowercased(), all.contains(name) else { return "blue" }
        return name
    }

    /// DaVinci Resolve's marker color names.
    static func resolveName(_ name: String) -> String {
        switch name.lowercased() {
        case "red": return "ResolveColorRed"
        case "orange": return "ResolveColorSand"
        case "yellow": return "ResolveColorYellow"
        case "green": return "ResolveColorGreen"
        case "purple": return "ResolveColorPurple"
        default: return "ResolveColorBlue"
        }
    }
}

/// Marker files written next to an exported recording.
public enum MarkerExport {
    /// Spreadsheet-friendly list.
    public static func csv(_ markers: [Marker], session: SessionInfo) -> String {
        var lines = ["Timecode,Time of day,Label,Added by"]
        for marker in markers.sorted(by: { $0.frame < $1.frame }) {
            let fields = [
                TimeFormat.timecode(frame: marker.frame, nominalFPS: session.nominalFPS),
                TimeFormat.clock(session.wallClock(forFrame: marker.frame)),
                marker.label,
                marker.author,
            ].map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            lines.append(fields.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// EDL that DaVinci Resolve imports as timeline markers
    /// (Timeline > Import > Timeline Markers from EDL).
    public static func resolveEDL(_ markers: [Marker], session: SessionInfo, title: String) -> String {
        var lines = ["TITLE: \(title)", "FCM: NON-DROP FRAME", ""]
        for (number, marker) in markers.sorted(by: { $0.frame < $1.frame }).enumerated() {
            let start = TimeFormat.timecode(frame: marker.frame, nominalFPS: session.nominalFPS)
            let end = TimeFormat.timecode(frame: marker.frame + 1, nominalFPS: session.nominalFPS)
            let label = marker.label.replacingOccurrences(of: "|", with: "/")
            lines.append(String(format: "%03d", number + 1) + "  001      V     C        \(start) \(end) \(start) \(end)  ")
            lines.append(" |C:\(MarkerColor.resolveName(marker.color)) |M:\(label) |D:1")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Shared marker panel UI

/// Preset buttons, free-text entry and the marker list. Used by both apps.
public struct MarkerPanel: View {
    let markers: [Marker]
    let presets: [MarkerPreset]
    let nominalFPS: Int
    let session: SessionInfo?
    let canAdd: Bool
    let canDelete: Bool
    let canRename: (Marker) -> Bool
    let addHint: String
    let onAddPreset: (MarkerPreset) -> Void
    let onAddCustom: (String, String) -> Void
    let onRename: (Marker, String) -> Void
    let onDelete: (Marker) -> Void
    let onJump: ((Marker) -> Void)?
    let onCreatePreset: (String, String) -> Void
    let onDeletePreset: (MarkerPreset) -> Void

    @State private var customLabel = ""
    @State private var customColor = "blue"
    @State private var editingPresets = false
    @State private var renaming: Marker?
    @State private var renameText = ""

    public init(markers: [Marker], presets: [MarkerPreset], nominalFPS: Int, session: SessionInfo?,
                canAdd: Bool, canDelete: Bool = true, canRename: @escaping (Marker) -> Bool = { _ in true },
                addHint: String,
                onAddPreset: @escaping (MarkerPreset) -> Void,
                onAddCustom: @escaping (String, String) -> Void,
                onRename: @escaping (Marker, String) -> Void,
                onDelete: @escaping (Marker) -> Void,
                onJump: ((Marker) -> Void)? = nil,
                onCreatePreset: @escaping (String, String) -> Void,
                onDeletePreset: @escaping (MarkerPreset) -> Void) {
        self.markers = markers
        self.presets = presets
        self.nominalFPS = nominalFPS
        self.session = session
        self.canAdd = canAdd
        self.canDelete = canDelete
        self.canRename = canRename
        self.addHint = addHint
        self.onAddPreset = onAddPreset
        self.onAddCustom = onAddCustom
        self.onRename = onRename
        self.onDelete = onDelete
        self.onJump = onJump
        self.onCreatePreset = onCreatePreset
        self.onDeletePreset = onDeletePreset
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Markers").font(.headline)
                Text(addHint).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Edit Presets…") { editingPresets = true }
                    .buttonStyle(.link)
            }

            FlowButtons(presets: presets, enabled: canAdd, onTap: onAddPreset)

            HStack(spacing: 6) {
                TextField("Custom marker", text: $customLabel)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addCustom)
                ColorDots(selection: $customColor)
                Button("Add", action: addCustom)
                    .disabled(!canAdd || customLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            List {
                if markers.isEmpty {
                    Text("No markers yet").foregroundStyle(.secondary)
                }
                ForEach(markers.sorted(by: { $0.frame > $1.frame })) { marker in
                    HStack(spacing: 8) {
                        if let onJump {
                            Button { onJump(marker) } label: { Image(systemName: "arrow.right.circle") }
                                .buttonStyle(.borderless)
                                .help("Go to this marker")
                        }
                        Button {
                            renameText = marker.label
                            renaming = marker
                        } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                            .help(canRename(marker) ? "Rename" : "Only the computer that added this marker can rename it")
                            .disabled(!canRename(marker))
                        Circle().fill(MarkerColor.color(marker.color)).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(marker.label).lineLimit(1)
                            Text(detail(for: marker)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if canDelete {
                            Button { onDelete(marker) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Delete")
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onJump?(marker) }
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 120)
        }
        .sheet(isPresented: $editingPresets) {
            PresetEditor(presets: presets, onCreate: onCreatePreset, onDelete: onDeletePreset)
        }
        .alert("Rename marker", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Label", text: $renameText)
            Button("Save") {
                if let renaming, !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                    onRename(renaming, renameText)
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private func addCustom() {
        let label = customLabel.trimmingCharacters(in: .whitespaces)
        guard canAdd, !label.isEmpty else { return }
        onAddCustom(label, customColor)
        customLabel = ""
    }

    private func detail(for marker: Marker) -> String {
        var parts = [TimeFormat.timecode(frame: marker.frame, nominalFPS: nominalFPS)]
        if let session { parts.append(TimeFormat.clock(session.wallClock(forFrame: marker.frame))) }
        parts.append(marker.author)
        return parts.joined(separator: "  ·  ")
    }
}

private struct FlowButtons: View {
    let presets: [MarkerPreset]
    let enabled: Bool
    let onTap: (MarkerPreset) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                Button { onTap(preset) } label: {
                    HStack(spacing: 4) {
                        if index < 9 { Text("\(index + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                        Text(preset.label).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .tint(MarkerColor.color(preset.color))
                .buttonStyle(.borderedProminent)
                .disabled(!enabled)
                .help(index < 9 ? "Shortcut: \(index + 1)" : "")
            }
        }
    }
}

private struct ColorDots: View {
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(MarkerColor.all, id: \.self) { name in
                Circle()
                    .fill(MarkerColor.color(name))
                    .frame(width: 14, height: 14)
                    .overlay(Circle().stroke(Color.primary, lineWidth: selection == name ? 2 : 0))
                    .onTapGesture { selection = name }
            }
        }
    }
}

private struct PresetEditor: View {
    let presets: [MarkerPreset]
    let onCreate: (String, String) -> Void
    let onDelete: (MarkerPreset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var color = "blue"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Marker Presets").font(.title3.bold())
            Text("Presets are shared by the Recorder and every Player. Keys 1–9 trigger the first nine.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(presets) { preset in
                    HStack {
                        Circle().fill(MarkerColor.color(preset.color)).frame(width: 10, height: 10)
                        Text(preset.label)
                        Spacer()
                        Button { onDelete(preset) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
            }
            .frame(minHeight: 200)
            HStack {
                TextField("New preset", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                ColorDots(selection: $color)
                Button("Add", action: add)
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 420, height: 420)
    }

    private func add() {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        onCreate(trimmed, color)
        label = ""
    }
}

// MARK: - Keyboard

/// App-wide single-key shortcuts that don't fire while the user is typing in a text field.
public final class KeyMonitor {
    private var monitor: Any?

    /// `handler` gets the key's characters (lowercased) and key code; return true if handled.
    public init(handler: @escaping (_ characters: String, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if NSApp.keyWindow?.firstResponder is NSText { return event }       // typing in a field
            if NSApp.keyWindow?.attachedSheet != nil { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags.contains(.command) || flags.contains(.control) { return event }
            let characters = (event.charactersIgnoringModifiers ?? "").lowercased()
            return handler(characters, event.keyCode, flags) ? nil : event
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
