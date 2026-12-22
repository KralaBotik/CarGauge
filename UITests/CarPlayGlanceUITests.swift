import Foundation
import XCTest

#if DEBUG && !CARGAUGE_BASIC
final class CarPlayGlanceUITests: XCTestCase {
    @MainActor func testUnverifiedECUIsLabelledAcrossSizes() {
        let app = XCUIApplication()
        app.launchArguments = ["-appearance", "dark", "--glance-preview-fixture", "--carplay-layout-fixture", "--outside-fixture-ecu"]
        app.launch()
        for card in surfaces(in: app) {
            let text = card.label
            XCTAssertTrue(text.contains("92") && text.contains("−18"), text)
            XCTAssertTrue(text.contains("ЭБУ") && text.contains("не проверено"), text)
            XCTAssertFalse(text.contains("Миасс"), text)
        }
        capture(app, "94-CarPlay-ECU")
    }

    @MainActor func testCarPlayTemperatureAndStatusAcrossSizes() {
        let app = launch("dark")
        let cards = surfaces(in: app)
        assertReadout(cards, temperature: 92, status: "Рабочая температура")
        capture(app, "50-CarPlay-Temperature")
        tap("carplay-state-warming", in: app)
        assertReadout(cards, temperature: 43, status: "Потихоньку")
        capture(app, "51-CarPlay-Warming")
        tap("carplay-state-warning", in: app)
        assertReadout(cards, temperature: 107, status: "Высокая температура")
        capture(app, "52-CarPlay-Warning")
        tap("carplay-state-hot", in: app)
        assertReadout(cards, temperature: 117, status: "Перегрев")
        capture(app, "53-CarPlay-Overheat")
        tap("carplay-state-idle", in: app)
        assertReadout(cards, temperature: 92, status: "Рабочая температура")
        capture(app, "54-CarPlay-Idle")
        tap("carplay-state-missing", in: app)
        assertReadout(cards, temperature: 92, status: "Рабочая температура")
        capture(app, "55-CarPlay-No-Fuel")
        tap("carplay-state-stale", in: app)
        assertUnavailable(cards)
        capture(app, "56-CarPlay-Lost-Link")
        tap("carplay-state-diagnosis", in: app)
        assertReadout(cards, temperature: 92, status: "Рабочая температура", diagnostics: true)
        capture(app, "57-CarPlay-Diagnostics")
        for (id, degrees, status, image) in [
            ("frost", -18, "Замёрзла", "72-CarPlay-Frost"),
            ("cold", 8, "Холодная", "73-CarPlay-Cold"),
            ("warm", 32, "Прогреваемся", "74-CarPlay-Warm"),
            ("gentle", 68, "До 3000 об/мин", "75-CarPlay-Gentle"),
            ("custom", 47, "Прогреваемся после долгой зимней стоянки у дома", "76-CarPlay-Custom")
        ] {
            tap("carplay-state-\(id)", in: app)
            assertReadout(cards, temperature: degrees, status: status)
            capture(app, image)
        }
    }

    @MainActor func testCarPlayCardLightThemeKeepsTemperatureWhenOnlyFuelExpires() {
        let app = launch("light")
        let cards = surfaces(in: app)
        assertReadout(cards, temperature: 92, status: "Рабочая температура")
        capture(app, "58-CarPlay-Light")
        tap("carplay-state-fuelExpired", in: app)
        assertReadout(cards, temperature: 92, status: "Рабочая температура")
        capture(app, "59-CarPlay-Fuel-Expired")
        tap("carplay-state-noCoolant", in: app)
        assertUnavailable(cards)
        capture(app, "61-CarPlay-Missing-Coolant")
        tap("carplay-state-oldCoolant", in: app)
        assertUnavailable(cards)
        capture(app, "62-CarPlay-Expired-Coolant")
        tap("carplay-state-custom", in: app)
        assertReadout(cards, temperature: 47, status: "Прогреваемся после долгой зимней стоянки у дома")
        capture(app, "79-CarPlay-Custom-Light")
    }

    @MainActor private func surfaces(in app: XCUIApplication) -> [XCUIElement] {
        let cards = ["wide", "narrow", "tall", "lock"].map { name in
            app.descendants(matching: .any)["carplay-card-\(name)"].firstMatch
        }
        for item in cards { XCTAssertTrue(item.waitForExistence(timeout: 20)) }
        XCTAssertGreaterThan(cards[0].frame.width, cards[1].frame.width)
        XCTAssertGreaterThan(cards[2].frame.height, cards[0].frame.height)
        return cards
    }

    @MainActor private func assertReadout(_ cards: [XCUIElement], temperature: Int, status: String,
                                           diagnostics: Bool = false) {
        for card in cards {
            let label = card.label
            assertTemperatureOnly(label)
            XCTAssertTrue(label.contains(String(temperature)), label)
            XCTAssertTrue(label.contains("°C"), label)
            XCTAssertTrue(label.contains(status), label)
            if !diagnostics {
                XCTAssertTrue(label.contains("Миасс") && label.contains("−24"), label)
                XCTAssertFalse(label.contains("Open-Meteo"), label)
            }
            XCTAssertFalse(label.contains("Нет свежих данных"), label)
            for detail in ["Замер ОЖ", "#42", "BLE", "OBD"] {
                XCTAssertEqual(label.contains(detail), diagnostics, label)
            }
        }
    }

    @MainActor private func assertUnavailable(_ cards: [XCUIElement]) {
        for card in cards {
            let label = card.label
            assertTemperatureOnly(label)
            XCTAssertTrue(label.contains("Нет свежих данных"), label)
            for hidden in ["Миасс", "−24", "92", "117", "°C", "Перегрев", "Рабочая", "Цель достигнута", "Ниже порога"] {
                XCTAssertFalse(label.contains(hidden), label)
            }
        }
    }

    private func assertTemperatureOnly(_ label: String) {
        XCTAssertTrue(label.contains("Температура ОЖ"), label)
        XCTAssertTrue(label.contains("Тестовые данные"), label)
        for hidden in ["≈", "л/100 км", "л/ч", "расход", "График"] {
            XCTAssertFalse(label.contains(hidden), label)
        }
    }

    @MainActor private func launch(_ appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-appearance", appearance, "--glance-preview-fixture", "--carplay-layout-fixture"]
        app.launch()
        return app
    }

    @MainActor private func tap(_ id: String, in app: XCUIApplication) {
        let button = app.buttons[id]
        guard button.waitForExistence(timeout: 5), button.isHittable else {
            XCTFail("Не удалось открыть \(id)")
            return
        }
        let title = NSRegularExpression.escapedPattern(for: button.label)
        let selection = app.staticTexts["carplay-fixture-selection"]
        button.tap()
        XCTAssertTrue(selection.waitForLabel(matching: ".*" + title + ".*", timeout: 5), id)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
#endif
