import XCTest

final class ClientTests: XCTestCase {
    @MainActor func photo(_ name: String) {
        let attachment = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    @MainActor func testTabs() {
        let app = XCUIApplication()
        let names = ["🇩🇪 Германия 🍏","🇳🇱 Нидерланды","🇵🇱 Польша","🇫🇮 Финляндия"]
        let links = names.enumerated().map { index, name in
            "vless://11111111-1111-4111-8111-111111111111@test\(index).example.org:443?security=tls&type=xhttp&path=%2F#" + name.addingPercentEncoding(withAllowedCharacters:.urlFragmentAllowed)!
        }
        app.launchEnvironment["IOS_IMPORT_FIXTURE"] = links.joined(separator:"\n")
        app.launch()
        let add = app.buttons["import.add"]
        XCTAssertTrue(add.waitForExistence(timeout:20))
        photo("Empty")
        add.tap()
        let submit = app.buttons["import.submit"]
        XCTAssertTrue(submit.waitForExistence(timeout:20))
        photo("Import")
        submit.tap()
        XCTAssertTrue(app.staticTexts["VLESS"].waitForExistence(timeout:10))
        photo("Locations")
        app.swipeUp()
        photo("Scrolled")
        app.buttons["tab.apps"].tap()
        XCTAssertTrue(app.buttons["traffic"].waitForExistence(timeout:12))
        photo("Apps")
        app.buttons["traffic"].tap()
        XCTAssertTrue(app.textFields["IP DNS-сервера"].waitForExistence(timeout:12))
        photo("Rules")
        app.buttons["tab.account"].tap()
        XCTAssertTrue(app.buttons["Войти через Google"].waitForExistence(timeout:12))
        photo("Account")
        app.buttons["tab.settings"].tap()
        XCTAssertTrue(app.staticTexts["AmneziaWG"].waitForExistence(timeout:12))
        photo("Settings")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["tab.support"].tap()
        XCTAssertTrue(app.buttons["Отправить"].waitForExistence(timeout:12))
    }
}
