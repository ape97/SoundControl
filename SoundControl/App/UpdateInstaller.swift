import AppKit
import CryptoKit
import Security

/// Installs a published release over the running app ("Install" in the update notice, never on its own).
///
/// Order: download the zip from this repository's release, compare its SHA-256 with the one GitHub reports, unpack next to
/// the app's volume, check bundle id, version, macOS requirement and code signature – only then swap the bundles. If the
/// swap fails, the old app is put back. Like `UpdateCheck`, the same file works in every app of this family.
enum UpdateInstaller {
    enum Failure: Error, Equatable {
        case notReplaceable, noDownload, upToDate, http(Int), checksum, unpack, wrongApp, needsNewerSystem, signature, notRestored(String)

        var text: String {
            switch self {
            case .notReplaceable: return "This app can't be replaced where it is. Move it to Applications first."
            case .noDownload: return "The release has no download that can be checked."
            case .upToDate: return "Already up to date."
            case .http: return "The download failed."
            case .checksum: return "The download is damaged. Nothing was changed."
            case .unpack, .wrongApp, .signature: return "The download didn't pass the checks. Nothing was changed."
            case .needsNewerSystem: return "The new version needs a newer macOS."
            case .notRestored(let path): return "The update failed. Your app was moved to \(path) – move it back to Applications."
            }
        }
    }

    /// Zip of a release: only from this repository, only with a checksum.
    struct Asset: Equatable {
        let url: URL
        let sha256: String
    }

    /// Picks `<App>-<version>.zip` from GitHub's release JSON. Anything with another address or without a SHA-256 is ignored.
    static func asset(in json: [String: Any], tag: String, version: String) -> Asset? {
        let name = "\(UpdateCheck.repository)-\(version).zip"
        let address = "https://github.com/\(UpdateCheck.owner)/\(UpdateCheck.repository)/releases/download/\(tag)/\(name)"
        for item in json["assets"] as? [[String: Any]] ?? [] where item["name"] as? String == name {
            guard item["browser_download_url"] as? String == address, let url = URL(string: address),
                  let digest = item["digest"] as? String, digest.hasPrefix("sha256:") else { return nil }
            let sum = digest.dropFirst("sha256:".count).lowercased()
            guard sum.count == 64, sum.allSatisfy(\.isHexDigit) else { return nil }
            return Asset(url: url, sha256: sum)
        }
        return nil
    }

