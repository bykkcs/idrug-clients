import XCTest

final class ClientTests: XCTestCase {
    @MainActor func testTabs() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Добавить"].waitForExistence(timeout:15))
        app.tabBars.buttons["Настройки"].tap()
        XCTAssertTrue(app.textFields["IP DNS-сервера"].waitForExistence(timeout:5))
        app.tabBars.buttons["Поддержка"].tap()
        XCTAssertTrue(app.buttons["Отправить"].waitForExistence(timeout:5))
    }
}
