import CryptoKit
import Foundation
import Security

enum UpdateInstaller {
    // Match the Developer ID and notarization of the published app, even if
    // the running copy was built locally with an ad-hoc signature.
    private static let requirement = """
        anchor apple generic and identifier "com.artlands.sibdocks"
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        and certificate leaf[subject.OU] = "R6DJVP8SHF" and notarized
        """

    @MainActor static func install(_ update: AppUpdate, current: String) async throws {
        let destination = Bundle.main.bundleURL
        func identifierOnDisk() throws -> (any NSObjectProtocol)? {
            // A fresh URL avoids reusing cached file attributes after downloading.
            try URL(filePath: destination.path).resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        guard destination.pathExtension == "app", let original = try identifierOnDisk() else {
            throw UpdateError.replacement
        }
        let stage = try await prepare(update, for: destination)
        defer { try? FileManager.default.removeItem(at: stage) }
        try Task.checkCancellation()
        // The user may have moved or updated the app during the download.
        guard let identifier = try identifierOnDisk(), original.isEqual(identifier),
              let existing = try? info(at: destination),
              existing["CFBundleIdentifier"] as? String == "com.artlands.sibdocks",
              existing["CFBundleShortVersionString"] as? String == current else {
            throw UpdateError.replacement
        }
        try replace(destination, with: stage.appending(path: "SibDocks.app")) {
            try relaunchAfterExit(destination)
        }
    }

    // LSMultipleInstancesProhibited requires the old process to exit before
    // Launch Services can open the replacement. Pass paths as data.
    static func relaunchAfterExit(_ app: URL) throws {
        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/sh")
        helper.arguments = ["-c", """
            while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
            exec /usr/bin/open "$2"
            """, "SibDocks", String(getpid()), app.path]
        try helper.run()
    }

    @concurrent static func prepare(_ update: AppUpdate, for destination: URL) async throws -> URL {
        let request = URLRequest(url: update.archive, timeoutInterval: 60)
        let (archive, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.unavailable }
        try Task.checkCancellation()
        return try stage(archive, update: update, for: destination)
    }

    static func stage(_ archive: URL, update: AppUpdate, for destination: URL) throws -> URL {
        let hash = SHA256.hash(data: try Data(contentsOf: archive, options: .mappedIfSafe))
        guard hash.map({ String(format: "%02x", $0) }).joined() == update.digest else {
            throw UpdateError.verification
        }
        let files = FileManager.default
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: destination, create: true)
        do {
            let extract = Process()
            extract.executableURL = URL(filePath: "/usr/bin/tar")
            extract.arguments = ["-xf", archive.path, "-C", staging.path, "SibDocks.app"]
            try extract.run()
            extract.waitUntilExit()
            guard extract.terminationStatus == 0 else { throw UpdateError.verification }
            let app = staging.appending(path: "SibDocks.app")
            try verify(app, version: update.version)
            return staging
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    private static func info(at app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
    }

    static func verify(_ app: URL, version: String) throws {
        var code: SecStaticCode?
        var rule: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess else { throw UpdateError.verification }

        let metadata = try info(at: app)
        guard metadata["CFBundleIdentifier"] as? String == "com.artlands.sibdocks",
              metadata["CFBundleShortVersionString"] as? String == version else { throw UpdateError.verification }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        #if arch(arm64)
        let cpu = CPU_TYPE_ARM64
        #else
        let cpu = CPU_TYPE_X86_64
        #endif
        guard let minimum = metadata["LSMinimumSystemVersion"] as? String,
              system.compare(minimum, options: .numeric) != .orderedAscending,
              let architectures = Bundle(url: app)?.executableArchitectures,
              architectures.contains(NSNumber(value: cpu)) else {
            throw UpdateError.incompatible
        }
    }

    static func replace(_ app: URL, with replacement: URL, relaunch: () throws -> Void) throws {
        // Both bundles are on the same volume. Exchange them atomically so that
        // a failed swap never leaves a missing app or a partially written one.
        func swap() throws {
            guard renamex_np(app.path, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
                throw UpdateError.replacement
            }
        }
        try swap()
        do {
            try relaunch()
        } catch {
            try swap()
            throw error
        }
    }
}