    /// False while macOS runs the app from a random read-only copy (opened straight from Downloads) or without write access.
    static func isReplaceable(_ app: URL) -> Bool {
        let files = FileManager.default
        return app.pathExtension == "app" && !app.path.contains("/AppTranslocation/")
            && files.isWritableFile(atPath: app.path) && files.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    /// Downloads, checks and swaps. Returns once the new version is in place; the caller restarts the app.
    static func install(_ release: UpdateCheck.Release, over app: URL) async throws {
        guard isReplaceable(app) else { throw Failure.notReplaceable }
        guard UpdateCheck.isNewer(release.version, than: UpdateCheck.current) else { throw Failure.upToDate }
        guard let asset = release.asset else { throw Failure.noDownload }

        // On the app's own volume, so the swap is a rename.
        let files = FileManager.default
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        // The work folder also holds the previous app during the swap: only tidy up while an app is in place.
        defer { if files.fileExists(atPath: app.path) { try? files.removeItem(at: work) } }

        let zip = work.appendingPathComponent("update.zip")
        try await download(asset.url, to: zip)
        guard try sha256(of: zip) == asset.sha256 else { throw Failure.checksum }

        let unpacked = work.appendingPathComponent("new", isDirectory: true)
        try unpack(zip, to: unpacked)
        let new = unpacked.appendingPathComponent("\(UpdateCheck.repository).app", isDirectory: true)
        try verify(new, version: release.version, bundleID: Bundle.main.bundleIdentifier ?? "")
        let previous = work.appendingPathComponent("previous", isDirectory: true)
        try files.createDirectory(at: previous, withIntermediateDirectories: true)
        try swap(app, with: new, backup: previous.appendingPathComponent(app.lastPathComponent, isDirectory: true))
    }

    /// Opens the new version as soon as this process has ended.
    static func relaunchAfterQuit(_ app: URL) throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 150 ]; do sleep 0.2; n=$((n+1)); done; exec /usr/bin/open -g \"$2\"",
                           "relaunch", String(ProcessInfo.processInfo.processIdentifier), app.path]
        try shell.run()
    }

    // MARK: Steps

    private static func download(_ url: URL, to file: URL) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("\(UpdateCheck.repository)/\(UpdateCheck.current)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (temporary, response) = try await session.download(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Failure.http(code) }
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    static func sha256(of file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    static func unpack(_ zip: URL, to folder: URL) throws {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, folder.path]
        ditto.standardError = FileHandle.nullDevice
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw Failure.unpack }
    }

    /// The right app in the promised version, able to run here, with an intact signature.
    static func verify(_ app: URL, version: String, bundleID: String) throws {
        let isLink = (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? true
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard !isLink, let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              !bundleID.isEmpty, info["CFBundleIdentifier"] as? String == bundleID,
              info["CFBundleShortVersionString"] as? String == version else { throw Failure.wrongApp }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let minimum = info["LSMinimumSystemVersion"] as? String,
           UpdateCheck.isNewer(minimum, than: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)") {
            throw Failure.needsNewerSystem
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("identifier \"\(bundleID)\"" as CFString, [], &requirement) == errSecSuccess, let requirement
        else { throw Failure.signature }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw Failure.signature }
    }

    /// Two renames; if the second one fails, the previous app goes back to its place.
    static func swap(_ app: URL, with new: URL, backup: URL) throws {
        let files = FileManager.default
        try files.moveItem(at: app, to: backup)
        do {
            try files.moveItem(at: new, to: app)
        } catch {
            do { try files.moveItem(at: backup, to: app) } catch { throw Failure.notRestored(backup.path) }
            throw error
        }
    }

    // MARK: Self-test (own files in a throwaway folder, no network)

    static func selfTest() -> [String] {
        var failures: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failures.append("update installer: \(what)") } }
        func fails(_ failure: Failure, _ body: () throws -> Void) -> Bool {
            do { try body(); return false } catch { return error as? Failure == failure }
        }

        let name = "\(UpdateCheck.repository)-9.9.9.zip"
        let address = "https://github.com/\(UpdateCheck.owner)/\(UpdateCheck.repository)/releases/download/v9.9.9/\(name)"
        let sum = String(repeating: "ab", count: 32)
        func pick(_ url: String, _ digest: String?) -> Asset? {
            var item: [String: Any] = ["name": name, "browser_download_url": url]
            item["digest"] = digest
            return asset(in: ["assets": [["name": "other.zip"], item]], tag: "v9.9.9", version: "9.9.9")
        }
        expect(pick(address, "sha256:\(sum)") == Asset(url: URL(string: address)!, sha256: sum), "zip found")
        expect(pick("https://example.com/\(name)", "sha256:\(sum)") == nil, "foreign address rejected")
        expect(pick(address, nil) == nil && pick(address, "sha256:12") == nil, "missing checksum rejected")
        expect(!isReplaceable(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/y/d/A.app")), "translocated app refused")

        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("update-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: folder) }
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let text = folder.appendingPathComponent("abc")
            try Data("abc".utf8).write(to: text)
            expect(try sha256(of: text) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256")
            expect(fails(.unpack) { try unpack(text, to: folder.appendingPathComponent("no")) }, "broken zip rejected")

            // A copy of this very app stands in for the download.
            let id = Bundle.main.bundleIdentifier!, version = UpdateCheck.current
            let new = folder.appendingPathComponent("New.app"), old = folder.appendingPathComponent("Old.app")
            try files.copyItem(at: Bundle.main.bundleURL, to: new)
            try verify(new, version: version, bundleID: id)
            expect(fails(.wrongApp) { try verify(new, version: "0.0.1", bundleID: id) }, "wrong version rejected")
            expect(fails(.wrongApp) { try verify(new, version: version, bundleID: id + ".x") }, "wrong bundle id rejected")

            try files.createDirectory(at: old, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: old.appendingPathComponent("mark"))
            let backup = folder.appendingPathComponent("previous.app")
            let missing = folder.appendingPathComponent("missing.app")
            expect((try? swap(old, with: missing, backup: backup)) == nil
                && files.fileExists(atPath: old.appendingPathComponent("mark").path), "old app restored after a failed swap")
            try swap(old, with: new, backup: backup)
            try verify(old, version: version, bundleID: id)
            expect(files.fileExists(atPath: backup.appendingPathComponent("mark").path), "previous app kept until the swap is done")

            try Data("changed".utf8).write(to: old.appendingPathComponent("Contents/Resources/added"))
            expect(fails(.signature) { try verify(old, version: version, bundleID: id) }, "changed app rejected")
        } catch {
            failures.append("update installer: \(error)")
        }
        return failures
    }
}
