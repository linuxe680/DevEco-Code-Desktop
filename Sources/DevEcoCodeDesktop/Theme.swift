import SwiftUI

/// Semantic design tokens. Ad hoc `Color.x.opacity(y)` literals get swept to
/// these so banners/cards/strokes stay consistent across views.
enum Theme {
    /// Codex-like neutral surfaces. The transcript sits on the darkest canvas,
    /// while navigation and chrome step up one level for separation.
    static let canvas = adaptive(light: 0xFFFFFF, dark: 0x181818)
    static let sidebarFill = adaptive(light: 0xF9F9F9, dark: 0x1F1F1F)
    static let barFill = adaptive(light: 0xF4F4F4, dark: 0x242424)
    static let chromeFill = adaptive(light: 0xF7F7F7, dark: 0x222222)
    static let composerFill = adaptive(light: 0xFFFFFF, dark: 0x303030)
    /// Opaque elevated surface for the transcript detail panel. Unlike the
    /// lightweight card fills, this floats above prose and must not let the
    /// text underneath bleed through.
    static let detailPanelFill = adaptive(light: 0xFFFFFF, dark: 0x242424)
    static let windowChromeNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 36.0 / 255.0, green: 36.0 / 255.0, blue: 36.0 / 255.0, alpha: 1)
            : NSColor(srgbRed: 247.0 / 255.0, green: 247.0 / 255.0, blue: 247.0 / 255.0, alpha: 1)
    }

    // Diff semantics — Codex uses a green/red pair that stays legible on
    // both surfaces instead of the macOS system green/red (too neon in dark).
    static let diffAdded = adaptive(light: 0x1A7F37, dark: 0x40C977)
    static let diffRemoved = adaptive(light: 0xCF222E, dark: 0xFA423E)
    static let diffMeta = adaptive(light: 0x57606A, dark: 0x8F8F8F)

    // Syntax palette — Codex's dark tokens (keyword pink, string green,
    // number orange, name blue) are quieter than SwiftUI's system purple/teal.
    static let syntaxComment = adaptive(light: 0x6E7781, dark: 0xB9B9B9)
    static let syntaxKeyword = adaptive(light: 0xA40E77, dark: 0xF8A6C8)
    static let syntaxLiteral = adaptive(light: 0x9A6700, dark: 0xF1A275)
    static let syntaxString = adaptive(light: 0x0A7D3E, dark: 0x83D197)
    static let syntaxName = adaptive(light: 0x0550AE, dark: 0x63A8F8)

    /// Neutral legend steps for the context breakdown. Fixed sRGB grays
    /// instead of `secondary.opacity(x)`, whose alpha reads in reverse on a
    /// dark surface (lower alpha = darker = less visible, not lighter).
    static let legendStrong = adaptive(light: 0x57606A, dark: 0xAFB0B0)
    static let legendMedium = adaptive(light: 0x8B949E, dark: 0x8F8F8F)
    static let legendWeak = adaptive(light: 0xB8BFC7, dark: 0x5D5D5D)
    static let legendFaint = adaptive(light: 0xD8DDE3, dark: 0x414141)

    // Banners
    static let bannerWarning = Color.orange.opacity(0.12)
    static let bannerInfo = Color.blue.opacity(0.10)
    static let bannerError = Color.red.opacity(0.08)
    // Cards & chips. Fixed white/black alpha instead of `Color.primary`:
    // labelColor is only ~85% white in dark mode and drifts with vibrancy,
    // so `primary.opacity(0.06)` rendered noticeably heavier than the 6%
    // hairline it was meant to be.
    static let cardFill = alphaFill(dark: 0.045, light: 0.040)
    static let chipFill = alphaFill(dark: 0.060, light: 0.050)
    static let subtleFill = alphaFill(dark: 0.035, light: 0.030)
    static let hoverFill = alphaFill(dark: 0.070, light: 0.060)
    static let refinedSelectedFill = alphaFill(dark: 0.080, light: 0.070)
    static let refinedCardFill = alphaFill(dark: 0.038, light: 0.030)
    static let refinedSurfaceFill = alphaFill(dark: 0.045, light: 0.040)
    static let refinedIconFill = Color.accentColor.opacity(0.10)
    // Strokes — Codex's three-step border scale: subtle 6%, border 12%,
    // strong 20%. The old 12/18/22/28 ladder made every card read as a box.
    static let stroke = alphaFill(dark: 0.20, light: 0.14)
    static let softStroke = alphaFill(dark: 0.12, light: 0.09)
    static let hairline = alphaFill(dark: 0.06, light: 0.06)
    static let refinedCardStroke = alphaFill(dark: 0.10, light: 0.08)
    static let refinedSurfaceStroke = alphaFill(dark: 0.08, light: 0.06)
    static let refinedDangerStroke = Color.red.opacity(0.45)
    /// Codex keeps the composer lifted with three soft layers rather than one
    /// hard drop shadow: a 1px contact shadow, a 4px ambient shadow, and a
    /// wide 40px glow that only becomes visible on large displays.
    static let composerShadow = Color.black.opacity(0.04)
    static let composerGlow = Color.black.opacity(0.025)
    // Outgoing turns use a neutral elevated surface, not the brand color.
    // Codex reserves color for state (accent, diff, error); a purple bubble
    // made the transcript look louder than the assistant prose it frames.
    static let userBubble = adaptive(light: 0xF0F0F0, dark: 0x2A2A2A)
    static let userBubbleStroke = alphaFill(dark: 0.08, light: 0.06)
    static let userBubbleText = adaptive(light: 0x1A1C1F, dark: 0xEDEDED)
    /// Brand purple used by the assistant identity mark and accent surfaces.
    /// Kept dark enough that the white glyph on the tile stays legible in
    /// both appearances.
    static let brandPurple = adaptive(light: 0x7B4FD0, dark: 0x8B5CE0)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        let lightColor = NSColor(srgbRed: CGFloat((light >> 16) & 0xFF) / 255,
                                 green: CGFloat((light >> 8) & 0xFF) / 255,
                                 blue: CGFloat(light & 0xFF) / 255,
                                 alpha: 1)
        let darkColor = NSColor(srgbRed: CGFloat((dark >> 16) & 0xFF) / 255,
                                green: CGFloat((dark >> 8) & 0xFF) / 255,
                                blue: CGFloat(dark & 0xFF) / 255,
                                alpha: 1)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? darkColor
                : lightColor
        })
    }

    /// A fixed white/black alpha that does not follow `labelColor`. Used for
    /// borders and fills so dark mode stays on Codex's literal 6/10/12/20%
    /// scale instead of compounding labelColor's own ~85% opacity.
    private static func alphaFill(dark: Double, light: Double) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: dark)
                : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: light)
        })
    }

    static func toolTint(_ tool: String) -> Color {
        switch tool.lowercased() {
        case let name where name.contains("edit") || name.contains("write") || name.contains("patch"):
            return .orange
        default:
            // Read/search/web/shell stay neutral: Codex budgets color for
            // state changes, and five per-tool hues drowned the diff colors.
            return .secondary
        }
    }

    static func toolSymbol(_ tool: String) -> String {
        switch tool.lowercased() {
        case let name where name.contains("edit") || name.contains("write") || name.contains("patch"):
            return "square.and.pencil"
        case let name where name.contains("read"):
            return "doc.text"
        case let name where name.contains("grep") || name.contains("search") || name.contains("glob"):
            return "magnifyingglass"
        case let name where name.contains("list") || name.contains("find"):
            return "folder"
        case let name where name.contains("web") || name.contains("fetch"):
            return "globe"
        case let name where name.contains("bash") || name.contains("shell") || name.contains("terminal"):
            return "terminal"
        default:
            return "wrench.and.screwdriver"
        }
    }

    /// Localized, human-readable tool names for transcript cards and activity
    /// labels. Unknown tools keep a readable title instead of a raw id.
    static func toolName(_ tool: String?) -> String {
        let raw = (tool ?? "tool")
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")

        let key: String
        switch raw {
        case "read": key = "Read"
        case "write": key = "Write"
        case "edit": key = "Edit"
        case "patch", "apply-patch": key = "Patch"
        case "bash", "shell": key = "Bash"
        case "grep": key = "Grep"
        case "glob": key = "Glob"
        case "list": key = "List"
        case "webfetch", "web-fetch": key = NSLocalizedString("Web Fetch", comment: "")
        case "websearch", "web-search": key = NSLocalizedString("Web Search", comment: "")
        case "codesearch", "code-search": key = NSLocalizedString("Code Search", comment: "")
        case "read-image", "image": key = NSLocalizedString("Read Image", comment: "")
        case "task": key = NSLocalizedString("Task", comment: "")
        case "question": key = NSLocalizedString("Question", comment: "")
        case "todoread", "todo-read": key = NSLocalizedString("Todo Read", comment: "")
        case "todowrite", "todo-write": key = NSLocalizedString("Todo Write", comment: "")
        case "memory-read": key = NSLocalizedString("Memory Read", comment: "")
        case "memory-search": key = NSLocalizedString("Memory Search", comment: "")
        case "memory-write": key = NSLocalizedString("Memory Write", comment: "")
        case "memory-delete": key = NSLocalizedString("Memory Delete", comment: "")
        case "skill": key = NSLocalizedString("Skill", comment: "")
        default:
            if raw.contains("memory") && raw.contains("search") {
                key = NSLocalizedString("Memory Search", comment: "")
            } else if raw.contains("memory") && raw.contains("write") {
                key = NSLocalizedString("Memory Write", comment: "")
            } else if raw.contains("memory") && raw.contains("delete") {
                key = NSLocalizedString("Memory Delete", comment: "")
            } else if raw.contains("memory") && raw.contains("read") {
                key = NSLocalizedString("Memory Read", comment: "")
            } else if raw.contains("web") && raw.contains("search") {
                key = NSLocalizedString("Web Search", comment: "")
            } else if raw.contains("web") && (raw.contains("fetch") || raw.contains("read")) {
                key = NSLocalizedString("Web Fetch", comment: "")
            } else if raw.contains("todo") && raw.contains("write") {
                key = NSLocalizedString("Todo Write", comment: "")
            } else if raw.contains("todo") && raw.contains("read") {
                key = NSLocalizedString("Todo Read", comment: "")
            } else if raw == "tool" || raw.isEmpty {
                key = NSLocalizedString("Tool", comment: "")
            } else {
                let readable = raw.replacingOccurrences(of: "-", with: " ")
                return readable.prefix(1).uppercased() + readable.dropFirst()
            }
        }
        return NSLocalizedString(key, comment: "tool name")
    }
}

