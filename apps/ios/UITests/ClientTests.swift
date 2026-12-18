import XCTest

final class ClientTests: XCTestCase {
    @MainActor func photo(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testTabs() {
        let app = XCUIApplication()
        let names = ["🇪🇺 🧠 Лучший для вас", "🇩🇪 Германия 🍏", "🇳🇱 Нидерланды", "🇫🇮 Финляндия"]
        let links = names.enumerated().map { index, name in
            "vless://11111111-1111-4111-8111-111111111111@test\(index).example.org:443?security=tls&type=xhttp&path=%2F#"
                + name.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!
        }
        app.launchEnvironment["IOS_IMPORT_FIXTURE"] = links.joined(separator: "\n")
        app.launchArguments += ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()

        let add = app.buttons["import.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 20))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: add)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        XCTAssertFalse(app.buttons["tab.support"].exists)
        XCTAssertFalse(app.tabBars.buttons["Настройки"].exists)
        XCTAssertTrue(app.navigationBars.buttons["import.add"].exists)
        photo("Empty")

        add.tap()
        let paste = app.buttons["import.clipboard"]
        XCTAssertTrue(paste.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["import.qr"].exists)
        XCTAssertTrue(app.buttons["import.file"].exists)
        XCTAssertFalse(app.textViews["subscription.input"].exists)
        photo("ImportMenu")
        paste.tap()

        let servers = app.buttons["vpn.servers"]
        XCTAssertTrue(servers.waitForExistence(timeout: 15))
        let power = app.buttons["vpn.power"]
        XCTAssertTrue(power.exists)
        if app.frame.height > app.frame.width {
            XCTAssertGreaterThanOrEqual(power.frame.width, 88)
            XCTAssertEqual(power.frame.midX, app.frame.midX, accuracy: 3)
        }
        photo("Connection")
        XCTAssertTrue(servers.label.contains("🧠"))
        servers.tap()
        let server = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "VLESS")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Выбрано"].exists)
        XCTAssertFalse(app.segmentedControls.buttons["Все"].exists)
        XCTAssertFalse(app.segmentedControls.buttons["Smart"].exists)
        let elements = app.descendants(matching: .any)
        let smart = elements.matching(identifier: "locations.section.Smart").firstMatch
        let vless = elements.matching(identifier: "locations.section.VLESS").firstMatch
        XCTAssertTrue(smart.waitForExistence(timeout: 5))
        XCTAssertTrue(vless.waitForExistence(timeout: 5))
        XCTAssertLessThan(smart.frame.minY, vless.frame.minY)
        let menu = app.buttons["locations.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        photo("Locations")
        menu.tap()
        let list = app.buttons["Список"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        list.tap()
        XCTAssertTrue(smart.waitForExistence(timeout: 5))
        XCTAssertTrue(vless.waitForExistence(timeout: 5))
        XCTAssertLessThan(smart.frame.minY, vless.frame.minY)
        photo("List")
        menu.tap()
        app.buttons["Сетка"].tap()

        app.swipeUp()
        photo("Scrolled")

        app.swipeDown()
        app.tabBars.buttons["Маршруты"].tap()
        XCTAssertTrue(app.navigationBars["Маршруты"].waitForExistence(timeout: 10))
        XCTAssertFalse(add.exists)
        XCTAssertFalse(app.buttons["tab.support"].exists)
        photo("Routes")
        app.tabBars.buttons["Профиль"].tap()
        XCTAssertTrue(app.buttons["Войти через Google"].waitForExistence(timeout: 12))
        photo("Account")

        XCTAssertFalse(add.exists)
        XCTAssertTrue(app.navigationBars.buttons["tab.support"].exists)
        app.navigationBars.buttons["profile.settings"].tap()
        XCTAssertTrue(app.navigationBars["Настройки"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.switches["Локации сеткой"].exists)
        let about = app.buttons["settings.about"]
        if !about.isHittable { app.swipeUp() }
        XCTAssertTrue(about.waitForExistence(timeout: 12))
        photo("Settings")
        app.buttons["settings.diagnostics"].tap()
        let sample = app.staticTexts["memory.app"]
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        let reading = XCTAttachment(string: sample.label)
        reading.name = "App memory after fixture import and tab navigation"
        reading.lifetime = .keepAlways
        self.add(reading)
        photo("Diagnostics")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(about.waitForExistence(timeout: 10))
        if !about.isHittable { app.swipeUp() }
        about.tap()
        XCTAssertTrue(app.staticTexts["AmneziaWG"].waitForExistence(timeout: 12))
        app.navigationBars.buttons.firstMatch.tap()

        XCTAssertTrue(app.navigationBars["Настройки"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        let support = app.buttons["tab.support"]
        XCTAssertTrue(support.waitForExistence(timeout: 10))
        if !support.isHittable { app.swipeUp() }
        support.tap()
        XCTAssertTrue(app.navigationBars["Поддержка"].waitForExistence(timeout: 12))
    }
}
