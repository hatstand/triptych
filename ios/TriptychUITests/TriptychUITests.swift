import XCTest

@MainActor
final class TriptychUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - 1. Offline Trips List, Trip Detail Timeline & Journey Expansion

    func testOfflineTripsListAndTimelineJourneyExpansion() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--seed-demo-offline"]
        app.launch()

        // Trips list renders immediately from local SQLite
        let tripsScroll = app.scrollViews["trips.scrollView"]
        XCTAssertTrue(tripsScroll.waitForExistence(timeout: 8))

        // Verify offline status indicator and featured ongoing trip
        XCTAssertTrue(app.buttons["trips.offlineSyncBanner"].waitForExistence(timeout: 5))
        let japanCard = app.buttons["trip.card.trip-ongoing-japan"]
        XCTAssertTrue(japanCard.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Japan Autumn"].exists)

        // Verify upcoming trip card appears
        XCTAssertTrue(app.buttons["trip.card.trip-upcoming-lisbon"].exists || app.staticTexts["Lisbon Long Weekend"].exists)

        // Open ongoing Japan trip
        japanCard.tap()
        let scrollView = app.scrollViews["tripDetail.scrollView"]
        XCTAssertTrue(scrollView.waitForExistence(timeout: 8))

        // Scroll up to Day 1 to inspect connecting journey + hero photo credit
        let journeyToggle = app.buttons["journey.toggle.journey-res-jp-flight-1-res-jp-flight-2"]
        for _ in 0..<6 {
            if journeyToggle.exists && journeyToggle.isHittable {
                break
            }
            scrollView.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(journeyToggle.waitForExistence(timeout: 5), "Connecting journey should appear on Day 1")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Airport change")).firstMatch.exists)

        // Tap journey to expand legs
        journeyToggle.tap()
        XCTAssertTrue(app.staticTexts["BA 452 MAN → LHR"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["JL 44 LGW → NRT"].waitForExistence(timeout: 5))
    }

    // MARK: - 2. Offline Reservation Edit + Pending Sync Badge + Performance Diagnostics

    func testOfflineReservationEditAndPendingSyncIndicator() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--seed-demo-offline"]
        app.launch()

        let tripsScroll = app.scrollViews["trips.scrollView"]
        XCTAssertTrue(tripsScroll.waitForExistence(timeout: 8))

        let lisbonCard = app.buttons["trip.card.trip-upcoming-lisbon"]
        if !lisbonCard.waitForExistence(timeout: 4) || !lisbonCard.isHittable {
            tripsScroll.swipeUp()
        }
        XCTAssertTrue(lisbonCard.waitForExistence(timeout: 5))
        lisbonCard.tap()

        let detailScroll = app.scrollViews["tripDetail.scrollView"]
        XCTAssertTrue(detailScroll.waitForExistence(timeout: 8))

        // Edit the TAP flight offline
        let editButton = app.buttons["reservation.edit.res-lis-1"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5))
        editButton.tap()

        let titleField = app.textFields["editor.titleField"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        titleField.tap()
        titleField.typeText(" Updated")

        let saveButton = app.buttons["editor.saveButton"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        saveButton.tap()

        // Verify instant optimistic update and pending sync indicator
        XCTAssertTrue(app.staticTexts["TP 1353 LHR → LIS Updated"].waitForExistence(timeout: 5))
        let syncBadge = app.buttons["tripDetail.syncBadge"]
        XCTAssertTrue(syncBadge.waitForExistence(timeout: 5))
        XCTAssertTrue(syncBadge.label.contains("1 pending") || app.staticTexts["1 pending"].exists)

        // Navigate back to Trips and inspect Settings -> App Settings -> Performance Diagnostics
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(tripsScroll.waitForExistence(timeout: 6))

        let settingsButton = app.buttons["trips.settingsButton"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.tap()

        let appSettingsButton = app.buttons["settings.appSettingsButton"]
        XCTAssertTrue(appSettingsButton.waitForExistence(timeout: 5))
        appSettingsButton.tap()

        let perfButton = app.buttons["appSettings.performanceDiagnosticsButton"]
        XCTAssertTrue(perfButton.waitForExistence(timeout: 5))
        perfButton.tap()

        XCTAssertTrue(app.staticTexts["Cold Launch Milestones"].waitForExistence(timeout: 5))
    }

    // MARK: - 2b. App Settings Theme Toggle & Persistence

    func testAppSettingsThemeToggleAndPersistence() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--seed-demo-offline"]
        app.launch()

        let tripsScroll = app.scrollViews["trips.scrollView"]
        XCTAssertTrue(tripsScroll.waitForExistence(timeout: 8))

        // Open Settings -> App Settings
        let settingsButton = app.buttons["trips.settingsButton"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.tap()

        let appSettingsButton = app.buttons["settings.appSettingsButton"]
        XCTAssertTrue(appSettingsButton.waitForExistence(timeout: 5))
        appSettingsButton.tap()

        let systemTile = app.buttons["appSettings.theme.system"]
        let lightTile = app.buttons["appSettings.theme.light"]
        let darkTile = app.buttons["appSettings.theme.dark"]
        XCTAssertTrue(systemTile.waitForExistence(timeout: 5))
        XCTAssertTrue(lightTile.exists)
        XCTAssertTrue(darkTile.exists)
        XCTAssertTrue(app.staticTexts["appSettings.versionFooter"].exists)

        // Select Dark and verify selection state
        darkTile.tap()
        XCTAssertTrue(darkTile.isSelected)
        XCTAssertFalse(lightTile.isSelected)

        // Relaunch and confirm Dark persisted
        app.terminate()
        app.launchArguments = ["--simulate-offline"]
        app.launch()

        XCTAssertTrue(app.scrollViews["trips.scrollView"].waitForExistence(timeout: 8))
        app.buttons["trips.settingsButton"].tap()
        let appSettingsAfterRelaunch = app.buttons["settings.appSettingsButton"]
        XCTAssertTrue(appSettingsAfterRelaunch.waitForExistence(timeout: 5))
        appSettingsAfterRelaunch.tap()

        let darkTileAfterRelaunch = app.buttons["appSettings.theme.dark"]
        XCTAssertTrue(darkTileAfterRelaunch.waitForExistence(timeout: 5))
        XCTAssertTrue(darkTileAfterRelaunch.isSelected)

        // Switch to Light, then reset back to System
        app.buttons["appSettings.theme.light"].tap()
        XCTAssertTrue(app.buttons["appSettings.theme.light"].isSelected)

        app.buttons["appSettings.theme.system"].tap()
        XCTAssertTrue(app.buttons["appSettings.theme.system"].isSelected)
    }

    // MARK: - 3. Ongoing Trip Cold-Restart Auto-Reopen & Scroll to Today

    func testOngoingTripColdRestartAutoReopenAndClearOnBack() throws {
        // Launch 1: Seed ongoing 14-day trip with last_viewed_trip_id already pointing to it
        let app = XCUIApplication()
        app.launchArguments = ["--seed-last-viewed-ongoing", "--simulate-offline"]
        app.launch()

        // Should automatically reopen the ongoing trip AND scroll to Today's badge
        let scrollView = app.scrollViews["tripDetail.scrollView"]
        XCTAssertTrue(scrollView.waitForExistence(timeout: 8))
        let todayBadge = app.staticTexts["timeline.todayBadge"]
        XCTAssertTrue(todayBadge.waitForExistence(timeout: 6), "Auto-reopened ongoing trip should scroll to Today")
        let visiblePredicate = NSPredicate(format: "isHittable == true")
        let exp = XCTNSPredicateExpectation(predicate: visiblePredicate, object: todayBadge)
        let waitResult = XCTWaiter.wait(for: [exp], timeout: 4.0)
        XCTAssertEqual(
            waitResult,
            .completed,
            "Today badge should be visible in viewport after auto-scroll (badgeFrame=\(todayBadge.frame), scrollFrame=\(scrollView.frame), tsukijiFrame=\(app.staticTexts["Tsukiji Outer Market Tour"].frame))"
        )

        // Launch 2: Cold restart preserving persisted SQLite state (no --seed flag!)
        app.terminate()
        app.launchArguments = ["--simulate-offline"]
        app.launch()

        // Must still auto-reopen the ongoing trip and land on Today
        let scrollView2 = app.scrollViews["tripDetail.scrollView"]
        XCTAssertTrue(scrollView2.waitForExistence(timeout: 8))
        let todayBadgeAfterRestart = app.staticTexts["timeline.todayBadge"]
        XCTAssertTrue(todayBadgeAfterRestart.waitForExistence(timeout: 6))
        let exp2 = XCTNSPredicateExpectation(predicate: visiblePredicate, object: todayBadgeAfterRestart)
        XCTAssertEqual(
            XCTWaiter.wait(for: [exp2], timeout: 4.0),
            .completed,
            "Today badge should be visible after cold restart (badgeFrame=\(todayBadgeAfterRestart.frame), scrollFrame=\(scrollView2.frame))"
        )

        // Navigate back to Trips list -> clears last_viewed_trip_id
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.scrollViews["trips.scrollView"].waitForExistence(timeout: 6))
        // Allow async SQLite write (<1ms) to flush before terminating
        Thread.sleep(forTimeInterval: 0.4)

        // Launch 3: Cold restart after navigating back -> must stay on Trips list!
        app.terminate()
        app.launchArguments = ["--simulate-offline"]
        app.launch()

        XCTAssertTrue(app.scrollViews["trips.scrollView"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.scrollViews["tripDetail.scrollView"].exists, "App must NOT reopen trip after user navigated back to Trips list")
    }

    // MARK: - 3b. Search Matches Reservation & Jumps Directly to Item

    func testSearchMatchesReservationAndJumpsToItem() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--seed-demo-offline"]
        app.launch()

        let tripsScroll = app.scrollViews["trips.scrollView"]
        XCTAssertTrue(tripsScroll.waitForExistence(timeout: 8))

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        searchField.tap()
        searchField.typeText("Nozomi")

        // Search result should display the matched reservation row inside Japan Autumn
        let matchRow = app.buttons["search.match.trip-ongoing-japan.res-jp-day-7"]
        XCTAssertTrue(matchRow.waitForExistence(timeout: 5), "Matching reservation row should appear in search results")
        matchRow.tap()

        // Should open TripDetailView and jump directly to Nozomi 23
        let detailScroll = app.scrollViews["tripDetail.scrollView"]
        XCTAssertTrue(detailScroll.waitForExistence(timeout: 8))
        let targetCard = app.staticTexts["Nozomi 23 Tokyo → Kyoto"]
        XCTAssertTrue(targetCard.waitForExistence(timeout: 5))
        let visiblePredicate = NSPredicate(format: "isHittable == true")
        let exp = XCTNSPredicateExpectation(predicate: visiblePredicate, object: targetCard)
        XCTAssertEqual(XCTWaiter.wait(for: [exp], timeout: 4.0), .completed, "Matched reservation should be scrolled into view")
    }

    // MARK: - 4. Launch & Scroll Performance Metrics

    func testLaunchPerformanceMetric() throws {
        let options = XCTMeasureOptions()
        options.iterationCount = 2
        measure(metrics: [XCTApplicationLaunchMetric()], options: options) {
            let app = XCUIApplication()
            app.launchArguments = ["--seed-demo-offline"]
            app.launch()
            _ = app.scrollViews["trips.scrollView"].waitForExistence(timeout: 10)
        }
    }

    func testTimelineScrollPerformanceMetric() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--seed-last-viewed-ongoing", "--simulate-offline"]
        app.launch()

        let scrollView = app.scrollViews["tripDetail.scrollView"]
        XCTAssertTrue(scrollView.waitForExistence(timeout: 8))

        let options = XCTMeasureOptions()
        options.iterationCount = 2
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric], options: options) {
            scrollView.swipeUp(velocity: .fast)
            scrollView.swipeDown(velocity: .fast)
        }
    }
}
