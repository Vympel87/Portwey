import Foundation
import Observation

@MainActor
@Observable
public final class GameRunner {
    public enum State: Equatable {
        case idle
        case preparing(gameID: UUID)
        case running(gameID: UUID)
    }

    public private(set) var state: State = .idle
    public private(set) var logs: [String] = []
    public private(set) var lastError: String?
    /// Advice for a known problem spotted in the log of the last launch.
    public private(set) var hint: String?
    /// The game that was launched most recently, so errors and hints show on the right page.
    public private(set) var lastGameID: UUID?
    /// Progress of an RPG Maker translation in progress (0...1 and a short description).
    public private(set) var translationProgress: (fraction: Double, message: String)?
    private var translationTask: Task<Void, Never>?
    /// A game waiting for the user to choose whether to translate it before playing.
    public var translationOffer: Game?

    private let library: GameLibrary
    private var process: Process?
    private var startedAt: Date?
    private var runningGameID: UUID?
    private var runningIsSteamGame = false
    private var runningBottle: URL?
    private var runningRuntime: RuntimeInfo?
    private let maxLogLines = 3000

    public init(library: GameLibrary) {
        self.library = library
    }

    public var isBusy: Bool { state != .idle }

    public func isPreparing(_ id: UUID) -> Bool { state == .preparing(gameID: id) }

    public func isRunning(_ id: UUID) -> Bool { state == .running(gameID: id) }

    // MARK: - Launch

    public func launch(_ game: Game, runtime: RuntimeInfo) async {
        guard state == .idle else { return }
        logs.removeAll()
        lastError = nil
        hint = nil
        lastGameID = game.id
        state = .preparing(gameID: game.id)

        do {
            guard game.executableExists else {
                throw game.isSteamGame
                    ? LauncherError.steamNotInstalled
                    : LauncherError.executableNotFound(game.executablePath)
            }

            let process: Process
            switch game.launchMethod {
            case .wine:
                process = try await makeWineProcess(for: game, runtime: runtime)
            case .nwjs:
                process = try await makeNWJSProcess(for: game)
            case .godot:
                process = try await makeGodotProcess(for: game)
            case .electron:
                process = try await makeElectronProcess(for: game)
            }

            attachOutput(to: process)
            try process.run()

            self.process = process
            startedAt = Date()
            runningGameID = game.id
            runningIsSteamGame = game.isSteamGame
            state = .running(gameID: game.id)
        } catch {
            lastError = error.localizedDescription
            log("❌ \(error.localizedDescription)")
            runningBottle = nil
            runningRuntime = nil
            state = .idle
        }
    }

    // MARK: - RPG Maker translation

    /// Whether to offer translating this game before it starts.
    public func shouldOfferTranslation(for game: Game) -> Bool {
        guard game.launchMethod == .nwjs, game.translationPromptDisabled != true,
              game.engine == .rpgMakerMV || game.engine == .rpgMakerMZ
        else { return false }
        return RPGMakerTranslator.looksUntranslatedJapanese(gameRoot: game.workingDirectoryURL)
    }

    /// Translates the game's data files, then starts it (when `thenPlay` is set).
    public func translate(_ game: Game, runtime: RuntimeInfo, thenPlay: Bool) async {
        guard state == .idle else { return }
        logs.removeAll()
        lastError = nil
        hint = nil
        lastGameID = game.id
        state = .preparing(gameID: game.id)
        translationProgress = (0, "Starting…")
        log("Translating \(game.title) from Japanese to English with Google Translate…")

        let task = Task { [weak self] in
            do {
                try await RPGMakerTranslator.translate(gameRoot: game.workingDirectoryURL, gameID: game.id) { fraction, message in
                    Task { @MainActor in self?.translationProgress = (fraction, message) }
                }
                self?.log("✅ Translation finished. The Japanese originals are kept in the data.portwey-jp folder.")
            } catch is CancellationError {
                self?.log("Translation cancelled.")
            } catch {
                self?.lastError = error.localizedDescription
                self?.log("❌ \(error.localizedDescription)")
            }
        }
        translationTask = task
        await task.value
        translationTask = nil
        translationProgress = nil
        state = .idle

        if thenPlay, lastError == nil, !task.isCancelled {
            await launch(game, runtime: runtime)
        }
    }

    public func cancelTranslation() {
        translationTask?.cancel()
    }

