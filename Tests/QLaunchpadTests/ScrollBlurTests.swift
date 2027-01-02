import AppKit
import CoreImage
import Metal
import QuartzCore
import XCTest

@testable import QLaunchpad
@testable import QLaunchpadCore

final class ScrollBlurTests: XCTestCase {
  @MainActor
  func testShaderSourceCompilesAndExposesRequiredFunctions() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let library = try device.makeLibrary(source: LaunchpadMetalView.shaderSource, options: nil)
    XCTAssertNotNil(library.makeFunction(name: "ql_vertex"))
    XCTAssertNotNil(library.makeFunction(name: "ql_icon_fragment"))
    XCTAssertNotNil(library.makeFunction(name: "ql_text_fragment"))
  }

  func testDeferredFolderPlateFrameRejectsLateAndInvalidatedCallbacks() {
    var gate = FolderPlateFrameGate()
    let first = gate.issue()
    let second = gate.issue()
    XCTAssertTrue(gate.accept(second))
    XCTAssertFalse(gate.accept(first))
    XCTAssertFalse(gate.accept(second))

    let pending = gate.issue()
    gate.invalidate()
    XCTAssertFalse(gate.accept(pending))
    let next = gate.issue()
    XCTAssertTrue(gate.accept(next))
    XCTAssertFalse(gate.accept(next + 1))
  }

  func testSharedRootDocumentBudgetAcceptsResidentRetinaGrid() {
    XCTAssertTrue(SharedRootDocumentBudget.permits(widthPixels: 1680, heightPixels: 2814,
      documentHeight: 1407, viewportHeight: 600, bytesPerPixel: 8))
    XCTAssertTrue(SharedRootDocumentBudget.permits(widthPixels: 1680, heightPixels: 2814,
      documentHeight: 1407, viewportHeight: 600, bytesPerPixel: 4))
  }

  func testSharedRootDocumentBudgetRejectsOversizedOrInvalidDocuments() {
    XCTAssertFalse(SharedRootDocumentBudget.permits(widthPixels: 1680, heightPixels: 4000,
      documentHeight: 2000, viewportHeight: 600, bytesPerPixel: 8))
    XCTAssertFalse(SharedRootDocumentBudget.permits(widthPixels: 4096, heightPixels: 4096,
      documentHeight: 2048, viewportHeight: 800, bytesPerPixel: 8))
    XCTAssertFalse(SharedRootDocumentBudget.permits(widthPixels: 0, heightPixels: 100,
      documentHeight: 50, viewportHeight: 50, bytesPerPixel: 4))
  }

  @MainActor
  func testFolderDepthBackdropOverscanCoversSinkAndBlurSupport() {
    let height: CGFloat = 600
    let overscan = FolderDepthBackdropView.requiredVerticalOverscan(viewportHeight: height)
    let sinkTop = (1 - 0.85) * height / 2 + 22
    XCTAssertEqual(overscan, 127)
    XCTAssertGreaterThanOrEqual(overscan - sinkTop / 0.85, 3 * 16)
    // Larger panels require more source padding, preserving the same pivot.
    let tall = FolderDepthBackdropView.requiredVerticalOverscan(viewportHeight: 900)
    XCTAssertGreaterThan(tall, overscan)
  }

  @MainActor
  func testFolderDepthBackdropOverscanRejectsInvalidHeight() {
    XCTAssertEqual(FolderDepthBackdropView.requiredVerticalOverscan(viewportHeight: 0), 0)
    XCTAssertEqual(FolderDepthBackdropView.requiredVerticalOverscan(viewportHeight: -1), 0)
    XCTAssertEqual(FolderDepthBackdropView.requiredVerticalOverscan(viewportHeight: .infinity), 0)
  }

  func testSharedDocumentMaskTracksViewportInPointSpace() {
    let header: CGFloat = 86
    let travel: CGFloat = 284.5
    let field = ScrollEdgeBlur.documentMaskBounds(header: header, travel: travel)
    XCTAssertEqual(field.start - travel, ScrollEdgeBlur.startY(header: header), accuracy: 0.001)
    XCTAssertEqual(field.end - travel, ScrollEdgeBlur.endY(header: header), accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: field.start - travel, header: header, intensity: 1),
                   ScrollEdgeBlur.maximumRadius, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: field.end - travel, header: header, intensity: 1), 0)
    let advanced = ScrollEdgeBlur.documentMaskBounds(header: header, travel: travel + 0.5)
    XCTAssertEqual(advanced.start - field.start, 0.5, accuracy: 0.001)
    XCTAssertEqual(advanced.end - field.end, 0.5, accuracy: 0.001)
  }

  func testSharedDocumentMaskGradientUsesFlippedDocumentPoints() {
    let header: CGFloat = 86
    let travel: CGFloat = 284.5
    let gradient = ScrollEdgeBlur.maskGradient(header: header, travel: travel)
    XCTAssertEqual(gradient.white.x, 0)
    XCTAssertEqual(gradient.white.y, travel + ScrollEdgeBlur.startY(header: header), accuracy: 0.001)
    XCTAssertEqual(gradient.black.x, 0)
    XCTAssertEqual(gradient.black.y, travel + ScrollEdgeBlur.endY(header: header), accuracy: 0.001)
    XCTAssertLessThan(gradient.white.y, gradient.black.y)
    let advanced = ScrollEdgeBlur.maskGradient(header: header, travel: travel + 0.5)
    XCTAssertEqual(advanced.white.y - gradient.white.y, 0.5, accuracy: 0.001)
    XCTAssertEqual(advanced.black.y - gradient.black.y, 0.5, accuracy: 0.001)
  }

  @MainActor
  func testFolderPlateScrollEdgeBlurTargetsContentLayerOnly() {
    _ = NSApplication.shared
    let item = FolderGlassPlateItemView(frame: CGRect(x: 0, y: 0, width: 104, height: 104))
    XCTAssertNotNil(item.scrollEdgeBlurTargetLayer)
    item.setScrollEdgeBlurRadius(4)
    XCTAssertNil(item.layer?.filters)
    XCTAssertNotNil(item.scrollEdgeBlurTargetLayer?.filters)
    item.setScrollEdgeBlurRadius(0)
    XCTAssertNil(item.layer?.filters)
    XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
  }

  @MainActor
  func testFolderHostResetSinkTransformClearsDepthBlur() {
    _ = NSApplication.shared
    let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
    host.usesIndividualDepthBlur = true
    let plate = FolderPlateModel(
      id: "folder",
      rect: CGRect(x: 20, y: 20, width: 104, height: 104),
      alpha: 1,
      members: [],
      previewVisible: false,
      iconSize: 128
    )
    host.update(plates: [plate], removeUnused: true)
    host.applySinkTransform(CATransform3DIdentity, progress: 1)
    let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
    XCTAssertNotNil(item)
    guard let item else { return }
    let glass = item.subviews.compactMap { $0 as? NSGlassEffectView }.first
    XCTAssertNotNil(glass)
    XCTAssertFalse(glass?.isHidden ?? true)
    XCTAssertEqual(glass?.frame ?? .zero, item.bounds)
    for layer in item.depthBlurTargetLayers {
        XCTAssertNotNil(layer.filters?.compactMap { $0 as? CIFilter }.first { $0.name == "plateDepthBlur" })
    }
    XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters?.compactMap { $0 as? CIFilter }.first { $0.name == "scrollEdgeBlur" })
    host.resetSinkTransform()
    for layer in item.depthBlurTargetLayers {
        XCTAssertNil(layer.filters?.compactMap { $0 as? CIFilter }.first { $0.name == "plateDepthBlur" })
    }
    XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
    XCTAssertFalse(glass?.isHidden ?? true)
    XCTAssertEqual(glass?.frame ?? .zero, item.bounds)
  }

  @MainActor
  func testFolderHostScrollEdgeBlurClearsWhenIntensityReturnsToZero() {
    _ = NSApplication.shared
    let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
    let plate = FolderPlateModel(
      id: "folder",
      rect: CGRect(x: 20, y: 20, width: 104, height: 104),
      alpha: 1,
      members: [],
      previewVisible: false,
      iconSize: 128
    )
    host.update(plates: [plate], removeUnused: true)
    host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
    let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
    XCTAssertNotNil(item?.scrollEdgeBlurTargetLayer?.filters)
    XCTAssertNil(item?.subviews.compactMap { $0 as? NSGlassEffectView }.first?.layer?.filters)
    host.updateScrollEdgeBlur(header: 0, intensity: 0, offsetY: 0)
    XCTAssertNil(item?.scrollEdgeBlurTargetLayer?.filters)
  }

  @MainActor
  func testFolderHostResetSinkTransformRemovesHostBlurFilter() {
    _ = NSApplication.shared
    let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
    host.usesNativeGlassBlur = true
    let plate = FolderPlateModel(
      id: "folder",
      rect: CGRect(x: 20, y: 20, width: 104, height: 104),
      alpha: 1,
      members: [],
      previewVisible: false,
      iconSize: 128
    )
    host.update(plates: [plate], removeUnused: true)
    host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
    let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
    XCTAssertNil(item?.scrollEdgeBlurTargetLayer?.filters)
    let glass = item?.subviews.compactMap { $0 as? NSGlassEffectView }.first
    XCTAssertNotNil(glass)
    host.applySinkTransform(CATransform3DIdentity, progress: 1)
    let filtered = allSubviews(of: host).first { $0.layer?.filters != nil }
    XCTAssertNotNil(filtered)
    XCTAssertFalse(glass?.isHidden ?? true)
    XCTAssertEqual(glass?.frame ?? .zero, item?.bounds ?? .zero)
    host.resetSinkTransform()
    XCTAssertNil(filtered?.layer?.filters)
    XCTAssertFalse(glass?.isHidden ?? true)
    XCTAssertEqual(glass?.frame ?? .zero, item?.bounds ?? .zero)
  }

  @MainActor
  private func allSubviews(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
  }

  func testScrollBlurRadiusFallsSmoothlyToZeroBelowHeader() {
    let header: CGFloat = 86
    let start = ScrollEdgeBlur.startY(header: header)
    let end = ScrollEdgeBlur.endY(header: header)
    let radius = ScrollEdgeBlur.maximumRadius
    XCTAssertEqual(ScrollEdgeBlur.radius(at: 0, header: header, intensity: 1), radius, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: start, header: header, intensity: 1), radius, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: (start + end) / 2, header: header, intensity: 1), radius / 2, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: end, header: header, intensity: 1), 0, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: end + 50, header: header, intensity: 1), 0, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.radius(at: start, header: header, intensity: 0), 0, accuracy: 0.001)
  }

  func testUnifiedBackdropBlurExpandsWithoutIncreasingTopStrength() {
    let field = UnifiedBackdropBlur(startY: 130, endY: 250, rootIntensity: 1, maximumRadius: ScrollEdgeBlur.maximumRadius)
    let closed = field.intensityRange(progress: 0)
    XCTAssertEqual(closed.top, 1)
    XCTAssertEqual(closed.bottom, 0)
    let halfway = field.intensityRange(progress: 0.5)
    XCTAssertEqual(halfway.top, 1)
    XCTAssertEqual(halfway.bottom, 0.5)
    let open = field.intensityRange(progress: 1)
    XCTAssertEqual(open.top, 1)
    XCTAssertEqual(open.bottom, 1)
    XCTAssertEqual(field.maximumRadius, 8.5)
  }

  func testUnifiedBackdropBlurClampsAndPreservesPartialBaseline() {
    let field = UnifiedBackdropBlur(startY: 130, endY: 250, rootIntensity: 0.4, maximumRadius: ScrollEdgeBlur.maximumRadius)
    XCTAssertEqual(field.intensityRange(progress: -1).top, 0.4, accuracy: 0.001)
    XCTAssertEqual(field.intensityRange(progress: -1).bottom, 0)
    XCTAssertEqual(field.intensityRange(progress: 0.5).top, 0.7, accuracy: 0.001)
    XCTAssertEqual(field.intensityRange(progress: 0.5).bottom, 0.5)
    XCTAssertEqual(field.intensityRange(progress: 2).top, 1)
    XCTAssertEqual(field.intensityRange(progress: 2).bottom, 1)
  }

  func testRootTransitionBlurWeightStaysContinuousAndClamps() {
    XCTAssertEqual(ScrollEdgeBlur.rootTransitionWeight(progress: -0.1), 1)
    XCTAssertEqual(ScrollEdgeBlur.rootTransitionWeight(progress: 0), 1)
    XCTAssertEqual(ScrollEdgeBlur.rootTransitionWeight(progress: 0.11), 0.5, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.rootTransitionWeight(progress: 0.22), 0, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.rootTransitionWeight(progress: 1), 0)
  }

  func testScrollBlurIntensityUsesActualTravelAndClamps() {
    XCTAssertEqual(ScrollEdgeBlur.intensity(offset: -1, gridHeight: 300), 0)
    XCTAssertEqual(ScrollEdgeBlur.intensity(offset: 0, gridHeight: 300), 0)
    XCTAssertEqual(ScrollEdgeBlur.intensity(offset: 0.04, gridHeight: 300), 0.5, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.intensity(offset: 0.08, gridHeight: 300), 1, accuracy: 0.001)
    XCTAssertEqual(ScrollEdgeBlur.intensity(offset: 1, gridHeight: 300), 1)
  }

  func testHalfScreenEmptyGridHasNoVerticalScrollTravel() {
    let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
    let limit = HalfScreenGridMetrics.limit(
      count: 0, columns: grid.columns, rows: grid.rows)

    XCTAssertEqual(limit, 0)
    XCTAssertEqual(grid.scrollViewport, CGRect(origin: .zero, size: grid.size))
  }

  func testHalfScreenHalfRowScrollMovesGridInsideFixedViewport() {
    let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))
    let limit = HalfScreenGridMetrics.limit(
      count: 22, columns: grid.columns, rows: grid.rows)
    let halfRow = 0.5 / Double(grid.rows)
    let base = grid.iconCenter(localIndex: 0, page: 0, pageOffset: 0)
    let shifted = grid.iconCenter(localIndex: 0, page: 0, pageOffset: halfRow)
    let iconRadius = grid.iconSize / 2
    let shiftedIcon = CGRect(
      x: shifted.x - iconRadius,
      y: shifted.y - iconRadius,
      width: grid.iconSize,
      height: grid.iconSize
    )

    XCTAssertEqual(limit, 1.0 / 3, accuracy: 0.001)
    XCTAssertEqual(
      base.y - shifted.y,
      grid.gridHeight * CGFloat(halfRow),
      accuracy: 0.001
    )
    XCTAssertLessThan(shiftedIcon.minY, grid.gridTop)
    XCTAssertTrue(grid.scrollViewport.contains(shiftedIcon))
  }

  func testHalfScreenVerticalScrollLimitCountsOnlyRowsBeyondViewport() {
    let grid = HalfScreenGridMetrics(size: CGSize(width: 840, height: 600))

    XCTAssertEqual(
      HalfScreenGridMetrics.limit(
        count: grid.pageCapacity, columns: grid.columns, rows: grid.rows),
      0
    )
    XCTAssertEqual(
      HalfScreenGridMetrics.limit(
        count: grid.pageCapacity + 1, columns: grid.columns, rows: grid.rows),
      1.0 / Double(grid.rows),
      accuracy: 0.001
    )
    XCTAssertEqual(
      HalfScreenGridMetrics.limit(
        count: grid.pageCapacity * 2 + 1, columns: grid.columns, rows: grid.rows),
      1 + 1.0 / Double(grid.rows),
      accuracy: 0.001
    )
  }

  func testSharedRootLayoutSplitsClearRegionAndSamplingStrip() throws {
    let header: CGFloat = 86
    let travel: CGFloat = 100
    let imageHeight: CGFloat = 300
    let scale: CGFloat = 2
    let layout = try XCTUnwrap(ScrollEdgeBlur.sharedRootLayout(
      header: header, travel: travel, imageHeight: imageHeight,
      scale: scale, intensity: 1))
    let gradient = ScrollEdgeBlur.maskGradient(header: header, travel: travel)

    XCTAssertGreaterThanOrEqual(layout.clearTop, gradient.black.y)
    XCTAssertEqual(layout.clearTop * scale, (layout.clearTop * scale).rounded(), accuracy: 0.001)
    XCTAssertEqual(layout.stripClipBottom, layout.clearTop, accuracy: 0.001)
    XCTAssertLessThan(layout.stripSourceTop, travel)
    XCTAssertEqual(layout.stripSourceTop * scale, (layout.stripSourceTop * scale).rounded(), accuracy: 0.001)
    XCTAssertGreaterThan(layout.stripSourceBottom, layout.stripClipBottom)
    XCTAssertLessThanOrEqual(layout.stripSourceBottom, imageHeight)
    XCTAssertEqual(layout.maskWhiteY, gradient.white.y - layout.stripSourceTop, accuracy: 0.001)
    XCTAssertEqual(layout.maskBlackY, gradient.black.y - layout.stripSourceTop, accuracy: 0.001)
    XCTAssertLessThan(layout.stripSourceBottom - layout.stripSourceTop, imageHeight)

    let partial = try XCTUnwrap(ScrollEdgeBlur.sharedRootLayout(
      header: header, travel: travel, imageHeight: imageHeight,
      scale: scale, intensity: 0.5))
    XCTAssertGreaterThan(partial.stripSourceTop, layout.stripSourceTop)
    XCTAssertLessThan(partial.stripSourceBottom, layout.stripSourceBottom)
    XCTAssertEqual(partial.clearTop, layout.clearTop, accuracy: 0.001)
  }

  func testSharedRootLayoutClampsAtDocumentEdgesAndZeroIntensity() throws {
    XCTAssertNil(ScrollEdgeBlur.sharedRootLayout(
      header: 86, travel: 100, imageHeight: 300, scale: 2, intensity: 0))
    XCTAssertNil(ScrollEdgeBlur.sharedRootLayout(
      header: 86, travel: 100, imageHeight: 0, scale: 2, intensity: 1))
    XCTAssertNil(ScrollEdgeBlur.sharedRootLayout(
      header: 86, travel: 100, imageHeight: 300, scale: 0, intensity: 1))

    let top = try XCTUnwrap(ScrollEdgeBlur.sharedRootLayout(
      header: 86, travel: 0, imageHeight: 300, scale: 2, intensity: 1))
    XCTAssertEqual(top.stripSourceTop, 0, accuracy: 0.001)
    XCTAssertGreaterThan(top.clearTop, 0)

    let bottom = try XCTUnwrap(ScrollEdgeBlur.sharedRootLayout(
      header: 86, travel: 300, imageHeight: 300, scale: 2, intensity: 1))
    XCTAssertEqual(bottom.clearTop, 300, accuracy: 0.001)
    XCTAssertEqual(bottom.stripClipBottom, 300, accuracy: 0.001)
    XCTAssertEqual(bottom.stripSourceBottom, 300, accuracy: 0.001)
  }

  @MainActor
  func testSharedRootBitmapViewKeepsClearRegionUnfilteredAndPixelExact() throws {
    _ = NSApplication.shared
    let scale: CGFloat = 2
    let image = makePatternImage(width: 64, height: 600)
    let view = SharedRootBitmapView(image: image, scale: scale)
    view.update(header: 86, travel: 100, intensity: 1)
    let layout = try XCTUnwrap(view.layout)

    XCTAssertNil(view.layer?.filters)
    XCTAssertNil(view.clearImageView.layer?.filters)
    XCTAssertNotNil(view.stripImageView.layer?.filters)
    XCTAssertTrue(view.clearClipView.layer?.masksToBounds ?? false)
    XCTAssertTrue(view.stripClipView.layer?.masksToBounds ?? false)
    XCTAssertEqual(view.clearClipView.frame.origin.y, layout.clearTop, accuracy: 0.001)
    XCTAssertEqual(view.clearClipView.frame.height, view.imageSize.height - layout.clearTop, accuracy: 0.001)
    XCTAssertEqual(view.clearImageView.frame.origin.y, -layout.clearTop, accuracy: 0.001)
    XCTAssertEqual(view.stripClipView.frame.origin.y, layout.stripSourceTop, accuracy: 0.001)
    XCTAssertEqual(view.stripClipView.frame.height,
                   layout.stripClipBottom - layout.stripSourceTop, accuracy: 0.001)
    XCTAssertEqual(view.stripImageView.frame.height,
                   layout.stripSourceBottom - layout.stripSourceTop, accuracy: 0.001)
    XCTAssertLessThan(view.stripImageView.frame.height, view.imageSize.height)

    let contentsRect = try XCTUnwrap(view.stripImageView.layer?.contentsRect)
    XCTAssertEqual(contentsRect.origin.y, layout.stripSourceTop / view.imageSize.height, accuracy: 0.0001)
    XCTAssertEqual(contentsRect.height,
                   (layout.stripSourceBottom - layout.stripSourceTop) / view.imageSize.height,
                   accuracy: 0.0001)
    let filter = try XCTUnwrap(view.stripImageView.layer?.filters?.first as? CIFilter)
    XCTAssertEqual(filter.name, "CIMaskedVariableBlur")
    XCTAssertEqual((filter.value(forKey: kCIInputRadiusKey) as? CGFloat) ?? 0,
                   ScrollEdgeBlur.maximumRadius, accuracy: 0.001)

    let host = FlippedTestView(frame: CGRect(origin: .zero, size: view.imageSize))
    host.addSubview(view)
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    let rendered = try XCTUnwrap(rep.cgImage)
    XCTAssertEqual(rendered.width, image.width)
    XCTAssertEqual(rendered.height, image.height)
    let originalBytes = rgbaBytes(of: image)
    let renderedBytes = rgbaBytes(of: rendered)
    let visibleStartRow = Int(ceil(layout.stripSourceTop * scale))
    for y in visibleStartRow..<image.height {
      let start = y * image.width * 4
      let end = start + image.width * 4
      XCTAssertEqual(Array(renderedBytes[start..<end]), Array(originalBytes[start..<end]),
                     "row \(y) changed or left a seam")
    }
  }

  @MainActor
  func testSharedRootStripFilterBlursTopAndLeavesBandBottomUnchanged() throws {
    let scale: CGFloat = 2
    let image = makePatternImage(width: 64, height: 600)
    let view = SharedRootBitmapView(image: image, scale: scale)
    view.update(header: 86, travel: 100, intensity: 1)
    let layout = try XCTUnwrap(view.layout)
    let sourceHeight = Int(ceil((layout.stripSourceBottom - layout.stripSourceTop) * scale))
    let sourceImage = makePatternImage(width: image.width, height: sourceHeight)
    let ci = CIImage(cgImage: sourceImage)
    let extent = ci.extent
    let whiteY = extent.height - layout.maskWhiteY * scale
    let blackY = extent.height - layout.maskBlackY * scale
    let mask = try XCTUnwrap(CIFilter(name: "CISmoothLinearGradient", parameters: [
      "inputPoint0": CIVector(x: 0, y: blackY),
      "inputPoint1": CIVector(x: 0, y: whiteY),
      "inputColor0": CIColor.black,
      "inputColor1": CIColor.white
    ])?.outputImage?.cropped(to: extent))
    let filter = try XCTUnwrap(CIFilter(name: "CIMaskedVariableBlur", parameters: [
      "inputMask": mask,
      "inputRadius": ScrollEdgeBlur.maximumRadius * scale
    ]))
    filter.setValue(ci, forKey: kCIInputImageKey)
    let output = try XCTUnwrap(filter.outputImage?.cropped(to: extent))
    let rendered = try XCTUnwrap(CIContext().createCGImage(output, from: extent))
    let originalBytes = rgbaBytes(of: sourceImage)
    let renderedBytes = rgbaBytes(of: rendered)
    let blackRow = Int(ceil(layout.maskBlackY * scale))
    for y in blackRow..<sourceHeight {
      let start = y * sourceImage.width * 4
      let end = start + sourceImage.width * 4
      XCTAssertEqual(Array(renderedBytes[start..<end]), Array(originalBytes[start..<end]),
                     "row \(y) blurred below band")
    }
    let whiteRow = max(1, Int(floor(layout.maskWhiteY * scale)))
    var topChanged = false
    for y in 0..<whiteRow {
      let start = y * sourceImage.width * 4
      let end = start + sourceImage.width * 4
      if Array(renderedBytes[start..<end]) != Array(originalBytes[start..<end]) {
        topChanged = true
        break
      }
    }
    XCTAssertTrue(topChanged)
  }

  @MainActor
  func testSharedRootMaskIsWhiteAtLowYBlackAtHighYAndContinuous() throws {
    let view = SharedRootBitmapView(
      image: makePatternImage(width: 64, height: 600),
      scale: 2
    )
    view.update(header: 86, travel: 100, intensity: 1)
    let filters = view.stripImageView.layer?.filters ?? []
    let filter = try XCTUnwrap(filters.compactMap { $0 as? CIFilter }
      .first { $0.name == "CIMaskedVariableBlur" })
    let mask = try XCTUnwrap(filter.value(forKey: "inputMask") as? CIImage)
    let extent = mask.extent.integral
    XCTAssertGreaterThanOrEqual(extent.width, 3)
    XCTAssertGreaterThanOrEqual(extent.height, 3)

    let context = CIContext()
    let x = Int(extent.midX)
    let lowY = Int(extent.minY) + 1
    let highY = Int(extent.maxY) - 2
    let lowPixel = sampleMaskPixel(mask, x: x, y: lowY, context: context)
    let highPixel = sampleMaskPixel(mask, x: x, y: highY, context: context)

    XCTAssertGreaterThanOrEqual(lowPixel[0], 253, "CI mask low y must be white")
    XCTAssertLessThanOrEqual(highPixel[0], 2, "CI mask high y must be black")

    let sampleCount = 64
    let levels = (0...sampleCount).map { index in
      let y = lowY + (highY - lowY) * index / sampleCount
      return Int(sampleMaskPixel(mask, x: x, y: y, context: context)[0])
    }
    for (previous, next) in zip(levels, levels.dropFirst()) {
      XCTAssertLessThanOrEqual(
        next,
        previous + 1,
        "CI mask must stay monotonic from white at low y to black at high y"
      )
      XCTAssertLessThanOrEqual(
        previous - next,
        64,
        "CI mask must not contain an abrupt luminance discontinuity"
      )
    }
  }

  @MainActor
  func testSharedRootBitmapViewClearsBlurAndRestoresFullBitmapAtZeroIntensity() throws {
    _ = NSApplication.shared
    let scale: CGFloat = 2
    let image = makePatternImage(width: 64, height: 600)
    let view = SharedRootBitmapView(image: image, scale: scale)
    view.update(header: 86, travel: 100, intensity: 1)
    XCTAssertNotNil(view.stripImageView.layer?.filters)

    view.clearBlur()
    XCTAssertNil(view.layout)
    XCTAssertNil(view.stripImageView.layer?.filters)
    XCTAssertTrue(view.stripClipView.isHidden)
    XCTAssertEqual(view.clearClipView.frame, CGRect(origin: .zero, size: view.imageSize))

    view.update(header: 86, travel: 100, intensity: 1)
    XCTAssertNotNil(view.stripImageView.layer?.filters)
    view.update(header: 86, travel: 100, intensity: 0)
    XCTAssertNil(view.layout)
    XCTAssertNil(view.stripImageView.layer?.filters)
    XCTAssertTrue(view.stripClipView.isHidden)
    XCTAssertFalse(view.clearClipView.isHidden)
    XCTAssertEqual(view.clearClipView.frame, CGRect(origin: .zero, size: view.imageSize))
    XCTAssertEqual(view.clearImageView.frame, CGRect(origin: .zero, size: view.imageSize))

    let host = FlippedTestView(frame: CGRect(origin: .zero, size: view.imageSize))
    host.addSubview(view)
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    let rendered = try XCTUnwrap(rep.cgImage)
    XCTAssertEqual(rgbaBytes(of: rendered), rgbaBytes(of: image))
  }

  private func makePatternImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    for x in stride(from: 2, to: width, by: 8) {
      context.fill(CGRect(x: x, y: 0, width: 3, height: height))
    }
    for y in stride(from: 3, to: height, by: 12) {
      context.fill(CGRect(x: 0, y: y, width: width, height: 2))
    }
    return context.makeImage()!
  }

  private func rgbaBytes(of image: CGImage) -> [UInt8] {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
      bytesPerRow: image.width * 4, space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = context.data!.assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: data, count: image.width * image.height * 4))
  }

  private func sampleMaskPixel(
    _ mask: CIImage,
    x: Int,
    y: Int,
    context: CIContext
  ) -> [UInt8] {
    let bounds = CGRect(x: x, y: y, width: 1, height: 1)
    var pixel = [UInt8](repeating: 0, count: 4)
    pixel.withUnsafeMutableBytes { buffer in
      context.render(
        mask.cropped(to: bounds),
        toBitmap: buffer.baseAddress!,
        rowBytes: 4,
        bounds: bounds,
        format: .RGBA8,
        colorSpace: CGColorSpaceCreateDeviceRGB()
      )
    }
    return pixel
  }
}

private final class FlippedTestView: NSView {
  override var isFlipped: Bool { true }
}
