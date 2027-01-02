import CoreGraphics
import Foundation

/// Top-level presentation mode for the Launchpad panel.
///
/// Fullscreen keeps the existing system-Launchpad-style overlay. Half-screen
/// presents a centered, rounded panel on the screen that currently contains
/// the mouse pointer.
public enum LaunchpadPanelMode: String, CaseIterable, Identifiable, Sendable {
    case fullscreen
    case halfScreen = "half-screen"

    public static let defaultsKey = "launchpadPanelMode"
    public static let defaultMode: Self = .fullscreen

    public var id: String { rawValue }

    public var isHalfScreen: Bool { self == .halfScreen }

    public static var current: Self {
        resolved(defaults: .standard)
    }

    public static func resolved(defaults: UserDefaults) -> Self {
        guard let raw = defaults.string(forKey: defaultsKey),
              let mode = Self(rawValue: raw) else {
            return defaultMode
        }
        return mode
    }
}

/// Geometry, chrome and presentation constants for the centered half-screen
/// panel. All values are expressed in points.
public enum HalfScreenPanelMetrics {
    public static let automaticSizeKey = "halfScreenAutomaticSize"
    public static let aspectRatio: CGFloat = 1.4

    public static func automaticFrame(in visible: CGRect, minimumHeight: CGFloat) -> CGRect {
        guard visible.width > 0, visible.height > 0 else { return .zero }
        let limit = min(visible.height, visible.width / aspectRatio)
        let desired = min(600, visible.height * 0.68, visible.width * 0.84 / aspectRatio)
        let height = min(limit, max(minimumHeight, desired))
        let width = height * aspectRatio
        return CGRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                      width: width, height: height)
    }

    public static let defaultWidthFraction: CGFloat = 0.68
    public static let defaultHeightFraction: CGFloat = 0.56
    public static let minimumWidthFraction: CGFloat = 0.35
    public static let maximumWidthFraction: CGFloat = 1.0
    public static let minimumHeightFraction: CGFloat = 0.30
    public static let maximumHeightFraction: CGFloat = 1.0
    public static let maximumWidth: CGFloat = 1200
    public static let minimumWidth: CGFloat = 360
    public static let minimumHeight: CGFloat = 260
    /// Width of the draggable border strip inside the panel edge.
    public static let resizeEdgeThickness: CGFloat = 10
    /// Corner hit region length along each edge, covering the rounded corner.
    public static let resizeCornerLength: CGFloat = 24
    /// Extra hit slop outside the panel edge inside the transparent host margin.
    public static let resizeOuterSlop: CGFloat = 4
    public static let cornerRadius: CGFloat = 32
    public static let borderWidth: CGFloat = 1
    public static let presentationScale: CGFloat = 1.06
    /// Transparent margin kept around the half-screen panel on every side so
    /// the 1.06 presentation scale never clips against the window bounds.
    public static let presentationMarginFraction: CGFloat = (presentationScale - 1) / 2
    public static let fadeInDuration: CFTimeInterval = 0.24
    public static let fadeOutDuration: CFTimeInterval = 0.18

    public static func duration(from progress: CGFloat, opening: Bool) -> CFTimeInterval {
        let phase = min(1, max(0, Double(progress)))
        return opening ? (1 - phase) * fadeInDuration : phase * fadeOutDuration
    }

    /// Presentation scale for a gesture/animation progress: 1.06 at 0 and 1 at 1.
    public static func scale(for progress: CGFloat) -> CGFloat {
        let phase = min(1, max(0, progress))
        return presentationScale + (1 - presentationScale) * phase
    }

    /// Window frame that hosts the half-screen panel with transparent margin
    /// on all sides for the presentation scale.
    public static func windowFrame(for panelFrame: CGRect) -> CGRect {
        let frame = panelFrame.standardized
        guard frame.width > 0, frame.height > 0 else { return frame }
        let marginX = ceil(frame.width * presentationMarginFraction) + 1
        let marginY = ceil(frame.height * presentationMarginFraction) + 1
        return frame.insetBy(dx: -marginX, dy: -marginY)
    }

    /// Container frame inside the expanded window: the original panel size,
    /// centered in the window.
    public static func containerFrame(in windowBounds: CGRect, panelSize: CGSize) -> CGRect {
        let bounds = windowBounds.standardized
        return CGRect(
            x: bounds.midX - panelSize.width / 2,
            y: bounds.midY - panelSize.height / 2,
            width: panelSize.width,
            height: panelSize.height
        )
    }

    public static func clampedWidthFraction(_ value: CGFloat) -> CGFloat {
        min(max(value, minimumWidthFraction), maximumWidthFraction)
    }

    public static func clampedHeightFraction(_ value: CGFloat) -> CGFloat {
        min(max(value, minimumHeightFraction), maximumHeightFraction)
    }

    /// Largest panel size whose expanded presentation window still fits
    /// inside the screen's visible frame. The transparent host margin is
    /// included so the 1.06 presentation animation never clips on screen.
    public static func maximumPanelSize(in visibleFrame: CGRect) -> CGSize {
        let safe = visibleFrame.standardized
        guard safe.width > 0, safe.height > 0 else { return .zero }
        return CGSize(
            width: maximumPanelDimension(fitting: safe.width),
            height: maximumPanelDimension(fitting: safe.height)
        )
    }

    private static func maximumPanelDimension(fitting available: CGFloat) -> CGFloat {
        guard available.isFinite, available > 0 else { return 0 }
        var low: CGFloat = 0
        var high = available
        for _ in 0..<48 {
            let mid = (low + high) / 2
            let windowDimension = mid + 2 * (ceil(mid * presentationMarginFraction) + 1)
            if windowDimension <= available {
                low = mid
            } else {
                high = mid
            }
        }
        return max(0, low)
    }

    /// Smallest resizable panel dimensions that keep the half-screen grid usable.
    /// Capped by the screen maximum so tiny displays still have a valid range.
    public static func minimumPanelSize(in visibleFrame: CGRect) -> CGSize {
        let maximum = maximumPanelSize(in: visibleFrame)
        guard maximum.width > 0, maximum.height > 0 else { return .zero }
        return CGSize(
            width: min(minimumWidth, maximum.width),
            height: min(minimumHeight, maximum.height)
        )
    }

    public static func centeredFrame(for size: CGSize, in visibleFrame: CGRect) -> CGRect {
        let safe = visibleFrame.standardized
        return CGRect(
            x: safe.midX - size.width / 2,
            y: safe.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Constrains a requested panel size to the current screen while preserving
    /// its aspect ratio and leaving the presentation margin around the panel.
    public static func constrainedPanelSize(_ size: CGSize, in visibleFrame: CGRect) -> CGSize {
        let safe = visibleFrame.standardized
        guard size.width > 0, size.height > 0,
              safe.width > 0, safe.height > 0 else { return size }
        let maximum = maximumPanelSize(in: safe)
        guard maximum.width > 0, maximum.height > 0 else { return size }
        let minimum = minimumPanelSize(in: safe)
        var minScale = max(minimum.width / size.width, minimum.height / size.height)
        let maxScale = min(maximum.width / size.width, maximum.height / size.height)
        if minScale > maxScale { minScale = maxScale }
        let scale = min(max(1, minScale), maxScale)
        guard abs(scale - 1) > 0.0000001 else { return size }
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// Resolves which edge/corner resize handle contains a point in the
    /// host view's coordinate space. Points outside the small outer slop or
    /// inside the panel body return `nil`.
    public static func resizeEdges(at point: CGPoint, in panelFrame: CGRect) -> HalfScreenResizeEdges? {
        let frame = panelFrame.standardized
        guard frame.width > 0, frame.height > 0 else { return nil }
        let expanded = frame.insetBy(dx: -resizeOuterSlop, dy: -resizeOuterSlop)
        guard expanded.contains(point) else { return nil }

        let fromLeft = point.x - frame.minX
        let fromRight = frame.maxX - point.x
        let fromBottom = point.y - frame.minY
        let fromTop = frame.maxY - point.y

        var edges: HalfScreenResizeEdges = []
        if fromLeft <= resizeEdgeThickness { edges.insert(.left) }
        if fromRight <= resizeEdgeThickness { edges.insert(.right) }
        if fromBottom <= resizeEdgeThickness { edges.insert(.bottom) }
        if fromTop <= resizeEdgeThickness { edges.insert(.top) }

        let nearLeft = fromLeft <= resizeCornerLength
        let nearRight = fromRight <= resizeCornerLength
        let nearBottom = fromBottom <= resizeCornerLength
        let nearTop = fromTop <= resizeCornerLength
        if nearLeft && nearTop { edges.formUnion(.topLeft) }
        if nearRight && nearTop { edges.formUnion(.topRight) }
        if nearLeft && nearBottom { edges.formUnion(.bottomLeft) }
        if nearRight && nearBottom { edges.formUnion(.bottomRight) }

        return edges.isEmpty ? nil : edges
    }

    /// Centered panel frame inside the screen's visible frame (which already
    /// excludes the menu bar and Dock). Width is capped at `maximumWidth`.
    public static func frame(
        in visibleFrame: CGRect,
        widthFraction: CGFloat = defaultWidthFraction,
        heightFraction: CGFloat = defaultHeightFraction
    ) -> CGRect {
        let safeFrame = visibleFrame.standardized
        guard safeFrame.width > 0, safeFrame.height > 0 else { return .zero }

        let requestedWidth = safeFrame.width * clampedWidthFraction(widthFraction)
        let requestedHeight = safeFrame.height * clampedHeightFraction(heightFraction)
        let width = min(
            max(requestedWidth, min(minimumWidth, safeFrame.width)),
            min(maximumWidth, safeFrame.width)
        )
        let height = min(
            max(requestedHeight, min(minimumHeight, safeFrame.height)),
            safeFrame.height
        )
        return CGRect(
            x: safeFrame.midX - width / 2,
            y: safeFrame.midY - height / 2,
            width: width,
            height: height
        )
    }
}

/// Edges and corners of the half-screen panel that can drive a proportional
/// symmetric resize. Uses global/AppKit coordinates (positive Y is up).
public struct HalfScreenResizeEdges: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let left = HalfScreenResizeEdges(rawValue: 1 << 0)
    public static let right = HalfScreenResizeEdges(rawValue: 1 << 1)
    public static let bottom = HalfScreenResizeEdges(rawValue: 1 << 2)
    public static let top = HalfScreenResizeEdges(rawValue: 1 << 3)

    public static let topLeft: HalfScreenResizeEdges = [.top, .left]
    public static let topRight: HalfScreenResizeEdges = [.top, .right]
    public static let bottomLeft: HalfScreenResizeEdges = [.bottom, .left]
    public static let bottomRight: HalfScreenResizeEdges = [.bottom, .right]

    public static let allDirections: [HalfScreenResizeEdges] = [
        .left, .right, .top, .bottom,
        .topLeft, .topRight, .bottomLeft, .bottomRight
    ]

    /// -1 for the left edge, +1 for the right edge, 0 when neither/both.
    public var horizontalSign: CGFloat {
        switch (contains(.left), contains(.right)) {
        case (true, false): return -1
        case (false, true): return 1
        default: return 0
        }
    }

    /// -1 for the bottom edge, +1 for the top edge, 0 when neither/both.
    public var verticalSign: CGFloat {
        switch (contains(.top), contains(.bottom)) {
        case (true, false): return 1
        case (false, true): return -1
        default: return 0
        }
    }

    public var isCorner: Bool {
        horizontalSign != 0 && verticalSign != 0
    }

    public var isEdge: Bool {
        (horizontalSign != 0) != (verticalSign != 0)
    }
}

/// One continuous edge/corner drag. Every event recomputes the size from the
/// original panel size and pointer, so moving the window during the gesture
/// cannot accumulate center drift or scale error.
public struct HalfScreenResizeSession: Equatable, Sendable {
    public let edges: HalfScreenResizeEdges
    public let initialSize: CGSize
    public let initialPointer: CGPoint
    public let visibleFrame: CGRect
    public let aspectRatio: CGFloat
    public let minimumScale: CGFloat
    public let maximumScale: CGFloat

    public init?(
        edges: HalfScreenResizeEdges,
        initialSize: CGSize,
        initialPointer: CGPoint,
        visibleFrame: CGRect
    ) {
        guard (edges.horizontalSign != 0 || edges.verticalSign != 0),
              initialSize.width > 0, initialSize.height > 0 else { return nil }
        let safe = visibleFrame.standardized
        guard safe.width > 0, safe.height > 0 else { return nil }
        let maximum = HalfScreenPanelMetrics.maximumPanelSize(in: safe)
        guard maximum.width > 0, maximum.height > 0 else { return nil }
        let minimum = HalfScreenPanelMetrics.minimumPanelSize(in: safe)

        var minScale = max(
            minimum.width / initialSize.width,
            minimum.height / initialSize.height
        )
        let maxScale = min(
            maximum.width / initialSize.width,
            maximum.height / initialSize.height
        )
        if minScale > maxScale { minScale = maxScale }

        self.edges = edges
        self.initialSize = initialSize
        self.initialPointer = initialPointer
        self.visibleFrame = safe
        self.aspectRatio = initialSize.width / initialSize.height
        self.minimumScale = minScale
        self.maximumScale = maxScale
    }

    public var center: CGPoint {
        CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)
    }

    public func scale(for pointer: CGPoint) -> CGFloat {
        let delta = CGPoint(
            x: pointer.x - initialPointer.x,
            y: pointer.y - initialPointer.y
        )
        let halfWidth = initialSize.width / 2
        let halfHeight = initialSize.height / 2
        let horizontal = edges.horizontalSign
        let vertical = edges.verticalSign
        let rawScale: CGFloat
        if horizontal != 0 && vertical != 0 {
            // Project pointer motion onto the corner's diagonal scaling ray.
            let vx = horizontal * halfWidth
            let vy = vertical * halfHeight
            let lengthSquared = vx * vx + vy * vy
            guard lengthSquared > 0 else { return 1 }
            rawScale = 1 + (delta.x * vx + delta.y * vy) / lengthSquared
        } else if horizontal != 0 {
            rawScale = 1 + (delta.x * horizontal) / max(halfWidth, 1)
        } else if vertical != 0 {
            rawScale = 1 + (delta.y * vertical) / max(halfHeight, 1)
        } else {
            rawScale = 1
        }
        return min(max(rawScale, minimumScale), maximumScale)
    }

    public func panelSize(for pointer: CGPoint) -> CGSize {
        let factor = scale(for: pointer)
        return CGSize(width: initialSize.width * factor, height: initialSize.height * factor)
    }

    public func panelFrame(for pointer: CGPoint) -> CGRect {
        HalfScreenPanelMetrics.centeredFrame(
            for: panelSize(for: pointer),
            in: visibleFrame
        )
    }
}

