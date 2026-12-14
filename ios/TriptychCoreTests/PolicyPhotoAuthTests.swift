import Foundation
import XCTest
@testable import TriptychCore

final class PolicyPhotoAuthTests: XCTestCase {
    // MARK: - OngoingTripPolicy

    func testOngoingTripUsesTripActiveTimeZone() {
        // 2026-06-10 22:30 UTC is still June 10 in London (23:30 BST) / UTC,
        // but already June 11 07:30 in Tokyo (UTC+9)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 22, minute: 30))!

        let tokyoTrip = Trip(
            id: "t-jp",
            owner: "u1",
            name: "Tokyo",
            reservations: [
                Reservation(
                    id: "r1",
                    kind: .activity,
                    title: "Morning Walk",
                    startLocal: LocalDateTime(year: 2026, month: 6, day: 11, hour: 9, minute: 0),
                    startTz: "Asia/Tokyo"
                ),
                Reservation(
                    id: "r2",
                    kind: .activity,
                    title: "Evening Dinner",
                    startLocal: LocalDateTime(year: 2026, month: 6, day: 14, hour: 19, minute: 0),
                    startTz: "Asia/Tokyo"
                ),
            ]
        )

        // Device in San Francisco (still June 10 afternoon) must still recognize Tokyo trip as ongoing!
        let sfTZ = TimeZone(identifier: "America/Los_Angeles")!
        XCTAssertTrue(OngoingTripPolicy.isOngoing(trip: tokyoTrip, now: now, deviceTimeZone: sfTZ))
        XCTAssertEqual(OngoingTripPolicy.today(for: tokyoTrip, now: now, deviceTimeZone: sfTZ), LocalDate(year: 2026, month: 6, day: 11))
    }

