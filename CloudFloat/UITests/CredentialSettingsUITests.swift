import XCTest

/// Verifies the optional "记住密码" setting is discoverable and the saved-credential list is
/// reachable and shows an empty state. Save/fill logic itself is covered by the integration
/// tests with a native prompt recorder.
final class CredentialSettingsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
    }

    func testRememberPasswordSettingsAndSavedList() {
        app.launchArguments = ["-CFOpenSettings"]
        app.launch()

        let toggle = app.switches["记住密码"]
        for _ in 0..<8 where !toggle.exists {
            app.swipeUp()
        }
        XCTAssertTrue(toggle.exists, "设置页应提供“记住密码”开关")
        XCTAssertTrue(
            toggle.value as? String == "0",
            "记住密码必须默认关闭"
        )

        let settingsShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        settingsShot.name = "settings-remember-password-toggle"
        settingsShot.lifetime = .keepAlways
        add(settingsShot)

        let savedLink = app.staticTexts["已保存的密码"]
        XCTAssertTrue(savedLink.exists, "设置页应提供已保存密码入口")
        savedLink.tap()

        let emptyState = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "暂无已保存的密码")
        ).firstMatch
        XCTAssertTrue(
            emptyState.waitForExistence(timeout: 10) ||
            app.navigationBars["已保存的密码"].exists,
            "应进入已保存的密码页面"
        )

        let listShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        listShot.name = "saved-passwords-empty"
        listShot.lifetime = .keepAlways
        add(listShot)
    }
}
