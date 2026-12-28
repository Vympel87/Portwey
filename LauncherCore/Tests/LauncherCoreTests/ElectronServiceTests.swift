import Foundation
import Testing
@testable import LauncherCore

@Suite("Electron games")
struct ElectronServiceTests {
    // MARK: - Version file

    @Test("Reads the Electron version from the version file", arguments: [
        ("44.4.3", "44.4.3"),
        ("44.4.3\n", "44.4.3"),
        ("v33.0.0", "33.0.0"),
        ("\u{FEFF}28.2.1\r\n", "28.2.1"),
        ("33.0.0-beta.1", "33.0.0-beta.1")
    ])
    func parseVersion(text: String, expected: String) {
        #expect(ElectronService.parseVersion(text) == expected)
    }

    @Test("Rejects text that isn't a version", arguments: ["", "latest", "44", "44.4", "not a version"])
    func rejectsBadVersion(text: String) {
        #expect(ElectronService.parseVersion(text) == nil)
    }

    @Test("Download name matches Electron's releases")
    func assetName() {
        let name = ElectronService.assetName(for: "44.4.3")
        #expect(name.hasPrefix("electron-v44.4.3-darwin-"))
        #expect(name.hasSuffix(".zip"))
    }

    // MARK: - Finding the app

    @Test("Finds app.asar and the version")
    func findsApp() throws {
        let folder = try makeTemporaryFolder()
        let exe = try touch("Game.exe", in: folder)
        try touch("resources/app.asar", in: folder)
        try touch("version", in: folder, contents: Data("44.4.3\n".utf8))

        let app = try #require(ElectronService.findApp(for: exe))
        #expect(app.appURL.lastPathComponent == "app.asar")
        #expect(app.version == "44.4.3")
    }

    @Test("Finds an unpacked app folder")
    func findsUnpackedApp() throws {
        let folder = try makeTemporaryFolder()
        let exe = try touch("Game.exe", in: folder)
        try touch("resources/app/package.json", in: folder)

        let app = try #require(ElectronService.findApp(for: exe))
        #expect(app.appURL.lastPathComponent == "app")
        #expect(app.version == nil)
    }

    @Test("No app means nothing to run")
    func noApp() throws {
        let folder = try makeTemporaryFolder()
        let exe = try touch("Game.exe", in: folder)

        #expect(ElectronService.findApp(for: exe) == nil)
        #expect(ElectronService.nativeSupport(for: exe).isSupported == false)
    }

    // MARK: - Native support

    @Test("A normal Electron game can run natively")
    func supported() throws {
        let folder = try makeTemporaryFolder()
        let exe = try touch("Game.exe", in: folder)
        try touch("resources/app.asar", in: folder)
        try touch("version", in: folder, contents: Data("44.4.3".utf8))

        #expect(ElectronService.nativeSupport(for: exe).isSupported)
    }

    @Test("Windows-only native modules block native mode")
    func nativeModules() throws {
        let folder = try makeTemporaryFolder()
        let exe = try touch("Game.exe", in: folder)
        try touch("resources/app.asar", in: folder)
        try touch("resources/app.asar.unpacked/node_modules/steam/steam.node", in: folder)

        let support = ElectronService.nativeSupport(for: exe)
        #expect(support.isSupported == false)
        #expect(support.reason?.contains(".node") == true)
    }

    #if arch(arm64)
    @Test("Electron versions without an Apple Silicon build are refused")
    func tooOld() throws {
        let folder = try makeTemporaryFolder()
        let exe = try touch("Game.exe", in: folder)
        try touch("resources/app.asar", in: folder)
        try touch("version", in: folder, contents: Data("9.4.4".utf8))

        #expect(ElectronService.nativeSupport(for: exe).isSupported == false)
    }
    #endif

    // MARK: - The per-game shell

