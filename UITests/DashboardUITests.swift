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
        XCTAssertTrue(app.staticTexts["Ожидание ответа ЭБУ"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        XCTAssertFalse(app.buttons["retry-connection"].exists)
        snapshot(app, named: "03-Connecting")
    }

    @MainActor func testDarkDashboardFitsBeforeScrolling() {
        let app = launch(options: ["--connected-dashboard-fixture"])
        assertConnectedDashboard(app, includingChart: true)
        snapshot(app, named: "04-Driving-Dark")
    }

    @MainActor func testLightDashboardAndNavigation() {
        let app = launch(appearance: "light", options: ["--connected-dashboard-fixture"])
        assertConnectedDashboard(app, includingChart: true)
        snapshot(app, named: "05-Driving-Light")

        app.buttons["chart-preview"].tap()
        XCTAssertTrue(app.staticTexts["Завершённые поездки"].waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.staticTexts["source-indicator"].exists)
        XCTAssertTrue(app.buttons["history-nav"].isSelected)
        snapshot(app, named: "06-Trip-History")

        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        app.buttons["history-nav"].tap()
        XCTAssertTrue(app.staticTexts["Завершённые поездки"].waitForExistence(timeout: responseTimeout))
        app.buttons["settings-nav"].tap()
        XCTAssertTrue(app.staticTexts["Оформление"].waitForExistence(timeout: responseTimeout))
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
        diagnostics.tap()
        let technical = app.buttons["Подробности подключения"]
        for _ in 0..<5 where !technical.isHittable { app.swipeUp() }
        technical.tap()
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
        let diagnostics = app.buttons["diagnostics-nav"]
        for _ in 0..<6 where !diagnostics.isHittable { app.swipeUp() }
        XCTAssertTrue(diagnostics.isHittable)
        diagnostics.tap()
        let start = app.buttons["survey-start"]
        for _ in 0..<10 where !start.isHittable { app.swipeUp() }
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
        let fuel = app.descendants(matching: .any).matching(identifier: "live-fuel-rate").firstMatch
        XCTAssertTrue(fuel.waitForExistence(timeout: responseTimeout))
        for _ in 0..<5 where !fuel.isHittable { app.swipeUp() }
        XCTAssertTrue(fuel.waitForLabel(matching: "(?s).*[0-9].*л/ч.*", timeout: responseTimeout))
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

    @MainActor func testComponentPickerPreservesAnEditingDraftDuringTelemetry() {
        let app = launch(appearance: "light", options: ["--telemetry-history-fixture", "--verify-form-telemetry"])
        let fuel = app.descendants(matching: .any)["live-fuel-rate"].firstMatch
        XCTAssertTrue(fuel.waitForLabel(matching: "(?s).*[0-9].*л/ч.*", timeout: responseTimeout))
        app.buttons["maintenance-nav"].tap()
        let actions = app.buttons["garage-quick-work"]
        XCTAssertTrue(actions.waitForExistence(timeout: responseTimeout))
        actions.tap()
        app.buttons["Другая работа"].firstMatch.tap()
        let component = app.buttons["maintenance-work-component"].firstMatch
        XCTAssertTrue(component.waitForExistence(timeout: responseTimeout))
        let details = app.buttons["Запчасти, расходы и комментарий"].firstMatch
        reveal(details, in: app)
        details.tap()
        let comment = app.textFields["Комментарий к работе"].firstMatch
        reveal(comment, in: app)
        comment.tap()
        comment.typeText("retained 092")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let frameCount = app.staticTexts["maintenance-live-frame-count"]
        XCTAssertTrue(frameCount.waitForExistence(timeout: responseTimeout))
        let before = frameCount.label
        XCTAssertTrue(frameCount.waitForLabelChange(from: before, timeout: responseTimeout))
        XCTAssertEqual(comment.value as? String, "retained 092")
        // The field can scroll toward the keyboard. Move back toward the first row if needed.
        for _ in 0..<3 where !component.isHittable { app.swipeDown() }
        XCTAssertTrue(component.isHittable)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        component.tap()
        let close = app.buttons["close-maintenance-components"]
        XCTAssertTrue(close.waitForExistence(timeout: responseTimeout))
        XCTAssertTrue(app.keyboards.firstMatch.wait(for: \.exists, toEqual: false, timeout: responseTimeout))
        snapshot(app, named: "46-Component-List")
        app.swipeUp()
        app.swipeUp()
        snapshot(app, named: "47-Component-Categories")
        close.tap()
        reveal(comment, in: app)
        XCTAssertEqual(comment.value as? String, "retained 092")
        for _ in 0..<3 where !component.isHittable { app.swipeDown() }
        component.tap()
        XCTAssertTrue(close.waitForExistence(timeout: responseTimeout))
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: responseTimeout))
        search.tap()
        search.typeText("ZZZ")
        XCTAssertTrue(app.descendants(matching: .any)["component-no-results"].firstMatch.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "48-Component-Search")
        if !close.exists {
            // The native search replaces the toolbar with its own Close button on iOS 26.
            let dismissSearch = app.buttons.matching(NSPredicate(format: "label IN %@", ["Закрыть", "Close", "Отмена", "Cancel"]))
                .allElementsBoundByIndex.first(where: { $0.isHittable })
            guard let dismissSearch else { return XCTFail("The native search has no dismiss button") }
            dismissSearch.tap()
        }
        XCTAssertTrue(close.waitForExistence(timeout: responseTimeout))
        close.tap()
        for _ in 0..<3 where !component.isHittable { app.swipeDown() }
        component.tap()
        let oil = app.buttons["component-engine-oil"].firstMatch
        XCTAssertTrue(oil.waitForExistence(timeout: responseTimeout))
        oil.tap()
        reveal(comment, in: app)
        XCTAssertEqual(comment.value as? String, "retained 092")
        let save = app.buttons["maintenance-save-record"]
        save.tap()
        XCTAssertTrue(save.wait(for: \.exists, toEqual: false, timeout: responseTimeout))
        let recent = app.buttons.matching(identifier: "maintenance-recent-record").firstMatch
        reveal(recent, in: app)
        XCTAssertTrue(recent.isHittable)
        recent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(save.waitForExistence(timeout: responseTimeout))
        let expandedWork = app.buttons["Моторное масло"].firstMatch
        if !details.exists {
            reveal(expandedWork, in: app)
            expandedWork.tap()
        }
        XCTAssertTrue(details.waitForExistence(timeout: responseTimeout))
        reveal(details, in: app)
        details.tap()
        reveal(comment, in: app)
        XCTAssertEqual(comment.value as? String, "retained 092")
        app.buttons["Отмена"].firstMatch.tap()
        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(fuel.waitForLabel(matching: "(?s).*[0-9].*л/ч.*", timeout: responseTimeout))
    }

    @MainActor func testMaintenanceNavigationAndReport() {
        let app = launch(appearance: "light", options: ["--telemetry-history-fixture"])
        app.buttons["maintenance-nav"].tap()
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
        XCTAssertTrue(app.buttons["maintenance-add-odometer"].waitForExistence(timeout: responseTimeout))

        let quick = app.buttons["garage-quick-work"]
        reveal(quick, in: app)
        quick.tap()
        let oil = app.buttons["Масло и масляный фильтр"].firstMatch
        XCTAssertTrue(oil.waitForExistence(timeout: responseTimeout))
        oil.tap()
        let filter = app.staticTexts["Масляный фильтр"].firstMatch
        XCTAssertTrue(filter.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "20-Maintenance-Editor")
        app.buttons["maintenance-save-record"].tap()
        XCTAssertTrue(quick.waitForExistence(timeout: responseTimeout))

        reveal(quick, in: app)
        quick.tap()
        app.buttons["Осмотр передних колодок"].firstMatch.tap()
        let findings = app.buttons["Результат и измерения"].firstMatch
        reveal(findings, in: app)
        findings.tap()
        let verdict = app.descendants(matching: .any)["inspection-finding-satisfactory"].firstMatch
        reveal(verdict, in: app)
        verdict.tap()
        let saveInspection = app.buttons["maintenance-save-record"]
        XCTAssertTrue(saveInspection.isHittable)
        saveInspection.tap()
        XCTAssertTrue(saveInspection.wait(for: \.exists, toEqual: false, timeout: responseTimeout))
        let savedInspection = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Передние колодки")).firstMatch
        XCTAssertTrue(savedInspection.waitForExistence(timeout: responseTimeout))

        let addFuel = app.buttons["maintenance-add-fill"].firstMatch
        reveal(addFuel, in: app)
        addFuel.tap()
        let litres = app.textFields["maintenance-fill-litres"]
        XCTAssertTrue(litres.waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "27-Refuel-Editor")
        litres.tap()
        litres.typeText("30")
        let paid = app.textFields["Стоимость, ₽"]
        reveal(paid, in: app)
        paid.tap()
        paid.typeText("2100")
        XCTAssertTrue(app.descendants(matching: .any)["fuel-calculated-field"].firstMatch.exists)
        app.buttons["maintenance-save-fill"].tap()
        XCTAssertTrue(quick.waitForExistence(timeout: responseTimeout))

        let due = app.staticTexts["garage-due"]
        reveal(due, in: app)
        snapshot(app, named: "18-Maintenance-Filled")
        let journal = app.buttons["Журнал"].firstMatch
        reveal(journal, in: app)
        journal.tap()
        XCTAssertTrue(app.staticTexts["maintenance-journal"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "19-Maintenance-Journal")
        app.buttons["В гараж"].tap()
        let fills = app.buttons["Заправки"].firstMatch
        reveal(fills, in: app)
        fills.tap()
        XCTAssertTrue(app.staticTexts["maintenance-fills"].waitForExistence(timeout: responseTimeout))
        snapshot(app, named: "21-Maintenance-Fuel")
        app.buttons["В гараж"].tap()
        let catalog = app.buttons["Каталог"].firstMatch
        reveal(catalog, in: app)
        catalog.tap()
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

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable, element.debugDescription)
    }

    @MainActor func testMonitoringRuleDetailsAndReadOnlyHistory() {
        let app = launch(options: ["--telemetry-history-fixture"])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: responseTimeout))
        let diagnostics = app.buttons["diagnostics-nav"]
        for _ in 0..<7 where !diagnostics.isHittable { app.swipeUp() }
        XCTAssertTrue(diagnostics.isHittable)
        diagnostics.tap()
        let report = app.buttons["vehicle-report"]
        for _ in 0..<8 where !report.isHittable { app.swipeUp() }
        XCTAssertTrue(report.isHittable)
        XCTAssertTrue(app.staticTexts["source-indicator"].firstMatch.isHittable)
        snapshot(app, named: "24-Vehicle-Monitoring")
        let finding = app.buttons["dtc-finding"].firstMatch
        if finding.waitForExistence(timeout: 15) {
            reveal(finding, in: app)
            finding.tap()
            XCTAssertTrue(app.buttons["Закрыть"].waitForExistence(timeout: responseTimeout))
            snapshot(app, named: "29-Diagnostic-Problem")
            app.buttons["Закрыть"].tap()
        }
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

    @MainActor func testOfflineHomeAndDailyTabsWithSavedData() {
        for appearance in ["light", "dark"] {
            let app = launch(appearance: appearance, options: ["--offline-usability-fixture", "-autoConnect", "NO"])
            let saved = app.staticTexts["last-reading-date"].firstMatch
            XCTAssertTrue(saved.waitForExistence(timeout: responseTimeout))
            reveal(saved, in: app)
            XCTAssertFalse(app.staticTexts["coolant-value"].exists)
            snapshot(app, named: appearance == "light" ? "30-Offline-Home-Light" : "31-Offline-Home-Dark")
            app.buttons["history-nav"].tap()
            let trip = app.buttons["recorded-trip"].firstMatch
            XCTAssertTrue(trip.waitForExistence(timeout: responseTimeout))
            snapshot(app, named: appearance == "light" ? "32-Trip-List-Light" : "33-Trip-List-Dark")
            app.buttons["diagnostics-nav"].tap()
            let code = app.buttons["dtc-finding"].firstMatch
            XCTAssertTrue(code.waitForExistence(timeout: responseTimeout))
            reveal(code, in: app)
            snapshot(app, named: appearance == "light" ? "34-Diagnosis-Light" : "35-Diagnosis-Dark")
            app.buttons["maintenance-nav"].tap()
            XCTAssertTrue(app.staticTexts["maintenance-odometer"].waitForExistence(timeout: responseTimeout))
            snapshot(app, named: appearance == "light" ? "36-Garage-Light" : "37-Garage-Dark")
            app.terminate()
        }
    }

    @MainActor func testDailyTabsWithNoSavedData() {
        for appearance in ["light", "dark"] {
            let app = launch(appearance: appearance, options: ["--empty-usability-fixture", "-autoConnect", "NO"])
            XCTAssertTrue(app.buttons["find-adapter"].waitForExistence(timeout: responseTimeout))
            XCTAssertTrue(app.buttons["home-diagnostic-summary"].exists)
            XCTAssertFalse(app.staticTexts["last-reading-date"].exists)
            snapshot(app, named: appearance == "light" ? "38-Empty-Home-Light" : "39-Empty-Home-Dark")
            app.buttons["history-nav"].tap()
            XCTAssertTrue(app.staticTexts["recorded-trips"].waitForExistence(timeout: responseTimeout))
            XCTAssertFalse(app.buttons["recorded-trip"].exists)
            snapshot(app, named: appearance == "light" ? "40-Empty-Trips-Light" : "41-Empty-Trips-Dark")
            app.buttons["diagnostics-nav"].tap()
            XCTAssertTrue(app.staticTexts["monitoring-screen"].waitForExistence(timeout: responseTimeout))
            XCTAssertFalse(app.buttons["dtc-finding"].exists)
            snapshot(app, named: appearance == "light" ? "42-Empty-Diagnosis-Light" : "43-Empty-Diagnosis-Dark")
            app.buttons["maintenance-nav"].tap()
            XCTAssertTrue(app.staticTexts["maintenance-odometer"].waitForExistence(timeout: responseTimeout))
            snapshot(app, named: appearance == "light" ? "44-Empty-Garage-Light" : "45-Empty-Garage-Dark")
            app.terminate()
        }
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
        let retry = app.buttons["retry-connection"]
        XCTAssertTrue(retry.waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(temperature.exists)
        XCTAssertTrue(app.staticTexts["connection-status"].exists)
        snapshot(app, named: "10-Lost-Connection")
    }

    @MainActor func testReconnectReplacesMissingTemperatureWithFreshSample() {
        let app = launch(scenario: "reconnect")
        let value = app.staticTexts["coolant-value"]
        XCTAssertTrue(value.waitForLabel(matching: "[0-9]+ градусов Цельсия", timeout: responseTimeout))
        XCTAssertTrue(value.wait(for: \.exists, toEqual: false, timeout: responseTimeout))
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
        snapshot(app, named: "14-Glance-Fresh")

        app.buttons["glance-fixture-stale"].tap()
        for item in [widget, activity, lock] {
            expect("Нет свежих данных", in: item)
            XCTAssertFalse(item.label.contains("92"))
        }
        snapshot(app, named: "15-Glance-Stale")

        app.buttons["glance-fixture-no-group"].tap()
        expect("Данные недоступны", in: widget)
        expect("92", in: activity)
        expect("92", in: lock)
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
            "--connected-dashboard-fixture",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL",
        ])
        assertConnectedDashboard(app, includingChart: false)
        snapshot(app, named: "12-Dynamic-Type")
    }

    @MainActor func testLargestTextCanScrollToValuesWithNavigationAvailable() {
        let app = launch(appearance: "light", options: [
            "--connected-dashboard-fixture",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForLabel(matching: "92 градусов Цельсия", timeout: responseTimeout))
        let voltage = app.staticTexts["voltage-value"]
        for _ in 0..<5 where !voltage.isHittable { app.swipeUp() }
        XCTAssertTrue(voltage.isHittable)
        assertBottomNavigation(app)
        XCTAssertLessThanOrEqual(voltage.frame.maxY, app.buttons["maintenance-nav"].frame.minY)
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
        let buttons = ["instruments-nav", "history-nav", "diagnostics-nav", "maintenance-nav"].map { app.buttons[$0] }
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
        app.launchArguments = ["--telemetry-history-fixture", "--diagnostic-survey-fixture", "--simulation-scenario", "overheat", "--adapter-list-fixture", "--adapter-waiting-fixture",
                               "--glance-preview-fixture", "--connected-dashboard-fixture", "--offline-usability-fixture", "--empty-usability-fixture"]
        app.launch()
        XCTAssertTrue(app.buttons["find-adapter"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        XCTAssertFalse(app.staticTexts["rpm-value"].exists)
        XCTAssertFalse(app.staticTexts["source-indicator"].exists)
        snapshot(app, named: "Release-Cold-Launch")
    }

    @MainActor func testReleaseUpgradeRetainsPreferences() {
        let app = XCUIApplication()
        app.launchArguments = ["--telemetry-history-fixture", "--diagnostic-survey-fixture", "--simulation-scenario", "overheat", "--adapter-list-fixture", "--adapter-waiting-fixture",
                               "--glance-preview-fixture", "--connected-dashboard-fixture", "--offline-usability-fixture", "--empty-usability-fixture"]
        app.launch()
        XCTAssertTrue(app.buttons["retry-connection"].waitForExistence(timeout: responseTimeout))
        XCTAssertFalse(app.staticTexts["coolant-value"].exists)
        app.buttons["settings-nav"].tap()
        let adapter = app.descendants(matching: .any)["configured-adapter"].firstMatch
        XCTAssertTrue(adapter.waitForExistence(timeout: responseTimeout))
        XCTAssertEqual(adapter.value as? String, "Vgate iCar Pro BLE (CI)")
        let automatic = app.switches["auto-connect"]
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

private extension XCUIElement {
    @MainActor func waitForTemperature(_ degrees: Int, timeout: TimeInterval) -> Bool {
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

    @MainActor func waitForLabelChange(from label: String, timeout: TimeInterval) -> Bool {
        wait(for: NSPredicate(format: "exists == YES AND label != %@", label), timeout: timeout)
    }
}
