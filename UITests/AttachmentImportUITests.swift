import XCTest

#if DEBUG
final class AttachmentImportUITests: XCTestCase {
    @MainActor func testAttachmentImportBlocksSaveAndCancelRetainsPreviousPhoto() {
        let app = XCUIApplication()
        app.launchArguments = ["--telemetry-history-fixture", "--slow-attachment-fixture"]
        app.launch()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: 40))
        app.buttons["maintenance-nav"].tap()
        let quickWork = app.buttons["garage-quick-work"]
        XCTAssertTrue(quickWork.waitForExistence(timeout: 40))
        quickWork.tap()
        app.buttons["Масло и масляный фильтр"].firstMatch.tap()

        let attachments = app.buttons["Фото и чеки"].firstMatch
        let importButton = app.buttons["Добавить файл"].firstMatch
        reveal(attachments, in: app)
        attachments.tap()
        reveal(importButton, in: app)
        importButton.tap()

        let save = app.buttons["maintenance-save-record"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 15))
        let complete = app.buttons["maintenance-complete-file-fixture"]
        reveal(complete, in: app)
        complete.tap()
        let photo = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Фото 1.jpg")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        let loaded = XCTAttachment(screenshot: app.screenshot())
        loaded.name = "49-Attachment-Imported"
        loaded.lifetime = .keepAlways
        add(loaded)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 15))

        reveal(importButton, in: app)
        importButton.tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 15))
        let cancel = app.buttons["maintenance-cancel-file"]
        reveal(cancel, in: app)
        cancel.tap()
        XCTAssertTrue(photo.exists)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        save.tap()
        XCTAssertTrue(save.wait(for: \.exists, toEqual: false, timeout: 40))

        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: 40))
        app.buttons["maintenance-nav"].tap()
        let record = app.buttons.matching(identifier: "maintenance-recent-record").firstMatch
        reveal(record, in: app)
        XCTAssertTrue(record.label.contains("Моторное масло"))
        record.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(save.waitForExistence(timeout: 30), app.debugDescription)
        reveal(attachments, in: app)
        attachments.tap()
        reveal(photo, in: app)
        XCTAssertTrue(photo.exists)
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable, element.debugDescription)
    }
}
#endif
