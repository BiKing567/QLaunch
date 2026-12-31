import XCTest
import Metal
@testable import QLaunchpad
@testable import QLaunchpadCore

final class AppMetadataAndTextSignatureTests: XCTestCase {
    private func makeApp(customName: String? = nil, note: String = "") -> AppInfo {
        AppInfo(
            id: "com.example.app",
            name: "Original",
            url: URL(fileURLWithPath: "/Applications/Example.app"),
            bundleIdentifier: "com.example.app",
            customName: customName,
            note: note
        )
    }

    func testAppInfoCustomNameAndNoteMetadata() {
        let original = makeApp()
        XCTAssertEqual(original.name, "Original")
        XCTAssertNil(original.appName.custom)
        XCTAssertEqual(original.note, "")

        let renamed = makeApp(customName: "  Renamed  ", note: "  search hint  ")
        XCTAssertEqual(renamed.id, original.id)
        XCTAssertEqual(renamed.name, "Renamed")
        XCTAssertEqual(renamed.appName.original, "Original")
        XCTAssertEqual(renamed.appName.custom, "Renamed")
        XCTAssertEqual(renamed.note, "  search hint  ")
        XCTAssertEqual(renamed.pinyin, renamed.appName.pinyin)
    }

    func testTextAtlasSignatureDetectsDisplayNameChange() {
        let original = makeApp()
        let renamed = makeApp(customName: "Renamed")
        let options = TextAtlas.Options.standard
        let signature = TextAtlasSignature(apps: [original], scale: 2, options: options)

        XCTAssertTrue(signature.matches([original], scale: 2, options: options))
        XCTAssertFalse(signature.matches([renamed], scale: 2, options: options))
        XCTAssertNotEqual(
            signature,
            TextAtlasSignature(apps: [renamed], scale: 2, options: options)
        )
    }

    func testTextAtlasSignatureDetectsLabelSizeOptionChanges() {
        let app = makeApp()
        func options(for size: AppLabelSize) -> TextAtlas.Options {
            var options = TextAtlas.Options.standard
            options.pointSize = size.pointSize
            options.maxWidthPoints = size.maxWidthPoints
            return options
        }

        let small = options(for: .small)
        let medium = options(for: .medium)
        let large = options(for: .large)
        let signature = TextAtlasSignature(apps: [app], scale: 2, options: medium)

        XCTAssertTrue(signature.matches([app], scale: 2, options: medium))
        XCTAssertFalse(signature.matches([app], scale: 2, options: small))
        XCTAssertFalse(signature.matches([app], scale: 2, options: large))
        XCTAssertNotEqual(small, medium)
        XCTAssertNotEqual(medium, large)
    }

    func testTextAtlasSignatureDetectsBlackTextOptionChange() {
        let app = makeApp()
        let options = TextAtlas.Options.standard
        XCTAssertFalse(options.usesBlackText)

        var blackTextOptions = options
        blackTextOptions.usesBlackText = true
        let signature = TextAtlasSignature(apps: [app], scale: 2, options: options)

        XCTAssertTrue(signature.matches([app], scale: 2, options: options))
        XCTAssertFalse(signature.matches([app], scale: 2, options: blackTextOptions))
        XCTAssertNotEqual(
            signature,
            TextAtlasSignature(apps: [app], scale: 2, options: blackTextOptions)
        )
    }

    @MainActor
    func testOfficeLabelsFitHalfScreenColumns() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let atlas = TextAtlas(device: device)
        for width: CGFloat in [112, 80, 40] {
            var options = TextAtlas.Options.performance
            options.pointSize = AppLabelSize.large.pointSize
            options.fitHalfScreenLabels(columnWidth: width)
            for name in ["Microsoft Excel", "Microsoft PowerPoint", "Adobe Activation Tool", "文本编辑"] {
                let app = makeApp(customName: name)
                for scale: CGFloat in [1, 2] {
                    atlas.rebuild(with: [app], scale: scale, options: options)
                    let label = try XCTUnwrap(atlas.layouts[app.id])
                    XCTAssertLessThanOrEqual(label.widthPoints, width, name)
                }
            }
        }
    }

    func testLaunchpadSearchFieldSizeChangesOptions() {
        let compact = LaunchpadSearchFieldSize.compact
        let standard = LaunchpadSearchFieldSize.standard
        let large = LaunchpadSearchFieldSize.large

        XCTAssertNotEqual(compact.dimensions, standard.dimensions)
        XCTAssertNotEqual(standard.dimensions, large.dimensions)
        XCTAssertNotEqual(compact.fontSize, standard.fontSize)
        XCTAssertNotEqual(standard.fontSize, large.fontSize)
    }
}
