import Foundation
import XCTest

/// Reads the sources and the Japanese translations as files: the apps get them
/// from build-apps.sh, and nothing else notices a text without a translation.
final class LocalizationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func strings(_ name: String) throws -> [String: String] {
        let file = Self.root.appendingPathComponent("Resources/ja.lproj/\(name).strings")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        return try XCTUnwrap(plist as? [String: String])
    }

    private func sources() throws -> [(name: String, text: String)] {
        let all = FileManager.default.enumerator(at: Self.root.appendingPathComponent("Sources"), includingPropertiesForKeys: nil)
        let files = try XCTUnwrap(all).compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        return try files.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// The keys macOS looks up: a value in the text is %@, or its specifier.
    private func keys(in source: String) -> [String] {
        source.matches(of: /String\(localized: "((?:\\\((?:[^()"]|"[^"]*")*\)|\\.|[^"\\])*)"/).map { match in
            String(match.1)
                .replacing(/\\\([^()"]*specifier: "([^"]*)"\)/) { String($0.1) }
                .replacing(/\\\([^()]*\)/, with: "%@")
                .replacing("\\\"", with: "\"")
        }
    }

    /// The values a text takes, in the order given to it.
    private func values(_ text: String) -> [String] {
        let found = text.matches(of: /%(?:(\d)\$)?(@|\.0f)/).enumerated()
        return found.map { (Int($1.1 ?? "") ?? $0 + 1, String($1.2)) }.sorted { $0.0 < $1.0 }.map { "\($0.0)\($0.1)" }
    }

    func testEveryTextIsInJapanese() throws {
        let japanese = try strings("Localizable")
        let used = Set(try sources().flatMap { keys(in: $0.text) })
        XCTAssertGreaterThan(used.count, 40)
        XCTAssertEqual(used.subtracting(japanese.keys), [], "not translated")
        XCTAssertEqual(Set(japanese.keys).subtracting(used), [], "translated, but no longer in the apps")
        for (english, translation) in japanese {
            XCTAssertEqual(values(translation), values(english), english)
        }
    }

    func testEveryTextShownIsLocalized() throws {
        for source in try sources() {
            XCTAssertEqual(source.text.matches(of: /String\(localized:/).count, keys(in: source.text).count,
                           "\(source.name): a String(localized:) this test cannot read")
            // Shaders and the like have names in lowercase; Retarget is one in every language.
            let shown = /\b(?:title|withTitle|name|purpose|note|button|prompt|[lL]abelWithString|messageText|informativeText|sessionStatus)(?:: String)?(?::| =)\s*"(?!Retarget")[A-Z\\][^"]*"/
            let bare = source.text.matches(of: shown.wordBoundaryKind(.simple))
            XCTAssertEqual(bare.map { String($0.0) }, [], source.name)
        }
    }

    func testPermissionTextsAreInJapanese() throws {
        let script = try String(contentsOf: Self.root.appendingPathComponent("scripts/build-apps.sh"), encoding: .utf8)
        let used = Set(script.matches(of: /<key>(NS\w+UsageDescription)</).map { String($0.1) })
        XCTAssertEqual(used, Set(try strings("InfoPlist").keys))
        XCTAssertTrue(script.contains("<key>CFBundleDevelopmentRegion</key><string>en</string>"),
                      "without it, Macs in every other language get Japanese")
    }
}
