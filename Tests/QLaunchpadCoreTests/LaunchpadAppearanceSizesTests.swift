import XCTest
@testable import QLaunchpadCore

final class LaunchpadAppearanceSizesTests: XCTestCase {
    func testAppLabelSizeDefaultsMatchCurrentDesign() {
        XCTAssertEqual(AppLabelSize.defaultsKey, "launchpadAppLabelSize")
        XCTAssertEqual(AppLabelSize.defaultSize, .medium)
        XCTAssertEqual(AppLabelSize.defaultSize.pointSize, 14)
        XCTAssertEqual(AppLabelSize.defaultSize.maxWidthPoints, 152)
    }

    func testAppLabelSizeValues() {
        XCTAssertEqual(AppLabelSize.allCases, [.small, .medium, .large])
        XCTAssertEqual(AppLabelSize.small.pointSize, 12)
        XCTAssertEqual(AppLabelSize.medium.pointSize, 14)
        XCTAssertEqual(AppLabelSize.large.pointSize, 16)
        XCTAssertEqual(AppLabelSize.small.maxWidthPoints, 144)
        XCTAssertEqual(AppLabelSize.medium.maxWidthPoints, 152)
        XCTAssertEqual(AppLabelSize.large.maxWidthPoints, 168)
        XCTAssertEqual(AppLabelSize.large.id, "large")
    }

    func testSearchFieldSizeDefaultsMatchCurrentDesign() {
        XCTAssertEqual(LaunchpadSearchFieldSize.defaultsKey, "launchpadSearchFieldSize")
        XCTAssertEqual(LaunchpadSearchFieldSize.defaultSize, .standard)
        XCTAssertEqual(LaunchpadSearchFieldSize.defaultSize.dimensions, CGSize(width: 320, height: 38))
        XCTAssertEqual(LaunchpadSearchFieldSize.defaultSize.fontSize, 16)
    }

    func testSearchFieldSizeValues() {
        XCTAssertEqual(LaunchpadSearchFieldSize.allCases, [.compact, .standard, .large])
        XCTAssertEqual(LaunchpadSearchFieldSize.compact.dimensions, CGSize(width: 280, height: 34))
        XCTAssertEqual(LaunchpadSearchFieldSize.standard.dimensions, CGSize(width: 320, height: 38))
        XCTAssertEqual(LaunchpadSearchFieldSize.large.dimensions, CGSize(width: 420, height: 48))
        XCTAssertEqual(LaunchpadSearchFieldSize.compact.fontSize, 14)
        XCTAssertEqual(LaunchpadSearchFieldSize.standard.fontSize, 16)
        XCTAssertEqual(LaunchpadSearchFieldSize.large.fontSize, 18)
    }

    func testSearchFieldCornerRadiusIsPillShaped() {
        for size in LaunchpadSearchFieldSize.allCases {
            XCTAssertEqual(size.cornerRadius, size.dimensions.height * 0.5)
        }
    }
}
