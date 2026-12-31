import CoreGraphics
import Foundation
import QLaunchpadCore

/// Layout metrics for a Launchpad-style icon grid.
/// Icon texture pixel size normally follows the selected render quality. Compact
/// 64pt layouts always bake at 128px so their textures stay at the intended 2× size.
enum GridLayoutPreset: String, CaseIterable, Identifiable {
    case fourByTwo = "4x2-256"
    case fiveByFour = "5x4-128"
    case sixByFour = "6x4-128"
    case sevenByFive = "7x5-128"
    case infiniteCanvas = "infinite-canvas-128"
    case infiniteCanvas256 = "infinite-canvas-256"
    case sevenByFiveCompact = "7x5-64"
    case eightBySevenCompact = "8x7-64"
    /// Centered half-screen grid. Its columns, rows and icon size come from
    /// `HalfScreenGridConfiguration` (default 7 × 3, 80pt) and are adjustable.
    case halfScreen = "half-screen"

    static let defaultsKey = LaunchpadPersistence.gridLayoutPresetKey
    static let defaultPreset: Self = .sixByFour
    static let menuGroups: [[Self]] = [
        [.fourByTwo, .fiveByFour, .sixByFour, .sevenByFive, .eightBySevenCompact],
        [.infiniteCanvas]
    ]

    var id: Self { self }

    var columns: Int {
        switch self {
        case .fourByTwo: 4
        case .fiveByFour: 5
        case .sixByFour: 6
        case .sevenByFive, .sevenByFiveCompact: 7
        case .eightBySevenCompact: 8
        case .infiniteCanvas, .infiniteCanvas256: 16
        case .halfScreen: HalfScreenPreferences.gridConfiguration().columns
        }
    }

    var rows: Int {
        switch self {
        case .fourByTwo: 2
        case .fiveByFour, .sixByFour: 4
        case .sevenByFive, .sevenByFiveCompact: 5
        case .eightBySevenCompact: 7
        case .infiniteCanvas, .infiniteCanvas256: 1
        case .halfScreen: HalfScreenPreferences.gridConfiguration().rows
        }
    }

    var title: String {
        switch self {
        case .fourByTwo: "4 × 2"
        case .fiveByFour: "5 × 4"
        case .sixByFour: "6 × 4"
        case .sevenByFive, .sevenByFiveCompact: "7 × 5"
        case .eightBySevenCompact: "8 × 7"
        case .infiniteCanvas, .infiniteCanvas256: L10n.tr("grid.infiniteCanvas")
        case .halfScreen: "\(columns) × \(rows)"
        }
    }

    /// Stored fullscreen layout preset. Fullscreen layout export/import and
    /// profile operations must keep using this even while half-screen is active.
    static var fullscreenCurrent: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let preset = Self(rawValue: rawValue),
              preset != .halfScreen else {
            return defaultPreset
        }
        return preset
    }

    /// Active render preset for the current panel mode.
    static var current: Self {
        resolved(panelMode: LaunchpadPanelMode.current)
    }

    static func resolved(
        panelMode: LaunchpadPanelMode,
        defaults: UserDefaults = .standard
    ) -> Self {
        if panelMode.isHalfScreen {
            return defaults.bool(forKey: HalfScreenPreferences.canvasKey) ? .infiniteCanvas : .halfScreen
        }
        guard let rawValue = defaults.string(forKey: defaultsKey),
              let preset = Self(rawValue: rawValue),
              preset != .halfScreen else {
            return defaultPreset
        }
        return preset
    }

    var iconPointSize: CGFloat {
        if self == .halfScreen {
            return HalfScreenPreferences.gridConfiguration().iconPointSize
        }
        return IconSizeTier.current.pointSize
    }

    /// Compact layouts tighten the clear space between neighboring icons.
    var spacingScale: CGFloat {
        if self == .halfScreen { return 0.85 }
        return IconSizeTier.current.spacingScale
    }

    /// Texture edge length used to rasterize icons for this layout.
    func iconPixelSize(for quality: IconRenderQuality) -> Int {
        Int(iconPointSize * quality.rasterScale)
    }

    var isInfiniteCanvas: Bool {
        switch self {
        case .infiniteCanvas, .infiniteCanvas256: true
        case .fourByTwo, .fiveByFour, .sixByFour, .sevenByFive,
             .sevenByFiveCompact, .eightBySevenCompact, .halfScreen: false
        }
    }

    /// Row count written to layout snapshots. Paged grids use their fixed
    /// geometry; an infinite canvas grows vertically to contain every root item.
    func exportedRows(itemCount: Int) -> Int {
        guard isInfiniteCanvas else { return rows }
        return max(
            1,
            Int(ceil(Double(max(itemCount, 1)) / Double(columns)))
        )
    }

    /// Infinite canvases share a 128pt world grid and differ only in zoom ceiling.
    var infiniteCanvasMaximumScale: CGFloat {
        isInfiniteCanvas ? iconPointSize / 128 : 1
    }

    /// Sprite size before the infinite-canvas transform is applied.
    var layoutIconPointSize: CGFloat {
        isInfiniteCanvas ? 128 : iconPointSize
    }
}

