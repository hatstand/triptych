import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import TriptychCore

final class PerformanceBenchmarkTests: XCTestCase {
    private static func makeLargeSnapshot(tripCount: Int, reservationsPerTrip: Int) -> SyncSnapshot {
        var trips: [TripEnvelope] = []
        trips.reserveCapacity(tripCount)
        let baseDate = LocalDate(year: 2026, month: 1, day: 1)

        for t in 0..<tripCount {
            let startDay = baseDate.addingDays(t * 7)
            var res: [Reservation] = []
            res.reserveCapacity(reservationsPerTrip)
            for r in 0..<reservationsPerTrip {
                let day = startDay.addingDays(r % 5)
                res.append(Reservation(
                    id: "bench-t\(t)-r\(r)",
                    kind: r % 3 == 0 ? .flight : (r % 3 == 1 ? .lodging : .activity),
                    title: "Reservation \(t)-\(r)",
                    provider: "Provider \(r)",
                    confirmationCode: "CONF\(t)\(r)",
                    startLocal: LocalDateTime(date: day, hour: 8 + (r % 12), minute: 0),
                    startTz: "Europe/London",
                    endLocal: LocalDateTime(date: day.addingDays(r % 3 == 1 ? 2 : 0), hour: 11 + (r % 10), minute: 30),
                    endTz: "Europe/London",
                    startLocation: r % 3 == 0 ? "London (LHR)" : nil,
                    endLocation: r % 3 == 0 ? "Lisbon (LIS)" : nil,
                    city: "Lisbon"
                ))
            }
            trips.append(TripEnvelope(
                trip: Trip(id: "bench-trip-\(t)", owner: "u1", name: "Trip \(t)", destination: "Lisbon", reservations: res),
                role: .owner
            ))
        }
        return SyncSnapshot(user: UserProfile(id: "u1", email: "bench@example.com"), trips: trips)
    }

    private static func makeSyntheticPNGData(width: Int, height: Int) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.96, green: 0.37, blue: 0.33, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = ctx.makeImage()!

        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    private static func runBlockingOffMain(_ work: @escaping @Sendable () async throws -> Void) throws {
        let sem = DispatchSemaphore(value: 0)
        let capturedError = LockBox<Error?>(nil)
        Task.detached(priority: .userInitiated) {
            do {
                try await work()
            } catch {
                capturedError.withLock { $0 = error }
            }
            sem.signal()
        }
        sem.wait()
        if let err = capturedError.withLock({ $0 }) {
            throw err
        }
    }

    func testColdDBOpenAndLoad100Trips500ReservationsBenchmark() throws {
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("triptych-bench-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: dbURL)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: dbURL.path + "-wal"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: dbURL.path + "-shm"))
        }

        let snapshot = Self.makeLargeSnapshot(tripCount: 100, reservationsPerTrip: 5)
        try Self.runBlockingOffMain {
            let store = SQLiteStore(databaseURL: dbURL)
            try await store.seedSnapshot(snapshot)
        }

        let metrics: [XCTMetric] = [XCTClockMetric(), XCTMemoryMetric(), XCTCPUMetric()]
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: metrics, options: options) {
            let loadedCount = LockBox<Int>(0)
            do {
                try Self.runBlockingOffMain {
                    let coldStore = SQLiteStore(databaseURL: dbURL)
                    let loaded = try await coldStore.loadCachedSnapshot()
                    loadedCount.withLock { $0 = loaded.trips.count }
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(loadedCount.withLock { $0 }, 100)
        }
    }

    func testTimelineEngine200ReservationsBenchmark() throws {
        let baseDate = LocalDate(year: 2026, month: 5, day: 1)
        var reservations: [Reservation] = []
        reservations.reserveCapacity(200)
        for i in 0..<200 {
            let day = baseDate.addingDays(i / 4)
            let isFlight = i % 4 == 0 || i % 4 == 1
            let isHotel = i % 4 == 2
            reservations.append(Reservation(
                id: "tl-\(i)",
                kind: isFlight ? .flight : (isHotel ? .lodging : .restaurant),
                title: "Item \(i)",
                startLocal: LocalDateTime(date: day, hour: 8 + (i % 4) * 3, minute: 0),
                startTz: "Europe/London",
                endLocal: isFlight
                    ? LocalDateTime(date: day, hour: 10 + (i % 4) * 3, minute: 0)
                    : (isHotel ? LocalDateTime(date: day.addingDays(2), hour: 11, minute: 0) : nil),
                endTz: "Europe/London",
                startLocation: i % 4 == 0 ? "London (LHR)" : (i % 4 == 1 ? "Paris (CDG)" : nil),
                endLocation: i % 4 == 0 ? "Paris (CDG)" : (i % 4 == 1 ? "Rome (FCO)" : nil),
                city: "Paris"
            ))
        }

        let engine = TimelineEngine()
        let immutableReservations = reservations
        // Pre-warm IATA index off main thread
        try Self.runBlockingOffMain {
            _ = engine.build(reservations: immutableReservations)
        }

        let metrics: [XCTMetric] = [XCTClockMetric(), XCTMemoryMetric(), XCTCPUMetric()]
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: metrics, options: options) {
            let dayCount = LockBox<Int>(0)
            do {
                try Self.runBlockingOffMain {
                    let days = engine.build(reservations: immutableReservations)
                    dayCount.withLock { $0 = days.count }
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertGreaterThan(dayCount.withLock { $0 }, 0)
        }
    }

    func testBatchOptimisticEditsBenchmark() {
        let snap = Self.makeLargeSnapshot(tripCount: 1, reservationsPerTrip: 10)
        let metrics: [XCTMetric] = [XCTClockMetric(), XCTMemoryMetric(), XCTCPUMetric()]
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: metrics, options: options) {
            do {
                try Self.runBlockingOffMain {
                    let store = SQLiteStore(inMemory: true)
                    try await store.seedSnapshot(snap)
                    for i in 0..<50 {
                        _ = try await store.enqueuePatchReservation(
                            tripId: "bench-trip-0",
                            reservationId: "bench-t0-r\(i % 10)",
                            patch: ReservationPatch(notes: .set("Edit #\(i)"))
                        )
                    }
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testOffMainThreadImageDownsampleBenchmark() {
        let pngData = Self.makeSyntheticPNGData(width: 1600, height: 1000)

        let metrics: [XCTMetric] = [XCTClockMetric(), XCTMemoryMetric(), XCTCPUMetric()]
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: metrics, options: options) {
            let maxDim = LockBox<Int>(0)
            do {
                try Self.runBlockingOffMain {
                    let img = ImagePipeline.downsample(data: pngData, maxPixelSize: 400)
                    maxDim.withLock { $0 = max(img?.width ?? 0, img?.height ?? 0) }
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertGreaterThan(maxDim.withLock { $0 }, 0)
            XCTAssertLessThanOrEqual(maxDim.withLock { $0 }, 400)
        }
    }
}
