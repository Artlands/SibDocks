import AppKit

struct AppUpdate: Equatable, Sendable {
    static let releases = URL(string: "https://github.com/Artlands/SibDocks/releases")!
    static let endpoint = URL(string: "https://api.github.com/repos/Artlands/SibDocks/releases/latest")!

    let version: String
    let digest: String
    var notes: URL { Self.releases.appending(path: "tag/v\(version)") }
    var archive: URL { Self.releases.appending(path: "download/v\(version)/SibDocks-\(version).zip") }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
            let digest: String?
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    // The release workflow publishes vMAJOR.MINOR.PATCH. Only construct download
    // URLs from a validated tag, never from an arbitrary URL in the API response.
    static func available(in data: Data, current: String) throws -> AppUpdate? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        func components(_ version: String) throws -> [Int] {
            let fields = version.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw UpdateError.metadata }
            return try fields.map {
                guard let n = Int($0), n >= 0, String(n) == $0 else { throw UpdateError.metadata }
                return n
            }
        }
        guard !release.draft, !release.prerelease, release.tag_name.hasPrefix("v") else {
            throw UpdateError.metadata
        }
        let version = String(release.tag_name.dropFirst())
        guard try components(current).lexicographicallyPrecedes(components(version)) else { return nil }
        guard let asset = release.assets.first(where: { $0.name == "SibDocks-\(version).zip" }),
              asset.state == "uploaded", let digest = asset.digest,
              digest.wholeMatch(of: /sha256:[0-9a-f]{64}/) != nil else { throw UpdateError.metadata }
        return AppUpdate(version: version, digest: String(digest.dropFirst(7)))
    }

    static func check(current: String) async throws -> AppUpdate? {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("SibDocks/\(current)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.unavailable }
        return try available(in: data, current: current)
    }
}

enum UpdateError: LocalizedError {
    case unavailable, metadata, verification, incompatible, replacement

    var errorDescription: String? {
        switch self {
        case .unavailable: "GitHub couldn’t provide the update. Try again later."
        case .metadata: "The latest release doesn’t have valid update information."
        case .verification: "The download couldn’t be verified as an official SibDocks release."
        case .incompatible: "This update isn’t compatible with this Mac."
        case .replacement: "SibDocks couldn’t replace this copy. You can install the update from GitHub."
        }
    }
}

struct UpdatePreferences {
    let defaults: UserDefaults

    var automatic: Bool {
        get { defaults.object(forKey: "automaticUpdateChecks") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "automaticUpdateChecks") }
    }
    var skipped: String? {
        get { defaults.string(forKey: "skippedUpdate") }
        nonmutating set { defaults.set(newValue, forKey: "skippedUpdate") }
    }
    var lastCheck: Date? {
        get { defaults.object(forKey: "lastUpdateCheck") as? Date }
        nonmutating set { defaults.set(newValue, forKey: "lastUpdateCheck") }
    }

    func due(at now: Date) -> Bool {
        guard automatic else { return false }
        guard let lastCheck else { return true }
        return lastCheck > now || now.timeIntervalSince(lastCheck) >= 24 * 60 * 60
    }

    func shouldOffer(_ version: String, manual: Bool) -> Bool {
        manual || (automatic && version != skipped)
    }
}

@MainActor final class UpdateController: NSObject {
    private let preferences = UpdatePreferences(defaults: .standard)
    private let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    private let checkItem = NSMenuItem()
    private let automaticItem = NSMenuItem()
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var pending: AppUpdate?

    func addItems(to menu: NSMenu) {
        checkItem.title = "Check for Updates…"
        checkItem.target = self
        checkItem.action = #selector(checkManually)
        menu.addItem(checkItem)
        automaticItem.title = "Automatically Check for Updates"
        automaticItem.target = self
        automaticItem.action = #selector(toggleAutomatic)
        automaticItem.state = preferences.automatic ? .on : .off
        menu.addItem(automaticItem)
    }

    func start() {
        // A menu bar app may stay open for weeks. Retry failed checks on the
        // next hourly tick, but persist successful checks across launches.
        guard current != nil else { return }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        timer.fireDate = Date(timeIntervalSinceNow: 10)
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        task?.cancel()
    }

    @objc private func toggleAutomatic() {
        preferences.automatic.toggle()
        automaticItem.state = preferences.automatic ? .on : .off
        checkIfDue()
    }

    private func checkIfDue() {
        if preferences.due(at: Date()) { check(manual: false) }
    }

    @objc private func checkManually() { check(manual: true) }

    private func check(manual: Bool) {
        guard task == nil else { return }
        guard let current, Bundle.main.bundleIdentifier == "com.artlands.sibdocks" else {
            if manual { showMessage("Open SibDocks.app to check for updates", "This is a development build.") }
            return
        }
        checkItem.title = "Checking for Updates…"
        checkItem.isEnabled = false
        task = Task {
            defer {
                task = nil
                checkItem.isEnabled = true
                checkItem.title = pending.map { "Update to SibDocks \($0.version)…" } ?? "Check for Updates…"
            }
            let result: AppUpdate?
            do {
                result = try await AppUpdate.check(current: current)
            } catch {
                guard !Task.isCancelled, manual else { return }
                showMessage("Couldn’t check for updates", error.localizedDescription, fallback: AppUpdate.releases)
                return
            }
            guard !Task.isCancelled, manual || preferences.automatic else { return }
            preferences.lastCheck = Date()
            pending = nil
            guard let update = result else {
                if manual { showMessage("You’re up to date", "You’re running SibDocks \(current).") }
                return
            }
            guard preferences.shouldOffer(update.version, manual: manual) else { return }
            pending = update
            guard offer(update, current: current, manual: manual) else { return }
            do {
                try await install(update, current: current)
                NSApp.terminate(nil)
            } catch {
                guard !Task.isCancelled else { return }
                showMessage("Couldn’t install SibDocks \(update.version)", error.localizedDescription, fallback: update.notes)
            }
        }
    }

    private func offer(_ update: AppUpdate, current: String, manual: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "SibDocks \(update.version) is available"
        alert.informativeText = "You’re running \(current). Would you like to download the update and restart SibDocks?"
        let install = alert.addButton(withTitle: "Update and Restart")
        // A background check can finish while the user is typing in another app.
        if !manual { install.keyEquivalent = "" }
        alert.addButton(withTitle: "Remind Me Later").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Release Notes")
        alert.addButton(withTitle: "Skip This Version")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertThirdButtonReturn: NSWorkspace.shared.open(update.notes)
        case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3):
            preferences.skipped = update.version
            pending = nil
        default: break
        }
        return false
    }

    private func install(_ update: AppUpdate, current: String) async throws {
        checkItem.title = "Installing SibDocks \(update.version)…"
        let progress = NSAlert()
        progress.messageText = checkItem.title
        progress.informativeText = "SibDocks will restart after it downloads and verifies the update."
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 260, height: 16))
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        progress.accessoryView = bar
        let cancel = progress.addButton(withTitle: "Cancel")
        cancel.target = self
        cancel.action = #selector(cancelInstall)
        progress.window.makeKeyAndOrderFront(nil)
        defer { progress.window.orderOut(nil) }
        try await UpdateInstaller.install(update, current: current)
    }

    @objc private func cancelInstall() { task?.cancel() }

    private func showMessage(_ title: String, _ message: String, fallback: URL? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if fallback != nil { alert.addButton(withTitle: "View Releases") }
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn, let fallback { NSWorkspace.shared.open(fallback) }
    }
}