    /// Puts the Japanese data files back.
    public func restoreOriginalText(for game: Game) {
        do {
            try RPGMakerTranslator.restore(gameRoot: game.workingDirectoryURL)
            log("Restored the original Japanese text for \(game.title).")
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func stop() async {
        guard let process else { return }
        log("Stopping game…")
        process.terminate()
        if let bottle = runningBottle, let runtime = runningRuntime {
            await BottleManager.killAll(in: bottle, runtime: runtime)
        }
    }

    // MARK: - Wine

    private func makeWineProcess(for game: Game, runtime: RuntimeInfo) async throws -> Process {
        let bottle = try await BottleManager.ensureBottle(named: game.bottleName, runtime: runtime) { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }

        // Graphics backend: DXVK and DXMT games run on a modified copy of Wine, WineD3D games on the original.
        var launchRuntime = runtime
        var extraEnvironment: [String: String] = [:]
        switch game.graphicsBackend {
        case .dxvk:
            if let dxvk = DXVKService.installed() {
                launchRuntime = try await DXVKService.runtimeVariant(base: runtime, dxvk: dxvk) { [weak self] line in
                    Task { @MainActor in self?.log(line) }
                }
                extraEnvironment = DXVKService.environment(for: bottle)
                log("Graphics: DXVK \(dxvk.tag)")
            } else {
                log("⚠️ DXVK isn't installed, falling back to WineD3D")
            }
        case .dxmt:
            let dxmt = try await DXMTService.ensureInstalled { [weak self] line in
                Task { @MainActor in self?.log(line) }
            }
            launchRuntime = try await DXMTService.runtimeVariant(base: runtime, dxmt: dxmt) { [weak self] line in
                Task { @MainActor in self?.log(line) }
            }
            try DXMTService.install(dxmt, into: bottle)
            log("Graphics: DXMT \(dxmt.tag) (experimental, 64-bit games only)")
        case .wined3d:
            log("Graphics: WineD3D (OpenGL)")
        }

        // Per-game custom environment variables win over the defaults above.
        extraEnvironment.merge(game.environment) { _, custom in custom }
        logCustomSettings(for: game)

        // Steam games: start Steam quietly (if it isn't running) and ask it to launch the game.
        // Steam's UI renders on the CPU so its window isn't black, while the game itself keeps the chosen backend.
        var gameArguments = game.arguments
        if let appID = game.steamAppID {
            gameArguments = SteamService.clientArguments + ["-silent", "-applaunch", String(appID)] + game.arguments
            log("Steam game \(appID): Steam starts the game. If Steam asks you to sign in, do that in its window.")
        }

        let process = Process()
        process.executableURL = launchRuntime.wineBinaryURL
        process.arguments = [game.executablePath] + gameArguments
        process.currentDirectoryURL = game.workingDirectoryURL
        process.environment = BottleManager.environment(for: bottle, extra: extraEnvironment)

        log("Launching \(game.title) with Wine…")
        log("$ WINEPREFIX=\"\(bottle.path)\" \"\(launchRuntime.wineBinaryPath)\" \"\(game.executablePath)\" \(gameArguments.joined(separator: " "))")

        runningBottle = bottle
        runningRuntime = launchRuntime
        return process
    }

    // MARK: - Native NW.js

    private func makeNWJSProcess(for game: Game) async throws -> Process {
        let nwjs = try await NWJSService.ensureInstalled { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }

        let gameRoot = game.workingDirectoryURL
        try NWJSService.prepareGameFolder(gameRoot, fallbackName: game.title) { line in
            log(line)
        }
        logCustomSettings(for: game)

        // Browsers block audio until the user clicks; games expect music right away.
        let arguments = ["--autoplay-policy=no-user-gesture-required"] + game.arguments + [gameRoot.path]

        let process = Process()
        process.executableURL = nwjs.executableURL
        process.arguments = arguments
        process.currentDirectoryURL = gameRoot
        process.environment = ProcessInfo.processInfo.environment
            .merging(game.environment) { _, custom in custom }

        log("Runner: native NW.js \(nwjs.version) (no Wine, no Rosetta)")
        log("Launching \(game.title)…")
        log("$ \"\(nwjs.executableURL.path)\" \(arguments.map { "\"\($0)\"" }.joined(separator: " "))")

        runningBottle = nil
        runningRuntime = nil
        return process
    }

    // MARK: - Native Godot

    private func makeGodotProcess(for game: Game) async throws -> Process {
        let pack: GodotPackInfo
        switch GodotService.nativeSupport(for: game.executableURL) {
        case .supported(let info):
            pack = info
        case .unsupported(let reason):
            throw LauncherError.godotNotSupported(reason)
        }

        let location = pack.isEmbedded ? "data inside the .exe" : pack.packURL.lastPathComponent
        log("Godot \(pack.version) game detected (\(location))")

        let godot = try await GodotService.ensureInstalled(version: pack.version) { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        logCustomSettings(for: game)

        // --main-pack runs the game's data with the matching Godot build, as a game (not the editor).
        let arguments = ["--main-pack", pack.packURL.path] + game.arguments

        let process = Process()
        process.executableURL = godot.executableURL
        process.arguments = arguments
        process.currentDirectoryURL = game.workingDirectoryURL
        process.environment = ProcessInfo.processInfo.environment
            .merging(game.environment) { _, custom in custom }

        log("Runner: native Godot \(godot.version) (no Wine, no Rosetta)")
        log("Launching \(game.title)…")
        log("$ \"\(godot.executableURL.path)\" \(arguments.map { "\"\($0)\"" }.joined(separator: " "))")

        runningBottle = nil
        runningRuntime = nil
        return process
    }

    // MARK: - Native Electron

    private func makeElectronProcess(for game: Game) async throws -> Process {
        let app: ElectronAppInfo
        switch ElectronService.nativeSupport(for: game.executableURL) {
        case .supported(let info):
            app = info
        case .unsupported(let reason):
            throw LauncherError.electronNotSupported(reason)
        }

        log("Electron \(app.version ?? "(unknown version)") game detected (\(app.appURL.lastPathComponent))")

        let electron = try await ElectronService.ensureInstalled(version: app.version) { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        let executable = try await ElectronService.prepareShell(
            gameID: game.id,
            gameFolder: game.workingDirectoryURL,
            title: game.title,
            runtime: electron
        ) { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        logCustomSettings(for: game)

        // Electron starts the app found in its own Resources folder (linked to the game's resources/app.asar).
        let process = Process()
        process.executableURL = executable
        process.arguments = game.arguments
        process.currentDirectoryURL = game.workingDirectoryURL

        var environment = ProcessInfo.processInfo.environment
        // This variable would turn Electron into a plain Node.js and the game would never open a window.
        environment.removeValue(forKey: "ELECTRON_RUN_AS_NODE")
        process.environment = environment.merging(game.environment) { _, custom in custom }

        log("Runner: native Electron \(electron.version) (no Wine, no Rosetta)")
        log("Launching \(game.title)…")
        log("$ \"\(executable.path)\" \(game.arguments.map { "\"\($0)\"" }.joined(separator: " "))")

        runningBottle = nil
        runningRuntime = nil
        return process
    }

    // MARK: - Process output

    private func attachOutput(to process: Process) {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in self?.appendOutput(text) }
        }

        process.terminationHandler = { [weak self] finished in
            let exitCode = finished.terminationStatus
            Task { @MainActor in self?.didTerminate(exitCode: exitCode) }
        }
    }

