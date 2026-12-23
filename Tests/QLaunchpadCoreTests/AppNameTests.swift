import XCTest
@testable import QLaunchpadCore

final class AppNameTests: XCTestCase {
    func testCustomNameIsTrimmedAndUsedAsDisplay() {
        let name = AppName(original: "Safari", custom: "  My Browser \n")

        XCTAssertEqual(name.original, "Safari")
        XCTAssertEqual(name.custom, "My Browser")
        XCTAssertEqual(name.display, "My Browser")
    }

    func testNilOrEmptyCustomFallsBackToOriginal() {
        let nilCustom = AppName(original: "Safari", custom: nil)
        XCTAssertNil(nilCustom.custom)
        XCTAssertEqual(nilCustom.display, "Safari")

        let blankCustom = AppName(original: "Safari", custom: "   \t\n")
        XCTAssertNil(blankCustom.custom)
        XCTAssertEqual(blankCustom.display, "Safari")
    }

    func testCustomEqualToOriginalResetsToNil() {
        let name = AppName(original: "Safari", custom: "Safari")

        XCTAssertNil(name.custom)
        XCTAssertEqual(name.display, "Safari")
    }

    func testPinyinUsesCustomNameWhenPresent() {
        let name = AppName(original: "Music", custom: "音乐")

        XCTAssertTrue(name.pinyin.matches("yy"))
        XCTAssertTrue(name.pinyin.matches("yinyue"))
        XCTAssertFalse(name.originalPinyin.matches("yy"))
    }

    func testPinyinFallsBackToOriginalPinyin() {
        let name = AppName(original: "音乐")

        XCTAssertEqual(name.display, "音乐")
        XCTAssertEqual(name.pinyin, name.originalPinyin)
        XCTAssertTrue(name.pinyin.matches("yy"))
    }

    func testInjectedOriginalPinyinIsPreserved() {
        let customMetadata = PinyinSearchMetadata.make(for: "快乐")
        let name = AppName(original: "Happy", originalPinyin: customMetadata)

        XCTAssertEqual(name.originalPinyin, customMetadata)
        XCTAssertEqual(name.pinyin, customMetadata)
        XCTAssertTrue(name.pinyin.matches("kl"))
    }

    func testEmptyCustomFallsBackToOriginalPinyin() {
        let originalPinyin = PinyinSearchMetadata.make(for: "音乐")
        let name = AppName(original: "音乐", custom: "  ", originalPinyin: originalPinyin)

        XCTAssertNil(name.custom)
        XCTAssertEqual(name.pinyin, originalPinyin)
    }
}
