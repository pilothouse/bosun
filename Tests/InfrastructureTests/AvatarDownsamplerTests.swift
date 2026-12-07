import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Infrastructure

/// Contract tests for the avatar decode: whatever size GitHub serves, the in-memory bitmap is capped
/// at `maxPixelSize` on its long edge (aspect kept, never upscaled), and bytes that aren't an image
/// decode to nil instead of crashing. This cap is what bounds the resident avatar cache — a full
/// 460 px original costs ~0.8 MB decoded, a 128 px one 64 KB.
final class AvatarDownsamplerTests: XCTestCase {
    /// Encode a solid `width`×`height` PNG, the shape of a GitHub avatar response body.
    private func png(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testFullSizeAvatarIsCappedAtMaxPixelSize() throws {
        let image = try XCTUnwrap(AvatarDownsampler.image(from: png(width: 460, height: 460), maxPixelSize: 128))
        XCTAssertEqual(image.width, 128)
        XCTAssertEqual(image.height, 128)
    }

    func testNonSquareImageKeepsItsAspectRatio() throws {
        let image = try XCTUnwrap(AvatarDownsampler.image(from: png(width: 400, height: 200), maxPixelSize: 128))
        XCTAssertEqual(image.width, 128)
        XCTAssertEqual(image.height, 64)
    }

    func testSmallImageIsNotUpscaled() throws {
        let image = try XCTUnwrap(AvatarDownsampler.image(from: png(width: 40, height: 40), maxPixelSize: 128))
        XCTAssertEqual(image.width, 40)
        XCTAssertEqual(image.height, 40)
    }

    func testBytesThatAreNotAnImageDecodeToNil() {
        XCTAssertNil(AvatarDownsampler.image(from: Data("<html>rate limited</html>".utf8), maxPixelSize: 128))
    }
}
