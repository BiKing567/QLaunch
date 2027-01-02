import Foundation
import XCTest
import QLaunchpadCore

final class UpdateCompatibilityTests: XCTestCase {
    private let macOS14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
    private let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    private func release(
        _ tag: String,
        body: String = "",
        draft: Bool = false,
        prerelease: Bool = false
    ) -> [String: Any] {
        ["tag_name": tag, "body": body, "draft": draft, "prerelease": prerelease]
    }

    func testDisplayNotesRemovesCompatibilityMarker() {
        let body = "Changes\r\n<!-- qlaunch-min-macos: 14.0 -->\r\nMore changes\r\n<!-- other comment -->"
        XCTAssertEqual(UpdateCompatibility.displayNotes(body), "Changes\r\nMore changes\r\n<!-- other comment -->")
        XCTAssertEqual(UpdateCompatibility.displayNotes("<!-- qlaunch-min-macos: 26.0 -->"), "")
        XCTAssertEqual(UpdateCompatibility.displayNotes("Text qlaunch-min-macos: 14.0"), "Text qlaunch-min-macos: 14.0")
    }

    func testSupportsComparesAllVersionComponents() {
        let system = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 3)
        for minimum in ["13.9", "14", "14.2", "14.2.3"] {
            XCTAssertTrue(UpdateCompatibility.supports(minimum, system: system), minimum)
        }
        for minimum in ["14.2.4", "14.3", "15.0", "26.0"] {
            XCTAssertFalse(UpdateCompatibility.supports(minimum, system: system), minimum)
        }
    }

    func testSupportsRejectsMalformedVersions() {
        for minimum in ["", "abc", "14.x", "14..2", "14.2.3.4", "-1.0"] {
            XCTAssertFalse(UpdateCompatibility.supports(minimum, system: macOS26), minimum)
        }
    }

    func testSelectsHighestCompatibleReleaseFromUnorderedResults() {
        let releases = [
            release("v1.5.2"),
            release("v1.6.0", body: "<!-- qlaunch-min-macos: 26.0 -->"),
            release("v1.5.4", body: "Notes\n<!-- qlaunch-min-macos: 14.0 -->\nMore notes"),
            release("v1.5.3")
        ]
        let selected = UpdateCompatibility.selectRelease(releases, allowPrerelease: false, system: macOS14)
        XCTAssertEqual(selected?["tag_name"] as? String, "v1.5.4")
        let current = UpdateCompatibility.selectRelease(releases, allowPrerelease: false, system: macOS26)
        XCTAssertEqual(current?["tag_name"] as? String, "v1.6.0")
    }

    func testHistoricalUnmarkedReleases() {
        for tag in ["v1.0", "v1.5.2", "v1.5.3"] {
            XCTAssertNotNil(UpdateCompatibility.selectRelease([release(tag)], allowPrerelease: false, system: macOS14), tag)
        }
        for tag in ["v1.6", "v1.6.0"] {
            XCTAssertNil(UpdateCompatibility.selectRelease([release(tag)], allowPrerelease: false, system: macOS14), tag)
            XCTAssertNotNil(UpdateCompatibility.selectRelease([release(tag)], allowPrerelease: false, system: macOS26), tag)
        }
        for tag in ["v1.5.4", "v1.6.1", "v2.0", "broken", ""] {
            XCTAssertNil(UpdateCompatibility.selectRelease([release(tag)], allowPrerelease: false, system: macOS26), tag)
        }
    }

    func testDraftsAndPrereleases() {
        let releases = [
            release("v2.0", body: "<!-- qlaunch-min-macos: 14.0 -->", draft: true),
            release("v1.7", body: "<!-- qlaunch-min-macos: 14.0 -->", prerelease: true),
            release("v1.5.3")
        ]
        let stable = UpdateCompatibility.selectRelease(releases, allowPrerelease: false, system: macOS14)
        let preview = UpdateCompatibility.selectRelease(releases, allowPrerelease: true, system: macOS14)
        XCTAssertEqual(stable?["tag_name"] as? String, "v1.5.3")
        XCTAssertEqual(preview?["tag_name"] as? String, "v1.7")
    }

    func testMarkerMustBeValidAndOnItsOwnLine() {
        for body in [
            "<!-- qlaunch-min-macos: nope -->",
            "<!-- qlaunch-min-macos: 14.x -->",
            "Text <!-- qlaunch-min-macos: 14.0 -->",
            "<!-- qlaunch-min-macos: 14.0 --> text"
        ] {
            XCTAssertNil(UpdateCompatibility.selectRelease([release("v1.5.4", body: body)], allowPrerelease: false, system: macOS26), body)
        }
        XCTAssertNotNil(UpdateCompatibility.selectRelease(
            [release("v1.5.4", body: "Notes\r\n<!-- qlaunch-min-macos: 14.0 -->\r\n")],
            allowPrerelease: false,
            system: macOS14
        ))
    }

    func testIgnoresMissingAndMalformedReleaseTags() {
        let releases: [[String: Any]] = [
            ["body": "<!-- qlaunch-min-macos: 14.0 -->"],
            ["tag_name": 123, "body": "<!-- qlaunch-min-macos: 14.0 -->"],
            release("garbage", body: "<!-- qlaunch-min-macos: 14.0 -->"),
            release("v1.5.3")
        ]
        let selected = UpdateCompatibility.selectRelease(releases, allowPrerelease: true, system: macOS26)
        XCTAssertEqual(selected?["tag_name"] as? String, "v1.5.3")
    }
}
