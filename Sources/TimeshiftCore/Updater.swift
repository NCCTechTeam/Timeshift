import Foundation
import AppKit
import SwiftUI

/// Checks the Timeshift GitHub releases for a newer version and installs it in place.
///
/// A release is found through the GitHub API (latest published release of NCCTechTeam/Timeshift).
/// Its tag is the version (for example `v0.5`) and it must have each app attached as a zip,
/// as `build.sh` makes them ("Timeshift Recorder.zip", "Timeshift Player.zip").
///
/// Installing downloads the zip, unpacks it, clears the quarantine flag and re-signs the new
/// copy for this Mac (the same two commands as in the README), swaps it in for the running copy
/// after the app quits, and opens it again.
public final class Updater: ObservableObject {
    public struct Release: Equatable {
        public let version: String      // without a leading "v"
        public let notes: String
        public let pageURL: URL?
        public let assetURL: URL
        public let assetSize: Int
    }

    public static let releasesPage = URL(string: "https://github.com/NCCTechTeam/Timeshift/releases")!
    private static let latestAPI = URL(string: "https://api.github.com/repos/NCCTechTeam/Timeshift/releases/latest")!
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    private enum Keys {
        static let auto = "autoCheckForUpdates"
        static let last = "lastUpdateCheck"
    }

    /// Display name, such as "Timeshift Player".
    public let appName: String
    /// Word that identifies this app's zip among the release's downloads ("player" or "recorder").
    private let assetKeyword: String

    @Published public var autoCheck: Bool {
        didSet { UserDefaults.standard.set(autoCheck, forKey: Keys.auto) }
    }
    @Published public private(set) var lastCheck: Date?
    @Published public private(set) var status = ""
    @Published public private(set) var isChecking = false
    @Published public private(set) var isInstalling = false
    @Published public private(set) var downloadProgress: Double?
    @Published public private(set) var available: Release?

    /// Returns why the app can't restart right now (for example "A recording is in progress."), or nil.
    public var busyReason: () -> String? = { nil }

    private var timer: Timer?
    private var started = false
    /// An update was found while the app was busy; offer it once it isn't.
    private var promptPending = false
    private var progressObservation: NSKeyValueObservation?
    private var progressWindow: NSWindow?

    public init(appName: String, assetKeyword: String) {
        self.appName = appName
        self.assetKeyword = assetKeyword.lowercased()
        let defaults = UserDefaults.standard
        autoCheck = defaults.object(forKey: Keys.auto) as? Bool ?? true
        lastCheck = defaults.object(forKey: Keys.last) as? Date
    }

