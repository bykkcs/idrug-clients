import XCTest

final class ClientTests: XCTestCase {
    @MainActor func photo(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func goBack(_ app: XCUIApplication, from title: String, to previous: String) {
        let bar = app.navigationBars[title]
        guard bar.waitForExistence(timeout: 10) else {
            XCTFail("Не найдена панель «\(title)»")
            return
        }
        // The test launches in Russian (LTR). The system may name Back after the
        // previous page or give it a generic label. Never tap a trailing action.
        let bounds = bar.frame
        guard let back = bar.buttons.allElementsBoundByIndex.first(where: {
            $0.isHittable && $0.frame.midX < bounds.midX
        }) else {
            XCTFail("Недоступна кнопка возврата на экране «\(title)»")
            return
        }
        let center = CGPoint(x: back.frame.midX, y: back.frame.midY)
        XCTAssertTrue(bounds.contains(center))
        if app.frame.height > app.frame.width {
            XCTAssertLessThanOrEqual(center.x - bounds.minX, bounds.width / 6)
        }
        back.tap()
        XCTAssertTrue(app.navigationBars[previous].waitForExistence(timeout: 10))
    }

    @MainActor private func checkJournal(_ app: XCUIApplication, attachmentName: String, expectTimestamp: Bool = false) -> Bool {
        let bar = app.navigationBars["Журнал VPN"]
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        let refresh = bar.buttons["Обновить"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        XCTAssertTrue(refresh.isEnabled && refresh.isHittable)

        let elements = app.descendants(matching: .any)
        let sample = elements.matching(identifier: "memory.app").firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        XCTAssertFalse(sample.label.isEmpty)
        // A missing system measurement still has a visible row, without a timestamp.
        let timestamp = elements.matching(identifier: "memory.app.timestamp").firstMatch
        if expectTimestamp { XCTAssertTrue(timestamp.waitForExistence(timeout: 5)) }
        let hasReading = timestamp.exists
        if hasReading { XCTAssertFalse(timestamp.label.isEmpty) }
        let reading = XCTAttachment(string: [sample.label, sample.value as? String ?? ""].joined(separator: " "))
        reading.name = attachmentName
        reading.lifetime = .keepAlways
        add(reading)
        return hasReading
    }

    @MainActor private func checkRoutesBeforeImport(_ app: XCUIApplication) {
        let hadSelection = app.buttons["vpn.servers"].exists
        app.tabBars.buttons["Маршруты"].tap()
        defer { app.tabBars.buttons["VPN"].tap() }
        let elements = app.descendants(matching: .any)
        let dns = elements.matching(identifier: "routes.dns").firstMatch
        let hasDNS = dns.waitForExistence(timeout: 10)
        photo("RoutesBeforeImport")
        guard hasDNS else {
            XCTFail("Не найдена строка DNS на вкладке «Маршруты»")
            return
        }

        // При повторном запуске в хранилище может остаться импортированный профиль.
        let picker = elements.matching(identifier: "website.mode").firstMatch
        let editable = hadSelection && picker.exists
        let mode = editable ? picker : elements.matching(identifier: "website.managed").firstMatch
        guard mode.waitForExistence(timeout: 5) else {
            XCTFail("Не найдена строка режима сайтов")
            return
        }
        let row = mode.frame
        let next = dns.frame
        XCTAssertFalse(row.isEmpty || next.isEmpty)
        XCTAssertLessThan(row.minY, next.minY)
        let limit = 3 * max(44, next.height)
        XCTAssertLessThanOrEqual(row.height, limit)
        if !editable {
            // AX может вернуть только рамку текста. Начало пояснения учитывает и
            // пустое место в ячейке, но не зависит от числа строк в самом пояснении.
            let note = elements.matching(identifier: "website.managed.explanation").firstMatch
            guard note.waitForExistence(timeout: 5) else {
                XCTFail("Не найдено пояснение режима сайтов")
                return
            }
            let bottom = note.frame.minY
            XCTAssertGreaterThan(bottom, row.minY)
            XCTAssertLessThan(bottom, next.minY)
            XCTAssertLessThanOrEqual(bottom - row.minY, limit, "Под режимом сайтов слишком много пустого места")
        }
    }

    @MainActor func testTabs() {
        let app = XCUIApplication()
        let names = ["🇪🇺 🧠 Лучший для вас", "🇩🇪 Германия 🍏", "🇳🇱 Нидерланды", "🇫🇮 Финляндия"]
        let links = names.enumerated().map { index, name in
            "vless://11111111-1111-4111-8111-111111111111@test\(index).example.org:443?security=tls&type=xhttp&path=%2F#"
                + name.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!
        }
        app.launchEnvironment["IOS_IMPORT_FIXTURE"] = links.joined(separator: "\n")
        app.launchArguments += ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU", "-globalSites", "NO"]
        app.launch()
        let notice = app.buttons["privacy.continue"]
        if notice.waitForExistence(timeout: 3) { notice.tap() }

        let add = app.buttons["import.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 20))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: add)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        XCTAssertFalse(app.buttons["tab.support"].exists)
        XCTAssertFalse(app.tabBars.buttons["Настройки"].exists)
        XCTAssertTrue(app.navigationBars.buttons["import.add"].exists)
        photo("Empty")

        checkRoutesBeforeImport(app)
        XCTAssertTrue(add.waitForExistence(timeout: 10))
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
        let elements = app.descendants(matching: .any)
        let state = elements.matching(identifier: "vpn.state").firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        // Inspect the action exposed to VoiceOver without starting or stopping a tunnel.
        let power = app.buttons["vpn.power"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        XCTAssertTrue(power.isEnabled && power.isHittable)
        XCTAssertFalse(power.label.isEmpty)
        let announcedState = power.value as? String ?? ""
        XCTAssertFalse(announcedState.isEmpty)
        XCTAssertTrue(state.label.contains(announcedState))
        if announcedState == "Статус VPN недоступен" {
            XCTAssertEqual(power.label, "Проверить VPN")
        }
        if app.frame.height > app.frame.width {
            XCTAssertGreaterThanOrEqual(power.frame.width, 88)
            XCTAssertEqual(power.frame.midX, app.frame.midX, accuracy: 3)
        }
        XCTAssertEqual(app.searchFields.count, 0)
        photo("Connection")
        XCTAssertTrue(servers.label.contains("🧠"))
        servers.tap()
        let server = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "VLESS")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Выбрано"].exists)
        XCTAssertFalse(app.segmentedControls.buttons["Все"].exists)
        XCTAssertFalse(app.segmentedControls.buttons["Smart"].exists)
        let smart = elements.matching(identifier: "locations.section.Smart").firstMatch
        let vless = elements.matching(identifier: "locations.section.VLESS").firstMatch
        XCTAssertTrue(smart.waitForExistence(timeout: 5))
        XCTAssertTrue(vless.waitForExistence(timeout: 5))
        XCTAssertLessThan(smart.frame.minY, vless.frame.minY)
        let menu = app.buttons["locations.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        XCTAssertEqual(app.searchFields.count, 0)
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
        app.buttons["Правила доменов"].tap()
        XCTAssertTrue(app.navigationBars["Правила доменов"].waitForExistence(timeout: 10))
        photo("DomainRules")
        goBack(app, from: "Правила доменов", to: "Маршруты")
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
        let hadReading = checkJournal(app, attachmentName: "App memory after fixture import and tab navigation")
        photo("Diagnostics")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        _ = checkJournal(app, attachmentName: "App memory after foreground activation", expectTimestamp: hadReading)
        photo("DiagnosticsAfterActivation")
        goBack(app, from: "Журнал VPN", to: "Настройки")
        XCTAssertTrue(about.waitForExistence(timeout: 10))
        if !about.isHittable { app.swipeUp() }
        about.tap()
        XCTAssertTrue(app.staticTexts["AmneziaWG"].waitForExistence(timeout: 12))
        goBack(app, from: "О приложении", to: "Настройки")
        goBack(app, from: "Настройки", to: "Профиль")
        let support = app.buttons["tab.support"]
        XCTAssertTrue(support.waitForExistence(timeout: 10))
        if !support.isHittable { app.swipeUp() }
        support.tap()
        XCTAssertTrue(app.navigationBars["Поддержка"].waitForExistence(timeout: 12))
        let field = elements.matching(identifier: "support.message").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(field.isEnabled && field.isHittable)
        XCTAssertEqual(field.label, "Сообщение")
        field.tap()
        // The draft stays local. Never tap Send or type a return key.
        field.typeText("12345")
        XCTAssertTrue((field.value as? String)?.contains("12345") == true)
    }
}