struct GridMetrics {
    static var columns: Int { current.columns }
    static var rows: Int { current.rows }
    static var pageCapacity: Int { columns * rows }

    private static var current: GridLayoutPreset { GridLayoutPreset.current }

    /// Display size of each app icon in points.
    static var iconPointSize: CGFloat { current.layoutIconPointSize }

    let size: CGSize
    let safeInsets: LaunchpadSafeInsets
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let gridWidth: CGFloat
    let gridHeight: CGFloat
    let gridLeft: CGFloat
    let gridTop: CGFloat
    let iconSize: CGFloat
    let layoutColumns: Int
    let layoutRows: Int
    let layoutCapacity: Int
    private(set) var verticalGrid: HalfScreenGridMetrics?

    init(size: CGSize, safeInsets: LaunchpadSafeInsets = .zero) {
        self.size = size
        self.safeInsets = safeInsets
        let preset = Self.current

        if preset == .halfScreen {
            let grid = HalfScreenGridMetrics(
                size: size, configuration: HalfScreenPreferences.gridConfiguration(), safeInsets: safeInsets
            )
            verticalGrid = grid
            layoutColumns = grid.columns
            layoutRows = grid.rows
            layoutCapacity = grid.pageCapacity
            iconSize = grid.iconSize
            cellWidth = grid.cellWidth
            cellHeight = grid.cellHeight
            gridWidth = grid.gridWidth
            gridHeight = grid.gridHeight
            gridLeft = grid.gridLeft
            gridTop = grid.gridTop
            return
        }
        layoutColumns = preset.columns
        layoutRows = preset.rows
        layoutCapacity = layoutColumns * layoutRows
        let requestedIconSize = preset.layoutIconPointSize
        let spacingScale = preset.spacingScale
        let hInset: CGFloat = 80
        let usableWidth = max(size.width - safeInsets.left - safeInsets.right, 1)
        let availableWidth = max(usableWidth - hInset * 2, 1)
        let minGap: CGFloat = 28

        let vertical = Self.verticalPlacement(
            screenHeight: size.height,
            iconSize: requestedIconSize,
            rows: layoutRows,
            safeInsets: safeInsets
        )
        let usableHeight = max(size.height - safeInsets.top - safeInsets.bottom, 1)
        let availableHeight = max(usableHeight - vertical.insetTop - vertical.insetBottom, 1)

        // Safety clamp: Ensure icon size fits within usable screen bounds for the selected columns and rows.
        let maxFittingWidth = max(48, (availableWidth - minGap * CGFloat(layoutColumns)) / CGFloat(layoutColumns))
        let maxFittingHeight = max(48, (availableHeight - vertical.minCellExtra * CGFloat(layoutRows)) / CGFloat(layoutRows))
        iconSize = min(requestedIconSize, min(maxFittingWidth, maxFittingHeight))

        let idealCell = availableWidth / CGFloat(layoutColumns)
        let maxCellWidth = max(240, iconSize + minGap)
        let unscaledCellWidth = min(max(idealCell, iconSize + minGap), maxCellWidth)
        cellWidth = iconSize
            + (unscaledCellWidth - iconSize) * spacingScale

        let idealRow = availableHeight / CGFloat(layoutRows)
        let unscaledCellHeight = min(
            max(idealRow, iconSize + vertical.minCellExtra),
            vertical.maxCell
        )
        cellHeight = iconSize
            + (unscaledCellHeight - iconSize) * spacingScale

        gridWidth = cellWidth * CGFloat(layoutColumns)
        gridHeight = cellHeight * CGFloat(layoutRows)
        gridLeft = safeInsets.left + (usableWidth - gridWidth) / 2
        if vertical.centerInChromeBand {
            gridTop = Self.centeredGridTop(
                screenHeight: size.height,
                gridHeight: gridHeight,
                cellHeight: cellHeight,
                iconSize: iconSize,
                placement: vertical,
                safeInsets: safeInsets
            )
        } else {
            // Prefer optical center slightly above geometric center in usable space.
            let opticalCenterY = safeInsets.top + (usableHeight - gridHeight) / 2 - vertical.opticalLift
            gridTop = max(safeInsets.top + vertical.insetTop, opticalCenterY)
        }
    }

