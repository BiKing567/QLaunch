import XCTest
import QLaunchpadCore

final class TextAtlasPackingTests: XCTestCase {
    private func isPowerOfTwo(_ value: Int) -> Bool {
        value > 0 && (value & (value - 1)) == 0
    }

    func testEmptyGlyphsReturnsMinimumPowerOfTwoSheet() {
        let size = TextAtlasPacking.compactAtlasSize(glyphs: [], maxWidth: 2048, maxHeight: 2048)
        XCTAssertEqual(size.width, 512)
        XCTAssertEqual(size.height, 64)
        XCTAssertTrue(isPowerOfTwo(size.width))
        XCTAssertTrue(isPowerOfTwo(size.height))
    }

    func testTypicalCatalogFitsCompactlyWellUnder2048Square() {
        // One page (~35 glyphs) shrinks well below 2048 on both dimensions.
        let singlePageGlyphs = (0..<35).map { index in
            (width: 96 + (index % 7) * 14, height: 28)
        }
        let singlePageSize = TextAtlasPacking.compactAtlasSize(glyphs: singlePageGlyphs, maxWidth: 2048, maxHeight: 2048)
        XCTAssertTrue(isPowerOfTwo(singlePageSize.width))
        XCTAssertTrue(isPowerOfTwo(singlePageSize.height))
        XCTAssertLessThan(singlePageSize.width, 2048)
        XCTAssertLessThan(singlePageSize.height, 2048)

        // 152 desktop-scale labels fit in width 512 x 2048 (1/4 area of fixed 2048x2048).
        let compactGlyphs = (0..<152).map { index in
            (width: 96 + (index % 7) * 14, height: 28)
        }
        let compactSize = TextAtlasPacking.compactAtlasSize(glyphs: compactGlyphs, maxWidth: 2048, maxHeight: 2048)
        XCTAssertEqual(compactSize.width, 512)
        XCTAssertEqual(compactSize.height, 2048)
        XCTAssertLessThan(compactSize.width * compactSize.height, 2048 * 2048)
        XCTAssertEqual(
            TextAtlasPacking.simulatePack(compactGlyphs, atlasWidth: compactSize.width, atlasHeight: compactSize.height).sheetCount,
            1
        )

        // Even larger Retina-scale labels (~212x52px) still fit in half the fixed 2048x2048 area.
        let retinaGlyphs = (0..<152).map { index in
            (width: 140 + (index % 7) * 24, height: 52)
        }
        let retinaSize = TextAtlasPacking.compactAtlasSize(glyphs: retinaGlyphs, maxWidth: 2048, maxHeight: 2048)
        XCTAssertTrue(isPowerOfTwo(retinaSize.width))
        XCTAssertTrue(isPowerOfTwo(retinaSize.height))
        XCTAssertLessThan(retinaSize.width * retinaSize.height, 2048 * 2048)
        XCTAssertEqual(
            TextAtlasPacking.simulatePack(retinaGlyphs, atlasWidth: retinaSize.width, atlasHeight: retinaSize.height).sheetCount,
            1
        )
    }

    func testOverflowingCatalogFallsBackToMaxBoundsAndMultipleSheets() {
        let glyphs = Array(repeating: (width: 300, height: 64), count: 300)
        let size = TextAtlasPacking.compactAtlasSize(glyphs: glyphs, maxWidth: 2048, maxHeight: 2048)
        XCTAssertEqual(size.width, 2048)
        XCTAssertEqual(size.height, 2048)
        let packed = TextAtlasPacking.simulatePack(glyphs, atlasWidth: size.width, atlasHeight: size.height)
        XCTAssertGreaterThan(packed.sheetCount, 1)
    }

    func testOversizedGlyphIsClampedSafelyWithoutInfiniteLoop() {
        let glyphs = [(width: 4096, height: 4096), (width: 120, height: 48)]
        let size = TextAtlasPacking.compactAtlasSize(glyphs: glyphs, maxWidth: 1024, maxHeight: 1024)
        XCTAssertLessThanOrEqual(size.width, 1024)
        XCTAssertLessThanOrEqual(size.height, 1024)
        XCTAssertTrue(isPowerOfTwo(size.width))
        XCTAssertTrue(isPowerOfTwo(size.height))
    }
}
