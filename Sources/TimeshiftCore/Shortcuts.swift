import Foundation
import AppKit
import SwiftUI

// MARK: - Key combination

/// A key plus modifiers, such as ⇧M or ⌘G.
public struct KeyCombo: Codable, Hashable {
    public var keyCode: UInt16
    public var command = false
    public var option = false
    public var control = false
    public var shift = false
    /// How the key is shown ("M", "Space", "←"). Not part of equality.
    public var key: String

    public init(_ keyCode: UInt16, _ key: String, command: Bool = false, option: Bool = false,
                control: Bool = false, shift: Bool = false) {
        self.keyCode = keyCode
        self.key = key
        self.command = command
        self.option = option
        self.control = control
        self.shift = shift
    }

    public init?(event: NSEvent) {
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        let flags = event.modifierFlags
        keyCode = event.keyCode
        command = flags.contains(.command)
        option = flags.contains(.option)
        control = flags.contains(.control)
        shift = flags.contains(.shift)
        let typed = (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        key = Self.names[event.keyCode] ?? typed
        if key.isEmpty { return nil }
    }

    public var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key
    }

    public static func == (a: KeyCombo, b: KeyCombo) -> Bool {
        a.keyCode == b.keyCode && a.command == b.command && a.option == b.option
            && a.control == b.control && a.shift == b.shift
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCode)
        hasher.combine(command)
        hasher.combine(option)
        hasher.combine(control)
        hasher.combine(shift)
    }

    /// Keys whose name isn't the character they type.
    private static let names: [UInt16: String] = [
        49: "Space", 36: "Return", 76: "Enter", 48: "Tab", 51: "Delete", 117: "⌦", 53: "Esc",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
    ]

    /// Shortcuts macOS and text editing rely on, which can't be taken.
    public var isReserved: Bool {
        guard command else { return false }
        // Q W , H M C V X A Z
        return [12, 13, 43, 4, 46, 8, 9, 7, 0, 6].contains(keyCode) && !option && !control
    }

    /// Top-row and keypad digits 1-9, as numbers.
    public static func digit(forKeyCode code: UInt16) -> Int? {
        let digits: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
                                     83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9]
        return digits[code]
    }

    static let digitKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
}

// MARK: - Store

/// The shortcuts an app offers and the keys they're set to. Changes are saved and survive updates.
public final class ShortcutStore: ObservableObject {
    public struct Action: Identifiable, Equatable {
        public let id: String
        public let title: String
        public let section: String
        public let defaultCombo: KeyCombo?

        public init(_ id: String, _ title: String, section: String, default combo: KeyCombo?) {
            self.id = id
            self.title = title
            self.section = section
            self.defaultCombo = combo
        }
    }

    public static let presetSection = "Preset markers"

    @Published public private(set) var actions: [Action]
    /// Keys the user changed. A stored nil means "no shortcut".
    @Published private var custom: [String: Stored] = [:]

    private struct Stored: Codable, Equatable { var combo: KeyCombo? }
    private let storageKey: String
    private let fixed: [Action]

    public init(storageKey: String, actions: [Action]) {
        self.storageKey = storageKey
        self.fixed = actions
        self.actions = actions
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([String: Stored].self, from: data) {
            custom = saved
        }
    }

    /// Adds one shortcut per marker preset. The first nine default to 1-9 in list order.
    public func setPresets(_ presets: [MarkerPreset]) {
        let presetActions = presets.enumerated().map { index, preset in
            Action("preset.\(preset.id)", preset.label, section: Self.presetSection,
                   default: index < 9 ? KeyCombo(KeyCombo.digitKeyCodes[index], "\(index + 1)") : nil)
        }
        let updated = fixed + presetActions
        if updated != actions { actions = updated }
    }

    public func combo(for id: String) -> KeyCombo? {
        if let stored = custom[id] { return stored.combo }
        return actions.first { $0.id == id }?.defaultCombo
    }

    public func display(_ id: String) -> String { combo(for: id)?.display ?? "None" }

    public func isCustomized(_ id: String) -> Bool { custom[id] != nil }

    /// The action a key press runs. Keys the user set win over defaults.
    public func action(matching combo: KeyCombo) -> String? {
        if let action = actions.first(where: { custom[$0.id]?.combo == combo }) { return action.id }
        return actions.first { custom[$0.id] == nil && $0.defaultCombo == combo }?.id
    }

    /// Another action already using `combo`, if any.
    public func owner(of combo: KeyCombo, except id: String) -> Action? {
        actions.first { $0.id != id && self.combo(for: $0.id) == combo }
    }

    /// Sets an action's key (nil clears it). An action already using that key gets this one's
    /// old key, so no two actions share a key.
    public func assign(_ combo: KeyCombo?, to id: String) {
        let old = self.combo(for: id)
        var updated = custom
        if let combo {
            var gaveOldKey = false
            for action in actions where action.id != id && self.combo(for: action.id) == combo {
                updated[action.id] = Stored(combo: gaveOldKey ? nil : old)
                gaveOldKey = true
            }
        }
        updated[id] = Stored(combo: combo)
        custom = updated
        save()
    }

