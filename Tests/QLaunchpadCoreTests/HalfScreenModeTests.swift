import XCTest
@testable import QLaunchpadCore

final class HalfScreenModeTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "HalfScreenModeTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Panel mode

    func testReverseAnimationUsesRemainingDistance() {
        XCTAssertEqual(HalfScreenPanelMetrics.duration(from: 0.25, opening: false), 0.045, accuracy: 0.001)
        XCTAssertEqual(HalfScreenPanelMetrics.duration(from: 0.25, opening: true), 0.18, accuracy: 0.001)
        XCTAssertEqual(HalfScreenPanelMetrics.duration(from: 1, opening: true), 0)
    }

    func testPanelAndContentStayCenteredDuringReversal() {
        for panel in [CGRect(x: -1400, y: 50, width: 840, height: 600),
                      CGRect(x: 220, y: 100, width: 573.5, height: 410)] {
            let window = HalfScreenPanelMetrics.windowFrame(for: panel)
            let bounds = CGRect(origin: .zero, size: window.size)
            let content = HalfScreenPanelMetrics.containerFrame(in: bounds, panelSize: panel.size)
            XCTAssertEqual(content.offsetBy(dx: window.minX, dy: window.minY), panel)
            for progress: CGFloat in [0, 0.4, 0.8, 0.3, 1] {
                let scale = HalfScreenPanelMetrics.scale(for: progress)
                let scaled = content.insetBy(dx: content.width * (1 - scale) / 2,
                                             dy: content.height * (1 - scale) / 2)
                XCTAssertTrue(bounds.contains(scaled))
                XCTAssertEqual(scaled.midX, bounds.midX, accuracy: 0.001)
                XCTAssertEqual(scaled.midY, bounds.midY, accuracy: 0.001)
            }
        }
    }

    func testPanelModeDefaultsToFullscreen() {
        XCTAssertEqual(LaunchpadPanelMode.resolved(defaults: defaults), .fullscreen)
        XCTAssertFalse(LaunchpadPanelMode.fullscreen.isHalfScreen)
        XCTAssertTrue(LaunchpadPanelMode.halfScreen.isHalfScreen)
    }

    func testPanelModeReadsStoredHalfScreenValue() {
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        XCTAssertEqual(LaunchpadPanelMode.resolved(defaults: defaults), .halfScreen)
    }

    func testPanelModeFallsBackForUnknownValue() {
        defaults.set("unknown-mode", forKey: LaunchpadPanelMode.defaultsKey)
        XCTAssertEqual(LaunchpadPanelMode.resolved(defaults: defaults), .fullscreen)
    }

    // MARK: - Panel geometry

    func testAutomaticPanelKeepsProportionsAcrossScreens() {
        for size in [CGSize(width: 1440, height: 830), CGSize(width: 3440, height: 1360),
                     CGSize(width: 760, height: 1240), CGSize(width: 320, height: 210)] {
            let screen = CGRect(origin: CGPoint(x: -1800, y: 57), size: size)
            let frame = HalfScreenPanelMetrics.automaticFrame(in: screen, minimumHeight: 310)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertEqual(frame.midX, screen.midX, accuracy: 0.001)
            XCTAssertEqual(frame.midY, screen.midY, accuracy: 0.001)
            XCTAssertEqual(frame.width / frame.height, 1.4, accuracy: 0.001)
            XCTAssertLessThanOrEqual(frame.width, 840)
        }
    }

    func testHalfScreenFrameUsesVisibleFrameFractionsAndCenters() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = HalfScreenPanelMetrics.frame(in: visible)

        XCTAssertEqual(frame.width, 1440 * 0.68, accuracy: 0.001)
        XCTAssertEqual(frame.height, 900 * 0.56, accuracy: 0.001)
        XCTAssertEqual(frame.midX, visible.midX, accuracy: 0.001)
        XCTAssertEqual(frame.midY, visible.midY, accuracy: 0.001)
    }

    func testHalfScreenFrameCapsWidthAt1200() {
        let visible = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let frame = HalfScreenPanelMetrics.frame(in: visible)

        XCTAssertEqual(frame.width, 1200, accuracy: 0.001)
        XCTAssertEqual(frame.height, 1440 * 0.56, accuracy: 0.001)
        XCTAssertEqual(frame.midX, visible.midX, accuracy: 0.001)
        XCTAssertEqual(frame.midY, visible.midY, accuracy: 0.001)
    }

    func testHalfScreenFrameClampsFractions() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let narrow = HalfScreenPanelMetrics.frame(
            in: visible,
            widthFraction: 0.01,
            heightFraction: 0.01
        )
        XCTAssertEqual(narrow.width, 1440 * 0.35, accuracy: 0.001)
        XCTAssertEqual(narrow.height, 900 * 0.30, accuracy: 0.001)

        let huge = HalfScreenPanelMetrics.frame(
            in: visible,
            widthFraction: 5,
            heightFraction: 5
        )
        XCTAssertEqual(huge.width, 1200, accuracy: 0.001)
        XCTAssertEqual(huge.height, 900, accuracy: 0.001)
    }

    func testHalfScreenFrameRespectsVisibleFrameOrigin() {
        let visible = CGRect(x: 120, y: 80, width: 1000, height: 700)
        let frame = HalfScreenPanelMetrics.frame(in: visible)

        XCTAssertEqual(frame.midX, visible.midX, accuracy: 0.001)
        XCTAssertEqual(frame.midY, visible.midY, accuracy: 0.001)
        XCTAssertTrue(visible.contains(frame))
    }

    func testHalfScreenFrameNeverExceedsTinyVisibleFrame() {
        let visible = CGRect(x: 0, y: 0, width: 300, height: 200)
        let frame = HalfScreenPanelMetrics.frame(in: visible)

        XCTAssertLessThanOrEqual(frame.width, visible.width)
        XCTAssertLessThanOrEqual(frame.height, visible.height)
        XCTAssertEqual(frame.midX, visible.midX, accuracy: 0.001)
        XCTAssertEqual(frame.midY, visible.midY, accuracy: 0.001)
    }

    func testHalfScreenChromeAndPresentationConstants() {
        XCTAssertEqual(HalfScreenPanelMetrics.cornerRadius, 32)
        XCTAssertEqual(HalfScreenPanelMetrics.borderWidth, 1)
        XCTAssertEqual(HalfScreenPanelMetrics.maximumWidth, 1200)
        XCTAssertEqual(HalfScreenPanelMetrics.presentationScale, 1.06, accuracy: 0.0001)
        XCTAssertEqual(HalfScreenPanelMetrics.fadeInDuration, 0.24, accuracy: 0.0001)
        XCTAssertEqual(HalfScreenPanelMetrics.fadeOutDuration, 0.18, accuracy: 0.0001)
    }

    // MARK: - Grid configuration

    func testHalfScreenGridDefaults() {
        let configuration = HalfScreenGridConfiguration.default
        XCTAssertEqual(configuration.columns, 7)
        XCTAssertEqual(configuration.rows, 3)
        XCTAssertEqual(configuration.iconPointSize, 80)
        XCTAssertEqual(configuration.pageCapacity, 21)
    }

    func testHalfScreenGridClampsValues() {
        let tiny = HalfScreenGridConfiguration(columns: 1, rows: 1, iconPointSize: 1)
        XCTAssertEqual(tiny.columns, HalfScreenGridConfiguration.minimumColumns)
        XCTAssertEqual(tiny.rows, HalfScreenGridConfiguration.minimumRows)
        XCTAssertEqual(tiny.iconPointSize, HalfScreenGridConfiguration.minimumIconPointSize)

        let huge = HalfScreenGridConfiguration(columns: 99, rows: 99, iconPointSize: 999)
        XCTAssertEqual(huge.columns, HalfScreenGridConfiguration.maximumColumns)
        XCTAssertEqual(huge.rows, HalfScreenGridConfiguration.maximumRows)
        XCTAssertEqual(huge.iconPointSize, HalfScreenGridConfiguration.maximumIconPointSize)
    }

    func testHalfScreenGridMetricsAdaptsIconSizeToPanel() {
        let configuration = HalfScreenGridConfiguration.default
        let metrics = HalfScreenGridMetrics(
            size: CGSize(width: 500, height: 300),
            configuration: configuration
        )

        XCTAssertLessThan(metrics.iconSize, configuration.iconPointSize)
        XCTAssertGreaterThanOrEqual(metrics.iconSize, 24)
        XCTAssertEqual(metrics.columns, configuration.columns)
        XCTAssertEqual(metrics.rows, configuration.rows)
        XCTAssertEqual(metrics.pageCapacity, configuration.pageCapacity)
        XCTAssertGreaterThan(metrics.cellWidth, 0)
        XCTAssertGreaterThan(metrics.cellHeight, 0)
        XCTAssertGreaterThanOrEqual(metrics.gridLeft, 0)
        XCTAssertGreaterThanOrEqual(metrics.gridTop, 0)
        XCTAssertLessThanOrEqual(metrics.gridLeft + metrics.gridWidth, 500.001)
        XCTAssertLessThanOrEqual(metrics.gridTop + metrics.gridHeight, 300.001)
    }

    func testHalfScreenGridMetricsKeepsConfiguredIconSizeWhenItFits() {
        let configuration = HalfScreenGridConfiguration.default
        let metrics = HalfScreenGridMetrics(
            size: CGSize(width: 1000, height: 600),
            configuration: configuration
        )

        XCTAssertEqual(metrics.iconSize, configuration.iconPointSize, accuracy: 0.001)
    }

    func testHalfScreenGridMetricsIconCenterAndPageShift() {
        let metrics = HalfScreenGridMetrics(
            size: CGSize(width: 1000, height: 600),
            configuration: .default
        )
        let first = metrics.iconCenter(localIndex: 0, page: 0, pageOffset: 0)
        XCTAssertEqual(first.x, metrics.gridLeft + metrics.cellWidth * 0.5, accuracy: 0.001)
        XCTAssertEqual(first.y, metrics.gridTop + metrics.cellHeight * 0.5, accuracy: 0.001)

        let secondPage = metrics.iconCenter(localIndex: 0, page: 1, pageOffset: 0)
        XCTAssertEqual(secondPage.x, first.x, accuracy: 0.001)
        XCTAssertEqual(secondPage.y - first.y, metrics.gridHeight, accuracy: 0.001)
    }

    func testScrollViewportCoversFullPanelAndShowsIconCrossingGridTop() {
        let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
        let viewport = grid.scrollViewport
        XCTAssertEqual(viewport.minY, 0, accuracy: 0.001)
        XCTAssertEqual(viewport.maxY, grid.size.height, accuracy: 0.001)
        XCTAssertEqual(viewport.height, grid.size.height, accuracy: 0.001)

        let center = grid.iconCenter(localIndex: 0, page: 0, pageOffset: 0.5 / Double(grid.rows))
        let half = grid.iconSize / 2
        let icon = CGRect(x: center.x - half, y: center.y - half, width: grid.iconSize, height: grid.iconSize)
        XCTAssertLessThan(icon.minY, grid.gridTop)
        XCTAssertGreaterThan(icon.maxY, grid.gridTop)
        XCTAssertEqual(icon.intersection(viewport).height, icon.height, accuracy: 0.01)
        XCTAssertTrue(viewport.contains(icon))
    }

    func testScrollViewportExtendsToPanelBottom() {
        let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
        let viewport = grid.scrollViewport
        XCTAssertEqual(viewport.minY, 0, accuracy: 0.001)
        XCTAssertEqual(viewport.maxY, grid.size.height, accuracy: 0.001)
        XCTAssertEqual(viewport.height, grid.size.height, accuracy: 0.001)
    }

    func testCellHitTestingExcludesAreaBehindSearchBox() {
        let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
        let x = grid.gridLeft + grid.cellWidth * 0.5
        let offset = 0.5 / Double(grid.rows)
        let center = grid.iconCenter(localIndex: 0, page: 0, pageOffset: offset)
        let icon = CGRect(
            x: center.x - grid.iconSize / 2,
            y: center.y - grid.iconSize / 2,
            width: grid.iconSize,
            height: grid.iconSize
        )
        XCTAssertLessThan(icon.minY, grid.gridTop)
        XCTAssertNil(grid.cell(at: CGPoint(x: x, y: grid.gridTop - 0.5), offset: offset))
        XCTAssertNil(grid.cell(at: CGPoint(x: x, y: 40), offset: 0))
        XCTAssertNil(grid.cell(at: CGPoint(x: x, y: 0), offset: 0))
    }

    func testCellHitTestingCoversExtendedViewportArea() throws {
        let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
        let x = grid.gridLeft + grid.cellWidth * 0.5
        let extendedY = grid.gridTop + grid.gridHeight + 1

        let topOfNextPage = try XCTUnwrap(
            grid.cell(at: CGPoint(x: x, y: extendedY), offset: 0)
        )
        XCTAssertEqual(topOfNextPage.page, 1)
        XCTAssertEqual(topOfNextPage.column, 0)
        XCTAssertEqual(topOfNextPage.row, 0)

        let shifted = try XCTUnwrap(
            grid.cell(at: CGPoint(x: x, y: extendedY), offset: 0.5)
        )
        XCTAssertEqual(shifted.page, 1)
        XCTAssertEqual(shifted.row, 1)

        XCTAssertNotNil(
            grid.cell(at: CGPoint(x: x, y: grid.size.height - 0.5), offset: 0)
        )
        XCTAssertNil(
            grid.cell(at: CGPoint(x: x, y: grid.size.height), offset: 0)
        )
    }

    func testExtendedViewportPreservesRowSpacingAndLastRowDockingPadding() {
        let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
        XCTAssertEqual(grid.gridHeight, grid.cellHeight * CGFloat(grid.rows), accuracy: 0.001)
        XCTAssertEqual(grid.size.height - (grid.gridTop + grid.gridHeight), 32, accuracy: 0.001)

        let limit = HalfScreenGridMetrics.limit(count: 22, columns: grid.columns, rows: grid.rows)
        let lastRowCenter = grid.iconCenter(localIndex: 0, page: 1, pageOffset: limit)
        XCTAssertEqual(
            lastRowCenter.y,
            grid.gridTop + grid.cellHeight * (CGFloat(grid.rows) - 0.5),
            accuracy: 0.001
        )
    }

    func testScrollAcrossOldPageBoundaryKeepsHitTargetsAligned() throws {
        let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
        for index in 14...27 {
            let point = grid.iconCenter(localIndex: index % 21, page: index / 21, pageOffset: 0.5)
            let hit = try XCTUnwrap(grid.cell(at: point, offset: 0.5))
            XCTAssertEqual(hit.page * 21 + hit.row * 7 + hit.column, index)
        }
        XCTAssertNil(grid.cell(at: CGPoint(x: 200, y: 40), offset: 0.5))
    }

    func testScrollStopsAtLastRow() {
        XCTAssertEqual(HalfScreenGridMetrics.limit(count: 21, columns: 7, rows: 3), 0)
        XCTAssertEqual(HalfScreenGridMetrics.limit(count: 22, columns: 7, rows: 3), 1.0 / 3)
        XCTAssertEqual(HalfScreenGridMetrics.limit(count: 43, columns: 7, rows: 3), 4.0 / 3)
    }

    func testHalfScreenRemovesGapsBetweenSavedPages() {
        let old = [LaunchpadCustomPage(itemIDs: ["c"]), LaunchpadCustomPage(itemIDs: ["a", "b"])]
        let packed = HalfScreenPagination.packed(old, capacity: 2)
        XCTAssertEqual(packed.map(\.itemIDs), [["c","a"],["b"]])
    }

    // MARK: - Independent pagination

    func testHalfScreenPaginationInitialPagesFollowFullscreenOrder() {
        let pages = HalfScreenPagination.initialPages(
            fullscreenOrder: ["a", "b", "c", "d", "e"],
            capacity: 2
        )
        XCTAssertEqual(pages.map(\.itemIDs), [["a", "b"], ["c", "d"], ["e"]])
    }

    func testHalfScreenPaginationInitialPagesAlwaysReturnsOnePage() {
        let pages = HalfScreenPagination.initialPages(fullscreenOrder: [], capacity: 21)
        XCTAssertEqual(pages.count, 1)
        XCTAssertTrue(pages[0].itemIDs.isEmpty)
    }

    func testHalfScreenPaginationReconcilePreservesIndependentOrder() {
        let existing = [
            LaunchpadCustomPage(id: "p1", itemIDs: ["c", "a"]),
            LaunchpadCustomPage(id: "p2", itemIDs: ["b"])
        ]
        let reconciled = HalfScreenPagination.reconcile(
            pages: existing,
            fullscreenOrder: ["a", "b", "c", "d"],
            capacity: 2
        )

        XCTAssertEqual(reconciled.map(\.itemIDs), [["c", "a"], ["b", "d"]])
    }

    func testHalfScreenPaginationReconcileSplitsOverflow() {
        let existing = [LaunchpadCustomPage(id: "p1", itemIDs: ["a", "b", "c"])]
        let reconciled = HalfScreenPagination.reconcile(
            pages: existing,
            fullscreenOrder: ["a", "b", "c"],
            capacity: 2
        )

        XCTAssertEqual(reconciled.map(\.itemIDs), [["a", "b"], ["c"]])
    }

    func testHalfScreenPaginationEncodeDecodeRoundTrip() throws {
        let pages = [
            LaunchpadCustomPage(id: "p1", itemIDs: ["a", "b"]),
            LaunchpadCustomPage(id: "p2", itemIDs: ["c"])
        ]
        let data = try HalfScreenPagination.encode(pages)
        let decoded = try HalfScreenPagination.decode(data)
        XCTAssertEqual(decoded.map(\.id), ["p1", "p2"])
        XCTAssertEqual(decoded.map(\.itemIDs), [["a", "b"], ["c"]])
    }

    // MARK: - Independent canvas state

    func testHalfScreenCanvasStateClampsScale() {
        XCTAssertEqual(HalfScreenCanvasState(scale: 0.001).scale, HalfScreenCanvasState.minimumScale)
        XCTAssertEqual(HalfScreenCanvasState(scale: 999).scale, HalfScreenCanvasState.maximumScale)
    }

    func testHalfScreenCanvasStateRoundTripsThroughDefaults() {
        let state = HalfScreenCanvasState(scale: 1.75, pan: CGPoint(x: 42, y: -18))
        state.save(defaults: defaults)

        let loaded = HalfScreenCanvasState.load(defaults: defaults)
        XCTAssertEqual(loaded?.scale ?? 0, 1.75, accuracy: 0.0001)
        XCTAssertEqual(loaded?.pan.x ?? 0, 42, accuracy: 0.0001)
        XCTAssertEqual(loaded?.pan.y ?? 0, -18, accuracy: 0.0001)
    }

    func testHalfScreenCanvasStateLoadReturnsNilWhenUnset() {
        XCTAssertNil(HalfScreenCanvasState.load(defaults: defaults))
    }

    // MARK: - Preferences

    func testHalfScreenPreferencesDefaults() {
        XCTAssertEqual(
            HalfScreenPreferences.widthFraction(defaults: defaults),
            HalfScreenPanelMetrics.defaultWidthFraction,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            HalfScreenPreferences.heightFraction(defaults: defaults),
            HalfScreenPanelMetrics.defaultHeightFraction,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            HalfScreenPreferences.gridConfiguration(defaults: defaults),
            HalfScreenGridConfiguration.default
        )
    }

    func testHalfScreenPreferencesPersistClampedValues() {
        HalfScreenPreferences.setWidthFraction(0.01, defaults: defaults)
        HalfScreenPreferences.setHeightFraction(5, defaults: defaults)
        HalfScreenPreferences.setGridConfiguration(
            HalfScreenGridConfiguration(columns: 9, rows: 4, iconPointSize: 96),
            defaults: defaults
        )

        XCTAssertEqual(
            HalfScreenPreferences.widthFraction(defaults: defaults),
            HalfScreenPanelMetrics.minimumWidthFraction,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            HalfScreenPreferences.heightFraction(defaults: defaults),
            HalfScreenPanelMetrics.maximumHeightFraction,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            HalfScreenPreferences.gridConfiguration(defaults: defaults),
            HalfScreenGridConfiguration(columns: 9, rows: 4, iconPointSize: 96)
        )
    }

    func testCompletedResizePersistsFractionsAndRestoresExactSameScreenSize() throws {
        let visible = CGRect(x: -1920, y: 120, width: 1440, height: 900)
        let finalSize = CGSize(width: 360, height: 260)
        defaults.set(true, forKey: HalfScreenPanelMetrics.automaticSizeKey)

        HalfScreenPreferences.saveResizedSize(finalSize, in: visible, defaults: defaults)

        XCTAssertFalse(defaults.bool(forKey: HalfScreenPanelMetrics.automaticSizeKey))
        XCTAssertEqual(
            defaults.double(forKey: HalfScreenPreferences.widthFractionKey),
            0.25,
            accuracy: 0.000000000001
        )
        XCTAssertEqual(
            defaults.double(forKey: HalfScreenPreferences.heightFractionKey),
            260.0 / 900.0,
            accuracy: 0.000000000001
        )

        let restored = try XCTUnwrap(HalfScreenPreferences.resizedFrame(
            in: visible,
            defaults: defaults
        ))
        XCTAssertEqual(restored.width, finalSize.width, accuracy: 0.000001)
        XCTAssertEqual(restored.height, finalSize.height, accuracy: 0.000001)
        XCTAssertEqual(restored.midX, visible.midX, accuracy: 0.000001)
        XCTAssertEqual(restored.midY, visible.midY, accuracy: 0.000001)
    }

    func testCompletedResizeRestoresSizeBeyondSettingsWidthCap() throws {
        let visible = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let finalSize = CGSize(width: 1600, height: 640)
        HalfScreenPreferences.saveResizedSize(finalSize, in: visible, defaults: defaults)

        let restored = try XCTUnwrap(HalfScreenPreferences.resizedFrame(
            in: visible,
            defaults: defaults
        ))
        XCTAssertEqual(restored.size.width, finalSize.width, accuracy: 0.000001)
        XCTAssertEqual(restored.size.height, finalSize.height, accuracy: 0.000001)
        XCTAssertGreaterThan(restored.width, HalfScreenPanelMetrics.maximumWidth)
    }

    func testSettingsFractionChangeReplacesCompletedResizeGeometry() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        HalfScreenPreferences.saveResizedSize(
            CGSize(width: 400, height: 300),
            in: visible,
            defaults: defaults
        )

        HalfScreenPreferences.setHeightFraction(0.45, defaults: defaults)

        XCTAssertNil(HalfScreenPreferences.resizedFrame(in: visible, defaults: defaults))
        XCTAssertEqual(
            HalfScreenPreferences.heightFraction(defaults: defaults),
            0.45,
            accuracy: 0.000001
        )
        let frame = HalfScreenPanelMetrics.frame(
            in: visible,
            widthFraction: HalfScreenPreferences.widthFraction(defaults: defaults),
            heightFraction: HalfScreenPreferences.heightFraction(defaults: defaults)
        )
        XCTAssertEqual(frame.width, 1440 * 0.35, accuracy: 0.001)
        XCTAssertEqual(frame.height, 900 * 0.45, accuracy: 0.001)
    }

    func testCompletedResizeReconstrainsOnAnotherScreen() throws {
        let largeScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let smallScreen = CGRect(x: 1440, y: 0, width: 760, height: 520)
        let finalSize = CGSize(width: 1200, height: 600)
        HalfScreenPreferences.saveResizedSize(finalSize, in: largeScreen, defaults: defaults)

        let restored = try XCTUnwrap(HalfScreenPreferences.resizedFrame(
            in: smallScreen,
            defaults: defaults
        ))
        XCTAssertEqual(restored.width / restored.height, 2, accuracy: 0.000001)
        let window = HalfScreenPanelMetrics.windowFrame(for: restored)
        XCTAssertGreaterThanOrEqual(window.minX, smallScreen.minX - 0.01)
        XCTAssertGreaterThanOrEqual(window.minY, smallScreen.minY - 0.01)
        XCTAssertLessThanOrEqual(window.maxX, smallScreen.maxX + 0.01)
        XCTAssertLessThanOrEqual(window.maxY, smallScreen.maxY + 0.01)
    }

    func testResizeKeepsOriginalSizeAfterMovingBetweenDifferentScreens() throws {
        let original = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let narrow = CGRect(x: 1920, y: -200, width: 700, height: 1000)
        let wide = CGRect(x: -2560, y: 0, width: 2560, height: 900)
        let size = CGSize(width: 1400, height: 700)
        HalfScreenPreferences.saveResizedSize(size, in: original, defaults: defaults)

        let constrained = try XCTUnwrap(HalfScreenPreferences.resizedFrame(in: narrow, defaults: defaults))
        XCTAssertLessThan(constrained.width, size.width)
        XCTAssertEqual(constrained.width / constrained.height, 2, accuracy: 0.000001)
        let expanded = try XCTUnwrap(HalfScreenPreferences.resizedFrame(in: wide, defaults: defaults))
        XCTAssertEqual(expanded.width, size.width, accuracy: 0.000001)
        XCTAssertEqual(expanded.height, size.height, accuracy: 0.000001)
        let returned = try XCTUnwrap(HalfScreenPreferences.resizedFrame(in: original, defaults: defaults))
        XCTAssertEqual(returned.size, size)
    }

    func testLegacyResizeFractionsStillRestoreWithoutSavedSize() throws {
        let visible = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        defaults.set(true, forKey: "halfScreenResizedGeometry")
        defaults.set(0.5, forKey: HalfScreenPreferences.widthFractionKey)
        defaults.set(0.4, forKey: HalfScreenPreferences.heightFractionKey)

        let frame = try XCTUnwrap(HalfScreenPreferences.resizedFrame(in: visible, defaults: defaults))
        XCTAssertEqual(frame.width, 800, accuracy: 0.000001)
        XCTAssertEqual(frame.height, 400, accuracy: 0.000001)
    }

    func testManualWidthAndHeightSettingsClearSavedResizeSize() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for setFraction in [HalfScreenPreferences.setWidthFraction, HalfScreenPreferences.setHeightFraction] {
            HalfScreenPreferences.saveResizedSize(CGSize(width: 800, height: 400), in: visible, defaults: defaults)
            XCTAssertNotNil(defaults.object(forKey: "halfScreenResizedSize"))
            setFraction(0.5, defaults)
            XCTAssertNil(defaults.object(forKey: "halfScreenResizedSize"))
            XCTAssertFalse(HalfScreenPreferences.hasResizedGeometry(defaults: defaults))
        }
    }
}