    private func didTerminate(exitCode: Int32) {
        if let id = runningGameID, let startedAt {
            // Steam tracks playtime for its own games, and our process is Steam rather than the game.
            let duration = runningIsSteamGame ? 0 : Date().timeIntervalSince(startedAt)
            library.recordSession(gameID: id, duration: duration)
        }
        log(runningIsSteamGame ? "Steam closed (exit code \(exitCode))" : "Game exited with code \(exitCode)")

        process = nil
        startedAt = nil
        runningGameID = nil
        runningIsSteamGame = false
        runningBottle = nil
        runningRuntime = nil
        state = .idle
    }

    // MARK: - Logging

    private func logCustomSettings(for game: Game) {
        if !game.environment.isEmpty {
            log("Custom environment: \(game.environment.keys.sorted().joined(separator: ", "))")
        }
        if !game.arguments.isEmpty {
            log("Arguments: \(game.arguments.joined(separator: " "))")
        }
    }

    private func appendOutput(_ text: String) {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(line)
            logs.append(line)
            // Keep the first known problem; it's usually the root cause.
            if hint == nil, let advice = KnownIssues.hint(for: line) {
                hint = advice
            }
        }
        trimLogs()
    }

    private func log(_ message: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        let line = "[\(time)] \(message)"
        logs.append(line)
        trimLogs()
        print(line)
    }

    private func trimLogs() {
        if logs.count > maxLogLines {
            logs.removeFirst(logs.count - maxLogLines)
        }
    }
}