    public func restoreDefaults() {
        custom = [:]
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(custom) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

// MARK: - Listening for shortcuts

/// Runs shortcuts from key presses in the app's windows. Single keys are ignored while typing in
/// a text field; shortcuts with ⌘ or ⌃ still work there.
///
/// The `chordAction` (the audio monitor key) works two ways: tap it to run the action, or hold it
/// and press 1-8 to run `onChord` with that number instead.
public final class ShortcutMonitor {
    private var monitor: Any?
    private var chordHeld = false
    private var chordUsed = false

    public init(store: ShortcutStore, chordAction: String? = nil,
                perform: @escaping (String) -> Bool, onChord: ((Int) -> Void)? = nil) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self, weak store] event in
            guard let self, let store, !ShortcutCapture.isActive else { return event }
            if NSApp.keyWindow?.attachedSheet != nil { return event }
            guard let combo = KeyCombo(event: event) else { return event }

            if event.type == .keyUp {
                guard self.chordHeld, let chordAction, store.combo(for: chordAction)?.keyCode == event.keyCode else { return event }
                self.chordHeld = false
                if !self.chordUsed { _ = perform(chordAction) }
                return nil
            }

            let typing = NSApp.keyWindow?.firstResponder is NSText
            if typing && !combo.command && !combo.control { return event }

            if self.chordHeld, let onChord, let digit = KeyCombo.digit(forKeyCode: event.keyCode), digit <= 8 {
                self.chordUsed = true
                onChord(digit)
                return nil
            }

            guard let id = store.action(matching: combo) else { return event }
            if id == chordAction, onChord != nil {
                if !event.isARepeat {
                    self.chordHeld = true
                    self.chordUsed = false
                }
                return nil   // runs on key up, unless a number was pressed while held
            }
            return perform(id) ? nil : event
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// Catches the next key press for the Shortcuts settings. While it's active, shortcuts don't run.
enum ShortcutCapture {
    static private(set) var isActive = false
    private static var monitor: Any?

    /// Calls `done` with the pressed combination, or nil if Esc was pressed.
    static func begin(_ done: @escaping (KeyCombo?) -> Void) {
        end()
        isActive = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let combo = event.keyCode == 53 ? nil : KeyCombo(event: event)
            end()
            done(combo)
            return nil
        }
    }

    static func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isActive = false
    }
}

// MARK: - Settings page

/// A list of shortcuts that can be changed: click one, then press the new key.
public struct ShortcutsSettingsView: View {
    @ObservedObject var store: ShortcutStore
    let sections: [String]
    let note: String?
    @State private var capturing: String?
    @State private var message = ""

    public init(store: ShortcutStore, sections: [String], note: String? = nil) {
        self.store = store
        self.sections = sections
        self.note = note
    }

    public var body: some View {
        Form {
            ForEach(sections, id: \.self) { section in
                let actions = store.actions.filter { $0.section == section }
                Section(section) {
                    if actions.isEmpty {
                        Text("None yet.").foregroundStyle(.secondary)
                    }
                    ForEach(actions) { action in
                        HStack {
                            Text(action.title)
                            Spacer()
                            Button(capturing == action.id ? "Press a key…" : store.display(action.id)) {
                                capture(action)
                            }
                            .frame(minWidth: 110)
                            Button {
                                store.assign(nil, to: action.id)
                                message = "Cleared the shortcut for \(action.title)."
                            } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless)
                            .help("Remove this shortcut")
                            .disabled(store.combo(for: action.id) == nil)
                        }
                    }
                }
            }
            Section {
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
                Text("Click a shortcut, then press the new key (with ⇧ ⌥ ⌃ ⌘ if you like). Esc cancels.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore Defaults") {
                        store.restoreDefaults()
                        message = "Shortcuts are back to their defaults."
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            ShortcutCapture.end()
            capturing = nil
        }
    }

    private func capture(_ action: ShortcutStore.Action) {
        if capturing == action.id {
            ShortcutCapture.end()
            capturing = nil
            return
        }
        capturing = action.id
        message = ""
        ShortcutCapture.begin { combo in
            capturing = nil
            guard let combo else { return }
            if combo.isReserved {
                message = "\(combo.display) is used by macOS, so it can't be a shortcut."
                return
            }
            if let other = store.owner(of: combo, except: action.id) {
                let alert = NSAlert()
                alert.messageText = "\(combo.display) is already used for “\(other.title)”."
                alert.informativeText = "Use it for “\(action.title)” instead? “\(other.title)” will get \(store.display(action.id))."
                alert.addButton(withTitle: "Swap")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            store.assign(combo, to: action.id)
            message = "\(action.title) is now \(combo.display)."
        }
    }
}