    public var currentVersion: String {
        Self.clean(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0")
    }

    /// "v0.4" style, for showing to people.
    public static func display(_ version: String) -> String { "v" + clean(version) }

    // MARK: - Scheduling

    /// Call once when the app has launched. Checks a little after launch and then hourly
    /// whether a day has passed since the last check.
    @MainActor
    public func start() {
        guard !started else { return }
        started = true
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            Task { @MainActor in self?.tick() }
        }
        // While an update is waiting for the app to be free, look every minute.
        _ = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.offerPendingIfFree() }
        }
    }

    @MainActor
    private func tick() {
        offerPendingIfFree()
        guard autoCheck else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.checkInterval { return }
        Task { await check(manual: false) }
    }

    @MainActor
    private func offerPendingIfFree() {
        guard promptPending, let release = available, !isInstalling, busyReason() == nil else { return }
        promptPending = false
        prompt(release)
    }

    // MARK: - Checking

    /// Looks for a newer release. A manual check always reports the result; an automatic one
    /// only speaks up when there's an update.
    @MainActor
    public func check(manual: Bool) async {
        guard !isChecking, !isInstalling else { return }
        isChecking = true
        status = "Checking for updates…"
        defer { isChecking = false }

        do {
            let latest = try await fetchLatest()
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: Keys.last)

            guard let latest else {
                available = nil
                status = "No releases have been published on GitHub yet."
                if manual { inform("No updates found", status) }
                return
            }
            guard Self.isNewer(latest.version, than: currentVersion) else {
                available = nil
                status = "You're up to date (\(Self.display(currentVersion)))."
                if manual { inform("You're up to date", "\(appName) \(Self.display(currentVersion)) is the newest version.") }
                return
            }
            guard let release = latest.release else {
                available = nil
                status = "\(Self.display(latest.version)) is on GitHub, but it doesn't include a \(appName) download."
                if manual { inform("Update not available for this app", status) }
                return
            }

            available = release
            status = "\(Self.display(release.version)) is available."
            if manual || busyReason() == nil {
                prompt(release)
            } else {
                promptPending = true
            }
        } catch {
            status = "Couldn't check for updates: \(error.localizedDescription)"
            if manual { inform("Couldn't check for updates", error.localizedDescription) }
        }
    }

    private struct Latest {
        let version: String
        let release: Release?   // nil when there's no download for this app
    }

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let body: String?
        let html_url: String?
        let assets: [GitHubAsset]
    }

    private struct GitHubAsset: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int
    }

    private func fetchLatest() async throws -> Latest? {
        var request = URLRequest(url: Self.latestAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("\(appName.replacingOccurrences(of: " ", with: ""))/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { return nil }
        guard code == 200 else { throw UpdateError.server(code) }

        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        let version = Self.clean(release.tag_name)
        let asset = release.assets.first { asset in
            let lower = asset.name.lowercased()
            let letters = lower.filter { $0.isLetter || $0.isNumber }
            return lower.hasSuffix(".zip") && letters.contains(assetKeyword)
        }
        guard let asset, let url = URL(string: asset.browser_download_url), url.scheme == "https",
              let host = url.host?.lowercased(), host == "github.com" || host.hasSuffix(".githubusercontent.com") else {
            return Latest(version: version, release: nil)
        }
        return Latest(version: version, release: Release(
            version: version,
            notes: release.body ?? "",
            pageURL: release.html_url.flatMap(URL.init(string:)),
            assetURL: url,
            assetSize: asset.size))
    }

    // MARK: - Asking

    /// Shows the "update available" question again, for the button in Settings.
    @MainActor
    public func offerAvailableUpdate() {
        if let available { prompt(available) }
    }

    @MainActor
    private func prompt(_ release: Release) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "\(appName) \(Self.display(release.version)) is available"
        var info = "You have \(Self.display(currentVersion)). Installing downloads the update from GitHub, replaces this copy of the app and restarts it. Your recordings, markers and settings are kept."
        if let reason = busyReason() {
            info += "\n\n\(reason) Installing will wait until you're done."
        }
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            let shortened = notes.count > 900 ? String(notes.prefix(900)) + "…" : notes
            info += "\n\nWhat's new:\n\(shortened)"
        }
        alert.informativeText = info
        alert.addButton(withTitle: "Install and Restart")
        alert.addButton(withTitle: "Skip for Now")
        guard alert.runModal() == .alertFirstButtonReturn else {
            promptPending = false
            return
        }
        if let reason = busyReason() {
            inform("Update will install later", "\(reason) The update will be offered again when you're done.")
            promptPending = true
            return
        }
        Task { await install(release) }
    }

    // MARK: - Installing

    @MainActor
    private func install(_ release: Release) async {
        guard !isInstalling else { return }
        let fileManager = FileManager.default
        let appURL = Bundle.main.bundleURL
        let parent = appURL.deletingLastPathComponent()

        guard appURL.pathExtension == "app" else {
            return fail("This copy isn't running as an app, so it can't update itself.")
        }
        if appURL.path.contains("/AppTranslocation/") {
            return fail("macOS is running this app from a temporary location. Move \(appURL.lastPathComponent) into the Applications folder, open it from there, and try again.")
        }
        guard fileManager.isWritableFile(atPath: parent.path) else {
            return fail("This Mac account can't change files in \(parent.path). Sign in as an administrator, or move the app to a folder you can change, and try again.")
        }

        isInstalling = true
        downloadProgress = 0
        status = "Downloading \(Self.display(release.version))…"
        showProgressWindow()
        defer {
            isInstalling = false
            downloadProgress = nil
            progressObservation = nil
            progressWindow?.close()
            progressWindow = nil
        }

        do {
            let work = fileManager.temporaryDirectory.appendingPathComponent("TimeshiftUpdate-\(UUID().uuidString)")
            try fileManager.createDirectory(at: work, withIntermediateDirectories: true)

            let zip = work.appendingPathComponent("update.zip")
            try await download(release.assetURL, to: zip)

            downloadProgress = nil
            status = "Unpacking…"
            let extract = work.appendingPathComponent("extract")
            try await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, extract.path])
            guard let newApp = Self.findApp(in: extract) else { throw UpdateError.noApp }
            guard Bundle(url: newApp)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                throw UpdateError.wrongApp(newApp.lastPathComponent)
            }

            status = "Preparing the new version…"
            // Same as the README's Terminal commands: clear quarantine, sign for this Mac.
            try await Self.run("/usr/bin/xattr", ["-cr", newApp.path])
            try await Self.run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", newApp.path])

            // Put the new copy next to the old one so the swap is a quick rename.
            let staged = parent.appendingPathComponent(".\(appURL.lastPathComponent).update")
            try? fileManager.removeItem(at: staged)
            try await Self.run("/usr/bin/ditto", [newApp.path, staged.path])

            let script = work.appendingPathComponent("install.sh")
            try Self.installScript.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier),
                                 appURL.path, staged.path, work.path]
            try process.run()

            status = "Restarting…"
            NSApp.terminate(nil)
        } catch {
            status = "Update failed: \(error.localizedDescription)"
            inform("Update failed", "\(error.localizedDescription)\n\nYou can also download it from the Releases page on GitHub.")
        }
    }

    /// Waits for the app to quit, swaps in the new copy (restoring the old one if that fails)
    /// and opens the app again.
    private static let installScript = """
    #!/bin/sh
    PID="$1"; OLD="$2"; NEW="$3"; WORK="$4"
    i=0
    while kill -0 "$PID" 2>/dev/null; do
      sleep 0.5
      i=$((i + 1))
      [ "$i" -gt 240 ] && exit 1
    done
    BACKUP="$OLD.previous"
    rm -rf "$BACKUP"
    if mv "$OLD" "$BACKUP"; then
      if mv "$NEW" "$OLD"; then
        rm -rf "$BACKUP"
      else
        mv "$BACKUP" "$OLD"
      fi
    fi
    rm -rf "$WORK"
    open "$OLD"
    """

    @MainActor
    private func download(_ url: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: url) { temporary, response, error in
                if let error { continuation.resume(throwing: error); return }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard let temporary, code == 200 else {
                    continuation.resume(throwing: UpdateError.server(code))
                    return
                }
                do {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
                let fraction = progress.fractionCompleted
                DispatchQueue.main.async { self?.downloadProgress = fraction }
            }
            task.resume()
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.terminationHandler = { finished in
                let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if finished.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let name = URL(fileURLWithPath: tool).lastPathComponent
                    continuation.resume(throwing: UpdateError.tool(name, output.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }

    private static func findApp(in folder: URL) -> URL? {
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
        if let app = items.first(where: { $0.pathExtension == "app" }) { return app }
        for item in items where item.hasDirectoryPath && !item.lastPathComponent.hasPrefix("__MACOSX") {
            if let app = findApp(in: item) { return app }
        }
        return nil
    }

    // MARK: - Windows

    @MainActor
    private func showProgressWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Updating \(appName)"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: UpdateProgressView(updater: self))
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        progressWindow = window
    }

    @MainActor
    private func inform(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @MainActor
    private func fail(_ message: String) {
        status = "Update failed: \(message)"
        inform("Can't install the update", message)
    }

    // MARK: - Versions

    static func clean(_ version: String) -> String {
        var text = version.trimmingCharacters(in: .whitespaces)
        if text.first == "v" || text.first == "V" { text.removeFirst() }
        return text
    }

    /// Compares dotted versions number by number, so 0.10 is newer than 0.9.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ value: String) -> [Int] {
            clean(value).split(separator: ".").map { piece in
                Int(piece.prefix { $0.isNumber }) ?? 0
            }
        }
        let a = parts(candidate), b = parts(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }
}

enum UpdateError: LocalizedError {
    case server(Int)
    case noApp
    case wrongApp(String)
    case tool(String, String)

    var errorDescription: String? {
        switch self {
        case .server(let code):
            return code == 403 ? "GitHub is limiting requests right now. Try again in a little while."
                               : "GitHub answered with an error (\(code))."
        case .noApp: return "The download didn't contain an app."
        case .wrongApp(let name): return "The download contained \(name), which isn't this app."
        case .tool(let name, let output): return "\(name) failed. \(output)"
        }
    }
}

private struct UpdateProgressView: View {
    @ObservedObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(updater.status)
            if let progress = updater.downloadProgress {
                ProgressView(value: progress)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// The Updates section for each app's Settings window.
public struct UpdateSettingsView: View {
    @ObservedObject var updater: Updater

    public init(updater: Updater) {
        self.updater = updater
    }

    public var body: some View {
        Form {
            Section("Updates") {
                LabeledContent("Current version", value: Updater.display(updater.currentVersion))
                Toggle("Check for updates automatically (once a day)", isOn: $updater.autoCheck)
                HStack(spacing: 8) {
                    Button("Check for Updates") {
                        Task { await updater.check(manual: true) }
                    }
                    .disabled(updater.isChecking || updater.isInstalling)
                    if updater.isChecking { ProgressView().controlSize(.small) }
                    if let release = updater.available, !updater.isInstalling {
                        Button("Install \(Updater.display(release.version)) and Restart") {
                            updater.offerAvailableUpdate()
                        }
                    }
                }
                if !updater.status.isEmpty {
                    Text(updater.status).font(.callout).foregroundStyle(.secondary)
                }
                if let last = updater.lastCheck {
                    Text("Last checked \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Link("Releases on GitHub", destination: Updater.releasesPage)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480)
    }
}

// All of Updater's state is changed on the main thread, so it's safe to refer to from
// the timer and download callbacks that hop back to the main thread.
extension Updater: @unchecked Sendable {}
