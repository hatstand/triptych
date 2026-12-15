import CoreGraphics
import Foundation
import XCTest
@testable import TriptychCore

final class DateProviderTests: XCTestCase {
    func testFixedDateProviderFormatsDeterministicallyInUTC() throws {
        let fixed = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-10T14:30:00Z"))
        let provider = FixedDateProvider(now: fixed)

        XCTAssertEqual(provider.now, fixed)
        XCTAssertEqual(provider.timeZone.secondsFromGMT(), 0)
        XCTAssertEqual(provider.locale.identifier, "en_US_POSIX")
        XCTAssertEqual(provider.calendar.timeZone.secondsFromGMT(), 0)

        let fmt = provider.dateFormatter(template: "yyyyMMddHHmm")
        let rendered = fmt.string(from: provider.now).replacingOccurrences(of: "\u{202F}", with: " ")
        XCTAssertTrue(rendered.contains("2026"))
        XCTAssertTrue(rendered.contains("14:30") || rendered.contains("2:30"))

        let compsFmt = provider.dateComponentsFormatter(unitsStyle: .abbreviated)
        XCTAssertEqual(compsFmt.string(from: 5400), "1h 30m")
    }

    func testImagePipelineDebugStubShortCircuitsDiskAndNetwork() async throws {
        defer { ImagePipeline.clearStubImages() }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 16 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.3, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let stub = try XCTUnwrap(ctx.makeImage())

        ImagePipeline.setStubImage(stub, tripId: "trip-1", version: "v1", size: .card)
        XCTAssertNotNil(ImagePipeline.stubbedImage(tripId: "trip-1", version: "v1", size: .card))
        XCTAssertNil(ImagePipeline.stubbedImage(tripId: "trip-1", version: "v1", size: .thumb))

        let pipeline = ImagePipeline(diskDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let loaded = await pipeline.image(
            tripId: "trip-1",
            version: "v1",
            size: .card,
            maxPixelSize: 320,
            serverURL: nil,
            bearerToken: nil
        )
        XCTAssertEqual(loaded?.width, 16)
        XCTAssertEqual(loaded?.height, 16)

        ImagePipeline.clearStubImages()
        XCTAssertNil(ImagePipeline.stubbedImage(tripId: "trip-1", version: "v1", size: .card))
    }
}