/// One source of truth for chat type scaling. The user setting drives prose,
/// metadata, code, and tool output instead of each view hard-coding a size.
enum ChatTypography {
    static let minFontSize = 13.0
    static let maxFontSize = 30.0
    static let sidebarSection: CGFloat = 12.5
    static let sidebarTitle: CGFloat = 15
    static let sidebarMeta: CGFloat = 12.5

    static func body(_ value: Double) -> CGFloat {
        CGFloat(min(max(value, minFontSize), maxFontSize))
    }

    static func meta(_ value: Double) -> CGFloat {
        max(12.5, body(value) - 2)
    }

    static func micro(_ value: Double) -> CGFloat {
        max(12, body(value) - 3)
    }

    static func code(_ value: Double) -> CGFloat {
        max(13, body(value) - 1)
    }

    static func heading(_ value: Double, level: Int) -> CGFloat {
        let bump: CGFloat = level <= 1 ? 5 : (level == 2 ? 3 : 1)
        return body(value) + bump
    }

    static func lineSpacing(_ value: Double) -> CGFloat {
        // 14pt × 0.34 + the system's ~1.2 leading lands near Codex's 21px
        // line box. 0.38 read as one notch looser than the reference.
        max(3, body(value) * 0.34)
    }

    /// Codex sets -0.15px on 14px prose. Applied to rendered text runs, not
    /// to layout containers.
    static let tracking: CGFloat = -0.15

    static func refinedDetail(_ value: Double) -> CGFloat {
        max(12.5, body(value) - 1)
    }
}
