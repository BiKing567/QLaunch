import AppKit
import QuartzCore
import XCTest
@testable import QLaunchpad

@MainActor
final class FolderDepthRadiusTests: XCTestCase {
    private static let filterPath = "filters.folderDepth.inputRadius"

    private func makeGroup() throws -> (FolderDepthGroup, CALayer) {
        let group = FolderDepthGroup(
            frame: CGRect(x: 0, y: 0, width: 320, height: 180)
        )
        return (group, try XCTUnwrap(group.layer))
    }

    private func filterRadius(
        on layer: CALayer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> CGFloat {
        let number = try XCTUnwrap(
            layer.value(forKeyPath: Self.filterPath) as? NSNumber,
            "Expected folderDepth filter radius through layer KVC",
            file: file,
            line: line
        )
        return CGFloat(number.doubleValue)
    }

    private func rawRadius(progress: CGFloat, scale: CGFloat) -> CGFloat {
        ScrollEdgeBlur.maximumRadius * scale * progress
    }

    private func quantizedRadius(_ rawRadius: CGFloat) -> CGFloat {
        guard rawRadius >= 0.5 else { return rawRadius }
        return (rawRadius * 2).rounded() / 2
    }

    func testActualFilterRadiusUsesNearestHalfPhysicalPixel() throws {
        let (group, layer) = try makeGroup()
        let samples: [(progress: CGFloat, scale: CGFloat)] = [
            (0.20, 1),
            (0.40, 1),
            (0.15, 2),
            (0.35, 2),
            (0.17, 3),
        ]

        for sample in samples {
            group.update(progress: sample.progress, edge: 0, header: 0, scale: sample.scale)
            let actual = try filterRadius(on: layer)
            let raw = rawRadius(progress: sample.progress, scale: sample.scale)
            let expected = quantizedRadius(raw)

            XCTAssertEqual(
                actual,
                expected,
                accuracy: 0.000_001,
                "radius \(raw) physical pixels with scale \(sample.scale)"
            )
            XCTAssertLessThanOrEqual(
                abs(actual - raw),
                0.25 + 0.000_001,
                "radius must stay within 0.25 physical pixels"
            )
        }
    }

    func testRadiusBelowHalfPhysicalPixelKeepsOriginalValue() throws {
        let (group, layer) = try makeGroup()
        let samples: [(progress: CGFloat, scale: CGFloat)] = [
            (0.04, 1),
            (0.02, 2),
            (0.028, 2),
        ]

        for sample in samples {
            group.update(progress: sample.progress, edge: 0, header: 0, scale: sample.scale)
            let actual = try filterRadius(on: layer)
            let raw = rawRadius(progress: sample.progress, scale: sample.scale)

            XCTAssertLessThan(raw, 0.5)
            XCTAssertEqual(
                actual,
                raw,
                accuracy: 0.000_001,
                "values below 0.5 physical pixels must not snap to 0.5"
            )
        }
    }

    func testProgressEndpointsAreExactAndClamped() throws {
        let (group, layer) = try makeGroup()

        for scale in [CGFloat(1), 1.25, 2, 3] {
            let maximum = ScrollEdgeBlur.maximumRadius * scale
            group.update(progress: 1, edge: 0, header: 0, scale: scale)
            XCTAssertEqual(try filterRadius(on: layer), maximum)

            group.update(progress: 1.5, edge: 0, header: 0, scale: scale)
            XCTAssertEqual(try filterRadius(on: layer), maximum)

            group.update(progress: -0.5, edge: 0, header: 0, scale: scale)
            XCTAssertNil(layer.value(forKeyPath: Self.filterPath))
            XCTAssertNil(layer.filters)
        }
    }

    func testRadiusIsMonotonicAcrossProgressAndQuantizationBounds() throws {
        let (group, layer) = try makeGroup()

        for scale in [CGFloat(1), 1.25, 2, 3] {
            var previous: CGFloat = 0
            for step in 0...200 {
                let progress = CGFloat(step) / 200
                group.update(progress: progress, edge: 0, header: 0, scale: scale)

                guard progress > 0 else {
                    XCTAssertNil(layer.value(forKeyPath: Self.filterPath))
                    continue
                }

                let raw = rawRadius(progress: progress, scale: scale)
                let actual = try filterRadius(on: layer)
                XCTAssertGreaterThanOrEqual(
                    actual,
                    previous,
                    "radius regressed at progress \(progress), scale \(scale)"
                )
                previous = actual

                if progress == 1 {
                    XCTAssertEqual(actual, ScrollEdgeBlur.maximumRadius * scale)
                } else if raw < 0.5 {
                    XCTAssertEqual(actual, raw, accuracy: 0.000_001)
                } else {
                    XCTAssertEqual(
                        actual * 2,
                        (actual * 2).rounded(),
                        accuracy: 0.000_001,
                        "actual radius must sit on a 0.5 physical-pixel step"
                    )
                    XCTAssertLessThanOrEqual(
                        abs(actual - raw),
                        0.25 + 0.000_001
                    )
                }
            }

            XCTAssertEqual(
                try filterRadius(on: layer),
                ScrollEdgeBlur.maximumRadius * scale
            )
        }
    }

    func testScaleChangesUpdateTheInstalledFilterRadius() throws {
        let (group, layer) = try makeGroup()
        let progress: CGFloat = 0.30

        for scale in [CGFloat(1), 2, 1] {
            group.update(progress: progress, edge: 0, header: 0, scale: scale)
            let raw = rawRadius(progress: progress, scale: scale)

            XCTAssertEqual(
                try filterRadius(on: layer),
                quantizedRadius(raw),
                accuracy: 0.000_001,
                "scale \(scale) must recompute and update the existing filter"
            )
            XCTAssertEqual(layer.filters?.count, 1)
        }
    }

    func testZeroClearsFilterAndPositiveUpdateReinstallsIt() throws {
        let (group, layer) = try makeGroup()

        group.update(progress: 0.30, edge: 0, header: 0, scale: 2)
        XCTAssertTrue(group.isFiltering)
        XCTAssertEqual(layer.filters?.count, 1)
        XCTAssertNotNil(layer.value(forKeyPath: Self.filterPath))

        group.update(progress: 0, edge: 0, header: 0, scale: 2)
        XCTAssertFalse(group.isFiltering)
        XCTAssertNil(layer.filters)
        XCTAssertNil(layer.value(forKeyPath: Self.filterPath))

        group.update(progress: 0.15, edge: 0, header: 0, scale: 2)
        XCTAssertTrue(group.isFiltering)
        XCTAssertEqual(layer.filters?.count, 1)
        let reentered = rawRadius(progress: 0.15, scale: 2)
        XCTAssertEqual(
            try filterRadius(on: layer),
            quantizedRadius(reentered),
            accuracy: 0.000_001
        )

        group.update(progress: 0.50, edge: 0, header: 0, scale: 0)
        XCTAssertFalse(group.isFiltering)
        XCTAssertNil(layer.filters)
        XCTAssertNil(layer.value(forKeyPath: Self.filterPath))
    }
}
