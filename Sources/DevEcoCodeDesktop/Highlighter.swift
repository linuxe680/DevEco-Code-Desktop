import SwiftUI

/// Lightweight, zero-dependency syntax highlighting for chat code blocks.
/// One ordered-alternative regex per language: block comments, line comments,
/// strings, keywords, numbers. Good enough for a chat transcript — this is
/// not an IDE-grade highlighter.
enum CodeHighlighter {
    private static let stringColor = Theme.syntaxString
    private static let keywordColor = Theme.syntaxKeyword
    private static let numberColor = Theme.syntaxLiteral
    /// Streaming produces one distinct code snapshot per delta. Bound the
    /// cache in both dimensions so an unclosed fence cannot pin every prefix
    /// of a growing code block until the system runs out of memory.
    private static let cacheCountLimit = 128
    private static let cacheCostLimit = 16 * 1024 * 1024
    /// A single snapshot larger than this is cheaper to re-highlight than to
    /// retain (it would evict a dozen small blocks on its own).
    private static let maxCacheableCodeBytes = 16 * 1024
    /// Absolute ceiling for coloring at all. Above this, regexing on the main
    /// thread is not worth it; the block renders as plain text.
    private static let maxHighlightBytes = 256 * 1024

    private static let cache: NSCache<NSString, CachedAttributedString> = {
        let cache = NSCache<NSString, CachedAttributedString>()
        cache.countLimit = cacheCountLimit
        cache.totalCostLimit = cacheCostLimit
        return cache
    }()

    /// One compiled regex per language pattern. NSCache keeps the lookup
    /// thread-safe without a lock.
    private static let regexCache = NSCache<NSString, NSRegularExpression>()

    /// Releases highlighted snapshots and compiled regexes on memory pressure.
    /// The colors are cheap to recompute from source; keeping them resident has
    /// no value once the system asks for memory back.
    static func purge() {
        cache.removeAllObjects()
        regexCache.removeAllObjects()
    }

    /// Test hook for the cache contract. NSCache exposes the configured limits
    /// directly, so no timing heuristics are needed.
    static func cacheConfigurationForTesting() -> (count: Int, cost: Int) {
        (cache.countLimit, cache.totalCostLimit)
    }

    private final class CachedAttributedString {
        let value: AttributedString
        /// Kept so a hash collision can never return another block's colors.
        let source: String
        init(_ value: AttributedString, source: String) {
            self.value = value
            self.source = source
        }
    }