    /// Comfortable padding on large displays. 7×5 128pt on a 13" built-in
    /// (~1440×900 / 1470×956) cannot keep that padding and still sit in the
    /// band between the search field and the page dots.
    private struct VerticalPlacement {
        var insetTop: CGFloat
        var insetBottom: CGFloat
        var minCellExtra: CGFloat
        var maxCell: CGFloat
        var opticalLift: CGFloat
        var centerInChromeBand: Bool
    }

    private static func verticalPlacement(
        screenHeight: CGFloat,
        iconSize: CGFloat,
        rows: Int,
        safeInsets: LaunchpadSafeInsets
    ) -> VerticalPlacement {
        let comfortable = VerticalPlacement(
            insetTop: 120,
            insetBottom: 96,
            minCellExtra: 48,
            maxCell: max(220, iconSize + 48),
            opticalLift: 12,
            centerInChromeBand: false
        )

        let usableHeight = max(screenHeight - safeInsets.top - safeInsets.bottom, 1)
        let comfortableBlock = (iconSize + comfortable.minCellExtra) * CGFloat(rows)
            + comfortable.insetTop
            + comfortable.insetBottom
        guard usableHeight + 0.5 < comfortableBlock else { return comfortable }

        // Search field occupies 36…74; page capsule sits ~36pt from the bottom.
        let chromeTop = LaunchpadFieldHitArea.topInset
            + LaunchpadFieldHitArea.fieldSize.height
            + 6
        let chromeBottom = LaunchpadPageIndicatorHitArea.bottomInset
            + LaunchpadPageIndicatorHitArea.dotHeight
            + LaunchpadPageIndicatorHitArea.verticalPadding * 2
        return VerticalPlacement(
            insetTop: chromeTop,
            insetBottom: chromeBottom,
            minCellExtra: 40,
            maxCell: comfortable.maxCell,
            opticalLift: 8,
            centerInChromeBand: true
        )
    }

    /// Center the grid, then lift it slightly for the search field. If the
    /// block is taller than the chrome-safe band, pin under the search field
    /// instead of the old 120pt floor (which left 7×5 sitting too low).
    private static func centeredGridTop(
        screenHeight: CGFloat,
        gridHeight: CGFloat,
        cellHeight: CGFloat,
        iconSize: CGFloat,
        placement: VerticalPlacement,
        safeInsets: LaunchpadSafeInsets
    ) -> CGFloat {
        let usableHeight = max(screenHeight - safeInsets.top - safeInsets.bottom, 1)
        let bandAvailable = usableHeight - placement.insetTop - placement.insetBottom
        let opticalTop = safeInsets.top + placement.insetTop + (bandAvailable - gridHeight) / 2 - placement.opticalLift
        let minTop = safeInsets.top + placement.insetTop - cellHeight * 0.5 + iconSize * 0.5
        let maxTop = screenHeight - safeInsets.bottom - placement.insetBottom - gridHeight
        if maxTop + 0.5 < minTop {
            return minTop
        }
        return min(max(opticalTop, minTop), maxTop)
    }

    /// Icon center in **top-left** coordinates (y grows downward). Used by Metal.
    func iconCenter(localIndex: Int, page: Int, pageOffset: Double) -> CGPoint {
        iconCenter(integerLocalIndex: max(0, localIndex), page: page, pageOffset: pageOffset)
    }

    /// Icon center for a fractional local index. Interpolating the cell center
    /// instead of rounding the index keeps reorder animations smooth across
    /// columns and rows.
    func iconCenter(localIndex: Double, page: Int, pageOffset: Double) -> CGPoint {
        let lowerIndex = max(0, Int(floor(localIndex)))
        let upperIndex = min(layoutCapacity - 1, Int(ceil(localIndex)))
        let fraction = CGFloat(localIndex - floor(localIndex))
        let lower = iconCenter(integerLocalIndex: lowerIndex, page: page, pageOffset: pageOffset)
        let upper = iconCenter(integerLocalIndex: upperIndex, page: page, pageOffset: pageOffset)
        return CGPoint(
            x: lower.x + (upper.x - lower.x) * fraction,
            y: lower.y + (upper.y - lower.y) * fraction
        )
    }