/// Session-only memory for a user-resized half-screen panel. Reopening on the
/// same screen restores the requested size, while each screen placement asks
/// for a frame constrained to that screen's visible area and margin.
public struct HalfScreenPanelSizeSession: Equatable, Sendable {
    public private(set) var requestedSize: CGSize?

    public init(requestedSize: CGSize? = nil) {
        if let requestedSize, requestedSize.width > 0, requestedSize.height > 0 {
            self.requestedSize = requestedSize
        } else {
            self.requestedSize = nil
        }
    }

    public mutating func record(size: CGSize, in visibleFrame: CGRect) {
        let constrained = HalfScreenPanelMetrics.constrainedPanelSize(size, in: visibleFrame)
        guard constrained.width > 0, constrained.height > 0 else { return }
        requestedSize = constrained
    }

    public mutating func reset() {
        requestedSize = nil
    }

    public func panelSize(in visibleFrame: CGRect) -> CGSize? {
        guard let requestedSize else { return nil }
        return HalfScreenPanelMetrics.constrainedPanelSize(requestedSize, in: visibleFrame)
    }

    public func panelFrame(in visibleFrame: CGRect) -> CGRect? {
        guard let size = panelSize(in: visibleFrame) else { return nil }
        return HalfScreenPanelMetrics.centeredFrame(for: size, in: visibleFrame)
    }
}

