import XCTest

final class ClientTests: XCTestCase {
    #if DEBUG && targetEnvironment(simulator)
    @MainActor func testRussianGridAccessibilityAndMenuIsolation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["IOS_GRID_LAYOUT_FIXTURE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
        let tiles = app.buttons.matching(identifier: "locations.tile")
        let menus = app.buttons.matching(identifier: "locations.tile.menu")
        let first = tiles.element(boundBy: 0)
        let second = tiles.element(boundBy: 1)
        let menu = menus.element(boundBy: 1)
        guard second.waitForExistence(timeout: 10), menu.waitForExistence(timeout: 5) else {
            XCTFail("Не найдена вторая плитка или её меню")
            return
        }
        checkTileLayout(app)
        XCTAssertTrue(first.isSelected)
        XCTAssertFalse(second.isSelected)
        XCTAssertTrue(menu.label.contains("Москва"))
        XCTAssertEqual(menu.frame.maxY, second.frame.minY, accuracy: 2)
        XCTAssertEqual(menu.frame.width, second.frame.width, accuracy: 2)
        for control in menus.allElementsBoundByIndex {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            for tile in tiles.allElementsBoundByIndex {
                XCTAssertFalse(control.frame.intersects(tile.frame))
            }
        }
        photo("RussianGrid")
        if #available(iOS 17, *) {
            try app.performAccessibilityAudit(for: [
                .hitRegion, .contrast, .sufficientElementDescription, .dynamicType, .textClipped
            ])
        }
        menu.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.12)).tap()
        XCTAssertTrue(app.buttons["Проверить задержку"].waitForExistence(timeout: 5))
        // Dismiss by tapping outside the menu, without selecting a command.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.9)).tap()
        XCTAssertTrue(first.isSelected)
        XCTAssertFalse(second.isSelected)
        // Previously the lower trailing corner below the menu had no action.
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.75)).tap()
        XCTAssertTrue(second.isSelected)
        XCTAssertFalse(first.isSelected)
        app.buttons["fixture.type"].tap()
        let rows = app.buttons.matching(identifier: "locations.row")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(rows.element(boundBy: 1).isSelected)
        XCTAssertFalse(menus.firstMatch.exists)
        photo("RussianGridLargeText")
        if #available(iOS 17, *) {
            try app.performAccessibilityAudit(for: [.textClipped, .hitRegion])
        }
    }

    @MainActor func testLongLocationNamesKeepDistinctLabelsAndEqualTiles() {
        let app = XCUIApplication()
        app.launchEnvironment["IOS_GRID_LAYOUT_FIXTURE"] = "1"
        app.launchEnvironment["IOS_GRID_LONG_NAMES"] = "1"
        app.launchArguments += ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
        checkTileLayout(app)
        let tiles = app.buttons.matching(identifier: "locations.tile")
        let menus = app.buttons.matching(identifier: "locations.tile.menu")
        for (index, suffix) in ["Южный маршрут", "Северный маршрут"].enumerated() {
            let tile = tiles.element(boundBy: index)
            let menu = menus.element(boundBy: index)
            guard tile.waitForExistence(timeout: 5), menu.exists else {
                XCTFail("Не найдена локация с длинным именем")
                return
            }
            XCTAssertTrue(tile.label.contains(suffix))
            XCTAssertTrue(menu.label.contains(suffix))
            XCTAssertEqual(menu.frame.maxY, tile.frame.minY, accuracy: 2)
            XCTAssertEqual(menu.frame.width, tile.frame.width, accuracy: 2)
        }
        photo("RussianGridLongNames")
    }

    @MainActor func testSessionAndProfileRowLayout() throws {
        let app = XCUIApplication()
        app.launchEnvironment["IOS_ROW_LAYOUT_FIXTURE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let elements = app.descendants(matching: .any)
        let metrics = ["vpn.elapsed", "vpn.sent", "vpn.received"].map {
            elements.matching(identifier: $0).firstMatch
        }
        let rows = ["profile.devices", "profile.linked.Telegram", "profile.linked.Google"].map {
            elements.matching(identifier: $0).firstMatch
        }
        for item in metrics + rows {
            XCTAssertTrue(item.waitForExistence(timeout: 10))
            XCTAssertTrue(item.isHittable)
        }
        XCTAssertFalse((metrics[0].value as? String ?? "").isEmpty)
        XCTAssertTrue(metrics[1].label.contains("4.0 KB"))
        XCTAssertTrue(metrics[2].label.contains("10.0 MB"))
        for metric in metrics {
            XCTAssertGreaterThan(metric.frame.width, 48)
            XCTAssertLessThan(metric.frame.height, 80)
            XCTAssertEqual(metric.frame.midY, metrics[0].frame.midY, accuracy: 3)
        }
        for (index, row) in rows.enumerated() {
            let spoken = row.label + " " + (row.value as? String ?? "")
            XCTAssertTrue(spoken.contains(["My devices", "Telegram", "Google"][index]))
            XCTAssertTrue(spoken.contains(index == 0 ? "4 of 5" : "Linked"))
            XCTAssertLessThan(row.frame.height, 88, "Название не должно разбираться по одной букве на строку")
        }
        photo("SessionAndProfileRows")
        app.buttons["fixture.time"].tap()
        XCTAssertEqual(metrics[0].value as? String, "—")
        XCTAssertTrue(metrics[1].label.contains("4.0 KB"))
        XCTAssertTrue(metrics[2].label.contains("10.0 MB"))
        photo("TrafficWithoutStartTime")
        app.buttons["fixture.time"].tap()
        XCTAssertNotEqual(metrics[0].value as? String, "—")
        if #available(iOS 17, *) {
            try app.performAccessibilityAudit(for: [.textClipped])
        }
        app.buttons["fixture.type"].tap()
        for (first, next) in zip(metrics, metrics.dropFirst()) {
            XCTAssertLessThanOrEqual(first.frame.maxY, next.frame.minY)
        }
        photo("SessionAndProfileRowsLargeType")
        if #available(iOS 17, *) {
            try app.performAccessibilityAudit(for: [.textClipped])
        }
    }
    #endif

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
            // The native button can include the previous page's localized title.
            XCTAssertLessThanOrEqual(back.frame.minX - bounds.minX, 44)
        }
        back.tap()
        XCTAssertTrue(app.navigationBars[previous].waitForExistence(timeout: 10))
    }

    @MainActor private func checkJournal(_ app: XCUIApplication, attachmentName: String, expectTimestamp: Bool = false) -> Bool {
        let bar = app.navigationBars["Журнал VPN"]
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        let export = app.buttons["journal.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        XCTAssertTrue(export.isEnabled && export.isHittable)
        XCTAssertTrue(app.buttons["journal.clear"].exists)
        XCTAssertFalse(bar.buttons["Обновить"].exists)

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

    @MainActor func testInvalidDNSDraftDoesNotReplaceSavedAddress() {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
        let tab = app.tabBars.buttons["Маршруты"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20))
        tab.tap()
        let row = app.descendants(matching: .any).matching(identifier: "routes.dns").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "routes.dns.application")
            .firstMatch.waitForExistence(timeout: 5))
        row.tap()
        let field = app.textFields["routes.dns.custom"]
        guard field.waitForExistence(timeout: 10), let initial = field.value as? String else {
            XCTFail("Не найден текущий DNS-сервер")
            return
        }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "routes.dns.explanation")
            .firstMatch.waitForExistence(timeout: 5))
        for name in ["AdGuard DNS", "Яндекс DNS"] {
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.exists)
        }
        for name in ["Cloudflare", "Google"] {
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.exists)
        }
        field.tap()
        // Two separate edits. With the default address the first is still
        // valid and must not become the persisted DNS when the second fails.
        field.typeText("9")
        field.typeText("!")
        XCTAssertTrue((field.value as? String)?.contains("!") == true)
        goBack(app, from: "DNS-сервер", to: "Маршруты")
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue((field.value as? String) == initial)
    }

    @MainActor private func checkRejectedDomainDraft(_ app: XCUIApplication) {
        let textMode = app.segmentedControls.buttons["Текст"]
        XCTAssertTrue(textMode.waitForExistence(timeout: 5))
        textMode.tap()
        let field = app.textViews["routes.domains.direct"]
        let proxy = app.textViews["routes.domains.proxy"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(proxy.waitForExistence(timeout: 5))
        let directBefore = field.value as? String ?? ""
        let proxyBefore = proxy.value as? String ?? ""
        proxy.tap()
        proxy.typeText("\nexample.org\n")
        let pendingProxy = proxy.value as? String ?? ""
        XCTAssertNotEqual(proxyBefore, pendingProxy)
        if !field.isHittable { app.swipeDown() }
        field.tap()
        field.typeText("!")
        let pendingDirect = field.value as? String ?? ""
        XCTAssertTrue(pendingDirect.contains("!"))
        let warning = app.descendants(matching: .any).matching(identifier: "routes.domains.invalid").firstMatch
        if !warning.waitForExistence(timeout: 1) { app.swipeUp() }
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        goBack(app, from: "Правила доменов", to: "Маршруты")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "routes.domains.rejected")
            .firstMatch.waitForExistence(timeout: 5))
        app.buttons["Правила доменов"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, pendingDirect)
        XCTAssertEqual(proxy.value as? String, pendingProxy)
        let cancel = app.buttons["routes.domains.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertEqual(field.value as? String ?? "", directBefore)
        XCTAssertEqual(proxy.value as? String ?? "", proxyBefore)
    }

    @MainActor private func checkTileLayout(_ app: XCUIApplication) {
        let tiles = app.buttons.matching(identifier: "locations.tile")
        guard tiles.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("Не найдены плитки локаций")
            return
        }
        let visible = tiles.allElementsBoundByIndex.filter { $0.isHittable }.map { $0.frame }
        guard let reference = visible.first else {
            XCTFail("Ни одна плитка не доступна для касания")
            return
        }
        for (index, frame) in visible.enumerated() {
            XCTAssertGreaterThanOrEqual(frame.height, 44)
            XCTAssertGreaterThanOrEqual(frame.width, 44)
            XCTAssertLessThan(frame.width, app.frame.width / 2, "Одиночная плитка не должна занимать весь ряд")
            XCTAssertEqual(frame.width, reference.width, accuracy: 2, "Неполный ряд не должен растягивать плитки")
            XCTAssertGreaterThanOrEqual(frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(frame.maxX, app.frame.maxX)
            for other in visible.dropFirst(index + 1) {
                XCTAssertFalse(frame.intersects(other), "Плитки перекрывают друг друга")
                if abs(frame.minY - other.minY) < 2 {
                    XCTAssertEqual(frame.height, other.height, accuracy: 2, "В ряду разная высота плиток")
                }
            }
        }
    }

    @MainActor func testAccessibilityOfTabDestinations() throws {
        guard #available(iOS 17, *) else {
            throw XCTSkip("Системная проверка доступности требует iOS 17")
        }
        let app = XCUIApplication()
        // The list exposes unabridged titles for the clipping audit.
        // testTabs separately exercises the two-line grid and its menu.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-locationsGrid", "NO"]
        app.launch()
        let tabs = app.tabBars.firstMatch.buttons
        guard tabs.firstMatch.waitForExistence(timeout: 15), tabs.count == 3 else {
            XCTFail("Ожидались три основные вкладки")
            return
        }
        for index in 0..<3 {
            let item = tabs.element(boundBy: index)
            XCTAssertTrue(item.isHittable)
            item.tap()
            XCTAssertTrue(item.isSelected)
            try app.performAccessibilityAudit(for: [
                .hitRegion, .contrast, .sufficientElementDescription, .dynamicType, .textClipped
            ])
        }
    }

    @MainActor func testTabs() {
        let app = XCUIApplication()
        let names = [
            "🇪🇺 🧠 Лучший для вас", "🇩🇪 Германия 🍏 · Франкфурт-на-Майне · Длинное название локации",
            "🇳🇱 Нидерланды", "🇫🇮 Финляндия"
        ]
        let links = names.enumerated().map { index, name in
            "vless://11111111-1111-4111-8111-111111111111@test\(index).example.org:443?security=tls&type=xhttp&path=%2F#"
                + name.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!
        }
        app.launchEnvironment["IOS_IMPORT_FIXTURE"] = links.joined(separator: "\n")
        app.launchArguments += ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU", "-globalSites", "NO", "-locationsGrid", "YES"]
        app.launch()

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
        XCTAssertEqual(app.buttons.matching(identifier: "vpn.power").count, 1)
        XCTAssertTrue(power.isEnabled && power.isHittable)
        XCTAssertFalse(power.label.isEmpty)
        XCTAssertLessThanOrEqual(state.frame.maxY, power.frame.minY)
        XCTAssertLessThanOrEqual(power.frame.maxY, servers.frame.minY)
        XCTAssertGreaterThanOrEqual(servers.frame.height, 44)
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
        checkTileLayout(app)
        photo("Locations")
        menu.tap()
        let list = app.buttons["Список"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        list.tap()
        XCTAssertTrue(smart.waitForExistence(timeout: 5))
        XCTAssertTrue(vless.waitForExistence(timeout: 5))
        XCTAssertLessThan(smart.frame.minY, vless.frame.minY)
        let row = app.buttons.matching(identifier: "locations.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)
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
        checkRejectedDomainDraft(app)
        goBack(app, from: "Правила доменов", to: "Маршруты")
        app.tabBars.buttons["Профиль"].tap()
        XCTAssertTrue(app.buttons["Войти через Google"].waitForExistence(timeout: 12))
        photo("Account")

        XCTAssertFalse(add.exists)
        let chat = app.navigationBars.buttons["tab.support"]
        let settings = app.navigationBars.buttons["profile.settings"]
        XCTAssertTrue(chat.isHittable && settings.isHittable)
        XCTAssertFalse(chat.frame.intersects(settings.frame))
        XCTAssertEqual(chat.frame.midY, settings.frame.midY, accuracy: 3)
        settings.tap()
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
        XCTAssertTrue(elements.matching(identifier: "about.amnezia").firstMatch.waitForExistence(timeout: 12))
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
        let send = app.buttons["support.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(send.frame.width, 44)
        XCTAssertGreaterThanOrEqual(send.frame.height, 44)
        XCTAssertFalse(field.frame.intersects(send.frame))
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitForExistence(timeout: 3) {
            XCTAssertLessThanOrEqual(field.frame.maxY, keyboard.frame.minY + 1)
            XCTAssertLessThanOrEqual(send.frame.maxY, keyboard.frame.minY + 1)
            photo("SupportKeyboard")
        }
    }
}