    static func highlight(_ code: String, language: String) -> AttributedString {
        // Hard ceiling: a pathological block (minified bundle, giant log pasted
        // as "code") would run the regex over the whole string on the main
        // thread for every redraw. Past this size, skip coloring entirely —
        // the plain text is still readable and copying/selecting still works.
        if code.utf8.count > Self.maxHighlightBytes {
            return AttributedString(code)
        }
        // A key built from the full source retained a second copy of every
        // code block in NSCache. Keep the key short and verify the source.
        let cacheKey = "\(language)|\(code.count)|\(code.hashValue)" as NSString
        if let cached = cache.object(forKey: cacheKey), cached.source == code {
            return cached.value
        }
        let lang = language.lowercased()
        var pattern = ""
        var colors: [Color] = []

        func add(_ fragment: String, _ color: Color) {
            pattern += (pattern.isEmpty ? "" : "|") + "(" + fragment + ")"
            colors.append(color)
        }

        if usesBlockComments(lang) {
            add(#"/\*(?s:.*?)\*/"#, Theme.syntaxComment)
        }
        if usesHashComments(lang) {
            add(#"#[^\n]*"#, Theme.syntaxComment)
        } else {
            add(#"//[^\n]*"#, Theme.syntaxComment)
        }
        // Quoted strings must not span lines. `[^"\\]` also matches a newline,
        // so one unterminated quote (exactly what a user pastes when reporting
        // "unterminated string literal") swallowed the rest of the block into
        // the string colour. Backticks keep `\n` because JS template literals
        // are legitimately multi-line.
        add(#""(?:[^"\\\n]|\\.)*""#, stringColor)
        if lang != "json" {
            add(#"'(?:[^'\\\n]|\\.)*'"#, stringColor)
        }
        add(#"`(?:[^`\\]|\\.)*`"#, stringColor)
        // Anchor on the identifier boundary directly instead of relying on `\b`:
        // in identifier-dense blocks (minified JS) `\b` forces the engine to
        // retry the whole keyword alternation at many positions. An explicit
        // non-word lookaround is cheaper and equally correct (also excludes `$`
        // so `$var` is not split).
        add("(?<![\\w$])(?:" + keywords(for: lang) + ")(?![\\w$])", keywordColor)
        add(#"\b\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, numberColor)

        guard !pattern.isEmpty else { return AttributedString(code) }
        // The pattern for a language is identical for every block, but it was
        // recompiled on each call — and a block too large to memoize is
        // re-highlighted on every redraw. Compile once per pattern instead.
        let regexKey = pattern as NSString
        let regex: NSRegularExpression
        if let compiled = Self.regexCache.object(forKey: regexKey) {
            regex = compiled
        } else if let compiled = try? NSRegularExpression(pattern: pattern, options: []) {
            Self.regexCache.setObject(compiled, forKey: regexKey)
            regex = compiled
        } else {
            return AttributedString(code)
        }

        // Build incrementally: plain runs between matches, colored run per match.
        var attributed = AttributedString()
        var cursor = code.startIndex
        let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
        for match in regex.matches(in: code, range: nsRange) {
            guard let matchRange = Range(match.range, in: code) else { continue }
            if cursor < matchRange.lowerBound {
                attributed += AttributedString(code[cursor..<matchRange.lowerBound])
            }
            var segment = AttributedString(code[matchRange])
            for group in 1..<match.numberOfRanges {
                if match.range(at: group).location != NSNotFound {
                    segment.foregroundColor = colors[group - 1]
                    break
                }
            }
            attributed += segment
            cursor = matchRange.upperBound
        }
        if cursor < code.endIndex {
            attributed += AttributedString(code[cursor..<code.endIndex])
        }
        // Gate on the *source* size (what this limit was tuned against), but
        // charge the cache a multiple of it: a highlighted AttributedString
        // retains several times its UTF-8 size, so charging the raw byte count
        // let the 16MB limit hold far more resident memory than intended.
        let sourceCost = max(1, code.utf8.count)
        if sourceCost <= Self.maxCacheableCodeBytes {
            cache.setObject(
                CachedAttributedString(attributed, source: code),
                forKey: cacheKey,
                cost: sourceCost * 3
            )
        }
        return attributed
    }

    private static func usesBlockComments(_ lang: String) -> Bool {
        ["swift", "js", "javascript", "ts", "typescript", "tsx", "jsx", "go", "golang", "rust", "java", "kotlin", "c", "cpp", "css", "scss", "php"].contains(lang)
    }

    private static func usesHashComments(_ lang: String) -> Bool {
        ["python", "py", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "ruby", "rb", "r"].contains(lang)
    }

    private static func keywords(for lang: String) -> String {
        switch lang {
        case "swift":
            return "func|let|var|if|else|guard|for|while|return|class|struct|enum|extension|import|switch|case|default|break|continue|defer|self|super|nil|true|false|static|private|public|internal|open|override|init|throws|throw|try|catch|async|await|actor|protocol|where|in|as|is|some|any"
        case "js", "javascript", "ts", "typescript", "tsx", "jsx":
            return "function|const|let|var|if|else|for|while|return|class|extends|import|export|from|switch|case|default|break|continue|new|this|super|null|undefined|true|false|async|await|try|catch|finally|throw|typeof|instanceof|of|in|delete|yield|static|get|set|interface|type|enum|implements|public|private|protected|readonly|declare|namespace|as|satisfies"
        case "python", "py":
            return "def|class|if|elif|else|for|while|return|import|from|as|with|try|except|finally|raise|lambda|yield|global|nonlocal|pass|break|continue|in|is|not|and|or|None|True|False|self|async|await|assert|del|match|case"
        case "go", "golang":
            return "func|var|const|if|else|for|range|return|package|import|type|struct|interface|map|chan|go|defer|select|switch|case|default|break|continue|fallthrough|nil|true|false"
        case "rust", "rs":
            return "fn|let|mut|if|else|match|for|while|loop|return|struct|enum|impl|trait|pub|use|mod|crate|super|self|Self|where|as|in|ref|move|async|await|dyn|const|static|type|break|continue|true|false|None|Some|Ok|Err"
        case "sh", "bash", "zsh", "shell":
            return "if|then|else|elif|fi|for|while|do|done|case|esac|function|return|export|local|read|echo|exit|in|set|unset|source"
        case "json":
            return "true|false|null"
        default:
            return "function|const|let|var|if|else|for|while|return|class|import|export|switch|case|default|true|false|null|this|self|new|def|fn|struct|enum|public|private|static|async|await|try|catch|throw"
        }
    }
}
