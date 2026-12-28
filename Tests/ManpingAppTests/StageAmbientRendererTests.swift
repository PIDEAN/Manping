#if DEBUG
import CoreGraphics
import CoreImage
import XCTest

@testable import ManpingApp

final class StageAmbientRendererTests: XCTestCase {
  private func sourceImage() throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8,
      bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    context.fill(CGRect(x: 16, y: 0, width: 16, height: 16))
    return try XCTUnwrap(context.makeImage())
  }

  func testSharedContextAndFilterExtentWithoutRendering() throws {
    let shared = StageAmbientRenderer.context
    XCTAssertTrue(shared === StageAmbientRenderer.context)
    let filtered = try XCTUnwrap(StageAmbientRenderer.filteredImage(try sourceImage()))
    XCTAssertEqual(filtered.extent, CGRect(x: 0, y: 0, width: 128, height: 64))
    XCTAssertTrue(shared === StageAmbientRenderer.context)
  }

  func testUncachedRendersMatchFreshContextPixelsWhenAvailable() throws {
    let source = try sourceImage()
    let filtered = try XCTUnwrap(StageAmbientRenderer.filteredImage(source))
    let fresh = CIContext(options: [.cacheIntermediates: false])
    guard let reference = fresh.createCGImage(filtered, from: filtered.extent) else {
      // Sandboxed/headless test environments may not support even a fresh context's rendering.
      throw XCTSkip("A fresh CIContext cannot render the fixture on this host")
    }
    let first = try XCTUnwrap(StageAmbientRenderer.render(source))
    let second = try XCTUnwrap(StageAmbientRenderer.render(source))
    XCTAssertEqual(first.width, 128)
    XCTAssertEqual(first.height, 64)
    for result in [first, second] {
      XCTAssertEqual(result.width, reference.width)
      XCTAssertEqual(result.height, reference.height)
      let actualData = try XCTUnwrap(result.dataProvider?.data)
      let expectedData = try XCTUnwrap(reference.dataProvider?.data)
      XCTAssertEqual(actualData as Data, expectedData as Data)
    }
  }
}
#endif