/// User-adjustable grid configuration for half-screen mode. Defaults to the
/// 7 × 3, 80pt layout requested for the centered panel.
public struct HalfScreenGridConfiguration: Equatable, Sendable {
    public static let defaultColumns = 7
    public static let defaultRows = 3
    public static let defaultIconPointSize: CGFloat = 80
    public static let minimumColumns = 4
    public static let maximumColumns = 10
    public static let minimumRows = 2
    public static let maximumRows = 6
    public static let minimumIconPointSize: CGFloat = 48
    public static let maximumIconPointSize: CGFloat = 128

    public var columns: Int
    public var rows: Int
    public var iconPointSize: CGFloat

    public init(
        columns: Int = defaultColumns,
        rows: Int = defaultRows,
        iconPointSize: CGFloat = defaultIconPointSize
    ) {
        self.columns = min(max(columns, Self.minimumColumns), Self.maximumColumns)
        self.rows = min(max(rows, Self.minimumRows), Self.maximumRows)
        self.iconPointSize = min(
            max(iconPointSize, Self.minimumIconPointSize),
            Self.maximumIconPointSize
        )
    }

    public static let `default` = HalfScreenGridConfiguration()

    public var pageCapacity: Int { columns * rows }
}

/// Adaptive geometry for the half-screen grid. The configured icon size is
/// clamped so every cell fits inside the panel's usable area.
public struct HalfScreenGridMetrics: Equatable, Sendable {
    public let size: CGSize
    public let configuration: HalfScreenGridConfiguration
    public let safeInsets: LaunchpadSafeInsets
    public let iconSize: CGFloat
    public let cellWidth: CGFloat
    public let cellHeight: CGFloat
    public let gridWidth: CGFloat
    public let gridHeight: CGFloat
    public let gridLeft: CGFloat
    public let gridTop: CGFloat
    public let columns: Int
    public let rows: Int

