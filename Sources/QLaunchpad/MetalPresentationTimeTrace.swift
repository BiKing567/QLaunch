import Foundation
import Metal
import QuartzCore

/// Opt-in, privacy-safe records of the presentation timestamps reported by
/// Metal. Output contains timing numbers only and never view or application
/// metadata.
final class MetalPresentationTimeTrace: @unchecked Sendable {
    static let environmentKey = "QL_METAL_PRESENT_TIME_TRACE"
    static let pathEnvironmentKey = "QL_METAL_PRESENT_TIME_TRACE_PATH"

    struct RefreshInfo: Equatable, Sendable {
        let requestedFramesPerSecond: Int
        let displayMaximumFramesPerSecond: Int

        var refreshHz: Int {
            if displayMaximumFramesPerSecond > 0 {
                return displayMaximumFramesPerSecond
            }
            return max(1, requestedFramesPerSecond)
        }
    }

    private let output: (String) -> Void
    private let lock = NSLock()
    private static let processOutputLock = NSLock()
    private var nextFrameNumber: UInt64 = 0
    private var lastIssuedFrame: UInt64 = 0
    private var lastPresentedFrame: UInt64 = 0
    private var lastPresentedTime: CFTimeInterval?
    private var isIdle = false

    init(output: @escaping (String) -> Void) {
        self.output = output
    }

    static func isEnabled(in environment: [String: String]) -> Bool {
        guard let rawValue = environment[environmentKey] else { return false }
        return isEnabled(rawValue: rawValue)
    }

    private static func isEnabled(rawValue: String) -> Bool {
        let normalizedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedValue.isEmpty else { return false }

        switch normalizedValue.lowercased() {
        case "0", "false", "no", "off":
            return false
        default:
            return true
        }
    }

    static func fromEnvironment() -> MetalPresentationTimeTrace? {
        guard let rawValue = processEnvironmentValue(forKey: environmentKey),
              isEnabled(rawValue: rawValue) else {
            return nil
        }
        let path = processEnvironmentValue(forKey: pathEnvironmentKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return makeTrace(path: path)
    }

    static func fromEnvironment(
        _ environment: [String: String]
    ) -> MetalPresentationTimeTrace? {
        guard isEnabled(in: environment) else { return nil }
        let path = environment[pathEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return makeTrace(path: path)
    }

    private static func makeTrace(path: String?) -> MetalPresentationTimeTrace {
        let output = path.flatMap(fileOutput(path:)) ?? standardErrorOutput()
        return MetalPresentationTimeTrace(output: output)
    }

    private static func processEnvironmentValue(forKey key: String) -> String? {
        getenv(key).map { String(cString: $0) }
    }

    func attach(
        to drawable: MTLDrawable,
        refresh: RefreshInfo,
        presentsWithTransaction: Bool
    ) {
        lock.lock()
        nextFrameNumber &+= 1
        let sequence = nextFrameNumber
        lastIssuedFrame = sequence
        isIdle = false
        lock.unlock()

        drawable.addPresentedHandler { [self] presented in
            recordPresented(
                sequence: sequence,
                presentedTime: presented.presentedTime,
                refresh: refresh,
                presentsWithTransaction: presentsWithTransaction
            )
        }
    }

    func recordPresented(
        sequence: UInt64,
        presentedTime: CFTimeInterval,
        refresh: RefreshInfo,
        presentsWithTransaction: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }

        let wasPresented = presentedTime.isFinite && presentedTime > 0
        let interval: CFTimeInterval?
        if wasPresented, let previous = lastPresentedTime {
            interval = presentedTime >= previous ? presentedTime - previous : nil
        } else {
            interval = nil
        }
        if wasPresented,
           lastPresentedTime == nil || presentedTime >= (lastPresentedTime ?? 0) {
            lastPresentedTime = presentedTime
            lastPresentedFrame = sequence
        }

        let intervalValue = interval.map { Self.number($0 * 1_000) } ?? "null"
        let line = """
        {"schema":"qlaunch.metal-present.v1","event":"frame","frame":\(sequence),\
        "presented":\(wasPresented ? "true" : "false"),\
        "presented_time":\(Self.number(presentedTime)),\
        "interval_ms":\(intervalValue),\
        "refresh_hz":\(refresh.refreshHz),\
        "requested_hz":\(max(1, refresh.requestedFramesPerSecond)),\
        "transaction_present":\(presentsWithTransaction ? "true" : "false")}

        """
        output(line)
    }

    func recordIdle(at time: CFTimeInterval, refresh: RefreshInfo) {
        lock.lock()
        defer { lock.unlock() }
        guard !isIdle else { return }
        isIdle = true

        let presentedTime = lastPresentedTime.map(Self.number) ?? "null"
        let line = """
        {"schema":"qlaunch.metal-present.v1","event":"idle",\
        "observed_time":\(Self.number(time)),\
        "last_issued_frame":\(lastIssuedFrame),\
        "last_presented_frame":\(lastPresentedFrame),\
        "last_presented_time":\(presentedTime),\
        "refresh_hz":\(refresh.refreshHz),\
        "requested_hz":\(max(1, refresh.requestedFramesPerSecond))}

        """
        output(line)
    }

    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        return String(value)
    }

    private static func fileOutput(path: String) -> ((String) -> Void)? {
        guard !path.isEmpty else { return nil }
        processOutputLock.lock()
        defer { processOutputLock.unlock() }

        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                return nil
            }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        return { line in
            processOutputLock.lock()
            defer { processOutputLock.unlock() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    private static func standardErrorOutput() -> (String) -> Void {
        { line in
            processOutputLock.lock()
            defer { processOutputLock.unlock() }
            try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
        }
    }
}
