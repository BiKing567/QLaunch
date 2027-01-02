import XCTest
@testable import QLaunchpad

final class SplitDepthBlurKernelPolicyTests: XCTestCase {
    private final class DeviceToken {}

    func testSplitSigmaUsesOriginalCoreImageRadiusScale() {
        let expectedMaximum = Float(ScrollEdgeBlur.maximumRadius)

        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: 1, scale: 1),
            expectedMaximum,
            accuracy: 0.000_001
        )
        let midRaw = expectedMaximum * 2 * 0.6
        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: 0.6, scale: 2),
            (midRaw * 2).rounded() / 2,
            accuracy: 0.000_001
        )

        for (progress, scale) in [
            (Float(0.20), CGFloat(1)),
            (Float(0.40), CGFloat(1)),
            (Float(0.15), CGFloat(2)),
            (Float(0.35), CGFloat(2)),
            (Float(0.17), CGFloat(3)),
        ] {
            let raw = expectedMaximum * Float(scale) * progress
            let expected = (raw * 2).rounded() / 2
            XCTAssertEqual(
                SplitDepthBlurPolicy.sigma(progress: progress, scale: scale),
                expected,
                accuracy: 0.000_001
            )
            XCTAssertLessThanOrEqual(
                abs(SplitDepthBlurPolicy.sigma(progress: progress, scale: scale) - raw),
                0.25 + 0.000_001
            )
        }
    }

    func testSplitSigmaKeepsSubHalfPixelRadiusAndClampsEndpoints() {
        for (progress, scale) in [
            (Float(0.04), CGFloat(1)),
            (Float(0.02), CGFloat(2)),
            (Float(0.14), CGFloat(0.25)),
        ] {
            let raw = Float(ScrollEdgeBlur.maximumRadius) * Float(scale) * progress
            XCTAssertLessThan(raw, 0.5)
            XCTAssertEqual(
                SplitDepthBlurPolicy.sigma(progress: progress, scale: scale),
                raw,
                accuracy: 0.000_001
            )
        }

        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: 0, scale: 2),
            0
        )
        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: -1, scale: 2),
            0
        )
        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: 2, scale: 2),
            Float(ScrollEdgeBlur.maximumRadius) * 2,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: 0.5, scale: .infinity),
            0
        )
        XCTAssertEqual(
            SplitDepthBlurPolicy.sigma(progress: .nan, scale: 1),
            0
        )
    }

    func testSplitKernelKeysKeepExactSigmaAndSeparateDevices() {
        let firstDevice = DeviceToken()
        let secondDevice = DeviceToken()
        let lowerSigmaKey = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(firstDevice),
            sigma: 0.31
        )
        let nearbySigmaKey = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(firstDevice),
            sigma: 0.33
        )
        let otherDeviceKey = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(secondDevice),
            sigma: 0.31
        )

        XCTAssertNotEqual(lowerSigmaKey, nearbySigmaKey)
        XCTAssertNotEqual(lowerSigmaKey, otherDeviceKey)

        var cache = SplitDepthBlurKernelCache<Int>(capacity: 2)
        cache.insert(1, forKey: lowerSigmaKey)
        cache.insert(2, forKey: nearbySigmaKey)

        XCTAssertEqual(cache.value(forKey: lowerSigmaKey), 1)
        XCTAssertEqual(cache.value(forKey: nearbySigmaKey), 2)
    }

    func testSplitKernelCacheEvictsLeastRecentlyUsedAndStaysBounded() {
        let device = DeviceToken()
        let capacity = SplitDepthBlurPolicy.maximumCachedKernels
        var cache = SplitDepthBlurKernelCache<Int>(capacity: capacity)

        for index in 0..<(capacity + 20) {
            let key = SplitDepthBlurKernelKey(
                deviceID: ObjectIdentifier(device),
                sigma: Float(index) + 1
            )
            cache.insert(index, forKey: key)
        }

        XCTAssertEqual(cache.count, capacity)
        for index in 0..<20 {
            let key = SplitDepthBlurKernelKey(
                deviceID: ObjectIdentifier(device),
                sigma: Float(index) + 1
            )
            XCTAssertNil(cache.value(forKey: key))
        }

        let retainedKey = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(device),
            sigma: Float(20) + 1
        )
        let secondRetainedKey = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(device),
            sigma: Float(21) + 1
        )
        let newKey = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(device),
            sigma: Float(capacity + 100) + 1
        )

        XCTAssertEqual(cache.value(forKey: retainedKey), 20)
        cache.insert(capacity + 100, forKey: newKey)

        XCTAssertEqual(cache.value(forKey: retainedKey), 20)
        XCTAssertNil(cache.value(forKey: secondRetainedKey))
        XCTAssertEqual(cache.value(forKey: newKey), capacity + 100)
        XCTAssertEqual(cache.count, capacity)
    }
}