    public init(
        size: CGSize,
        configuration: HalfScreenGridConfiguration = .default,
        safeInsets: LaunchpadSafeInsets = .zero
    ) {
        self.size = size
        self.configuration = configuration
        self.safeInsets = safeInsets
        columns = configuration.columns
        rows = configuration.rows

        let horizontalInset: CGFloat = 40
        let topInset: CGFloat = 84
        let bottomInset: CGFloat = 32
        let gap: CGFloat = 8
        let usableWidth = max(size.width - safeInsets.left - safeInsets.right, 1)
        let usableHeight = max(size.height - safeInsets.top - safeInsets.bottom, 1)
        let availableWidth = max(usableWidth - horizontalInset * 2, 1)
        let availableHeight = max(usableHeight - topInset - bottomInset, 1)

        let maxByWidth = (availableWidth - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let maxByHeight = availableHeight / CGFloat(rows) - 30
        iconSize = max(24, min(configuration.iconPointSize, maxByWidth, maxByHeight))
        cellWidth = availableWidth / CGFloat(columns)
        cellHeight = availableHeight / CGFloat(rows)
        gridWidth = cellWidth * CGFloat(columns)
        gridHeight = cellHeight * CGFloat(rows)
        gridLeft = safeInsets.left + horizontalInset + (availableWidth - gridWidth) / 2
        gridTop = safeInsets.top + topInset + (availableHeight - gridHeight) / 2
    }

    public var pageCapacity: Int { columns * rows }

    /// Icon center in top-left coordinates for a local slot on a page.
    public func iconCenter(localIndex: Int, page: Int, pageOffset: Double) -> CGPoint {
        let column = localIndex % columns
        let row = localIndex / columns
        let shift = CGFloat(Double(page) - pageOffset) * gridHeight
        return CGPoint(
            x: gridLeft + cellWidth * (CGFloat(column) + 0.5),
            y: gridTop + cellHeight * (CGFloat(row) + 0.5) + shift
        )
    }

    public func cell(at point: CGPoint, offset: Double) -> (page: Int, column: Int, row: Int, localX: CGFloat, localY: CGFloat)? {
        let x = point.x - gridLeft
        let y = point.y - gridTop
        let viewportHeight = max(0, size.height - gridTop)
        guard x >= 0, x < gridWidth, y >= 0, y < viewportHeight else { return nil }
        let contentY = y + CGFloat(offset) * gridHeight
        let page = Int(floor(contentY / gridHeight))
        let localY = contentY - CGFloat(page) * gridHeight
        guard page >= 0 else { return nil }
        return (page, Int(x / cellWidth), min(rows - 1, Int(localY / cellHeight)), x, localY)
    }

    public var scrollViewport: CGRect {
        // Scroll behind the search field. Hit testing still begins at gridTop.
        CGRect(origin: .zero, size: size)
    }

    // Offsets are measured in viewport heights so resizing preserves the visible row.
    public static func limit(count: Int, columns: Int, rows: Int) -> Double {
        let totalRows = (count + columns - 1) / columns
        return Double(max(0, totalRows - rows)) / Double(rows)
    }
}

/// Independent pagination for half-screen mode. The first generation follows
/// the fullscreen item order; later edits are stored under separate keys so
/// the fullscreen pages are never rewritten.
public enum HalfScreenPagination {
    public static let pagesKey = "launchpadHalfScreenPages"