    /// Icon center for a fractional position in the complete app catalog.
    /// This allows an item crossing a page boundary to travel continuously.
    func iconCenter(globalIndex: Double, pageOffset: Double) -> CGPoint {
        let lowerIndex = max(0, Int(floor(globalIndex)))
        let upperIndex = max(lowerIndex, Int(ceil(globalIndex)))
        let fraction = CGFloat(globalIndex - floor(globalIndex))
        let lower = iconCenter(
            localIndex: lowerIndex % layoutCapacity,
            page: lowerIndex / layoutCapacity,
            pageOffset: pageOffset
        )
        guard fraction != 0 else { return lower }
        let upper = iconCenter(
            localIndex: upperIndex % layoutCapacity,
            page: upperIndex / layoutCapacity,
            pageOffset: pageOffset
        )
        return CGPoint(
            x: lower.x + (upper.x - lower.x) * fraction,
            y: lower.y + (upper.y - lower.y) * fraction
        )
    }

    private func iconCenter(integerLocalIndex: Int, page: Int, pageOffset: Double) -> CGPoint {
        if let verticalGrid {
            return verticalGrid.iconCenter(localIndex: integerLocalIndex, page: page, pageOffset: pageOffset)
        }
        let column = integerLocalIndex % layoutColumns
        let row = integerLocalIndex / layoutColumns
        let pageShift = CGFloat(Double(page) - pageOffset) * size.width
        return CGPoint(
            x: gridLeft + cellWidth * (CGFloat(column) + 0.5) + pageShift,
            y: gridTop + cellHeight * (CGFloat(row) + 0.5)
        )
    }

    func labelCenter(localIndex: Int, page: Int, pageOffset: Double) -> CGPoint {
        let center = iconCenter(localIndex: localIndex, page: page, pageOffset: pageOffset)
        return CGPoint(x: center.x, y: center.y + iconSize * 0.5 + 16)
    }

    /// Hit-test using AppKit bottom-left point converted to top-left space.
    func hitTest(
        point: CGPoint,
        pageOffset: Double,
        hitRadiusScale: CGFloat = 0.62
    ) -> (page: Int, localIndex: Int)? {
        let topPoint = CGPoint(x: point.x, y: size.height - point.y)
        guard let cell = gridCell(topPoint: topPoint, pageOffset: pageOffset) else { return nil }

        // Require hit near the icon (not the entire cell).
        let dx = cell.localX - cellWidth * (CGFloat(cell.column) + 0.5)
        let dy = cell.localY - cellHeight * (CGFloat(cell.row) + 0.5)
        let hitRadius = iconSize * hitRadiusScale
        guard (dx * dx + dy * dy) <= hitRadius * hitRadius else { return nil }
        return (cell.page, cell.row * layoutColumns + cell.column)
    }

    /// Hit-test that returns the grid slot for the containing cell (including gaps and padding),
    /// without requiring the point to be within the icon's center radius.
    func cellSlot(
        topPoint: CGPoint,
        pageOffset: Double
    ) -> (page: Int, localIndex: Int)? {
        guard let cell = gridCell(topPoint: topPoint, pageOffset: pageOffset) else { return nil }
        return (cell.page, cell.row * layoutColumns + cell.column)
    }

    private func gridCell(
        topPoint: CGPoint,
        pageOffset: Double
    ) -> (page: Int, column: Int, row: Int, localX: CGFloat, localY: CGFloat)? {
        if let verticalGrid {
            return verticalGrid.cell(at: topPoint, offset: pageOffset)
        }
        let relative = (topPoint.x - gridLeft) / max(size.width, 1) + pageOffset
        let page = Int(floor(relative + 1e-6))
        guard page >= 0 else { return nil }

        let pageShift = CGFloat(Double(page) - pageOffset) * size.width
        let localX = topPoint.x - gridLeft - pageShift
        let localY = topPoint.y - gridTop
        let column = Int(floor(localX / cellWidth))
        let row = Int(floor(localY / cellHeight))
        guard row >= 0, row < layoutRows, column >= 0, column < layoutColumns else { return nil }
        return (page, column, row, localX, localY)
    }
}
