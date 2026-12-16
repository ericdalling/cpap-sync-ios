import XCTest

final class NightlyUsageTests: XCTestCase {
    func testFilesBackedPreviewAndExport() throws {
        // Synthetic plain EDF, authored outside the app. Includes idle, counter conflict and noon split.
        let fixture = "MCAgICAgICBTWU5USEVUSUMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgMDEuMDEuMjcxMi4wMC4wMDEyODAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAzMiAgICAgIDg2NDAwICAgNCAgIE1hc2tPbiAgICAgICAgICBNYXNrT2ZmICAgICAgICAgRHVyYXRpb24gICAgICAgIE1hc2tFdmVudHMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIG1pbiAgICAgbWluICAgICBtaW4gICAgICAgICAgICAgLTEgICAgICAtMSAgICAgIC0xICAgICAgLTEgICAgICAxNDQwICAgIDE0NDAgICAgMTQ0MCAgICA4ICAgICAgIC0xICAgICAgLTEgICAgICAtMSAgICAgIC0xICAgICAgMTQ0MCAgICAxNDQwICAgIDE0NDAgICAgOCAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIDIgICAgICAgMiAgICAgICAxICAgICAgIDEgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICC8Av//GAP//1wAAgC8Av//GQP//10AAgD//////////wAAAAAAAP//nAX//wAAAABkBf//oAX//zwAAgAAAP//HgD//x4AAgC8Av//HgP//2IAAgC8Av//HwP//2MAAgC8Av//IAP//2QAAgC8Av//IQP//2UAAgC8Av//IgP//2YAAgC8Av//IwP//2cAAgC8Av//JAP//2gAAgC8Av//JQP//2kAAgC8Av//JgP//2oAAgC8Av//JwP//2sAAgC8Av//KAP//2wAAgC8Av//KQP//20AAgC8Av//KgP//24AAgC8Av//KwP//28AAgC8Av//LAP//3AAAgC8Av//LQP//3EAAgC8Av//LgP//3IAAgC8Av//LwP//3MAAgC8Av//MAP//3QAAgC8Av//MQP//3UAAgC8Av//MgP//3YAAgC8Av//MwP//3cAAgC8Av//NAP//3gAAgC8Av//NQP//3kAAgC8Av//NgP//3oAAgC8Av//NwP//3sAAgA="
        let app = XCUIApplication()
        app.launchEnvironment["CPAP_UI_TEST_STR"] = fixture
        app.launch()
        let first = app.buttons["Choose Files folder"]
        let change = app.buttons["Change Files folder"]
        for _ in 0..<7 {
            if first.isHittable || change.isHittable { break }
            app.swipeUp()
        }
        let choose = first.isHittable ? first : change
        XCTAssertTrue(choose.isHittable)
        choose.tap()
        try openFixtureFolder(app)
        let opener = app.buttons["Open"]
        XCTAssertTrue(opener.waitForExistence(timeout: 8))
        opener.tap()
        let nightly = app.staticTexts["Nightly usage"]
        for _ in 0..<7 {
            if nightly.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(nightly.isHittable)
        nightly.tap()
        XCTAssertTrue(app.staticTexts["2027-02-01"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["123 min"].exists)
        try save(app)
        let month = app.buttons["30 nights"]
        for _ in 0..<24 {
            if month.isHittable { break }
            app.swipeDown()
        }
        XCTAssertTrue(month.isHittable)
        month.tap()
        try save(app)
    }

    private func openFixtureFolder(_ app: XCUIApplication) throws {
        // Files may restore a previous location. Walk back to the Browse root
        // only as far as necessary; never depend on a sleep or screen coordinates.
        if app.navigationBars["Synthetic CPAP Backup"].exists { return }
        for _ in 0..<5 {
            let folder = app.staticTexts["Synthetic CPAP Backup"]
            if folder.isHittable { folder.tap(); return }
            let container = app.staticTexts["CPAP Sync"]
            if container.isHittable { container.tap(); continue }
            let local = app.staticTexts["On My iPhone"]
            if local.isHittable { local.tap(); continue }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.isHittable && !["Open", "Save", "Cancel", "Close"].contains(back.label) {
                back.tap()
            } else {
                let browse = app.buttons["Browse"]
                if browse.isHittable { browse.tap() }
            }
        }
        let folder = app.staticTexts["Synthetic CPAP Backup"]
        guard folder.waitForExistence(timeout: 8), folder.isHittable else {
            XCTFail("Could not locate the synthetic backup in On My iPhone.")
            throw CocoaError(.fileNoSuchFile)
        }
        folder.tap()
    }

    private func save(_ app: XCUIApplication) throws {
        let export = app.buttons["Save summary CSV"]
        for _ in 0..<28 {
            if export.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(export.isHittable)
        export.tap()
        let save = app.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        try openFixtureFolder(app)
        save.tap()
        let replace = app.buttons["Replace"]
        if replace.waitForExistence(timeout: 2) { replace.tap() }
        XCTAssertTrue(app.navigationBars["Nightly usage"].waitForExistence(timeout: 8))
    }
}