    public static func initialPages(
        fullscreenOrder: [String],
        capacity: Int
    ) -> [LaunchpadCustomPage] {
        LaunchpadCustomPageReconciler.chunkItems(fullscreenOrder, capacity: capacity)
    }

    public static func reconcile(
        pages: [LaunchpadCustomPage],
        fullscreenOrder: [String],
        capacity: Int
    ) -> [LaunchpadCustomPage] {
        let ordered = LaunchpadCustomPageReconciler.reconcile(
            pages: pages, rootItemIDs: fullscreenOrder, capacity: capacity
        )
        return packed(ordered, capacity: capacity)
    }

    public static func packed(_ pages: [LaunchpadCustomPage], capacity: Int) -> [LaunchpadCustomPage] {
        let ids = pages.flatMap(\.itemIDs)
        var result = LaunchpadCustomPageReconciler.chunkItems(ids, capacity: capacity)
        for index in result.indices where pages.indices.contains(index) {
            result[index] = LaunchpadCustomPage(id: pages[index].id, itemIDs: result[index].itemIDs)
        }
        return result
    }

    public static func encode(_ pages: [LaunchpadCustomPage]) throws -> Data {
        try LaunchpadPersistence.encodePages(pages)
    }

    public static func decode(_ data: Data) throws -> [LaunchpadCustomPage] {
        try LaunchpadPersistence.decodePages(data)
    }
}

/// Independent canvas viewport state for half-screen mode.
public struct HalfScreenCanvasState: Equatable, Sendable {
    public static let scaleKey = "halfScreenCanvasScale"
    public static let panXKey = "halfScreenCanvasPanX"
    public static let panYKey = "halfScreenCanvasPanY"
    public static let minimumScale: CGFloat = 0.12
    public static let maximumScale: CGFloat = 8

