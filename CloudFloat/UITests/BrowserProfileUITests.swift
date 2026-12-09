import XCTest

/// End-to-end account management checks. Each test starts from a clean profile store via the
/// Debug-only `-CFResetProfiles` launch argument.
final class BrowserProfileUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
    }

    override func tearDown() {
        // Leave subsequent UI tests on a clean default profile instead of whichever account
        // the profile test happened to select.
        app?.terminate()
        let cleanup = XCUIApplication()
        cleanup.launchArguments = ["-CFResetProfiles"]
        cleanup.launch()
        cleanup.terminate()
        super.tearDown()
    }

    private func launchClean(extra: [String] = []) {
        app.launchArguments = ["-CFResetProfiles", "-CFUnlockProfiles"] + extra
        app.launch()
    }

    private func openPicker() {
        let button = app.buttons["home-profile-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        button.tap()
        XCTAssertTrue(app.navigationBars["浏览器账户"].waitForExistence(timeout: 10))
    }

    private func assertActiveProfileNamed(_ name: String) {
        let button = app.buttons["home-profile-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        let matches = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", name),
            object: button
        )
        XCTAssertEqual(XCTWaiter().wait(for: [matches], timeout: 10), .completed)
    }

    private func createProfile(name: String, icon: String? = nil) {
        let add = app.buttons["profile-add-button"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()

        let field = app.textFields["profile-name-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(name)
        if let icon {
            app.buttons["profile-icon-\(icon)"].tap()
        }
        app.buttons["profile-save-button"].tap()
        XCTAssertTrue(
            app.buttons["profile-row-\(name)"].waitForExistence(timeout: 15),
            "new profile row should appear"
        )
    }

    func testCreateSwitchAndRenameProfile() {
        launchClean()
        openPicker()
        createProfile(name: "ProfileA", icon: "gamecontroller")

        // Creation switches to the new profile automatically.
        app.buttons["profile-row-ProfileA"].tap()
        assertActiveProfileNamed("ProfileA")

        openPicker()
        XCTAssertTrue(app.buttons["profile-row-默认"].waitForExistence(timeout: 10))

        app.buttons["管理账户 ProfileA"].tap()
        let edit = app.buttons["编辑名称与图标"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()

        let field = app.textFields["profile-name-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 24))
        field.typeText("Work")
        app.buttons["profile-icon-briefcase"].tap()
        app.buttons["profile-save-button"].tap()

        XCTAssertTrue(app.buttons["profile-row-Work"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["profile-row-ProfileA"].exists)

        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "browser-profiles-picker"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testDeleteProfileRequiresConfirmationAndRemovesIt() {
        launchClean()
        openPicker()
        createProfile(name: "DeleteMe")

        app.buttons["管理账户 DeleteMe"].tap()
        let deleteMenu = app.buttons["删除账户…"]
        XCTAssertTrue(deleteMenu.waitForExistence(timeout: 5))
        deleteMenu.tap()

        XCTAssertTrue(
            app.staticTexts["删除账户「DeleteMe」？"].waitForExistence(timeout: 5)
        )
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "无法恢复")
            ).firstMatch.exists
        )
        app.buttons["删除账户"].tap()

        let row = app.buttons["profile-row-DeleteMe"]
        let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: row
        )
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 15), .completed)
        XCTAssertTrue(app.buttons["profile-row-默认"].exists)
    }

    func testDeleteFailureKeepsProfileAndShowsError() {
        launchClean(extra: ["-CFSimulateProfileRemovalFailure"])
        openPicker()
        createProfile(name: "FailMe")

        app.buttons["管理账户 FailMe"].tap()
        app.buttons["删除账户…"].tap()
        XCTAssertTrue(
            app.staticTexts["删除账户「FailMe」？"].waitForExistence(timeout: 5)
        )
        app.buttons["删除账户"].tap()

        XCTAssertTrue(app.alerts["无法删除账户"].waitForExistence(timeout: 15))
        XCTAssertTrue(
            app.alerts["无法删除账户"].staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "模拟的网站数据删除失败")
            ).firstMatch.exists
        )
        app.alerts["无法删除账户"].buttons["知道了"].tap()

        XCTAssertTrue(app.buttons["profile-row-FailMe"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["profile-row-默认"].exists)
    }

    func testProfileSelectionSurvivesRelaunch() {
        launchClean()
        openPicker()
        createProfile(name: "PersistedA")
        app.buttons["profile-row-PersistedA"].tap()
        assertActiveProfileNamed("PersistedA")

        app.terminate()
        app.launchArguments = ["-CFUnlockProfiles"]
        app.launch()

        assertActiveProfileNamed("PersistedA")
        openPicker()
        XCTAssertTrue(app.buttons["profile-row-PersistedA"].waitForExistence(timeout: 10))
    }

    func testLockedStateShowsUnlockPaywall() {
        app.launchArguments = ["-CFResetProfiles"]
        app.launch()
        openPicker()

        XCTAssertTrue(
            app.staticTexts["profile-unlock-title"].waitForExistence(timeout: 10)
        )
        XCTAssertFalse(app.buttons["profile-add-button"].exists)
        XCTAssertTrue(app.buttons["profile-unlock-buy-button"].exists)
        XCTAssertTrue(app.buttons["profile-unlock-restore-button"].exists)

        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "profile-unlock-paywall"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testAccountEntryIsAvailableFromBrowserMoreMenu() {
        launchClean(extra: ["-CFOpenBrowser"])

        let more = app.buttons["更多操作"]
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        more.tap()

        let account = app.buttons["浏览器账户"]
        XCTAssertTrue(account.waitForExistence(timeout: 10))
        account.tap()
        XCTAssertTrue(app.navigationBars["浏览器账户"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["profile-add-button"].waitForExistence(timeout: 10))
    }
}
