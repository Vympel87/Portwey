import Foundation

public struct ElectronRuntime: Codable, Sendable, Equatable, Identifiable {
    public let version: String
    public let appPath: String

    public var id: String { version }

    public var appURL: URL { URL(fileURLWithPath: appPath) }

    public var executableURL: URL {
        appURL.appendingPathComponent("Contents/MacOS/Electron")
    }
}

/// What Portwey knows about a game built with Electron.
public struct ElectronAppInfo: Sendable, Equatable {
    /// "resources/app.asar", or the unpacked "resources/app" folder.
    public let appURL: URL
    /// The Electron version the game was built with, read from the "version" file next to the .exe.
    public let version: String?
}

public enum ElectronNativeSupport: Sendable {
    case supported(ElectronAppInfo)
    case unsupported(String)

    public var isSupported: Bool {
        if case .supported = self { return true }
        return false
    }

    public var reason: String? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }
}

public enum ElectronService {
    static var rootDirectory: URL { AppPaths.runtimes.appendingPathComponent("electron", isDirectory: true) }
    static var registryFile: URL { AppPaths.runtimes.appendingPathComponent("electron.json") }
    /// One small copy of Electron.app per game (see `prepareShell`).
    static var shellsDirectory: URL { AppPaths.root.appendingPathComponent("electron-shells", isDirectory: true) }

    static let repository = (owner: "electron", repo: "electron")
    static let shellMarkerFileName = "shell.json"

    /// The oldest Electron that has a build for Apple Silicon.
    static let firstAppleSiliconMajor = 11

    static var platformTag: String {
        #if arch(arm64)
        return "darwin-arm64"
        #else
        return "darwin-x64"
        #endif
    }

    // MARK: - Checking a game

