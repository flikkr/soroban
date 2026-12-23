import AppKit
import CryptoKit

enum UpdateError: LocalizedError {
    case http(Int), noDownload, badDownload, notInstalled, notWritable(String), command(String)

    var errorDescription: String? {
        switch self {
        case .http(403), .http(429): return "GitHub is limiting requests. Try again later."
        case .http(let status): return "GitHub returned HTTP \(status)."
        case .noDownload: return "The latest release has no download."
        case .badDownload: return "The download is damaged or isn't Soroban."
        case .notInstalled: return "Move Soroban to your Applications folder first."
        case .notWritable(let folder): return "Soroban can't make changes in \(folder)."
        case .command(let name): return "\(name) failed."
        }
    }
}

/// Updates the app from the latest GitHub release.
enum Updater {
    struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            /// e.g. "sha256:3381…"
            let digest: String?
        }
        let tag_name: String
        let assets: [Asset]

        var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }
        var isNewer: Bool { version.compare(Updater.currentVersion, options: .numeric) == .orderedDescending }
    }

    private static let latestURL = URL(string: "https://api.github.com/repos/flikkr/soroban/releases/latest")!

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static func latestRelease() async throws -> Release {
        let request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        try checkStatus(response)
        return try JSONDecoder().decode(Release.self, from: data)
    }

    /// Downloads the release and replaces the running app with it. Call `relaunch()` afterwards.
    static func install(_ release: Release) async throws {
        let app = Bundle.main.bundleURL
        // macOS runs quarantined apps from a random read-only path, which can't be updated.
        guard app.pathExtension == "app", !app.path.contains("/AppTranslocation/") else { throw UpdateError.notInstalled }
        let folder = app.deletingLastPathComponent()
        let files = FileManager.default
        guard files.isWritableFile(atPath: folder.path) else { throw UpdateError.notWritable(folder.path) }
        guard let asset = release.assets.first(where: { $0.name.hasSuffix(".dmg") }) else { throw UpdateError.noDownload }

        // On the same volume as the app, so it can be swapped in with a rename.
        let temp = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? files.removeItem(at: temp) }

        let (download, response) = try await URLSession.shared.download(from: asset.browser_download_url)
        let dmg = temp.appendingPathComponent("Soroban.dmg")
        try files.moveItem(at: download, to: dmg)
        try checkStatus(response)
        if let digest = asset.digest, digest.hasPrefix("sha256:") {
            let hash = SHA256.hash(data: try Data(contentsOf: dmg)).map { String(format: "%02x", $0) }.joined()
            guard digest == "sha256:" + hash else { throw UpdateError.badDownload }
        }

        let mount = temp.appendingPathComponent("mount")
        let newApp = temp.appendingPathComponent("Soroban.app")
        try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", mount.path, dmg.path)
        do {
            defer { try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount.path) }
            try files.copyItem(at: mount.appendingPathComponent("Soroban.app"), to: newApp)
        }

        let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info?["CFBundleShortVersionString"] as? String == release.version,
              (try? run("/usr/bin/codesign", "--verify", "--deep", newApp.path)) != nil
        else { throw UpdateError.badDownload }

        _ = try files.replaceItemAt(app, withItemAt: newApp)
    }

    /// Quits, and opens the app again once this process has ended.
    @MainActor static func relaunch() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"",
            "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        try process.run()
        NSApp.terminate(nil)
    }

    private static func checkStatus(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError.http(status) }
    }

    private static func run(_ path: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.command((path as NSString).lastPathComponent)
        }
    }
}