    func testScrollTargetSelectsTodayOrNextUpcomingDayOnGapDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 10, minute: 0))!
        let utc = TimeZone(secondsFromGMT: 0)!

        let day10 = LocalDate(year: 2026, month: 7, day: 10)
        let day12 = LocalDate(year: 2026, month: 7, day: 12)
        let day14 = LocalDate(year: 2026, month: 7, day: 14)

        let trip = Trip(id: "t1", owner: "u1", name: "Gap Trip", reservations: [
            Reservation(id: "r1", kind: .activity, title: "Day 10", startLocal: LocalDateTime(date: day10, hour: 10, minute: 0), startTz: "UTC"),
            Reservation(id: "r2", kind: .activity, title: "Day 14", startLocal: LocalDateTime(date: day14, hour: 10, minute: 0), startTz: "UTC"),
        ])

        // Gap day (July 12 not in days) -> selects first day >= today (July 14)
        let gapDays = [TimelineDay(date: day10, items: []), TimelineDay(date: day14, items: [])]
        XCTAssertEqual(OngoingTripPolicy.scrollTargetDay(days: gapDays, trip: trip, now: now, deviceTimeZone: utc), day14)

        // Exact day present -> selects July 12
        let exactDays = [TimelineDay(date: day10, items: []), TimelineDay(date: day12, items: []), TimelineDay(date: day14, items: [])]
        XCTAssertEqual(OngoingTripPolicy.scrollTargetDay(days: exactDays, trip: trip, now: now, deviceTimeZone: utc), day12)
    }

    func testAutoReopenRespectsClearedLastViewedTripIdAndOngoingStatus() {
        let now = Date()
        let demo = SeededFixtures.demoSnapshot(now: now)

        // When lastViewedTripId is nil (navigated back), never auto-reopen
        XCTAssertNil(OngoingTripPolicy.tripToAutoReopen(lastViewedTripId: nil, trips: demo.trips, now: now))

        // When lastViewedTripId is the ongoing trip, auto-reopen it
        let opened = OngoingTripPolicy.tripToAutoReopen(lastViewedTripId: SeededFixtures.ongoingTripId, trips: demo.trips, now: now)
        XCTAssertEqual(opened?.trip.id, SeededFixtures.ongoingTripId)

        // When lastViewedTripId is a past or future trip, do not auto-reopen
        XCTAssertNil(OngoingTripPolicy.tripToAutoReopen(lastViewedTripId: SeededFixtures.pastTripId, trips: demo.trips, now: now))
        XCTAssertNil(OngoingTripPolicy.tripToAutoReopen(lastViewedTripId: SeededFixtures.upcomingTripId, trips: demo.trips, now: now))
    }

    // MARK: - TripPhoto.subjectFocus Parity with models.py:Photo.position

    func testPhotoSubjectFocusParity() {
        let noSubject = TripPhoto(file: "a.jpg", pageUrl: "https://example.com", version: "v1")
        let defaultFocus = noSubject.subjectFocus(frameAspect: 2.5)
        XCTAssertEqual(defaultFocus.cssPosition, "50% 35%")
        XCTAssertEqual(defaultFocus.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(defaultFocus.y, 0.35, accuracy: 0.001)

        // Wide photo (aspect 2.0) in square frame (1.0) -> horizontal crop, seen = 0.5
        // subject [0.6, 0.2, 0.9, 0.8] -> center = 0.75, start = 0.5, clamped = 0.5, 0.5/0.5 = 100.0%
        let wide = TripPhoto(file: "b.jpg", pageUrl: "https://example.com", version: "v1", aspect: 2.0, subject: [0.6, 0.2, 0.9, 0.8])
        let wideFocus = wide.subjectFocus(frameAspect: 1.0)
        XCTAssertEqual(wideFocus.cssPosition, "100.0% 50%")
        XCTAssertEqual(wideFocus.x, 1.0, accuracy: 0.001)
        XCTAssertEqual(wideFocus.y, 0.5, accuracy: 0.001)

        // Landscape photo (aspect 1.5) in hero banner (2.5) -> vertical crop, seen = 1.5/2.5 = 0.6
        // subject taller than seen [0.3, 0.1, 0.7, 0.85] (height 0.75 > 0.6) -> keeps top (start = 0.1)
        // ratio = 0.1 / (1 - 0.6) = 0.25 -> 25.0%
        let tower = TripPhoto(file: "c.jpg", pageUrl: "https://example.com", version: "v1", aspect: 1.5, subject: [0.3, 0.1, 0.7, 0.85])
        let towerFocus = tower.subjectFocus(frameAspect: 2.5)
        XCTAssertEqual(towerFocus.cssPosition, "50% 25.0%")
        XCTAssertEqual(towerFocus.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(towerFocus.y, 0.25, accuracy: 0.001)
    }

    // MARK: - Origin-Scoped Keychain & ServerOrigin

    func testOriginScopedTokenIsolation() throws {
        let store = InMemoryTokenStore()
        let prod = URL(string: "https://triptych.purplehatstands.com")!
        let prodExplicitPort = URL(string: "https://triptych.purplehatstands.com:443/trips")!
        let staging = URL(string: "https://staging.purplehatstands.com")!
        let localPort = URL(string: "http://localhost:8000")!
        let localOtherPort = URL(string: "http://localhost:8001")!

        try store.saveToken("prod-secret", forServerURL: prod)
        try store.saveToken("local-8000", forServerURL: localPort)

        XCTAssertEqual(store.token(forServerURL: prodExplicitPort), "prod-secret", "Default port :443 normalizes to same origin")
        XCTAssertNil(store.token(forServerURL: staging), "Different host must never receive prod token")
        XCTAssertEqual(store.token(forServerURL: localPort), "local-8000")
        XCTAssertNil(store.token(forServerURL: localOtherPort), "Different port must never share token")
    }

    // MARK: - WebAuthn Base64URL JSON Contract

    func testWebAuthnBase64URLEncodingAndPayloads() {
        // Bytes containing +, /, and padding = in standard base64: 0xFB, 0xFF, 0xFE -> "+//+" -> "-__-" (Wait: 0xFB, 0xEF, 0xBE -> "++++", 0xFF -> "/w==")
        let sampleBytes = Data([0xFB, 0xFF, 0xFE, 0x01])
        let b64url = sampleBytes.base64URLEncodedString()
        XCTAssertFalse(b64url.contains("+"))
        XCTAssertFalse(b64url.contains("/"))
        XCTAssertFalse(b64url.contains("="))
        XCTAssertEqual(Data(base64URLEncoded: b64url), sampleBytes)

        let loginWithHandle = WebAuthnPayloadBuilder.loginAssertionPayload(
            credentialID: Data([1, 2, 3, 4]),
            rawClientDataJSON: Data("{\"type\":\"webauthn.get\"}".utf8),
            rawAuthenticatorData: Data([0xAA, 0xBB]),
            signature: Data([0xCC, 0xDD, 0xEE]),
            userID: Data([0x10, 0x20])
        )
        XCTAssertEqual(loginWithHandle["type"] as? String, "public-key")
        XCTAssertEqual(loginWithHandle["id"] as? String, loginWithHandle["rawId"] as? String)
        let resp = loginWithHandle["response"] as? [String: Any]
        XCTAssertEqual(resp?["userHandle"] as? String, Data([0x10, 0x20]).base64URLEncodedString())

        let loginEmptyHandle = WebAuthnPayloadBuilder.loginAssertionPayload(
            credentialID: Data([1, 2]),
            rawClientDataJSON: Data([3]),
            rawAuthenticatorData: Data([4]),
            signature: Data([5]),
            userID: Data()
        )
        let emptyResp = loginEmptyHandle["response"] as? [String: Any]
        XCTAssertTrue(emptyResp?["userHandle"] is NSNull, "Empty userID must serialize as null")

        let reg = WebAuthnPayloadBuilder.registrationAttestationPayload(
            credentialID: Data([9, 8, 7]),
            rawClientDataJSON: Data([1]),
            rawAttestationObject: Data([2, 3])
        )
        XCTAssertEqual(reg["type"] as? String, "public-key")
        let regResp = reg["response"] as? [String: Any]
        XCTAssertEqual(regResp?["transports"] as? [String], ["internal"])
        XCTAssertEqual(regResp?["attestationObject"] as? String, Data([2, 3]).base64URLEncodedString())
    }

    func testWebAuthnRPValidatorAllowsExactAndSubdomainAndRejectsPhishingHosts() {
        let apex = URL(string: "https://purplehatstands.com")!
        let subdomain = URL(string: "https://triptych.purplehatstands.com")!
        let deepSub = URL(string: "https://a.b.PURPLEHATSTANDS.COM")!
        let phishingEvil = URL(string: "https://evil.example")!
        let phishingSuffix = URL(string: "https://notpurplehatstands.com")!
        let insecureRemote = URL(string: "http://triptych.purplehatstands.com")!
        let localDebug = URL(string: "http://localhost:8000")!

        XCTAssertNoThrow(try WebAuthnRPValidator.validate(rpId: "purplehatstands.com", serverURL: apex))
        XCTAssertNoThrow(try WebAuthnRPValidator.validate(rpId: "purplehatstands.com", serverURL: subdomain))
        XCTAssertNoThrow(try WebAuthnRPValidator.validate(rpId: "PurpleHatStands.com", serverURL: deepSub))
        XCTAssertNoThrow(try WebAuthnRPValidator.validate(rpId: "localhost", serverURL: localDebug))

        XCTAssertThrowsError(try WebAuthnRPValidator.validate(rpId: "purplehatstands.com", serverURL: phishingEvil))
        XCTAssertThrowsError(try WebAuthnRPValidator.validate(rpId: "purplehatstands.com", serverURL: phishingSuffix))
        XCTAssertThrowsError(try WebAuthnRPValidator.validate(rpId: "purplehatstands.com", serverURL: insecureRemote))
        XCTAssertThrowsError(try WebAuthnRPValidator.validate(rpId: "", serverURL: subdomain))
        XCTAssertThrowsError(try WebAuthnRPValidator.validate(rpId: ".purplehatstands.com", serverURL: subdomain))
    }

    func testMultipartFilenameEscapingAndUploadBodyCleanup() throws {
        let evilName = "trip \"2026\"\\evil\r\nX-Injected: yes café.pdf"
        let params = MultipartHeaderEncoding.contentDispositionFilenameParameters(for: evilName)
        XCTAssertFalse(params.contains("\r"), "CR must be stripped from multipart header")
        XCTAssertFalse(params.contains("\n"), "LF must be stripped from multipart header")
        XCTAssertTrue(params.contains(#"filename="trip \"2026\"\\evilX-Injected: yes café.pdf""#))
        XCTAssertTrue(params.contains("filename*=UTF-8''"), "RFC 5987 filename* must be present")
        XCTAssertTrue(params.contains("%C3%A9.pdf"), "UTF-8 bytes must be percent-encoded in filename*")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("triptych-stage-clean-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stager = ShareUploadStager(baseDirectoryURL: tempDir)
        let manifest = try stager.stageFile(
            data: Data("hello".utf8),
            filename: evilName,
            contentType: "application/pdf",
            notify: false
        )
        let (_, bodyURL) = try stager.prepareBackgroundUploadRequest(
            manifest: manifest,
            serverURL: URL(string: "https://triptych.example.com")!,
            bearerToken: "tok"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: bodyURL.path))
        let bodyString = String(decoding: try Data(contentsOf: bodyURL), as: UTF8.self)
        XCTAssertFalse(bodyString.contains("\r\nX-Injected:"), "Header injection must be prevented in staged multipart body")

        stager.removeAllFiles(uploadId: manifest.uploadId, fileRelPath: manifest.fileRelPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyURL.path), ".uploadbody must be deleted by removeAllFiles")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stager.fileURL(forRelPath: manifest.fileRelPath!).path))
        XCTAssertTrue(stager.listStagedManifests().isEmpty)
    }

    // MARK: - PerfMonitor

    func testPerfMonitorRollingStatsAndMilestones() {
        let monitor = PerfMonitor()
        monitor.markLaunchStart()
        monitor.recordLaunchMilestone(.dbReady)
        monitor.record(category: .sqliteQuery, durationMs: 1.0)
        monitor.record(category: .sqliteQuery, durationMs: 2.0)
        monitor.record(category: .sqliteQuery, durationMs: 5.0)
        monitor.recordImageCacheHit()
        monitor.recordImageCacheHit()
        monitor.recordImageCacheMiss()

        let snap = monitor.snapshot()
        XCTAssertNotNil(snap.launchMilestonesMs[.appInit])
        XCTAssertNotNil(snap.launchMilestonesMs[.dbReady])
        let stats = snap.categoryStats[.sqliteQuery]
        XCTAssertEqual(stats?.count, 3)
        XCTAssertEqual(stats?.minMs, 1.0)
        XCTAssertEqual(stats?.maxMs, 5.0)
        XCTAssertEqual(snap.imageCacheHitRate, 2.0 / 3.0, accuracy: 0.001)
    }

    // MARK: - ThemePreferenceStore

    func testThemePreferenceStoreDefaultsAndRoundTrip() {
        let suiteName = "com.davidsansome.triptych.tests.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ThemePreferenceStore(suiteName: suiteName)
        XCTAssertEqual(store.currentPreference, .system)

        for pref in AppThemePreference.allCases {
            store.setPreference(pref)
            XCTAssertEqual(store.currentPreference, pref)
        }

        // Corrupted/unknown stored value should fall back safely to .system
        defaults.set("sepia", forKey: "com.davidsansome.triptych.themePreference")
        XCTAssertEqual(store.currentPreference, .system)
    }
}
