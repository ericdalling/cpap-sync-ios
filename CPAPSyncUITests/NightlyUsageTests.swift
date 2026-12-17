import XCTest

final class NightlyUsageTests: XCTestCase {
    func testFilesBackedPreviewAndExport() throws {
        // Synthetic plain EDF, authored outside the app. Includes idle, counter conflict and noon split.
        let fixture = "MCAgICAgICBTWU5USEVUSUMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgMDEuMDEuMjcxMi4wMC4wMDEyODAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAzMiAgICAgIDg2NDAwICAgNCAgIE1hc2tPbiAgICAgICAgICBNYXNrT2ZmICAgICAgICAgRHVyYXRpb24gICAgICAgIE1hc2tFdmVudHMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIG1pbiAgICAgbWluICAgICBtaW4gICAgICAgICAgICAgLTEgICAgICAtMSAgICAgIC0xICAgICAgLTEgICAgICAxNDQwICAgIDE0NDAgICAgMTQ0MCAgICA4ICAgICAgIC0xICAgICAgLTEgICAgICAtMSAgICAgIC0xICAgICAgMTQ0MCAgICAxNDQwICAgIDE0NDAgICAgOCAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIDIgICAgICAgMiAgICAgICAxICAgICAgIDEgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICC8Av//GAP//1wAAgC8Av//GQP//10AAgD//////////wAAAAAAAP//nAX//wAAAABkBf//oAX//zwAAgAAAP//HgD//x4AAgC8Av//HgP//2IAAgC8Av//HwP//2MAAgC8Av//IAP//2QAAgC8Av//IQP//2UAAgC8Av//IgP//2YAAgC8Av//IwP//2cAAgC8Av//JAP//2gAAgC8Av//JQP//2kAAgC8Av//JgP//2oAAgC8Av//JwP//2sAAgC8Av//KAP//2wAAgC8Av//KQP//20AAgC8Av//KgP//24AAgC8Av//KwP//28AAgC8Av//LAP//3AAAgC8Av//LQP//3EAAgC8Av//LgP//3IAAgC8Av//LwP//3MAAgC8Av//MAP//3QAAgC8Av//MQP//3UAAgC8Av//MgP//3YAAgC8Av//MwP//3cAAgC8Av//NAP//3gAAgC8Av//NQP//3kAAgC8Av//NgP//3oAAgC8Av//NwP//3sAAgA="
        let app = XCUIApplication()
        app.launchEnvironment["CPAP_UI_TEST_STR"] = fixture
        app.launch()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", "Simulator fixture ready.")).firstMatch.waitForExistence(timeout: 12), app.debugDescription)
        let first = app.buttons["Choose Files folder"]
        let change = app.buttons["Change Files folder"]
        for _ in 0..<7 {
            if first.isHittable || change.isHittable { break }
            app.swipeUp()
        }
        let choose = first.isHittable ? first : change
        XCTAssertTrue(choose.isHittable)
        choose.tap()
        let picker = app.buttons.matching(NSPredicate(format:
            "identifier BEGINSWITH %@ OR label IN %@", "DOC.", ["Browse", "Cancel", "Open"])).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 30), "The system Files picker did not appear.")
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
        try save(app, count: 7)
        let month = app.buttons["30 nights"]
        for _ in 0..<24 {
            if month.isHittable { break }
            app.swipeDown()
        }
        XCTAssertTrue(month.isHittable)
        month.tap()
        try save(app, count: 30)
    }

    private func openFixtureFolder(_ app: XCUIApplication) throws {
        // Files may open on Recents, Browse, or the last chosen folder.
        // Restrict folder matches to collection content rather than tapping a
        // similarly named navigation title (not a location).
        func item(_ prefix: String) -> XCUIElement? {
            let match = NSPredicate(format: "label BEGINSWITH[c] %@", prefix)
            let types: [XCUIElement.ElementType] = [.cell, .button, .staticText, .other]
            for kind in types {
                for root in [app.collectionViews, app.tables] {
                    let elements = root.descendants(matching: kind).matching(match)
                    for element in elements.allElementsBoundByIndex where element.isHittable {
                        return element
                    }
                }
            }
            return nil
        }
        for _ in 0..<10 {
            if app.navigationBars["Synthetic CPAP Backup"].exists { return }
            if let folder = item("Synthetic CPAP Backup") { folder.tap(); return }
            if let container = item("CPAP Sync") { container.tap(); continue }
            if let location = item("On My iPhone") {
                location.tap()
                continue
            }
            if let location = app.cells.containing(.staticText, identifier: "On My iPhone").allElementsBoundByIndex.first(where: { $0.isHittable }) {
                location.tap()
                continue
            }
            let back = app.buttons["DOC.navBarButton.backInHistory"]
            if back.exists && back.isHittable { back.tap(); continue }
            let browse = app.buttons["Browse"]
            if browse.exists && browse.isHittable { browse.tap(); continue }
            _ = app.staticTexts["Synthetic CPAP Backup"].waitForExistence(timeout: 2)
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Files picker at fixture discovery failure"
        shot.lifetime = .keepAlways
        add(shot)
        XCTFail("Could not locate synthetic Files backup. Picker hierarchy: \(app.debugDescription)")
        throw CocoaError(.fileNoSuchFile)
    }

    private func save(_ app: XCUIApplication, count: Int) throws {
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
        // This is the actual file reopened from the selected Files directory.
        // Compare its bytes here, independently of the Swift reader and renderer.
        let readback = app.staticTexts["simulatorCSVReadback"]
        for _ in 0..<25 {
            if readback.exists { break }
            app.swipeDown()
        }
        let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", ""), object: readback)
        XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 12), .completed)
        let verified = try XCTUnwrap(readback.value as? String)
        let bytes = try XCTUnwrap(Data(base64Encoded: verified), verified)
        XCTAssertEqual(bytes, Data(expectedCSV(count).utf8))
        print("Reopened Files export: \(count) dates, values, coverage and order match synthetic source.")
    }
    private func expectedCSV(_ count: Int) -> String {
        let records = (0..<32).reversed().prefix(count).map { day -> String in
            let date = day == 31 ? "2027-02-01" : String(format: "2027-01-%02d", day + 1)
            let result: (String, String)
            switch day {
            case 2: result = ("0", "complete")
            case 3: result = ("", "partial")
            case 4: result = ("60", "complete")
            case 5: result = ("30", "complete")
            default: result = (String(92 + day), "complete")
            }
            return "\(date),\(result.0),\(result.1)\n"
        }
        return "therapy_date,usage_minutes,coverage_status\n" + records.joined()
    }
}
