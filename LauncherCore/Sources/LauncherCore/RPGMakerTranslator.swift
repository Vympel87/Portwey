import Foundation

/// Translates the text in an RPG Maker MV/MZ game's data files (dialogue, items, skills, names, system terms).
///
/// The original `data` folder is copied once to `data.portwey-jp` and can be restored at any time.
/// Control codes such as `\C[2]`, `\N[1]` and `%1` are left alone by the translator.
public enum RPGMakerTranslator {
    public static let backupSuffix = ".portwey-jp"

    // MARK: - Finding things

    /// The folder with Actors.json, System.json and friends: `www/data` for MV, `data` for MZ.
    public static func dataFolder(in gameRoot: URL) -> URL? {
        let fm = FileManager.default
        for relative in ["www/data", "data"] {
            let folder = gameRoot.appendingPathComponent(relative, isDirectory: true)
            if fm.fileExists(atPath: folder.appendingPathComponent("System.json").path) {
                return folder
            }
        }
        return nil
    }

    static func backupFolder(for dataFolder: URL) -> URL {
        URL(fileURLWithPath: dataFolder.path + backupSuffix, isDirectory: true)
    }

    /// True once Portwey has translated the game (the Japanese originals are kept in the backup).
    public static func isTranslated(gameRoot: URL) -> Bool {
        guard let folder = dataFolder(in: gameRoot) else { return false }
        return FileManager.default.fileExists(atPath: backupFolder(for: folder).path)
    }

    /// True for a Japanese game that hasn't been translated yet.
    /// Looks at the system terms (menu words, battle messages): Japanese ones always contain kana.
    public static func looksUntranslatedJapanese(gameRoot: URL) -> Bool {
        guard let folder = dataFolder(in: gameRoot),
              !FileManager.default.fileExists(atPath: backupFolder(for: folder).path),
              let data = try? Data(contentsOf: folder.appendingPathComponent("System.json")),
              let system = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }

