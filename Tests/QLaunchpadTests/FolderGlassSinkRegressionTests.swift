import AppKit
import CoreImage
import QuartzCore
import XCTest
@testable import QLaunchpad

final class FolderGlassSinkRegressionTests: XCTestCase {
    private let sinkTransform = CATransform3DConcat(
        CATransform3DMakeScale(0.85, 0.85, 1),
        CATransform3DMakeTranslation(0, 22, 0)
    )

    @MainActor
    private func makeHost(size: CGSize) -> FolderGlassHostView {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(origin: .zero, size: size))
        host.usesNativeGlassBlur = true
        host.update(
            plates: [
                FolderPlateModel(
                    id: "folder",
                    rect: CGRect(x: 40, y: 40, width: 104, height: 104),
                    alpha: 1,
                    members: [],
                    previewVisible: false,
                    iconSize: 128
                )
            ],
            removeUnused: true
        )
        return host
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    @MainActor
    private func hostBlurFilters(in host: FolderGlassHostView) -> [CIFilter] {
        allSubviews(of: host).flatMap { view in
            (view.layer?.filters ?? []).compactMap { $0 as? CIFilter }.filter {
                $0.name == "hostGlassBlur"
            }
        }
    }

    private func radius(of filter: CIFilter) -> CGFloat? {
        (filter.value(forKey: kCIInputRadiusKey) as? NSNumber).map { CGFloat($0.doubleValue) }
    }

    private func assertCenteredSinkTransform(
        _ transform: CATransform3D,
        bounds: CGRect,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let scale: CGFloat = 0.85
        let offsetY: CGFloat = 22
        XCTAssertEqual(transform.m11, scale, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(transform.m22, scale, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(
            transform.m41,
            bounds.midX * (1 - scale),
            accuracy: 0.0001,
            file: file,
            line: line
        )
        XCTAssertEqual(
            transform.m42,
            bounds.midY * (1 - scale) + offsetY,
            accuracy: 0.0001,
            file: file,
            line: line
        )
    }

    @MainActor
    func testRepeatedSinkUpdateKeepsOneFilterAndCenteredTransform() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let host = makeHost(size: bounds.size)

        host.applySinkTransform(sinkTransform, progress: 0.5)
        let initialFilter = try XCTUnwrap(hostBlurFilters(in: host).first)
        let initialFilterID = ObjectIdentifier(initialFilter)
        let initialTransform = try XCTUnwrap(host.layer?.sublayerTransform)

        for _ in 0..<8 {
            host.applySinkTransform(sinkTransform, progress: 0.5)
        }

        let filters = hostBlurFilters(in: host)
        XCTAssertEqual(filters.count, 1)
        let repeatedFilter = try XCTUnwrap(filters.first)
        XCTAssertEqual(ObjectIdentifier(repeatedFilter), initialFilterID)
        XCTAssertEqual(radius(of: repeatedFilter) ?? -1, 8, accuracy: 0.001)
        let repeatedTransform = try XCTUnwrap(host.layer?.sublayerTransform)
        XCTAssertTrue(CATransform3DEqualToTransform(repeatedTransform, initialTransform))
        assertCenteredSinkTransform(repeatedTransform, bounds: bounds)
    }

    @MainActor
    func testSinkUpdateRecentersTransformAfterSizeChange() throws {
        let initialBounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let resizedBounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        let host = makeHost(size: initialBounds.size)

        host.applySinkTransform(sinkTransform, progress: 0.5)
        assertCenteredSinkTransform(
            try XCTUnwrap(host.layer?.sublayerTransform),
            bounds: initialBounds
        )

        host.frame = resizedBounds
        host.layout()

        let resizedTransform = try XCTUnwrap(host.layer?.sublayerTransform)
        assertCenteredSinkTransform(resizedTransform, bounds: resizedBounds)
        let filters = hostBlurFilters(in: host)
        XCTAssertEqual(filters.count, 1)
        XCTAssertEqual(radius(of: try XCTUnwrap(filters.first)) ?? -1, 8, accuracy: 0.001)
    }

    @MainActor
    func testResetThenReenterAtSameProgressRestoresFilterAndTransform() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let host = makeHost(size: bounds.size)

        host.applySinkTransform(sinkTransform, progress: 0.5)
        XCTAssertEqual(hostBlurFilters(in: host).count, 1)

        host.resetSinkTransform()
        XCTAssertTrue(hostBlurFilters(in: host).isEmpty)
        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(host.layer?.sublayerTransform)))

        host.applySinkTransform(sinkTransform, progress: 0.5)

        let filters = hostBlurFilters(in: host)
        XCTAssertEqual(filters.count, 1)
        XCTAssertEqual(radius(of: try XCTUnwrap(filters.first)) ?? -1, 8, accuracy: 0.001)
        assertCenteredSinkTransform(
            try XCTUnwrap(host.layer?.sublayerTransform),
            bounds: bounds
        )
    }
}
