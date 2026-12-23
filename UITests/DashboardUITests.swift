import XCTest

final class DashboardUITests: XCTestCase {
    private let responseTimeout: TimeInterval = 40

    #if DEBUG
    @MainActor func testFirstLaunchHasUsefulOnboardingAndNoMeasurements() {
        let app = launch(appearance: "light")
        XCTAssertTrue(app.staticTexts["Подключите автомобиль"].waitForExistence(timeout: responseTimeout))
        let find = app.buttons["find-adapter"]
        XCTAssertTrue(find.isHittable)
        XCTAssertEqual(find.label, "Найти адаптер")
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        XCTAssertFalse(app.staticTexts["rpm-value"].exists)
        assertBottomNavigation(app)
        snapshot(app, named: "01-Onboarding")
    }

    @MainActor func testDiscoverySeparatesLikelyAdaptersAndShowsUnnamedOnRequest() {
        let app = launch(appearance: "light", options: ["--adapter-list-fixture"])
        app.buttons["find-adapter"].tap()
        XCTAssertTrue(app.staticTexts["likely-adapters"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["other-devices"].exists)
        let named = app.buttons.matching(NSPredicate(format: "label == %@", "Vgate iCar Pro BLE"))
        XCTAssertEqual(named.count, 2)
        XCTAssertTrue(app.buttons["IOS-VLINK"].exists)
        let identifiers = (0..<named.count).compactMap { named.element(boundBy: $0).value as? String }
        XCTAssertEqual(Set(identifiers), ["ID · A481B001", "ID · A481B002"])
        XCTAssertFalse(app.buttons["Устройство без имени"].exists)
        let extended = app.buttons["extended-discovery"]
        for _ in 0..<3 where !extended.isHittable { app.swipeUp() }
        extended.tap()
        XCTAssertTrue(app.buttons["Устройство без имени"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "02-Adapter-Discovery")
        app.buttons["close-adapter-setup"].tap()
        XCTAssertTrue(app.buttons["find-adapter"].waitForExistence(timeout: responseTimeout))
    }

    @MainActor func testWaitingForFirstReadingDoesNotShowEmptyInstruments() {
        let app = launch(appearance: "dark", options: ["--adapter-waiting-fixture"])
        XCTAssertTrue(app.staticTexts["Ожидание первого замера"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        XCTAssertFalse(app.buttons["retry-connection"].exists)
        snapshot(app, named: "03-Connecting")
    }

    @MainActor func testDailyDashboardStatesAndReadings() {
        let app = launch(options: ["--connected-dashboard-fixture", "--coolant-fixture=40"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForLabel(matching: "40 градусов Цельсия", timeout: responseTimeout))
        XCTAssertTrue(app.descendants(matching: .any)["temperature-state"].firstMatch.waitForLabel(
            matching: "Потихоньку", timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["rpm-value"].exists)
        XCTAssertFalse(app.staticTexts["voltage-value"].exists)
        XCTAssertFalse(app.staticTexts["Телеметрия"].exists)
        let all = app.buttons["all-readings"]
        XCTAssertTrue(all.isHittable)
        snapshot(app, named: "64-Daily-State")
        all.tap()
        XCTAssertTrue(app.staticTexts["rpm-value"].waitForLabel(matching: "850 оборотов в минуту", timeout: responseTimeout))
        XCTAssertTrue(app.descendants(matching: .any)["readings-coolant"].firstMatch.exists)
        snapshot(app, named: "65-Other-Readings")
        app.buttons["Готово"].tap()
        app.buttons["settings-nav"].tap()
        let settings = app.buttons["temperature-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "66-Daily-Settings")
        settings.tap()
        let band = app.buttons["band-3"]
        XCTAssertTrue(band.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "77-Temperature-Scale")
        band.tap()
        let stepper = app.steppers["band-boundary"]
        XCTAssertTrue(stepper.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "78-Temperature-Editor")
        stepper.buttons.element(boundBy: 1).tap()
        app.buttons["save-band"].tap()
        XCTAssertTrue(band.waitForLabel(matching: ".*41.*", timeout: responseTimeout))
        app.buttons["close-scale"].tap()
        app.buttons["instruments-nav"].tap()
        let state = app.descendants(matching: .any)["temperature-state"].firstMatch
        XCTAssertTrue(state.waitForLabel(matching: "Прогреваемся", timeout: responseTimeout))
        snapshot(app, named: "67-Daily-Warming")
        app.terminate()
        app.launch()
        XCTAssertTrue(state.waitForLabel(matching: "Прогреваемся", timeout: responseTimeout))
        app.buttons["settings-nav"].tap()
        settings.tap()
        band.tap()
        stepper.buttons.element(boundBy: 0).tap()
        app.buttons["save-band"].tap()
        XCTAssertTrue(band.waitForLabel(matching: ".*40.*", timeout: responseTimeout))
        app.buttons["close-scale"].tap()
        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(state.waitForLabel(matching: "Потихоньку", timeout: responseTimeout))
    }

    @MainActor func testAllTemperatureStates() {
        let cases = [
            (-18, "Замёрзла", "80-Phone-Frost"),
            (8, "Холодная", "81-Phone-Cold"),
            (32, "Прогреваемся", "82-Phone-Warm"),
            (47, "Потихоньку", "83-Phone-Cruise"),
            (68, "До 3000 об/мин", "84-Phone-Gentle"),
            (89, "Рабочая температура", "85-Phone-Normal"),
            (108, "Высокая температура", "86-Phone-High"),
            (117, "Перегрев", "87-Phone-Hot"),
            (47, "Прогреваемся после долгой зимней стоянки у дома", "88-Phone-Long"),
            (47, "Прогреваемся после долгой зимней стоянки у дома", "89-Phone-Long-Light")
        ]
        for (degree, caption, name) in cases {
            var flags = ["--connected-dashboard-fixture", "--coolant-fixture=\(degree)"]
            if name.contains("Long") { flags.append("--custom-band-fixture") }
            let app = launch(appearance: name.hasSuffix("-Light") ? "light" : "dark", options: flags)
            let identifier = degree >= 115 ? "overheat-critical" : degree >= 105 ? "overheat-warning" : "temperature-state"
            let text = app.descendants(matching: .any)[identifier].firstMatch
            XCTAssertTrue(text.waitForLabel(matching: caption, timeout: responseTimeout))
            XCTAssertTrue(app.staticTexts["coolant-value"].waitForLabel(
                matching: "\(degree) градусов Цельсия", timeout: responseTimeout))
            XCTAssertTrue(text.isHittable)
            XCTAssertLessThan(text.frame.maxY, app.buttons["settings-nav"].frame.minY)
            snapshot(app, named: name)
            app.terminate()
        }
    }

    @MainActor func testDailyTripLongRecordingWithGaps() {
        let app = launch(options: ["--connected-dashboard-fixture", "--telemetry-history-fixture", "--daily-trip-fixture"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "68-Daily-Operating")
        app.buttons["history-nav"].tap()
        let trip = app.buttons.matching(identifier: "recorded-trip").firstMatch
        XCTAssertTrue(trip.waitForExistence(timeout: responseTimeout))
        for _ in 0..<4 where !trip.isHittable { app.swipeUp() }
        trip.tap()
        let title = app.descendants(matching: .any)["trip-temperature-chart"].firstMatch
        XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: responseTimeout))
        let gaps = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Пропуски на графике")).firstMatch
        XCTAssertTrue(gaps.waitForLabel(matching: ".*4.*", timeout: responseTimeout))
        snapshot(app, named: "69-Trip-Temperature")
        let air = app.buttons["trip-outside"]
        XCTAssertTrue(air.waitForLabel(matching: ".*−24.*", timeout: responseTimeout))
        air.tap()
        let close = app.buttons["outside-history-close"]
        XCTAssertTrue(close.waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.buttons["air-json"].waitForExistence(timeout: responseTimeout))
        assertPlainWeather(in: app)
        snapshot(app, named: "93-Outside-Trip")
        close.tap()
        let detail = app.buttons["trip-more-summary"]
        for _ in 0..<4 where !detail.isHittable { app.swipeUp() }
        detail.tap()
        app.swipeUp()
        XCTAssertTrue(app.descendants(matching: .any)["trip-engine-time"].firstMatch.waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.descendants(matching: .any)["recording-gaps"].firstMatch.waitForLabel(
            matching: "Перерывы в записи поездки, 4", timeout: responseTimeout))
        snapshot(app, named: "70-Trip-Details")
    }

    @MainActor func testOutsideECU() {
        let app = launch(options: ["--connected-dashboard-fixture", "--coolant-fixture=32", "--outside-fixture-ecu"])
        let air = app.buttons["outside-temperature"]
        XCTAssertTrue(air.waitForLabel(matching: ".*ЭБУ.*не проверено.*−18.*", timeout: responseTimeout))
        snapshot(app, named: "95-Outside-ECU")
        air.tap()
        XCTAssertTrue(app.descendants(matching: .any)["ambient-hex"].firstMatch.waitForLabel(matching: ".*41 46 16.*", timeout: responseTimeout))
        snapshot(app, named: "96-Outside-Compare")
    }

    @MainActor private func assertPlainWeather(in app: XCUIApplication) {
        let provider = NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Open-Meteo", "GeoNames")
        XCTAssertFalse(app.descendants(matching: .any).matching(provider).firstMatch.exists)
    }

    @MainActor func testOutsideTemperature() {
        let app = launch(options: ["--connected-dashboard-fixture", "--coolant-fixture=32", "--outside-fixture"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForLabel(matching: "32 градусов Цельсия", timeout: responseTimeout))
        let air = app.buttons["outside-temperature"]
        XCTAssertTrue(air.waitForLabel(matching: ".*Миасс.*−24.*", timeout: responseTimeout))
        XCTAssertTrue(air.isHittable)
        assertPlainWeather(in: app)
        snapshot(app, named: "90-Outside-Dashboard")
        air.tap()
        let location = app.switches["outside-location"]
        XCTAssertTrue(location.waitForExistence(timeout: responseTimeout))
        XCTAssertEqual(location.value as? String, "0")
        assertPlainWeather(in: app)
        snapshot(app, named: "91-Outside-Settings")
        app.buttons["outside-city"].tap()
        XCTAssertTrue(app.buttons["Выбрать Миасс"].waitForExistence(timeout: responseTimeout))
        assertPlainWeather(in: app)
        snapshot(app, named: "92-Outside-City")
    }

    @MainActor func testDailyLightDashboard() {
        let app = launch(appearance: "light", options: ["--connected-dashboard-fixture"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForLabel(matching: "92 градусов Цельсия", timeout: responseTimeout))
        XCTAssertTrue(app.buttons["all-readings"].isHittable)
        snapshot(app, named: "71-Daily-Light")
    }

    @MainActor func testDarkDashboardFitsBeforeScrolling() {
        let app = launch(options: ["--connected-dashboard-fixture", "--extra-gauges-fixture"])
        assertConnectedDashboard(app, includingChart: true)
        snapshot(app, named: "04-Driving-Dark")
    }

    @MainActor func testLightDashboardAndNavigation() {
        let app = launch(appearance: "light", options: ["--connected-dashboard-fixture", "--extra-gauges-fixture"])
        assertConnectedDashboard(app, includingChart: true)
        snapshot(app, named: "05-Driving-Light")

        app.buttons["chart-preview"].tap()
        XCTAssertTrue(app.staticTexts["Температура за сеанс"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["source-indicator"].exists)
        XCTAssertTrue(app.buttons["history-nav"].isSelected)
        snapshot(app, named: "06-Trip-History")

        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        app.buttons["history-nav"].tap()
        XCTAssertTrue(app.staticTexts["Температура за сеанс"].waitForExistence(timeout: responseTimeout))
        app.buttons["settings-nav"].tap()
        XCTAssertTrue(app.buttons["settings-nav"].isSelected)
        XCTAssertTrue(app.staticTexts["Главный экран"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["Оформление"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["simulation-scenario"].firstMatch.exists)
        snapshot(app, named: "07-Settings")
        let diagnostics = app.buttons["diagnostics-nav"]
        for _ in 0..<5 where !diagnostics.isHittable { app.swipeUp() }
        #if CARGAUGE_BASIC
        XCTAssertFalse(app.switches["auto-live-activity"].exists)
        #else
        XCTAssertTrue(app.switches["auto-live-activity"].exists)
        #endif
        XCTAssertTrue(diagnostics.isHittable)
        XCTAssertLessThanOrEqual(diagnostics.frame.maxY, app.buttons["settings-nav"].frame.minY)
        diagnostics.tap()
        let pid = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "PID 0105")).firstMatch
        XCTAssertTrue(pid.waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "0100")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["source-indicator"].exists)
        XCTAssertFalse(app.staticTexts["Bluetooth"].exists)
        snapshot(app, named: "08-Diagnostics")
        assertBottomNavigation(app)
        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.buttons["instruments-nav"].isSelected)
    }

    @MainActor func testReadOnlySurveyShowsCompletedFixtureAndExportFormats() {
        let app = launch(options: ["--diagnostic-survey-fixture"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        app.buttons["settings-nav"].tap()
        let diagnostics = app.buttons["diagnostics-nav"]
        for _ in 0..<6 where !diagnostics.isHittable { app.swipeUp() }
        XCTAssertTrue(diagnostics.isHittable)
        diagnostics.tap()
        let start = app.buttons["survey-start"]
        for _ in 0..<4 where !start.isHittable { app.swipeUp() }
        XCTAssertTrue(start.isHittable)
        start.tap()
        let confirm = app.buttons.matching(identifier: "survey-confirm").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: responseTimeout))
        confirm.tap()
        let status = app.staticTexts["survey-state"]
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Обследование завершено", timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["survey-test-source"].exists)
        let export = app.buttons["survey-export"]
        for _ in 0..<6 where !export.isHittable { app.swipeUp() }
        XCTAssertTrue(export.isHittable)
        export.tap()
        for title in ["Отчёт JSON", "Измерения CSV", "Текстовая сводка"] {
            let format = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(format.waitForExistence(timeout: responseTimeout), title)
        }
    }

    @MainActor func testCalculatedFuelAndSQLiteTripAreVisible() {
        let app = launch(options: ["--telemetry-history-fixture"])
        let all = app.buttons["all-readings"]
        XCTAssertTrue(all.waitForExistence(timeout: responseTimeout))
        for _ in 0..<4 where !all.isHittable { app.swipeUp() }
        all.tap()
        let fuel = app.descendants(matching: .any).matching(identifier: "live-fuel-rate").firstMatch
        XCTAssertTrue(fuel.waitForExistence(timeout: responseTimeout))
        for _ in 0..<5 where !fuel.isHittable { app.swipeUp() }
        XCTAssertTrue(fuel.waitForLabel(matching: "(?s).*[0-9].*л/ч.*", timeout: responseTimeout))
        app.buttons["Готово"].tap()
        app.buttons["history-nav"].tap()
        let trip = app.buttons.matching(identifier: "recorded-trip").firstMatch
        XCTAssertTrue(trip.waitForExistence(timeout: responseTimeout))
        for _ in 0..<5 where !trip.isHittable { app.swipeUp() }
        trip.tap()
        let details = app.descendants(matching: .any).matching(identifier: "trip-details").firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: responseTimeout))
        let volume = app.descendants(matching: .any).matching(identifier: "trip-fuel-volume").firstMatch
        XCTAssertTrue(volume.waitForLabel(matching: ".*мл.*", timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["source-indicator"].firstMatch.exists)
        snapshot(app, named: "17-Recorded-Trip")
    }

    @MainActor func testMaintenanceNavigationAndReport() {
        let app = launch(appearance: "light", options: ["--telemetry-history-fixture"])
        app.buttons["settings-nav"].tap()
        let service = app.buttons["maintenance-nav"]
        XCTAssertTrue(service.waitForExistence(timeout: responseTimeout))
        service.tap()
        XCTAssertTrue(app.staticTexts["maintenance-odometer"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.buttons["maintenance-add-odometer"].exists)
        snapshot(app, named: "18-Maintenance-Plan")
        app.buttons["maintenance-add-odometer"].tap()
        let odometer = app.textFields["maintenance-odometer-value"]
        XCTAssertTrue(odometer.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "26-Odometer-Editor")
        odometer.tap()
        odometer.typeText("123456")
        app.buttons["maintenance-save-odometer"].tap()
        XCTAssertTrue(odometer.waitForNonExistence(timeout: responseTimeout))
        XCTAssertTrue(app.buttons["maintenance-add-odometer"].waitForExistence(timeout: responseTimeout))

        selectMaintenanceSection("Журнал", in: app)
        let add = app.buttons["maintenance-add-record"]
        XCTAssertTrue(add.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "19-Maintenance-Journal")
        add.tap()
        let closeEditor = app.buttons["Отмена"]
        XCTAssertTrue(closeEditor.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "20-Maintenance-Editor")
        closeEditor.tap()
        XCTAssertTrue(closeEditor.waitForNonExistence(timeout: responseTimeout))
        selectMaintenanceSection("Топливо", in: app)
        XCTAssertTrue(app.buttons["maintenance-add-fill"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "21-Maintenance-Fuel")
        app.buttons["maintenance-add-fill"].tap()
        XCTAssertTrue(app.textFields["maintenance-fill-litres"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "27-Refuel-Editor")
        closeEditor.tap()
        XCTAssertTrue(closeEditor.waitForNonExistence(timeout: responseTimeout))
        selectMaintenanceSection("Каталог", in: app)
        let engine = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Двигатель")).firstMatch
        XCTAssertTrue(engine.waitForExistence(timeout: responseTimeout))
        engine.tap()
        XCTAssertTrue(app.staticTexts["Моторное масло"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "22-Maintenance-Catalog")
        app.buttons["maintenance-export"].tap()
        XCTAssertTrue(app.buttons["prepare-report-json"].waitForExistence(timeout: responseTimeout))
        app.buttons["prepare-report-json"].tap()
        XCTAssertTrue(app.buttons["share-report-file"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "23-Maintenance-Export")
    }

    @MainActor private func selectMaintenanceSection(_ title: String, in app: XCUIApplication) {
        let segment = app.buttons[title]
        XCTAssertTrue(segment.wait(for: \.isHittable, toEqual: true, timeout: responseTimeout))
        // A standard XCTest tap sometimes left the old segment selected after
        // a sheet dismissal on Intel. Exercise the visible segment directly.
        segment.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(segment.wait(for: \.isSelected, toEqual: true, timeout: responseTimeout))
    }

    @MainActor func testMonitoringRuleDetailsAndReadOnlyHistory() {
        let app = launch(options: ["--telemetry-history-fixture"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        app.buttons["settings-nav"].tap()
        let diagnostics = app.buttons["diagnostics-nav"]
        for _ in 0..<7 where !diagnostics.isHittable { app.swipeUp() }
        XCTAssertTrue(diagnostics.isHittable)
        diagnostics.tap()
        let report = app.buttons["vehicle-report"]
        for _ in 0..<8 where !report.isHittable { app.swipeUp() }
        XCTAssertTrue(report.isHittable)
        XCTAssertTrue(app.staticTexts["source-indicator"].firstMatch.isHittable)
        snapshot(app, named: "24-Vehicle-Monitoring")
        let rule = app.buttons["monitoring-rule-coolant.warning"]
        for _ in 0..<8 where !rule.isHittable { app.swipeUp() }
        XCTAssertTrue(rule.isHittable)
        rule.tap()
        XCTAssertTrue(app.switches["Оценивать правило"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["source-indicator"].firstMatch.isHittable)
        snapshot(app, named: "25-Monitoring-Rule")
        app.buttons["Закрыть"].tap()
        let baseline = app.buttons["vehicle-baseline"]
        for _ in 0..<8 where !baseline.isHittable { app.swipeUp() }
        XCTAssertTrue(baseline.isHittable)
        baseline.tap()
        XCTAssertTrue(app.buttons["Закрыть"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "28-Vehicle-Baseline")
    }

    @MainActor func testThresholdCanBeAdjustedAndReset() {
        let app = launch()
        app.buttons["settings-nav"].tap()
        let reset = app.buttons["reset-thresholds"]
        for _ in 0..<4 where !reset.isHittable { app.swipeUp() }
        if reset.isEnabled { reset.tap() }
        let stepper = app.steppers["warning-threshold"]
        XCTAssertTrue(stepper.waitForTemperature(105, timeout: responseTimeout))
        if !stepper.isHittable { app.swipeDown() }
        stepper.buttons.element(boundBy: 1).tap()
        XCTAssertTrue(stepper.waitForTemperature(106, timeout: responseTimeout))
        for _ in 0..<3 where !reset.isHittable { app.swipeUp() }
        reset.tap()
        XCTAssertTrue(stepper.waitForTemperature(105, timeout: responseTimeout))
    }

    @MainActor func testOverheatIsVisibleAndExplained() {
        let app = launch(scenario: "overheat")
        let warning = app.descendants(matching: .any)["overheat-critical"].firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "09-Overheat")
    }

    @MainActor func testDisconnectClearsTemperatureAndOffersRetry() {
        let app = launch(scenario: "disconnect")
        let temperature = app.staticTexts["coolant-value"]
        XCTAssertTrue(temperature.waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(temperature.wait(for: \.label, toEqual: "Нет свежих данных", timeout: responseTimeout))
        let retry = app.buttons["retry-connection"]
        XCTAssertTrue(retry.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "10-Lost-Connection")
    }

    @MainActor func testReconnectReplacesMissingTemperatureWithFreshSample() {
        let app = launch(scenario: "reconnect")
        let value = app.staticTexts["coolant-value"]
        XCTAssertTrue(value.waitForLabel(matching: "[0-9]+ градусов Цельсия", timeout: responseTimeout))
        XCTAssertTrue(value.wait(for: \.label, toEqual: "Нет свежих данных", timeout: responseTimeout))
        XCTAssertTrue(value.waitForLabel(matching: "[0-9]+ градусов Цельсия", timeout: responseTimeout))
        snapshot(app, named: "13-Recovered")
    }

    #if !CARGAUGE_BASIC
    @MainActor func testGlanceSurfacesExpireAndActivityWorksWithoutGroup() {
        let app = launch(options: ["--glance-preview-fixture"])
        func surface(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        func expect(_ label: String, in element: XCUIElement) {
            XCTAssertTrue(element.waitForLabel(matching: "(?s).*" + label + ".*", timeout: responseTimeout))
        }

        let widget = surface("glance-widget")
        let activity = surface("glance-small-activity")
        let lock = surface("glance-lock-activity")
        for item in [widget, activity, lock] { expect("92", in: item) }
        for item in [activity, lock] {
            expect("Тестовые данные", in: item)
            expect("Рабочая", in: item)
            XCTAssertFalse(item.label.contains("расход"))
            XCTAssertFalse(item.label.contains("График"))
        }
        assertPlainWeather(in: app)
        snapshot(app, named: "14-Glance-Fresh")

        app.buttons["glance-fixture-stale"].tap()
        for item in [widget, activity, lock] {
            expect("Нет свежих данных", in: item)
            XCTAssertFalse(item.label.contains("92"))
        }
        snapshot(app, named: "15-Glance-Stale")

        app.buttons["glance-fixture-no-group"].tap()
        expect("Данные недоступны", in: widget)
        for item in [activity, lock] {
            expect("92", in: item)
            expect("Рабочая", in: item)
            XCTAssertFalse(item.label.contains("Нет свежих данных"))
        }
        snapshot(app, named: "16-Glance-No-Group")
    }
    #endif

    @MainActor func testZeroRPMLeadsToParkedState() {
        let app = launch(scenario: "engineOff")
        guard app.staticTexts["Двигатель не работает"].waitForExistence(timeout: responseTimeout) else {
            XCTFail("The engine-off scenario did not reach its parked state.")
            return
        }
        XCTAssertTrue(app.buttons["resume-measurements"].exists)
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        snapshot(app, named: "11-Parked")
    }

    @MainActor func testAccessibilityTextKeepsValuesAboveNavigation() {
        let app = launch(options: [
            "--connected-dashboard-fixture", "--extra-gauges-fixture",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL",
        ])
        assertConnectedDashboard(app, includingChart: false)
        snapshot(app, named: "12-Dynamic-Type")
    }

    @MainActor func testLargestTextCanScrollToValuesWithNavigationAvailable() {
        let app = launch(appearance: "light", options: [
            "--connected-dashboard-fixture", "--extra-gauges-fixture",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForLabel(matching: "92 градусов Цельсия", timeout: responseTimeout))
        let voltage = app.staticTexts["voltage-value"]
        for _ in 0..<5 where !voltage.isHittable { app.swipeUp() }
        XCTAssertTrue(voltage.isHittable)
        assertBottomNavigation(app)
        XCTAssertLessThanOrEqual(voltage.frame.maxY, app.buttons["settings-nav"].frame.minY)
        snapshot(app, named: "17-Maximum-Text-Scrolled")
    }

    @MainActor private func assertConnectedDashboard(_ app: XCUIApplication, includingChart: Bool,
                                                      file: StaticString = #filePath, line: UInt = #line) {
        let gauges = [
            ("coolant-value", "92 градусов Цельсия"),
            ("rpm-value", "850 оборотов в минуту"),
            ("voltage-value", "14,2 вольт"),
        ]
        let barTop = assertBottomNavigation(app, file: file, line: line)
        for (identifier, label) in gauges {
            let element = app.staticTexts[identifier]
            XCTAssertTrue(element.wait(for: \.label, toEqual: label, timeout: responseTimeout), file: file, line: line)
            XCTAssertTrue(element.isHittable, file: file, line: line)
            XCTAssertLessThanOrEqual(element.frame.maxY, barTop, file: file, line: line)
        }
        XCTAssertTrue(app.staticTexts["source-indicator"].exists, file: file, line: line)
        XCTAssertTrue(app.buttons["instruments-nav"].isSelected, file: file, line: line)
        if includingChart {
            let chart = app.descendants(matching: .any)["warmup-plot"].firstMatch
            XCTAssertTrue(chart.waitForExistence(timeout: responseTimeout), file: file, line: line)
            XCTAssertGreaterThan(chart.frame.height, 0, file: file, line: line)
            XCTAssertLessThan(app.staticTexts["rpm-value"].frame.minY, chart.frame.minY, file: file, line: line)
            XCTAssertLessThanOrEqual(chart.frame.maxY, barTop, file: file, line: line)
        }
    }

    @discardableResult
    @MainActor private func assertBottomNavigation(_ app: XCUIApplication, file: StaticString = #filePath,
                                                     line: UInt = #line) -> CGFloat {
        let buttons = ["instruments-nav", "history-nav", "totals-nav", "passport-nav", "settings-nav"].map { app.buttons[$0] }
        for button in buttons {
            XCTAssertTrue(button.waitForExistence(timeout: responseTimeout), file: file, line: line)
            XCTAssertTrue(button.isHittable, file: file, line: line)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, file: file, line: line)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, file: file, line: line)
            XCTAssertGreaterThan(button.frame.minY, app.frame.minY + app.frame.height * 0.75, file: file, line: line)
            XCTAssertLessThanOrEqual(button.frame.maxY, app.frame.maxY - 22, file: file, line: line)
        }
        return buttons.map { $0.frame.minY }.min() ?? .zero
    }

    @MainActor func testLegacyUUIDAllowsManualConnectionWithoutDemo() {
        let app = launch(options: ["-selectedBLEPeripheral", "00000000-0000-0000-0000-000000000001",
                                   "-autoConnect", "NO"])
        XCTAssertTrue(app.buttons["retry-connection"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        XCTAssertFalse(app.staticTexts["source-indicator"].exists)
    }

    @MainActor private func launch(scenario: String? = nil, appearance: String = "dark",
                                   options: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-appearance", appearance] + options
        if let scenario { app.launchArguments += ["--simulation-scenario", scenario] }
        app.launch()
        return app
    }
    #else
    @MainActor func testReleaseIgnoresTestLaunchFlags() {
        let app = XCUIApplication()
        app.launchArguments = ["--insights-fixture", "--telemetry-history-fixture", "--diagnostic-survey-fixture", "--simulation-scenario", "overheat", "--adapter-list-fixture", "--adapter-waiting-fixture",
                               "--glance-preview-fixture", "--carplay-layout-fixture", "--connected-dashboard-fixture", "--daily-trip-fixture", "--coolant-fixture=40", "--custom-band-fixture", "--outside-fixture", "--outside-fixture-ecu", "--extra-gauges-fixture"]
        app.launch()
        XCTAssertTrue(app.buttons["find-adapter"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        XCTAssertFalse(app.staticTexts["rpm-value"].exists)
        XCTAssertFalse(app.staticTexts["source-indicator"].exists)
        snapshot(app, named: "Release-Cold-Launch")
    }

    @MainActor func testReleaseUpgradeRetainsPreferences() {
        let app = XCUIApplication()
        app.launchArguments = ["--insights-fixture", "--telemetry-history-fixture", "--diagnostic-survey-fixture", "--simulation-scenario", "overheat", "--adapter-list-fixture", "--adapter-waiting-fixture",
                               "--glance-preview-fixture", "--carplay-layout-fixture", "--connected-dashboard-fixture", "--daily-trip-fixture", "--coolant-fixture=40", "--custom-band-fixture", "--outside-fixture", "--outside-fixture-ecu", "--extra-gauges-fixture"]
        app.launch()
        XCTAssertTrue(app.buttons["retry-connection"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        app.buttons["settings-nav"].tap()
        let adapter = app.descendants(matching: .any)["configured-adapter"].firstMatch
        XCTAssertTrue(adapter.waitForExistence(timeout: responseTimeout))
        XCTAssertEqual(adapter.value as? String, "Vgate iCar Pro BLE (CI)")
        let automatic = app.switches["auto-connect"]
        XCTAssertTrue(app.buttons["temperature-settings"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(automatic.waitForExistence(timeout: responseTimeout))
        XCTAssertEqual(automatic.value as? String, "0")
        let stepper = app.steppers["warning-threshold"]
        for _ in 0..<4 where !stepper.isHittable { app.swipeUp() }
        XCTAssertTrue(stepper.waitForTemperature(108, timeout: responseTimeout))
        #if !CARGAUGE_BASIC
        let activity = app.switches["auto-live-activity"]
        for _ in 0..<5 where !activity.isHittable { app.swipeUp() }
        XCTAssertEqual(activity.value as? String, "1")
        #endif
        snapshot(app, named: "Release-Upgrade")
    }
    #endif

    @MainActor private func snapshot(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension XCUIElement {
    @MainActor fileprivate func waitForTemperature(_ degrees: Int, timeout: TimeInterval) -> Bool {
        let temperature = "\(degrees) °C"
        return wait(for: NSPredicate(format: "exists == YES AND (value == %@ OR label CONTAINS %@)", temperature, temperature), timeout: timeout)
    }

    @MainActor func waitForLabel(matching pattern: String, timeout: TimeInterval) -> Bool {
        return wait(for: NSPredicate(format: "exists == YES AND label MATCHES %@", pattern), timeout: timeout)
    }

    @MainActor private func wait(for predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