    /// True when the folder next to the .exe looks like a packaged Electron app for Windows.
    /// Electron ships Chromium's data files; NW.js and the other engines don't have "resources/app.asar".
    public static func looksLikeElectronApp(in folder: URL) -> Bool {
        func exists(_ path: String) -> Bool {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path)
        }
        let hasApp = exists("resources/app.asar") || exists("resources/app/package.json")
        guard hasApp else { return false }
        return exists("LICENSES.chromium.html")
            || exists("v8_context_snapshot.bin")
            || exists("snapshot_blob.bin")
            || exists("resources.pak")
    }

    /// The game's code ("resources/app.asar" or "resources/app") and its Electron version.
    public static func findApp(for executable: URL) -> ElectronAppInfo? {
        let folder = executable.deletingLastPathComponent()
        let asar = folder.appendingPathComponent("resources/app.asar")
        let unpacked = folder.appendingPathComponent("resources/app")

        let appURL: URL
        if FileManager.default.fileExists(atPath: asar.path) {
            appURL = asar
        } else if FileManager.default.fileExists(atPath: unpacked.appendingPathComponent("package.json").path) {
            appURL = unpacked
        } else {
            return nil
        }
        return ElectronAppInfo(appURL: appURL, version: readVersion(in: folder))
    }

    /// Electron's Windows download has a "version" file such as "44.4.3".
    public static func readVersion(in folder: URL) -> String? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("version")) else { return nil }
        return parseVersion(String(decoding: data, as: UTF8.self))
    }

    static func parseVersion(_ text: String) -> String? {
        let cleaned = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)$"#
        guard let range = cleaned.range(of: pattern, options: .regularExpression) else { return nil }
        let match = String(cleaned[range])
        return match.hasPrefix("v") ? String(match.dropFirst()) : match
    }

    /// The first number of a version like "44.4.3".
    static func majorVersion(_ version: String) -> Int? {
        Int(version.split(separator: ".").first ?? "")
    }

    /// Whether the game can run on the macOS build of Electron, and why not if it can't.
    public static func nativeSupport(for executable: URL) -> ElectronNativeSupport {
        guard let app = findApp(for: executable) else {
            return .unsupported("Couldn't find this game's Electron app (resources/app.asar).")
        }

        #if arch(arm64)
        if let version = app.version, let major = majorVersion(version), major < firstAppleSiliconMajor {
            return .unsupported("Electron \(version) is too old: there's no build of it for Apple Silicon.")
        }
        #endif

        let folder = executable.deletingLastPathComponent()
        if containsNativeModule(in: folder.appendingPathComponent("resources/app.asar.unpacked"))
            || containsNativeModule(in: folder.appendingPathComponent("resources/app")) {
            return .unsupported("The game ships Windows-only native modules (.node files) that can't run natively.")
        }
        return .supported(app)
    }

    private static func containsNativeModule(in directory: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: directory.path),
              let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return false
        }
        while let url = enumerator.nextObject() as? URL {
            if url.pathExtension.lowercased() == "node" { return true }
        }
        return false
    }

    // MARK: - Installed versions

    public static func installedRuntimes() -> [ElectronRuntime] {
        guard let data = try? Data(contentsOf: registryFile) else { return [] }
        let list = (try? JSONDecoder().decode([ElectronRuntime].self, from: data)) ?? []
        return list.filter { FileManager.default.isExecutableFile(atPath: $0.executableURL.path) }
    }

    public static func installed(version: String) -> ElectronRuntime? {
        installedRuntimes().first { $0.version == version }
    }

    private static func register(_ runtime: ElectronRuntime) {
        var list = installedRuntimes()
        list.removeAll { $0.version == runtime.version }
        list.append(runtime)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(list) {
            try? data.write(to: registryFile, options: .atomic)
        }
    }

    // MARK: - Download

    /// Name of the macOS download for an Electron version, e.g. "electron-v44.4.3-darwin-arm64.zip".
    static func assetName(for version: String) -> String {
        "electron-v\(version)-\(platformTag).zip"
    }

    /// Returns the macOS build of this exact Electron version, downloading it first if needed.
    /// With no version (the game didn't say), the latest stable release is used.
    public static func ensureInstalled(
        version requested: String?,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> ElectronRuntime {
        if let requested, let existing = installed(version: requested) {
            return existing
        }

        try AppPaths.ensureDirectories()
        let release: GitHubRelease
        do {
            if let requested {
                log("Electron \(requested) for macOS isn't installed yet, downloading it (one-time)…")
                release = try await GitHubClient.release(
                    owner: repository.owner, repo: repository.repo, tag: "v\(requested)"
                )
            } else {
                log("This game doesn't say which Electron it needs, using the latest stable one…")
                release = try await GitHubClient.latestRelease(owner: repository.owner, repo: repository.repo)
            }
        } catch {
            throw LauncherError.electronVersionUnavailable(requested ?? "latest")
        }

        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        if let existing = installed(version: version) {
            return existing
        }
        guard let asset = release.assets.first(where: { $0.name == assetName(for: version) }) else {
            throw LauncherError.electronVersionUnavailable(version)
        }
        log("Electron \(version): \(asset.name)")

        let archive = AppPaths.downloads.appendingPathComponent(asset.name)
        try await WineRuntimeService.download(asset: asset, to: archive) { value in
            let percent = Int(value * 100)
            if percent % 10 == 0 {
                log("Downloading Electron… \(percent)%")
            }
        }

        log("Extracting Electron…")
        let destination = rootDirectory.appendingPathComponent(version, isDirectory: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try await Shell.runChecked("/usr/bin/ditto", ["-x", "-k", archive.path, destination.path])
        _ = try? await Shell.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", destination.path])
        try? FileManager.default.removeItem(at: archive)

        guard let app = findApp(in: destination) else {
            throw LauncherError.electronAppNotFound
        }

        let runtime = ElectronRuntime(version: version, appPath: app.path)
        register(runtime)
        log("Electron \(version) is ready ✓")
        return runtime
    }

    private static func findApp(in directory: URL) -> URL? {
        let direct = directory.appendingPathComponent("Electron.app")
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        while let url = enumerator.nextObject() as? URL {
            if url.lastPathComponent == "Electron.app" { return url }
        }
        return nil
    }

    // MARK: - Per-game shell

    /// Electron games written for Windows find their files relative to the .exe:
    /// saves in "<exe folder>/save" (from process.execPath) and fixes in "resources/patch"
    /// (from process.resourcesPath). On a Mac those paths point inside Electron.app, which every game would share.
    ///
    /// So each game gets its own copy of Electron.app. On APFS the copy is a clone and uses almost no extra disk space.
    /// The game's "resources" files and folders are linked into the copy's Resources, and the other folders next to
    /// the .exe (like "save") are linked next to its executable. That recreates the Windows layout.
    public static func prepareShell(
        gameID: UUID,
        gameFolder: URL,
        title: String,
        runtime: ElectronRuntime,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let shellRoot = shellDirectory(for: gameID)
        let shellApp = shellRoot.appendingPathComponent("Electron.app", isDirectory: true)
        let shellExecutable = shellApp.appendingPathComponent("Contents/MacOS/Electron")
        let marker = shellRoot.appendingPathComponent(shellMarkerFileName)

        if shellVersion(at: marker) != runtime.version || !fm.isExecutableFile(atPath: shellExecutable.path) {
            if fm.fileExists(atPath: shellRoot.path) {
                try fm.removeItem(at: shellRoot)
            }
            try fm.createDirectory(at: shellRoot, withIntermediateDirectories: true)
            log("Creating this game's own copy of Electron \(runtime.version)…")
            try await cloneApp(from: runtime.appURL, to: shellApp)
            setDisplayName(title, in: shellApp)
            let info = try JSONEncoder().encode(["electronVersion": runtime.version])
            try info.write(to: marker, options: .atomic)
        }

        try linkGameFiles(gameFolder: gameFolder, into: shellApp, log: log)
        return shellExecutable
    }

    static func shellDirectory(for gameID: UUID) -> URL {
        shellsDirectory.appendingPathComponent(gameID.uuidString, isDirectory: true)
    }

    /// Removes a game's shell (used when the game is removed from the library).
    public static func removeShell(for gameID: UUID) {
        try? FileManager.default.removeItem(at: shellDirectory(for: gameID))
    }

    private static func shellVersion(at marker: URL) -> String? {
        guard let data = try? Data(contentsOf: marker),
              let info = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return info["electronVersion"]
    }

    /// "cp -c" asks APFS for a clone (instant, no extra space). If the disk can't clone, it falls back to a normal copy.
    private static func cloneApp(from source: URL, to destination: URL) async throws {
        let clone = try await Shell.run("/bin/cp", ["-c", "-R", source.path, destination.path])
        if clone.succeeded { return }
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }
        try await Shell.runChecked("/bin/cp", ["-R", source.path, destination.path])
    }

    /// Shows the game's name in the Dock and the menu bar instead of "Electron".
    private static func setDisplayName(_ title: String, in app: URL) {
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return }
        plist["CFBundleName"] = title
        plist["CFBundleDisplayName"] = title
        if let updated = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? updated.write(to: plistURL, options: .atomic)
        }
    }

    /// Windows-only files next to the .exe that a Mac build never loads.
    private static func isWindowsBinary(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.hasSuffix(".exe") || lowered.hasSuffix(".dll")
    }

    static func linkGameFiles(
        gameFolder: URL,
        into app: URL,
        log: (String) -> Void
    ) throws {
        let fm = FileManager.default
        let resourcesDir = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        let macOSDir = app.appendingPathComponent("Contents/MacOS", isDirectory: true)

        // Portable games keep their saves in "<exe folder>/save". Create it now so the game writes into the
        // real game folder (through the link) instead of inside the shell.
        let saveFolder = gameFolder.appendingPathComponent("save", isDirectory: true)
        if !fm.fileExists(atPath: saveFolder.path) {
            try fm.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        }

        removeLinks(in: resourcesDir)
        removeLinks(in: macOSDir)

        // 1. resources/*  →  Contents/Resources/*  (app.asar, patch, app.asar.unpacked, …)
        let gameResources = gameFolder.appendingPathComponent("resources", isDirectory: true)
        let resourceItems = (try? fm.contentsOfDirectory(atPath: gameResources.path)) ?? []
        for name in resourceItems where !name.hasPrefix(".") {
            try link(
                name,
                from: gameResources.appendingPathComponent(name),
                into: resourcesDir
            )
        }

        // 2. Everything else next to the .exe  →  next to Electron's executable (save, config files, …)
        let folderItems = (try? fm.contentsOfDirectory(atPath: gameFolder.path)) ?? []
        for name in folderItems where name != "resources" && !name.hasPrefix(".") && !isWindowsBinary(name) {
            try link(
                name,
                from: gameFolder.appendingPathComponent(name),
                into: macOSDir
            )
        }
        log("Linked the game's files into its Electron copy")
    }

    /// Links `target` as `name` inside `directory`, unless Electron itself already has something with that name.
    private static func link(_ name: String, from target: URL, into directory: URL) throws {
        let destination = directory.appendingPathComponent(name)
        // fileExists follows links and we removed ours earlier, so anything here belongs to Electron.
        if FileManager.default.fileExists(atPath: destination.path) { return }
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)
    }

    /// Removes the symbolic links Portwey made earlier. Electron's own files are real files, so they stay.
    private static func removeLinks(in directory: URL) {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in items {
            let url = directory.appendingPathComponent(name)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
