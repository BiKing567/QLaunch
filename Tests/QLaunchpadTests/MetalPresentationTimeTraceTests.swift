import Foundation
import XCTest
@testable import QLaunchpad

final class MetalPresentationTimeTraceTests: XCTestCase {
    func testTraceIsDisabledByDefault() {
        XCTAssertFalse(MetalPresentationTimeTrace.isEnabled(in: [:]))
        XCTAssertFalse(MetalPresentationTimeTrace.isEnabled(in: [
            MetalPresentationTimeTrace.environmentKey: "0"
        ]))
        XCTAssertFalse(MetalPresentationTimeTrace.isEnabled(in: [
            MetalPresentationTimeTrace.environmentKey: " false "
        ]))
        XCTAssertTrue(MetalPresentationTimeTrace.isEnabled(in: [
            MetalPresentationTimeTrace.environmentKey: "1"
        ]))
        XCTAssertNil(MetalPresentationTimeTrace.fromEnvironment([:]))
    }

    func testRecordsPresentedTimeFrameIntervalAndRefreshData() throws {
        let collector = TraceLineCollector()
        let trace = MetalPresentationTimeTrace(output: collector.append)
        let refresh = MetalPresentationTimeTrace.RefreshInfo(
            requestedFramesPerSecond: 120,
            displayMaximumFramesPerSecond: 120
        )

        trace.recordPresented(
            sequence: 1,
            presentedTime: 100.0,
            refresh: refresh,
            presentsWithTransaction: false
        )
        trace.recordPresented(
            sequence: 2,
            presentedTime: 100.1125,
            refresh: refresh,
            presentsWithTransaction: true
        )

        let lines = collector.snapshot()
        XCTAssertEqual(lines.count, 2)
        let first = try decodedObject(lines[0])
        let second = try decodedObject(lines[1])

        XCTAssertEqual(first["schema"] as? String, "qlaunch.metal-present.v1")
        XCTAssertEqual(first["event"] as? String, "frame")
        XCTAssertEqual((first["frame"] as? NSNumber)?.uint64Value, 1)
        XCTAssertEqual((first["presented"] as? Bool), true)
        XCTAssertNil(first["interval_ms"] as? NSNumber)
        XCTAssertEqual((first["refresh_hz"] as? NSNumber)?.intValue, 120)
        XCTAssertEqual((first["requested_hz"] as? NSNumber)?.intValue, 120)

        XCTAssertEqual((second["frame"] as? NSNumber)?.uint64Value, 2)
        XCTAssertEqual(
            try XCTUnwrap((second["interval_ms"] as? NSNumber)?.doubleValue),
            112.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(second["transaction_present"] as? Bool, true)
    }

    func testZeroPresentedTimeIsRecordedWithoutChangingInterval() throws {
        let collector = TraceLineCollector()
        let trace = MetalPresentationTimeTrace(output: collector.append)
        let refresh = MetalPresentationTimeTrace.RefreshInfo(
            requestedFramesPerSecond: 60,
            displayMaximumFramesPerSecond: 60
        )

        trace.recordPresented(
            sequence: 1,
            presentedTime: 0,
            refresh: refresh,
            presentsWithTransaction: false
        )

        let object = try decodedObject(try XCTUnwrap(collector.snapshot().first))
        XCTAssertEqual(object["presented"] as? Bool, false)
        XCTAssertEqual((object["presented_time"] as? NSNumber)?.doubleValue, 0)
        XCTAssertTrue(object["interval_ms"] is NSNull)
    }

    func testIdleEventIsRecordedOnceUntilAnotherFrameIsIssued() throws {
        let collector = TraceLineCollector()
        let trace = MetalPresentationTimeTrace(output: collector.append)
        let refresh = MetalPresentationTimeTrace.RefreshInfo(
            requestedFramesPerSecond: 120,
            displayMaximumFramesPerSecond: 120
        )

        trace.recordPresented(
            sequence: 4,
            presentedTime: 20,
            refresh: refresh,
            presentsWithTransaction: false
        )
        trace.recordIdle(at: 20.25, refresh: refresh)
        trace.recordIdle(at: 21, refresh: refresh)

        let lines = collector.snapshot()
        XCTAssertEqual(lines.count, 2)
        let object = try decodedObject(lines[1])
        XCTAssertEqual(object["event"] as? String, "idle")
        XCTAssertEqual((object["last_presented_frame"] as? NSNumber)?.uint64Value, 4)
        XCTAssertEqual((object["last_presented_time"] as? NSNumber)?.doubleValue, 20)
    }

    func testConcurrentPresentationCallbacksAreSerialized() {
        let collector = TraceLineCollector()
        let trace = MetalPresentationTimeTrace(output: collector.append)
        let refresh = MetalPresentationTimeTrace.RefreshInfo(
            requestedFramesPerSecond: 60,
            displayMaximumFramesPerSecond: 60
        )

        DispatchQueue.concurrentPerform(iterations: 100) { index in
            trace.recordPresented(
                sequence: UInt64(index + 1),
                presentedTime: Double(index + 1) / 60,
                refresh: refresh,
                presentsWithTransaction: false
            )
        }

        XCTAssertEqual(collector.snapshot().count, 100)
    }

    func testSeparateTracesAppendToTheSameFileWithoutOverwriting() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("presentation.jsonl")
        let environment = [
            MetalPresentationTimeTrace.environmentKey: "1",
            MetalPresentationTimeTrace.pathEnvironmentKey: fileURL.path
        ]
        let first = try XCTUnwrap(
            MetalPresentationTimeTrace.fromEnvironment(environment)
        )
        let second = try XCTUnwrap(
            MetalPresentationTimeTrace.fromEnvironment(environment)
        )
        let refresh = MetalPresentationTimeTrace.RefreshInfo(
            requestedFramesPerSecond: 120,
            displayMaximumFramesPerSecond: 120
        )

        DispatchQueue.concurrentPerform(iterations: 100) { index in
            let trace = index.isMultiple(of: 2) ? first : second
            trace.recordPresented(
                sequence: UInt64(index + 1),
                presentedTime: Double(index + 1) / 120,
                refresh: refresh,
                presentsWithTransaction: false
            )
        }

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        let lines = contents.split(whereSeparator: \.isNewline)
        XCTAssertEqual(lines.count, 100)
        for line in lines {
            XCTAssertNoThrow(try decodedObject(String(line)))
        }
    }

    private func decodedObject(_ line: String) throws -> [String: Any] {
        let data = Data(line.utf8)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }
}

private final class TraceLineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
