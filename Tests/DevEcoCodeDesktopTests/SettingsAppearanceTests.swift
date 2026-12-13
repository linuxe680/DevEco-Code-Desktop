import XCTest
@testable import DevEcoCodeDesktop

final class SettingsAppearanceTests: XCTestCase {
    private var savedAppIcon: String?

    override func setUp() {
        super.setUp()
        savedAppIcon = UserDefaults.standard.string(forKey: AppSettings.Keys.appIconStyle)
    }

    override func tearDown() {
        if let savedAppIcon {
            UserDefaults.standard.set(savedAppIcon, forKey: AppSettings.Keys.appIconStyle)
        } else {
            UserDefaults.standard.removeObject(forKey: AppSettings.Keys.appIconStyle)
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

    func testSettingsPaneRequestIsConsumedOnce() {
        let key = SettingsNavigation.requestedPaneKey
        let previous = UserDefaults.standard.string(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertNil(SettingsNavigation.consumeRequestedPane())

        SettingsNavigation.requestPane(.models)
        XCTAssertEqual(SettingsNavigation.consumeRequestedPane(), .models)
        XCTAssertNil(SettingsNavigation.consumeRequestedPane())
        XCTAssertNil(UserDefaults.standard.string(forKey: key))
    }
}
