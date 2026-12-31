import AppKit
import CoreImage
import QuartzCore
import XCTest

@testable import QLaunchpad
@testable import QLaunchpadCore

final class WholePlateScrollBlurTests: XCTestCase {
    private func maskedVariableBlurFilters(on layer: CALayer?) -> [CIFilter] {
        (layer?.filters ?? []).compactMap { $0 as? CIFilter }.filter {
            ($0.attributes[kCIAttributeFilterName] as? String) == "CIMaskedVariableBlur"
        }
    }

    private func scrollEdgeFilters(on layer: CALayer?) -> [CIFilter] {
        (layer?.filters ?? []).compactMap { $0 as? CIFilter }.filter {
            $0.name == "scrollEdgeBlur"
        }
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    @MainActor
    func testWholePlateScrollBlurTracksOffsetAndRestores() throws {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesWholePlateScrollBlur = true
        let plate = FolderPlateModel(
            id: "folder",
            rect: CGRect(x: 40, y: 128, width: 104, height: 104),
            alpha: 1,
            members: [],
            previewVisible: false,
            iconSize: 128
        )
        host.update(plates: [plate], removeUnused: true)
        let item = try XCTUnwrap(
            allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        )
        let content = try XCTUnwrap(item.scrollEdgeBlurTargetLayer)
        let glass = try XCTUnwrap(item.subviews.compactMap { $0 as? NSGlassEffectView }.first)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertTrue(maskedVariableBlurFilters(on: content).isEmpty)
        XCTAssertEqual(glass.alphaValue, 1, accuracy: 0.001)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 100)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: glass.layer).isEmpty)
        XCTAssertTrue(scrollEdgeFilters(on: content).isEmpty)
        let upperOpacity = glass.alphaValue
        XCTAssertLessThan(upperOpacity, 0.1)
        XCTAssertGreaterThanOrEqual(upperOpacity, 0)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 120)
        XCTAssertEqual(glass.alphaValue, 0, accuracy: 0.001)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 80)
        XCTAssertGreaterThan(glass.alphaValue, upperOpacity)
        XCTAssertLessThan(glass.alphaValue, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: glass.layer).isEmpty)
        XCTAssertTrue(scrollEdgeFilters(on: content).isEmpty)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertTrue(maskedVariableBlurFilters(on: content).isEmpty)
        XCTAssertEqual(glass.alphaValue, 1, accuracy: 0.001)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 100)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: glass.layer).isEmpty)
        host.updateScrollEdgeBlur(header: 86, intensity: 0, offsetY: 100)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertTrue(scrollEdgeFilters(on: content).isEmpty)
        XCTAssertTrue(maskedVariableBlurFilters(on: content).isEmpty)
        XCTAssertEqual(glass.alphaValue, 1, accuracy: 0.001)
        XCTAssertFalse(glass.isHidden)
        XCTAssertEqual(glass.frame, item.bounds)
    }
}
