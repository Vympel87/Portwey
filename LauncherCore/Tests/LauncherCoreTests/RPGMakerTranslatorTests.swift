import Testing
import Foundation
@testable import LauncherCore

private struct FakeTranslator: TextTranslating {
    func translate(_ lines: [String]) async throws -> [String] {
        lines.map { "EN(\($0))" }
    }
}

private func makeGame(system: [String: Any]? = nil) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rpgm-\(UUID().uuidString)")
    let data = root.appendingPathComponent("www/data")
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)

    let systemJSON: [String: Any] = system ?? [
        "gameTitle": "勇者の冒険",
        "currencyUnit": "G",
        "terms": [
            "basic": ["レベル", "HP", "MP"],
            "commands": ["戦う", "逃げる", NSNull()],
            "messages": ["victory": "%1の勝利！", "defeat": "%1は戦いに敗れた。"]
        ]
    ]
    func write(_ object: Any, _ name: String) throws {
        let bytes = try JSONSerialization.data(withJSONObject: object)
        try bytes.write(to: data.appendingPathComponent(name))
    }
    try write(systemJSON, "System.json")
    try write([NSNull(), ["id": 1, "name": "ポーション", "description": "HPを回復する。", "note": "<メモ>"]], "Items.json")
    let list: [[String: Any]] = [
        ["code": 101, "indent": 0, "parameters": ["Actor1", 0, 0, 2]],
        ["code": 401, "indent": 0, "parameters": ["こんにちは、\\N[1]。"]],
        ["code": 401, "indent": 0, "parameters": ["今日はいい天気ですね。"]],
        ["code": 102, "indent": 0, "parameters": [["はい", "いいえ"], 1]],
        ["code": 355, "indent": 0, "parameters": ["$gameSwitches.setValue(1, true) // 日本語"]],
        ["code": 0, "indent": 0, "parameters": []]
    ]
    try write(["displayName": "始まりの村", "events": [NSNull(), ["id": 1, "pages": [["list": list]]]]], "Map001.json")
    try write(["something": "日本語"], "Plugin.json")
    return root
}

@Suite("RPGMakerTranslator")
struct RPGMakerTranslatorTests {
    @Test func findsDataFolderForMVAndMZ() throws {
        let mv = try makeGame()
        #expect(RPGMakerTranslator.dataFolder(in: mv)?.lastPathComponent == "data")
        #expect(RPGMakerTranslator.dataFolder(in: mv)?.deletingLastPathComponent().lastPathComponent == "www")
        #expect(RPGMakerTranslator.dataFolder(in: FileManager.default.temporaryDirectory) == nil)
    }

    @Test func detectsUntranslatedJapaneseGame() throws {
        let root = try makeGame()
        #expect(RPGMakerTranslator.looksUntranslatedJapanese(gameRoot: root))

        let english = try makeGame(system: ["gameTitle": "Hero", "terms": ["basic": ["Level", "HP"]]])
        #expect(!RPGMakerTranslator.looksUntranslatedJapanese(gameRoot: english))
    }

    @Test func translatesAndRestores() async throws {
        let root = try makeGame()
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: AppPaths.root.appendingPathComponent("translations/\(id.uuidString).json")) }

        try await RPGMakerTranslator.translate(gameRoot: root, gameID: id, translator: FakeTranslator()) { _, _ in }
        #expect(RPGMakerTranslator.isTranslated(gameRoot: root))
        #expect(!RPGMakerTranslator.looksUntranslatedJapanese(gameRoot: root))

        let data = root.appendingPathComponent("www/data")
        let system = try JSONSerialization.jsonObject(with: Data(contentsOf: data.appendingPathComponent("System.json"))) as! [String: Any]
        #expect(system["gameTitle"] as? String == "EN(勇者の冒険)")
        #expect(system["currencyUnit"] as? String == "G")
        let terms = system["terms"] as! [String: Any]
        let messages = terms["messages"] as! [String: String]
        #expect(messages["victory"] == "EN(%1の勝利！)")
        let commands = terms["commands"] as! [Any]
        #expect(commands[0] as? String == "EN(戦う)")
        #expect(commands[2] is NSNull)

        let items = try JSONSerialization.jsonObject(with: Data(contentsOf: data.appendingPathComponent("Items.json"))) as! [Any]
        let potion = items[1] as! [String: Any]
        #expect(potion["name"] as? String == "EN(ポーション)")
        #expect(potion["note"] as? String == "<メモ>")   // notes are not touched

        let map = try JSONSerialization.jsonObject(with: Data(contentsOf: data.appendingPathComponent("Map001.json"))) as! [String: Any]
        #expect(map["displayName"] as? String == "EN(始まりの村)")
        let page = ((map["events"] as! [Any])[1] as! [String: Any])["pages"] as! [[String: Any]]
        let list = page[0]["list"] as! [[String: Any]]
        // Both lines of the sentence continue into one paragraph (the first ends in 。 so they are two paragraphs).
        let texts = list.filter { $0["code"] as? Int == 401 }.map { ($0["parameters"] as! [String])[0] }
        #expect(texts == ["EN(こんにちは、\\N[1]。)", "EN(今日はいい天気ですね。)"])
        let choices = list.first { $0["code"] as? Int == 102 }!["parameters"] as! [Any]
        #expect((choices[0] as! [String]) == ["EN(はい)", "EN(いいえ)"])
        let script = list.first { $0["code"] as? Int == 355 }!["parameters"] as! [String]
        #expect(script[0].contains("日本語"))   // scripts are not touched

        // Unknown files are left byte for byte.
        let plugin = try String(contentsOf: data.appendingPathComponent("Plugin.json"), encoding: .utf8)
        #expect(plugin.contains("日本語"))

        try RPGMakerTranslator.restore(gameRoot: root)
        #expect(!RPGMakerTranslator.isTranslated(gameRoot: root))
        #expect(RPGMakerTranslator.looksUntranslatedJapanese(gameRoot: root))
    }

    @Test func wrapsLongEnglishAndSplitsIntoWindows() {
        let text = Array(repeating: "word", count: 60).joined(separator: " ")
        let lines = RPGMakerTranslator.wrap(text, width: 30)
        #expect(lines.allSatisfy { RPGMakerTranslator.visibleLength($0) <= 30 })
        #expect(lines.count > 4)
    }

    @Test func controlCodesDontCountTowardsWidth() {
        #expect(RPGMakerTranslator.visibleLength("\\C[2]Hero\\C[0] said %1") == "Hero said ".count)
    }

    @Test func needsTranslationOnlyForCJK() {
        #expect(RPGMakerTranslator.needsTranslation("魔王"))
        #expect(RPGMakerTranslator.needsTranslation("ｱｲｳ"))
        #expect(!RPGMakerTranslator.needsTranslation("Hello \\C[2] 123"))
    }
}
