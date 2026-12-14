import XCTest

/// Guards the two `Localizable.strings` files against the regressions that
/// `plutil -lint` cannot see: duplicate keys, a zh-Hans value left equal to
/// its key, and format-specifier drift between key and translation.
final class LocalizationLintTests: XCTestCase {
    private struct Entry {
        let key: String
        let value: String
    }

    /// Proper nouns, code samples and punctuation-only templates that are
    /// intentionally identical in both languages.
    private static let identicalValueAllowlist: Set<String> = [
        "@ai-sdk/openai-compatible",
        "DevEco Code Desktop",
        // Product name on the assistant identity row: a brand, not prose.
        "DevEco Code",
        "https://api.example.com/v1",
        "let answer = 42",
        "• %lld",
        // Technical unit label kept in English, matching Codex.
        "%@ tokens",
    ]

    private static let formatSpecifier = try! NSRegularExpression(
        pattern: #"%(?:\d+\$)?[-+0# ]*(?:\d+|\*)?(?:\.\d+)?(?:hh|h|ll|l|q|L|z|j|t)?[@dDiuUxXoOfFeEgGcCsSpaA%]"#
    )

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func entries(in relativePath: String) throws -> [Entry] {
        let url = repoRoot.appendingPathComponent(relativePath)
        let text = try String(contentsOf: url, encoding: .utf8)
        let pattern = #"^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;"#
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let keyRange = Range(match.range(at: 1), in: text),
                  let valueRange = Range(match.range(at: 2), in: text) else { return nil }
            return Entry(key: String(text[keyRange]), value: String(text[valueRange]))
        }
    }

    private func formatSpecifiers(in text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Self.formatSpecifier
            .matches(in: text, range: range)
            .compactMap { match in
                guard let range = Range(match.range, in: text) else { return nil }
                let specifier = String(text[range])
                return specifier == "%%" ? nil : specifier
            }
    }

    func testStringsFilesHaveNoDuplicateKeys() throws {
        for path in [
            "Resources/zh-Hans.lproj/Localizable.strings",
            "Resources/en.lproj/Localizable.strings",
        ] {
            let all = try entries(in: path)
            XCTAssertFalse(all.isEmpty, "\(path) should not be empty")
            let duplicates = Dictionary(grouping: all, by: \.key)
                .filter { $0.value.count > 1 }
                .keys
                .sorted()
            XCTAssertTrue(duplicates.isEmpty, "\(path) has duplicate keys: \(duplicates)")
        }
    }

    func testEnglishKeysAreCoveredByChineseStrings() throws {
        let zh = Set(try entries(in: "Resources/zh-Hans.lproj/Localizable.strings").map(\.key))
        let en = Set(try entries(in: "Resources/en.lproj/Localizable.strings").map(\.key))
        let missing = en.subtracting(zh).sorted()
        XCTAssertTrue(missing.isEmpty, "zh-Hans is missing English keys: \(missing)")
    }

    func testChineseValuesAreActuallyTranslated() throws {
        let entries = try entries(in: "Resources/zh-Hans.lproj/Localizable.strings")
        let untranslated = entries
            .filter { $0.key == $0.value }
            .map(\.key)
            .filter { !Self.identicalValueAllowlist.contains($0) }
            .sorted()
        XCTAssertTrue(
            untranslated.isEmpty,
            "zh-Hans values equal their keys (add a translation or the allowlist): \(untranslated)"
        )
    }

    func testFormatSpecifiersMatchBetweenKeyAndTranslation() throws {
        for path in [
            "Resources/zh-Hans.lproj/Localizable.strings",
            "Resources/en.lproj/Localizable.strings",
        ] {
            let mismatched = try entries(in: path)
                .filter {
                    formatSpecifiers(in: $0.key).sorted()
                        != formatSpecifiers(in: $0.value).sorted()
                }
                .map(\.key)
            XCTAssertTrue(
                mismatched.isEmpty,
                "\(path) has format-specifier drift: \(mismatched)"
            )
        }
    }
}