    /// A stand-in for Electron.app with the folders the linking code touches.
    private func makeFakeElectronApp(in folder: URL) throws -> URL {
        let app = folder.appendingPathComponent("Electron.app", isDirectory: true)
        try touch("Contents/MacOS/Electron", in: app)
        try touch("Contents/Resources/default_app.asar", in: app)
        return app
    }

    @Test("Links the game's resources and folders into the copy")
    func linksGameFiles() throws {
        let game = try makeTemporaryFolder()
        try touch("Game.exe", in: game)
        try touch("ffmpeg.dll", in: game)
        try touch("resources/app.asar", in: game)
        try touch("resources/patch/data/status.json", in: game)
        try touch("save/slot_0.save", in: game)
        try touch("config.json", in: game)
        let app = try makeFakeElectronApp(in: try makeTemporaryFolder())

        try ElectronService.linkGameFiles(gameFolder: game, into: app) { _ in }

        let resources = app.appendingPathComponent("Contents/Resources")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        let fm = FileManager.default

        // Electron finds app.asar and patch where it looks for them.
        #expect(fm.fileExists(atPath: resources.appendingPathComponent("app.asar").path))
        #expect(fm.fileExists(atPath: resources.appendingPathComponent("patch/data/status.json").path))
        // The save folder resolves to the real one in the game folder.
        let saveLink = macOS.appendingPathComponent("save")
        #expect(try fm.destinationOfSymbolicLink(atPath: saveLink.path) == game.appendingPathComponent("save").path)
        #expect(fm.fileExists(atPath: saveLink.appendingPathComponent("slot_0.save").path))
        #expect(fm.fileExists(atPath: macOS.appendingPathComponent("config.json").path))
        // Windows binaries aren't linked, and the "resources" folder itself isn't either.
        #expect(!fm.fileExists(atPath: macOS.appendingPathComponent("Game.exe").path))
        #expect(!fm.fileExists(atPath: macOS.appendingPathComponent("ffmpeg.dll").path))
        #expect(!fm.fileExists(atPath: macOS.appendingPathComponent("resources").path))
    }

    @Test("Never replaces Electron's own files")
    func keepsElectronFiles() throws {
        let game = try makeTemporaryFolder()
        try touch("resources/default_app.asar", in: game, contents: Data("game".utf8))
        try touch("Electron", in: game, contents: Data("game".utf8))
        let app = try makeFakeElectronApp(in: try makeTemporaryFolder())

        try ElectronService.linkGameFiles(gameFolder: game, into: app) { _ in }

        let resources = app.appendingPathComponent("Contents/Resources/default_app.asar")
        let executable = app.appendingPathComponent("Contents/MacOS/Electron")
        #expect(try Data(contentsOf: resources).isEmpty)
        #expect(try Data(contentsOf: executable).isEmpty)
    }

    @Test("Creates the save folder when the game has none")
    func createsSaveFolder() throws {
        let game = try makeTemporaryFolder()
        try touch("resources/app.asar", in: game)
        let app = try makeFakeElectronApp(in: try makeTemporaryFolder())

        try ElectronService.linkGameFiles(gameFolder: game, into: app) { _ in }

        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: game.appendingPathComponent("save").path, isDirectory: &isDirectory
        )
        #expect(exists && isDirectory.boolValue)
    }

    @Test("Linking again drops links to things that were removed")
    func relinkingRefreshes() throws {
        let game = try makeTemporaryFolder()
        try touch("resources/app.asar", in: game)
        try touch("resources/patch/a.json", in: game)
        let app = try makeFakeElectronApp(in: try makeTemporaryFolder())

        try ElectronService.linkGameFiles(gameFolder: game, into: app) { _ in }
        try FileManager.default.removeItem(at: game.appendingPathComponent("resources/patch"))
        try ElectronService.linkGameFiles(gameFolder: game, into: app) { _ in }

        let patchLink = app.appendingPathComponent("Contents/Resources/patch").path
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: patchLink)) == nil)
        #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Resources/app.asar").path))
    }
}
