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
    private func nativeGradient(glass: NSGlassEffectView, item: NSView) -> CAGradientLayer? {
        var view: NSView? = glass
        while let current = view, current !== item {
            if let gradient = current.layer?.mask as? CAGradientLayer {
                return gradient
            }
            view = current.superview
        }
        return nil
    }

    @MainActor
    private func assertComplementaryGradients(
        glass: NSGlassEffectView, item: NSView, content: CALayer
    ) throws {
        let native = try XCTUnwrap(nativeGradient(glass: glass, item: item))
        let proxy = try XCTUnwrap(content.sublayers?.compactMap { $0 as? CAShapeLayer }.first {
            !$0.isHidden && $0.mask is CAGradientLayer
        })
        XCTAssertTrue(proxy.superlayer === content)
        XCTAssertGreaterThan(proxy.opacity, 0)
        let rim = try XCTUnwrap(proxy.mask as? CAGradientLayer)
        let nativeColors = try XCTUnwrap(native.colors as? [CGColor])
        let rimColors = try XCTUnwrap(rim.colors as? [CGColor])
        XCTAssertGreaterThanOrEqual(nativeColors.count, 2)
        XCTAssertEqual(nativeColors.count, rimColors.count)
        XCTAssertEqual(native.startPoint.x, native.endPoint.x, accuracy: 0.001)
        XCTAssertEqual(rim.startPoint.x, rim.endPoint.x, accuracy: 0.001)
        let nativeOwner = try XCTUnwrap(([item] + allSubviews(of: item)).first { $0.layer?.mask === native })
        let contentView = try XCTUnwrap(([item] + allSubviews(of: item)).first { $0.layer === content })
        let topInItem = CGPoint(x: item.bounds.midX, y: item.isFlipped ? item.bounds.minY : item.bounds.maxY)
        let topInNativeView = nativeOwner.convert(topInItem, from: item)
        let topInNativeLayer = nativeOwner.convertToLayer(topInNativeView)
        let topInContentView = contentView.convert(topInItem, from: item)
        let topInContentLayer = contentView.convertToLayer(topInContentView)
        let topInProxy = proxy.convert(topInContentLayer, from: content)

        func startsAtTop(_ gradient: CAGradientLayer, owner: CALayer, topY: CGFloat) -> Bool {
            let top = (topY - owner.bounds.minY) / owner.bounds.height
            XCTAssertEqual(min(gradient.startPoint.y, gradient.endPoint.y), 0, accuracy: 0.001)
            XCTAssertEqual(max(gradient.startPoint.y, gradient.endPoint.y), 1, accuracy: 0.001)
            return abs(gradient.startPoint.y - top) < abs(gradient.endPoint.y - top)
        }
        let nativeStartsAtTop = startsAtTop(native, owner: try XCTUnwrap(nativeOwner.layer), topY: topInNativeLayer.y)
        let rimStartsAtTop = startsAtTop(rim, owner: proxy, topY: topInProxy.y)
        let nativeTop = try XCTUnwrap(nativeStartsAtTop ? nativeColors.first : nativeColors.last)
        let nativeBottom = try XCTUnwrap(nativeStartsAtTop ? nativeColors.last : nativeColors.first)
        let rimTop = try XCTUnwrap(rimStartsAtTop ? rimColors.first : rimColors.last)
        let rimBottom = try XCTUnwrap(rimStartsAtTop ? rimColors.last : rimColors.first)
        XCTAssertLessThan(nativeTop.alpha, nativeBottom.alpha)
        XCTAssertGreaterThan(rimTop.alpha, rimBottom.alpha)
        let alignedRimColors = nativeStartsAtTop == rimStartsAtTop ? rimColors : Array(rimColors.reversed())
        for (nativeColor, rimColor) in zip(nativeColors, alignedRimColors) {
            XCTAssertEqual(nativeColor.alpha + rimColor.alpha, 1, accuracy: 0.01)
        }
        for gradient in [native, rim] {
            if let locations = gradient.locations {
                XCTAssertEqual(locations.count, nativeColors.count)
                for (index, location) in locations.enumerated() {
                    XCTAssertEqual(location.doubleValue, Double(index) / Double(locations.count - 1), accuracy: 0.0001)
                }
            }
        }
        XCTAssertFalse(glass.isHidden)
        XCTAssertEqual(glass.alphaValue, 1, accuracy: 0.001)
    }

    @MainActor
    private func assertRestored(glass: NSGlassEffectView, item: NSView, content: CALayer) {
        XCTAssertNil(nativeGradient(glass: glass, item: item))
        XCTAssertFalse(content.sublayers?.contains { layer in
            layer is CAShapeLayer && !layer.isHidden && layer.mask is CAGradientLayer
        } ?? false)
        XCTAssertFalse(glass.isHidden)
        XCTAssertEqual(glass.alphaValue, 1, accuracy: 0.001)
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
        let glass = try XCTUnwrap(allSubviews(of: item).compactMap { $0 as? NSGlassEffectView }.first)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertTrue(maskedVariableBlurFilters(on: content).isEmpty)
        assertRestored(glass: glass, item: item, content: content)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 100)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: glass.layer).isEmpty)
        XCTAssertTrue(scrollEdgeFilters(on: content).isEmpty)
        try assertComplementaryGradients(glass: glass, item: item, content: content)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 120)
        try assertComplementaryGradients(glass: glass, item: item, content: content)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 80)
        try assertComplementaryGradients(glass: glass, item: item, content: content)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: glass.layer).isEmpty)
        XCTAssertTrue(scrollEdgeFilters(on: content).isEmpty)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertTrue(maskedVariableBlurFilters(on: content).isEmpty)
        assertRestored(glass: glass, item: item, content: content)

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 100)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertEqual(maskedVariableBlurFilters(on: content).count, 1)
        XCTAssertTrue(maskedVariableBlurFilters(on: glass.layer).isEmpty)
        host.updateScrollEdgeBlur(header: 86, intensity: 0, offsetY: 100)
        XCTAssertTrue(maskedVariableBlurFilters(on: item.layer).isEmpty)
        XCTAssertTrue(scrollEdgeFilters(on: content).isEmpty)
        XCTAssertTrue(maskedVariableBlurFilters(on: content).isEmpty)
        assertRestored(glass: glass, item: item, content: content)
        XCTAssertEqual(glass.frame, item.bounds)
    }
}
