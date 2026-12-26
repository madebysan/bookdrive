import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import ShelfIOS

/// Covers come from files other people made, so their size is checked before they are opened.
@MainActor
final class CoverSizeTests: XCTestCase {

    /// A one-colour PNG, which compresses to almost nothing. One bit per pixel, so that making
    /// a large one takes little memory here.
    private func png(width: Int, height: Int) throws -> Data {
        let bytesPerRow = (width + 7) / 8
        let provider = try XCTUnwrap(CGDataProvider(data: Data(count: bytesPerRow * height) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testAnImageThatClaimsAnEnormousSizeIsNotOpened() throws {
        let cover = try png(width: 12_000, height: 12_000)
        XCTAssertLessThan(cover.count, 200 * 1024, "small enough to be stored as it is otherwise")
        XCTAssertNil(CoverImageCache.decode(cover, maxPixelSize: 256))
        XCTAssertNil(LibraryViewModel.boundedCoverData(cover))
    }

    func testOrdinaryCoversStillWork() throws {
        let cover = try png(width: 3_000, height: 3_000)
        XCTAssertNotNil(CoverImageCache.decode(cover, maxPixelSize: 256))
        XCTAssertEqual(LibraryViewModel.boundedCoverData(cover), cover)
    }

    func testDataThatIsNotAnImageIsLeftAlone() {
        XCTAssertFalse(CoverImageCache.isTooLarge(Data("not an image".utf8)))
    }
}
