import AppKit
import CoreImage
import XCTest
@testable import QLaunchpad

final class PlateUpdateReuseTests: XCTestCase {
    private func makePlate(
        id: String = "folder",
        rect: CGRect = CGRect(x: 40, y: 48, width: 104, height: 104),
        alpha: Float = 1
    ) -> FolderPlateModel {
        FolderPlateModel(
            id: id,
            rect: rect,
            alpha: alpha,
            members: [],
            previewVisible: false,
            iconSize: 128
        )
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    @MainActor
    func testRepeatedUpdatesSyncGeometryAndStillApplyScrollBlurAndVisibility() throws {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 500, height: 420))
        let plate = makePlate()
        host.update(plates: [plate], removeUnused: true)
        let item = try XCTUnwrap(
            allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        )

        item.setFrameOrigin(.zero)
        host.update(plates: [makePlate()], removeUnused: true)
        XCTAssertEqual(item.frame, plate.rect)

        let movedRect = CGRect(x: 84, y: 64, width: 104, height: 104)
        let moved = makePlate(rect: movedRect)
        host.update(plates: [moved], removeUnused: true)
        XCTAssertEqual(item.frame, movedRect)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 20)
        host.update(plates: [moved], removeUnused: true)
        let layer = try XCTUnwrap(item.scrollEdgeBlurTargetLayer)
        let filter = try XCTUnwrap(
            layer.filters?.compactMap { $0 as? CIFilter }
                .first { $0.name == "scrollEdgeBlur" }
        )
        let appliedRadius = try XCTUnwrap(
            (filter.value(forKey: kCIInputRadiusKey) as? NSNumber).map { CGFloat($0.doubleValue) }
        )
        let expectedRadius = ScrollEdgeBlur.radius(
            at: movedRect.midY - 20,
            header: 86,
            intensity: 1
        ) * max(layer.contentsScale, 1)
        XCTAssertEqual(appliedRadius, expectedRadius, accuracy: 0.01)

        host.update(plates: [makePlate(rect: movedRect, alpha: 0)], removeUnused: true)
        XCTAssertTrue(item.isHidden)
        host.update(plates: [moved], removeUnused: true)
        XCTAssertFalse(item.isHidden)
    }
}
