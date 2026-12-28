import AppKit
import Testing
@testable import SibDocks

private let hash = String(repeating: "ab", count: 32)

private func release(_ version: String, draft: Bool = false, prerelease: Bool = false,
                     digest: String = hash, asset: String? = nil) -> Data {
    let name = asset ?? "SibDocks-\(version).zip"
    return Data("""
        {"tag_name":"v\(version)","draft":\(draft),"prerelease":\(prerelease),"assets":[
          {"name":"\(name)","state":"uploaded","digest":"sha256:\(digest)",
           "browser_download_url":"https://example.org/unrelated.zip"}
        ]}
        """.utf8)
}

@Test func onlyNewerStableVersions() throws {
    #expect(try AppUpdate.available(in: release("0.1.1"), current: "0.1.1") == nil)
    #expect(try AppUpdate.available(in: release("0.9.9"), current: "0.10.0") == nil)
    let newer = try #require(try AppUpdate.available(in: release("0.1.10"), current: "0.1.9"))
    #expect(newer.version == "0.1.10")
    #expect(newer.digest == hash)
    #expect(newer.archive.absoluteString == "https://github.com/Artlands/SibDocks/releases/download/v0.1.10/SibDocks-0.1.10.zip")
    #expect(newer.notes.absoluteString == "https://github.com/Artlands/SibDocks/releases/tag/v0.1.10")
    #expect(try AppUpdate.available(in: release("1.0.0"), current: "0.99.99") != nil)
}

@Test func rejectsInvalidReleases() {
    for data in [release("1.0.0", draft: true), release("1.0.0", prerelease: true),
                 release("1.0.0-beta"), release("1..2"), release("1.0.0/../other"),
                 release("1.0.0", digest: "bad"), release("1.0.0", asset: "source.zip"),
                 Data("not JSON".utf8)] {
        #expect(throws: (any Error).self) { try AppUpdate.available(in: data, current: "0.1.1") }
    }
}

@Test func automaticChecksPersistAcrossLaunches() throws {
    let name = "SibDocksTests." + UUID().uuidString
    let store = try #require(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    let prefs = UpdatePreferences(defaults: store)
    let now = Date()
    #expect(prefs.due(at: now))
    prefs.lastCheck = now
    prefs.skipped = "1.0.0"
    let next = UpdatePreferences(defaults: store)
    #expect(!next.due(at: now.addingTimeInterval(86399)))
    #expect(next.due(at: now.addingTimeInterval(86400)))
    #expect(next.due(at: now.addingTimeInterval(-60)))
    #expect(next.skipped == "1.0.0")
    #expect(!next.shouldOffer("1.0.0", manual: false))
    #expect(next.shouldOffer("1.0.0", manual: true))
    #expect(next.shouldOffer("1.0.1", manual: false))
    next.automatic = false
    #expect(!prefs.due(at: now.addingTimeInterval(90000)))
    #expect(!prefs.shouldOffer("1.0.1", manual: false))
    #expect(prefs.shouldOffer("1.0.1", manual: true))
}

@MainActor @Test func statusMenuWiring() throws {
    let controller = UpdateController()
    let menu = NSMenu()
    menu.autoenablesItems = false
    controller.addItems(to: menu)
    for title in ["Check for Updates…", "Automatically Check for Updates"] {
        let item = try #require(menu.item(withTitle: title))
        let action = try #require(item.action)
        #expect(item.isEnabled)
        #expect(item.target === controller)
        #expect(controller.responds(to: action))
    }
}

private func scratchDirectory() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

@Test func replacementRollsBackWhenRelaunchFails() throws {
    let folder = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let old = folder.appending(path: "Current.app")
    let new = folder.appending(path: "Update.app")
    for app in [old, new] {
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try Data(app.lastPathComponent.utf8).write(to: app.appending(path: "marker"))
    }
    func marker() throws -> String { try String(contentsOf: old.appending(path: "marker"), encoding: .utf8) }
    struct SimulatedFailure: Error {}
    #expect(throws: SimulatedFailure.self) {
        try UpdateInstaller.replace(old, with: new) {
            #expect(try marker() == "Update.app")
            throw SimulatedFailure()
        }
    }
    #expect(try marker() == "Current.app")
    try UpdateInstaller.replace(old, with: new) {}
    #expect(try marker() == "Update.app")
}

@Test func rejectsUntrustedDownloads() throws {
    let folder = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let zip = folder.appending(path: "bad.zip")
    try Data("corrupt".utf8).write(to: zip)
    let update = AppUpdate(version: "1.0.0", digest: hash)
    #expect(throws: UpdateError.verification) {
        try UpdateInstaller.stage(zip, update: update, for: folder)
    }
    #expect(throws: UpdateError.verification) { try UpdateInstaller.verify(folder, version: "1.0.0") }
}

// Opt in to a live check. Download and verify the real release, but never run it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SIBDOCKS_TEST_RELEASE"] == "1"))
func publishedRelease() async throws {
    let folder = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let release = try await AppUpdate.check(current: "0.0.0")
    let update = try #require(release)
    let destination = folder.appending(path: "SibDocks.app")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let staging = try await UpdateInstaller.prepare(update, for: destination)
    defer { try? FileManager.default.removeItem(at: staging) }
    let app = staging.appending(path: "SibDocks.app")
    #expect(throws: UpdateError.verification) { try UpdateInstaller.verify(app, version: "0.0.0") }
    try UpdateInstaller.replace(destination, with: app) {}
    try UpdateInstaller.verify(destination, version: update.version)
    print("Verified SibDocks \(update.version) in a temporary folder")
}
