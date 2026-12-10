import XCTest

/// End-to-end checks for the desktop-site flow: the page must be laid out at the configured
/// CSS width but fitted to the screen on first load, stay fitted after rotation, support pinch
/// zoom, and switch back to the mobile layout when desktop mode is turned off.
final class DesktopModeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
    }

    func testDesktopPageFitsRotatesAndZooms() {
        app.launchArguments = [
            "-CFOpenDesktopPage",
            "-CFDesktopSite",
            "-CFDesktopWidth", "1920"
        ]
        app.launch()

        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.waitForExistence(timeout: 30))

        let desktopMeta = webView.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "width=1920")
        ).firstMatch
        XCTAssertTrue(
            desktopMeta.waitForExistence(timeout: 20),
            "page did not report the desktop viewport meta"
        )
        attach("desktop-portrait-fit-1920")

        // Landscape: the same CSS width must be re-fitted to the wider visible width.
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        XCTAssertTrue(webView.exists)
        let landscapeMeta = webView.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "width=1920")
        ).firstMatch
        XCTAssertTrue(
            landscapeMeta.waitForExistence(timeout: 10),
            "desktop layout was lost after rotation"
        )
        attach("desktop-landscape-fit-1920")

        // Pinch in landscape, where the login card occupies the visible area.
        webView.pinch(withScale: 3.0, velocity: 3.0)
        sleep(2)
        attach("desktop-landscape-pinched")

        // Rotating back after a pinch must re-fit the full desktop layout again.
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        let refitMeta = webView.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "width=1920")
        ).firstMatch
        XCTAssertTrue(
            refitMeta.waitForExistence(timeout: 10),
            "desktop layout was lost after rotating out of a zoomed page"
        )
        attach("desktop-portrait-refit-after-pinch")

        // The chrome must remain usable after the zoom gesture.
        let more = app.buttons["更多操作"]
        XCTAssertTrue(more.waitForExistence(timeout: 10), "chrome lost after pinch zoom")
    }

    func testDesktopModeTogglesFromMenuAndRestoresMobileLayout() {
        app.launchArguments = [
            "-CFOpenDesktopPage",
            "-CFMobileSite",
            "-CFDesktopWidth", "1920"
        ]
        app.launch()

        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.waitForExistence(timeout: 30))

        let mobileMeta = webView.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "width=device-width")
        ).firstMatch
        XCTAssertTrue(
            mobileMeta.waitForExistence(timeout: 20),
            "mobile mode should keep width=device-width"
        )
        attach("mobile-portrait")

        openMoreMenu()
        let toggle = desktopToggle
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "更多菜单应提供桌面版网站开关")
        toggle.tap()
        dismissMoreMenuIfNeeded()
        attach("desktop-after-menu-toggle")

        let desktopMeta = webView.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "width=1920")
        ).firstMatch
        XCTAssertTrue(
            desktopMeta.waitForExistence(timeout: 20),
            "menu toggle did not apply the desktop viewport"
        )
        attach("desktop-portrait-fit-after-toggle")

        openMoreMenu()
        let toggleAgain = desktopToggle
        XCTAssertTrue(toggleAgain.waitForExistence(timeout: 5))
        attach("before-toggle-off")
        toggleAgain.tap()
        dismissMoreMenuIfNeeded()
        sleep(3)
        attach("after-toggle-off-tap")

        let mobileAgain = webView.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "width=device-width")
        ).firstMatch
        XCTAssertTrue(
            mobileAgain.waitForExistence(timeout: 20),
            "turning desktop mode off must restore the mobile layout"
        )
        attach("mobile-after-toggle-off")
    }

    func testDesktopSettingsExposeCSSWidthAndAutoFit() {
        app.launchArguments = [
            "-CFOpenSettings",
            "-CFDesktopSite",
            "-CFDesktopWidth", "1920"
        ]
        app.launch()

        let cssWidth = app.staticTexts["CSS 布局宽度"]
        for _ in 0..<8 where !cssWidth.exists {
            app.swipeUp()
        }
        XCTAssertTrue(cssWidth.exists, "设置页应明确标注 CSS 布局宽度")
        let autoFit = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "自动适配")
        ).firstMatch
        XCTAssertTrue(autoFit.exists, "设置页应说明宽度会自动适配屏幕")
        XCTAssertTrue(app.staticTexts["1920 CSS px"].exists)
        attach("settings-css-layout-width")
    }

    // MARK: - Helpers

    private var desktopToggle: XCUIElement {
        let button = app.buttons["桌面版网站"].firstMatch
        if button.exists { return button }
        return app.switches["桌面版网站"].firstMatch
    }

    private func openMoreMenu() {
        // A menu Toggle can keep the menu open after changing its value. Do not
        // tap the More button again while the menu is already present.
        if desktopToggle.exists { return }
        let more = app.buttons["更多操作"]
        XCTAssertTrue(more.waitForExistence(timeout: 10), "更多按钮不存在")
        sleep(1)
        more.tap()
        // The SwiftUI menu animates in; tapping its last row too early is unreliable.
        sleep(1)
    }

    private func dismissMoreMenuIfNeeded() {
        guard desktopToggle.exists else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.4)).tap()
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: desktopToggle
        )
        _ = XCTWaiter.wait(for: [dismissed], timeout: 5)
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