    public var scale: CGFloat
    public var pan: CGPoint

    public init(scale: CGFloat = 1, pan: CGPoint = .zero) {
        self.scale = min(max(scale, Self.minimumScale), Self.maximumScale)
        self.pan = pan
    }

    public static func load(defaults: UserDefaults = .standard) -> HalfScreenCanvasState? {
        guard defaults.object(forKey: scaleKey) != nil else { return nil }
        let scale = CGFloat(defaults.double(forKey: scaleKey))
        let pan = CGPoint(
            x: CGFloat(defaults.double(forKey: panXKey)),
            y: CGFloat(defaults.double(forKey: panYKey))
        )
        return HalfScreenCanvasState(scale: scale, pan: pan)
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(Double(scale), forKey: Self.scaleKey)
        defaults.set(Double(pan.x), forKey: Self.panXKey)
        defaults.set(Double(pan.y), forKey: Self.panYKey)
    }
}

/// Persistence helpers for half-screen preferences. Tests can inject a
/// dedicated `UserDefaults` suite so the user's real preferences are untouched.
public enum HalfScreenPreferences {
    public static let canvasKey = "halfScreenInfiniteCanvas"
    public static let widthFractionKey = "halfScreenWidthFraction"
    public static let heightFractionKey = "halfScreenHeightFraction"
    private static let resizedGeometryKey = "halfScreenResizedGeometry"
    private static let resizedSizeKey = "halfScreenResizedSize"
    public static let gridColumnsKey = "halfScreenGridColumns"
    public static let gridRowsKey = "halfScreenGridRows"
    public static let gridIconPointSizeKey = "halfScreenGridIconPointSize"

    public static func widthFraction(defaults: UserDefaults = .standard) -> CGFloat {
        guard defaults.object(forKey: widthFractionKey) != nil else {
            return HalfScreenPanelMetrics.defaultWidthFraction
        }
        return HalfScreenPanelMetrics.clampedWidthFraction(
            CGFloat(defaults.double(forKey: widthFractionKey))
        )
    }

    public static func heightFraction(defaults: UserDefaults = .standard) -> CGFloat {
        guard defaults.object(forKey: heightFractionKey) != nil else {
            return HalfScreenPanelMetrics.defaultHeightFraction
        }
        return HalfScreenPanelMetrics.clampedHeightFraction(
            CGFloat(defaults.double(forKey: heightFractionKey))
        )
    }

    public static func gridConfiguration(
        defaults: UserDefaults = .standard
    ) -> HalfScreenGridConfiguration {
        let columns = defaults.object(forKey: gridColumnsKey) as? Int
            ?? HalfScreenGridConfiguration.defaultColumns
        let rows = defaults.object(forKey: gridRowsKey) as? Int
            ?? HalfScreenGridConfiguration.defaultRows
        let iconPointSize = defaults.object(forKey: gridIconPointSizeKey) as? Double
            ?? Double(HalfScreenGridConfiguration.defaultIconPointSize)
        return HalfScreenGridConfiguration(
            columns: columns,
            rows: rows,
            iconPointSize: CGFloat(iconPointSize)
        )
    }

