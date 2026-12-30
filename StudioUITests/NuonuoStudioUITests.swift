import XCTest

final class NuonuoStudioUITests: XCTestCase {
    func testNativeStudioTabsAndThemeSelection() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["糯糯鍵盤"].firstMatch.waitForExistence(timeout: 25))
        capture("01-home")
        let tabs = app.tabBars
        tabs.buttons["主題"].tap()
        XCTAssertTrue(app.staticTexts["主題圖鑑"].waitForExistence(timeout: 15))
        capture("02-gallery")
        app.buttons["日常配色"].tap()
        let mist = app.buttons["霧紫銀月"].firstMatch
        if !mist.isHittable { app.swipeUp() }
        XCTAssertTrue(mist.waitForExistence(timeout: 10))
        mist.tap()
        capture("03-theme-selected")
        tabs.buttons["按鍵"].tap()
        XCTAssertTrue(app.staticTexts["按鍵設計"].waitForExistence(timeout: 15))
        capture("04-keys")
        tabs.buttons["字體"].tap()
        XCTAssertTrue(app.staticTexts["字體收藏"].waitForExistence(timeout: 15))
        capture("05-fonts")
        tabs.buttons["聲音"].tap()
        XCTAssertTrue(app.staticTexts["按鍵聲音"].firstMatch.waitForExistence(timeout: 15))
        capture("06-sounds")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
