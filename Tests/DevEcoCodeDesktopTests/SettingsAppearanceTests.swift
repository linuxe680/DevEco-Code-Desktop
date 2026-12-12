import XCTest
@testable import DevEcoCodeDesktop

final class SettingsAppearanceTests: XCTestCase {
    private var savedAppIcon: String?
    private var savedMenuBarIcon: String?

    override func setUp() {
        super.setUp()
        savedAppIcon = UserDefaults.standard.string(forKey: AppSettings.Keys.appIconStyle)
        savedMenuBarIcon = UserDefaults.standard.string(forKey: AppSettings.Keys.menuBarIconStyle)
    }

    override func tearDown() {
        if let savedAppIcon {
            UserDefaults.standard.set(savedAppIcon, forKey: AppSettings.Keys.appIconStyle)
        } else {
            UserDefaults.standard.removeObject(forKey: AppSettings.Keys.appIconStyle)
        }
        if let savedMenuBarIcon {
            UserDefaults.standard.set(savedMenuBarIcon, forKey: AppSettings.Keys.menuBarIconStyle)
        } else {
            UserDefaults.standard.removeObject(forKey: AppSettings.Keys.menuBarIconStyle)
        }
        super.tearDown()
    }

    func testAppIconStyleRoundTripsWithDistinctResources() {
        for style in AppIconStyle.allCases {
            AppSettings.appIconStyle = style
            XCTAssertEqual(AppSettings.appIconStyle, style)
            XCTAssertFalse(style.resourceName.isEmpty)
        }
        XCTAssertEqual(
            Set(AppIconStyle.allCases.map(\.resourceName)).count,
            AppIconStyle.allCases.count,
            "each selectable app icon must use a distinct resource"
        )
    }

    func testMenuBarIconDefaultsToAppIconAndCodeFallbackIsTemplate() {
        XCTAssertEqual(MenuBarIconStyle.allCases.count, 2)
        XCTAssertEqual(MenuBarIconStyle.allCases.first, .appIcon)
        for style in MenuBarIconStyle.allCases {
            AppSettings.menuBarIconStyle = style
            XCTAssertEqual(AppSettings.menuBarIconStyle, style)
            if style == .code {
                let image = style.image
                XCTAssertNotNil(image, "\(style.id) must resolve an icon")
                XCTAssertEqual(image?.isTemplate, true)
            }
        }
        XCTAssertEqual(
            Set(MenuBarIconStyle.allCases.map(\.id)).count,
            MenuBarIconStyle.allCases.count
        )
    }

    func testAlternateIconResourcesAreBundled() {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for style in AppIconStyle.allCases {
            let icon = repoRoot
                .appendingPathComponent("Resources")
                .appendingPathComponent("\(style.resourceName).icns")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: icon.path),
                "missing bundled icon \(icon.lastPathComponent)"
            )
        }
        for name in ["MenuBarIcon.png", "MenuBarIcon@2x.png"] {
            let icon = repoRoot.appendingPathComponent("Resources").appendingPathComponent(name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: icon.path),
                "missing menu bar icon \(icon.lastPathComponent)"
            )
        }
    }
}