    public static func setWidthFraction(
        _ value: CGFloat,
        defaults: UserDefaults = .standard
    ) {
        clearResizedGeometry(defaults: defaults)
        defaults.set(
            Double(HalfScreenPanelMetrics.clampedWidthFraction(value)),
            forKey: widthFractionKey
        )
    }

    public static func setHeightFraction(
        _ value: CGFloat,
        defaults: UserDefaults = .standard
    ) {
        clearResizedGeometry(defaults: defaults)
        defaults.set(
            Double(HalfScreenPanelMetrics.clampedHeightFraction(value)),
            forKey: heightFractionKey
        )
    }

    private static func clearResizedGeometry(defaults: UserDefaults) {
        defaults.removeObject(forKey: resizedGeometryKey)
        defaults.removeObject(forKey: resizedSizeKey)
    }

    /// Persists the completed size and its screen fractions, and leaves automatic sizing.
    public static func saveResizedSize(
        _ size: CGSize,
        in visibleFrame: CGRect,
        defaults: UserDefaults = .standard
    ) {
        let visible = visibleFrame.standardized
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              visible.width.isFinite, visible.height.isFinite,
              visible.width > 0, visible.height > 0 else { return }
        let widthFraction = size.width / visible.width
        let heightFraction = size.height / visible.height
        guard widthFraction.isFinite, heightFraction.isFinite,
              widthFraction > 0, widthFraction <= 1,
              heightFraction > 0, heightFraction <= 1 else { return }
        defaults.set(Double(widthFraction), forKey: widthFractionKey)
        defaults.set(Double(heightFraction), forKey: heightFractionKey)
        defaults.set([Double(size.width), Double(size.height)], forKey: resizedSizeKey)
        defaults.set(true, forKey: resizedGeometryKey)
        defaults.set(false, forKey: HalfScreenPanelMetrics.automaticSizeKey)
    }

    public static func hasResizedGeometry(
        defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.bool(forKey: resizedGeometryKey)
    }

    /// Restores a completed resize without applying the settings sliders'
    /// narrower limits or the fixed automatic width cap. Other screens still
    /// constrain the restored size to their visible area.
    public static func resizedFrame(
        in visibleFrame: CGRect,
        defaults: UserDefaults = .standard
    ) -> CGRect? {
        guard hasResizedGeometry(defaults: defaults) else { return nil }
        let visible = visibleFrame.standardized
        guard visible.width.isFinite, visible.height.isFinite,
              visible.width > 0, visible.height > 0,
              let widthFraction = storedFraction(forKey: widthFractionKey, defaults: defaults),
              let heightFraction = storedFraction(forKey: heightFractionKey, defaults: defaults)
        else { return nil }
        // Keep the original size as the source for every screen. Saving a
        // constrained size here would lose the aspect ratio on subsequent moves.
        // Older saves contain only fractions, so retain their original behavior.
        let savedSize = defaults.array(forKey: resizedSizeKey) as? [Double]
        let requested: CGSize
        if let savedSize, savedSize.count == 2,
           savedSize.allSatisfy({ $0.isFinite && $0 > 0 }) {
            requested = CGSize(width: savedSize[0], height: savedSize[1])
        } else {
            requested = CGSize(
                width: visible.width * widthFraction,
                height: visible.height * heightFraction
            )
        }
        let size = HalfScreenPanelMetrics.constrainedPanelSize(requested, in: visible)
        return HalfScreenPanelMetrics.centeredFrame(for: size, in: visible)
    }

    private static func storedFraction(
        forKey key: String,
        defaults: UserDefaults
    ) -> CGFloat? {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return nil }
        let value = CGFloat(number.doubleValue)
        guard value.isFinite, value > 0, value <= 1 else { return nil }
        return value
    }

    public static func setGridConfiguration(
        _ configuration: HalfScreenGridConfiguration,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(configuration.columns, forKey: gridColumnsKey)
        defaults.set(configuration.rows, forKey: gridRowsKey)
        defaults.set(Double(configuration.iconPointSize), forKey: gridIconPointSizeKey)
    }
}