        var kanaStrings = 0
        func scan(_ value: Any?) {
            if let text = value as? String {
                if text.unicodeScalars.contains(where: isKana) { kanaStrings += 1 }
            } else if let list = value as? [Any] {
                list.forEach(scan)
            } else if let map = value as? [String: Any] {
                map.values.forEach(scan)
            }
        }
        scan(system["terms"])
        scan(system["gameTitle"])
        return kanaStrings >= 3
    }

    // MARK: - Translating

    /// Translates the game's data. Safe to run again: it always starts from the Japanese originals.
    public static func translate(
        gameRoot: URL,
        gameID: UUID,
        translator: any TextTranslating = GoogleTranslator(),
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let folder = dataFolder(in: gameRoot) else { throw TranslationError.dataFolderNotFound }
        let fm = FileManager.default
        let backup = backupFolder(for: folder)
        let source = fm.fileExists(atPath: backup.path) ? backup : folder

        // 1. Collect every Japanese string.
        progress(0, "Reading the game's text…")
        let files = try fm.contentsOfDirectory(atPath: source.path)
            .filter { $0.hasSuffix(".json") && Self.translatableFile($0) }
            .sorted()

        var documents: [(name: String, json: Any)] = []
        var pending = Set<String>()
        for name in files {
            try Task.checkCancellation()
            let data = try Data(contentsOf: source.appendingPathComponent(name))
            guard let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            var collected = Set<String>()
            _ = transform(json, file: name) { line in
                collected.insert(line)
                return line
            }
            pending.formUnion(collected)
            documents.append((name, json))
        }

        // 2. Translate (with a cache, so a cancelled run picks up where it stopped).
        var cache = TranslationCache(gameID: gameID)
        let todo = pending.subtracting(cache.entries.keys).sorted()
        let total = max(todo.count, 1)
        if !todo.isEmpty {
            progress(0, "Translating \(todo.count) lines…")
            var done = 0
            for chunk in batches(todo) {
                try Task.checkCancellation()
                let translated = try await translator.translate(chunk)
                for (original, result) in zip(chunk, translated) {
                    cache.entries[original] = result
                }
                cache.save()
                done += chunk.count
                progress(Double(done) / Double(total) * 0.9, "Translating… \(done)/\(todo.count)")
            }
        }

        // 3. Back up the originals once, then write the translated files.
        try Task.checkCancellation()
        progress(0.92, "Writing translated files…")
        if !fm.fileExists(atPath: backup.path) {
            try fm.copyItem(at: folder, to: backup)
        }
        do {
            for document in documents {
                let translated = transform(document.json, file: document.name) { cache.entries[$0] ?? $0 }
                let data = try JSONSerialization.data(withJSONObject: translated, options: [.withoutEscapingSlashes])
                try data.write(to: folder.appendingPathComponent(document.name), options: .atomic)
            }
        } catch {
            try? restore(gameRoot: gameRoot)
            throw error
        }
        progress(1, "Done")
    }

    /// Puts the Japanese originals back.
    public static func restore(gameRoot: URL) throws {
        guard let folder = dataFolder(in: gameRoot) else { throw TranslationError.dataFolderNotFound }
        let fm = FileManager.default
        let backup = backupFolder(for: folder)
        guard fm.fileExists(atPath: backup.path) else { return }
        try fm.removeItem(at: folder)
        try fm.moveItem(at: backup, to: folder)
    }

    // MARK: - Walking the data

    /// Only files Portwey knows how to read are rewritten; anything else stays byte for byte as it was.
    static func translatableFile(_ name: String) -> Bool {
        if textFields[name] != nil { return true }
        if ["System.json", "CommonEvents.json", "Troops.json"].contains(name) { return true }
        return name.hasPrefix("Map") && name != "MapInfos.json"
    }

    private static let textFields: [String: [String]] = [
        "Actors.json": ["name", "nickname", "profile"],
        "Classes.json": ["name"],
        "Items.json": ["name", "description"],
        "Weapons.json": ["name", "description"],
        "Armors.json": ["name", "description"],
        "Skills.json": ["name", "description", "message1", "message2"],
        "States.json": ["name", "message1", "message2", "message3", "message4"],
        "Enemies.json": ["name"]
    ]

    /// Rebuilds the JSON with `map` applied to every translatable line.
    /// With a collecting `map` that returns its input, this lists the lines; with a lookup, it produces the result.
    static func transform(_ json: Any, file: String, map: @escaping (String) -> String) -> Any {
        let translator = LineMapper(map: map)

        if let fields = textFields[file], let list = json as? [Any] {
            return list.map { entry -> Any in
                guard var object = entry as? [String: Any] else { return entry }
                for field in fields {
                    if let text = object[field] as? String { object[field] = translator.line(text) }
                }
                return object
            }
        }

        switch file {
        case "System.json":
            guard var system = json as? [String: Any] else { return json }
            if let title = system["gameTitle"] as? String { system["gameTitle"] = translator.line(title) }
            if let unit = system["currencyUnit"] as? String { system["currencyUnit"] = translator.line(unit) }
            for key in ["armorTypes", "equipTypes", "skillTypes", "weaponTypes", "elements"] {
                if let list = system[key] as? [Any] { system[key] = translator.strings(in: list) }
            }
            if var terms = system["terms"] as? [String: Any] {
                for (key, value) in terms {
                    if let list = value as? [Any] {
                        terms[key] = translator.strings(in: list)
                    } else if var messages = value as? [String: Any], key == "messages" {
                        for (messageKey, message) in messages {
                            if let text = message as? String { messages[messageKey] = translator.line(text) }
                        }
                        terms[key] = messages
                    }
                }
                system["terms"] = terms
            }
            return system

        case "CommonEvents.json":
            guard let list = json as? [Any] else { return json }
            return list.map { entry -> Any in
                guard var object = entry as? [String: Any], let commands = object["list"] as? [Any] else { return entry }
                object["list"] = translator.commands(commands)
                return object
            }

        case "Troops.json":
            guard let list = json as? [Any] else { return json }
            return list.map { entry -> Any in
                guard var object = entry as? [String: Any] else { return entry }
                object["pages"] = translator.pages(object["pages"])
                return object
            }

        default:
            // Map001.json and the like.
            guard file.hasPrefix("Map"), var map = json as? [String: Any] else { return json }
            if let name = map["displayName"] as? String { map["displayName"] = translator.line(name) }
            if let events = map["events"] as? [Any] {
                map["events"] = events.map { entry -> Any in
                    guard var event = entry as? [String: Any] else { return entry }
                    event["pages"] = translator.pages(event["pages"])
                    return event
                }
            }
            return map
        }
    }

    /// Applies a line-level mapping to the different shapes of RPG Maker data.
    private struct LineMapper {
        let map: (String) -> String

        /// One line of text (may contain line breaks, e.g. item descriptions).
        func line(_ text: String) -> String {
            guard needsTranslation(text) else { return text }
            if text.contains("\n") {
                return text.components(separatedBy: "\n").map(line).joined(separator: "\n")
            }
            return map(text)
        }

        func strings(in list: [Any]) -> [Any] {
            list.map { ($0 as? String).map(line) ?? $0 }
        }

        func pages(_ value: Any?) -> Any? {
            guard let pages = value as? [Any] else { return value }
            return pages.map { entry -> Any in
                guard var page = entry as? [String: Any], let commands = page["list"] as? [Any] else { return entry }
                page["list"] = self.commands(commands)
                return page
            }
        }

        /// Event commands: dialogue, choices, scrolling text and name changes.
        func commands(_ list: [Any]) -> [Any] {
            var result: [Any] = []
            var index = 0
            while index < list.count {
                guard var command = list[index] as? [String: Any], let code = command["code"] as? Int else {
                    result.append(list[index])
                    index += 1
                    continue
                }
                var parameters = command["parameters"] as? [Any] ?? []

                switch code {
                case 101, 105:
                    // Message / scrolling text header, followed by its text lines (401 / 405).
                    let lineCode = code == 101 ? 401 : 405
                    var lines: [[String: Any]] = []
                    var next = index + 1
                    while next < list.count, let candidate = list[next] as? [String: Any], candidate["code"] as? Int == lineCode {
                        lines.append(candidate)
                        next += 1
                    }
                    if code == 101, parameters.count > 4, let speaker = parameters[4] as? String {
                        parameters[4] = self.line(speaker)
                        command["parameters"] = parameters
                    }
                    let texts = lines.map { ($0["parameters"] as? [Any])?.first as? String ?? "" }
                    if texts.contains(where: needsTranslation) {
                        let hasFace = (parameters.first as? String).map { !$0.isEmpty } ?? false
                        let layout = code == 101
                            ? layoutDialogue(texts, width: hasFace ? 38 : 52, maxLines: 4)
                            : layoutDialogue(texts, width: 60, maxLines: Int.max)
                        for chunk in layout {
                            result.append(command)   // the header again for each extra window
                            for text in chunk {
                                var lineCommand = lines.first ?? ["code": lineCode, "indent": command["indent"] ?? 0]
                                lineCommand["parameters"] = [text]
                                result.append(lineCommand)
                            }
                        }
                    } else {
                        result.append(command)
                        result.append(contentsOf: lines)
                    }
                    index = next
                    continue

                case 102:
                    if let choices = parameters.first as? [Any] {
                        parameters[0] = strings(in: choices)
                        command["parameters"] = parameters
                    }
                case 402:
                    if parameters.count > 1, let text = parameters[1] as? String {
                        parameters[1] = line(text)
                        command["parameters"] = parameters
                    }
                case 320, 324, 325:
                    if parameters.count > 1, let text = parameters[1] as? String {
                        parameters[1] = line(text)
                        command["parameters"] = parameters
                    }
                default:
                    break
                }
                result.append(command)
                index += 1
            }
            return result
        }

        /// Translates each paragraph, then re-wraps it so English fits the message window.
        /// Returns the lines grouped per window (at most `maxLines` each).
        private func layoutDialogue(_ lines: [String], width: Int, maxLines: Int) -> [[String]] {
            // Lines that continue a sentence are joined; a line ending in punctuation starts a new paragraph.
            var paragraphs: [String] = []
            var current = ""
            for text in lines {
                current += text
                if let last = text.last, "。！？!?…」』）)♪〜~】".contains(last) || text.isEmpty {
                    paragraphs.append(current)
                    current = ""
                }
            }
            if !current.isEmpty { paragraphs.append(current) }

            var wrapped: [String] = []
            for paragraph in paragraphs {
                let translated = needsTranslation(paragraph) ? map(paragraph) : paragraph
                wrapped.append(contentsOf: wrap(translated, width: width))
            }
            if wrapped.isEmpty { wrapped = [""] }

            var windows: [[String]] = []
            var start = 0
            while start < wrapped.count {
                let end = maxLines == Int.max ? wrapped.count : min(start + maxLines, wrapped.count)
                windows.append(Array(wrapped[start..<end]))
                start = end
            }
            return windows
        }
    }

    // MARK: - Text helpers

    /// Visible length: control codes like \C[2] or \. don't take space on screen.
    private static let controlCode = try! NSRegularExpression(pattern: #"\\(?:[A-Za-z]+\[\d*\]|[A-Za-z]|[.|!><^{}$\\])|%\d"#)

    static func visibleLength(_ text: String) -> Int {
        let range = NSRange(text.startIndex..., in: text)
        let stripped = controlCode.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return stripped.count
    }

    static func wrap(_ text: String, width: Int) -> [String] {
        var lines: [String] = []
        var current = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            let candidate = current.isEmpty ? String(word) : current + " " + word
            if visibleLength(candidate) > width, !current.isEmpty {
                lines.append(current)
                current = String(word)
            } else {
                current = candidate
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0xFF66...0xFF9F).contains(scalar.value)
    }

    /// Kana or ideographs (kanji / hanzi).
    static func needsTranslation(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            isKana(scalar) || (0x3400...0x4DBF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
        }
    }

    /// Groups lines into requests of a sensible size.
    private static func batches(_ lines: [String]) -> [[String]] {
        var result: [[String]] = []
        var current: [String] = []
        var size = 0
        for line in lines {
            if !current.isEmpty, size + line.count > 4500 || current.count >= 80 {
                result.append(current)
                current = []
                size = 0
            }
            current.append(line)
            size += line.count + 1
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

public enum TranslationError: LocalizedError {
    case dataFolderNotFound
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .dataFolderNotFound:
            return "Couldn't find this game's data folder (System.json)."
        case .network(let detail):
            return "Translation failed: \(detail)"
        }
    }
}

// MARK: - Cache

/// Translations already done for a game, so cancelling or re-running doesn't start over.
struct TranslationCache {
    var entries: [String: String]
    private let url: URL

    init(gameID: UUID) {
        let folder = AppPaths.root.appendingPathComponent("translations", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("\(gameID.uuidString).json")
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            entries = stored
        } else {
            entries = [:]
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Translators

public protocol TextTranslating: Sendable {
    /// Translates each line; the result has the same count and order.
    func translate(_ lines: [String]) async throws -> [String]
}

/// Spaces requests out so the free endpoint doesn't block us.
private actor RequestPacer {
    static let shared = RequestPacer()
    private var last = Date.distantPast
    private let interval: TimeInterval = 1.5

    func wait() async {
        let delay = last.addingTimeInterval(interval).timeIntervalSinceNow
        last = Date().addingTimeInterval(max(delay, 0))
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
    }
}

/// Google Translate's free web endpoint (no API key). The lines are sent to Google.
public struct GoogleTranslator: TextTranslating {
    public var sourceLanguage = "ja"
    public var targetLanguage = "en"

    public init(sourceLanguage: String = "ja", targetLanguage: String = "en") {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }

    public func translate(_ lines: [String]) async throws -> [String] {
        // One request for the whole batch (lines separated by line breaks)…
        if let joined = try? await request(lines.joined(separator: "\n")) {
            let parts = joined.components(separatedBy: "\n")
            if parts.count == lines.count { return parts.map { $0.trimmingCharacters(in: .whitespaces) } }
        }
        // …or one by one if Google merged or split lines.
        var result: [String] = []
        for line in lines {
            result.append(try await request(line).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    private func request(_ text: String) async throws -> String {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: sourceLanguage),
            URLQueryItem(name: "tl", value: targetLanguage),
            URLQueryItem(name: "dt", value: "t")
        ]
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "q", value: text)]

        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        var lastError: Error = TranslationError.network("no response")
        // Google limits free requests; waiting longer after each "429 Too Many Requests" usually clears it.
        let waits: [Double] = [10, 30, 60, 120, 180]
        for attempt in 0...waits.count {
            try Task.checkCancellation()
            await RequestPacer.shared.wait()
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200,
                   let root = try JSONSerialization.jsonObject(with: data) as? [Any],
                   let segments = root.first as? [Any] {
                    return segments.compactMap { ($0 as? [Any])?.first as? String }.joined()
                }
                lastError = TranslationError.network(status == 429
                    ? "Google is limiting requests (HTTP 429). Wait a few minutes and try again; progress is kept."
                    : "HTTP \(status)")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = TranslationError.network(error.localizedDescription)
            }
            guard attempt < waits.count else { break }
            try await Task.sleep(for: .seconds(waits[attempt]))
        }
        throw lastError
    }
}
