import AppKit
import Combine
import CoreImage
import os
import QLaunchpadCore
import SwiftUI

private let folderDepthLogger = Logger(
    subsystem: "com.biking567.qlaunch",
    category: "folder-depth"
)

extension Notification.Name {
    static let qlaunchpadStoreChanged = Notification.Name("QLaunchpadStoreChanged")
    static let qlaunchpadLayoutDidChange = Notification.Name("com.biking567.qlaunch.layoutDidChange")
    static let qlaunchpadDismiss = Notification.Name("QLaunchpadDismiss")
    static let qlaunchpadPresentationChanged = Notification.Name("QLaunchpadPresentationChanged")
    static let qlaunchpadFocusSearch = Notification.Name("QLaunchpadFocusSearch")
    static let qlaunchpadGridLayoutChanged = Notification.Name("QLaunchpadGridLayoutChanged")
    static let qlaunchpadCacheClearRequested = Notification.Name("QLaunchpadCacheClearRequested")
    static let qlaunchpadRenderQualityChanged = Notification.Name("QLaunchpadRenderQualityChanged")
    static let qlaunchpadBackgroundChanged = Notification.Name("QLaunchpadBackgroundChanged")
    /// Posted when a background icon bake finishes (may batch multiple).
    static let qlaunchpadIconTexturesUpdated = Notification.Name("QLaunchpadIconTexturesUpdated")
    static let qlaunchpadShowSystemDockChanged = Notification.Name("QLaunchpadShowSystemDockChanged")
    static let qlaunchpadSettingsChanged = Notification.Name("QLaunchpadSettingsChanged")
    static let qlaunchpadPanelModeWillChange = Notification.Name("QLaunchpadPanelModeWillChange")
    static let qlaunchpadPanelModeChanged = Notification.Name("QLaunchpadPanelModeChanged")
    static let qlaunchpadHalfScreenGeometryChanged = Notification.Name("QLaunchpadHalfScreenGeometryChanged")
}

extension LaunchpadSearchFieldSize {
    static var current: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let size = Self(rawValue: rawValue) else {
            return .standard
        }
        return size
    }
}

private final class PassthroughFlippedView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Non-interactive chrome layer used for the half-screen panel's thin border.
private final class GlassAppearanceProbe: NSView {
    var onChange: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onChange?()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Shared screen-space geometry for the Metal grid and native folder plates.
enum ScrollEdgeBlur {
    static let maximumRadius: CGFloat = 8.5
    static func startY(header: CGFloat) -> CGFloat { header * 0.28 }
    static func endY(header: CGFloat) -> CGFloat { header + 32 }

    /// Flipped document point coordinates, shared by its ordinary bitmap and
    /// native folder plates. The common scroll transform supplies the travel.
    static func documentMaskBounds(header: CGFloat, travel: CGFloat) -> (start: CGFloat, end: CGFloat) {
        (travel + startY(header: header), travel + endY(header: header))
    }

    /// Gradient endpoints in flipped document points. White (full radius) sits
    /// at the viewport top; black (no blur) sits at the bottom of the band.
    static func maskGradient(header: CGFloat, travel: CGFloat) -> (white: CGPoint, black: CGPoint) {
        let range = documentMaskBounds(header: header, travel: travel)
        return (CGPoint(x: 0, y: range.start), CGPoint(x: 0, y: range.end))
    }

    static func intensity(offset: Double, gridHeight: CGFloat) -> CGFloat {
        min(1, max(0, CGFloat(offset) * gridHeight / 24))
    }

    static func samplingMargin(intensity: CGFloat, scale: CGFloat) -> CGFloat {
        guard intensity > 0, scale > 0 else { return 0 }
        let marginPixels = ceil(maximumRadius * intensity * 3 * scale) + 2
        return marginPixels / scale
    }

    static func rootTransitionWeight(progress: CGFloat) -> CGFloat {
        let local = min(1, max(0, progress / 0.22))
        return 1 - local * local * (3 - 2 * local)
    }

    static func radius(at y: CGFloat, header: CGFloat, intensity: CGFloat) -> CGFloat {
        guard header > 0, intensity > 0 else { return 0 }
        let start = startY(header: header)
        let end = endY(header: header)
        let progress = 1 - max(0, min(1, (y - start) / (end - start)))
        return maximumRadius * progress * progress * (3 - 2 * progress) * intensity
    }
}

/// Pixel-aligned split between the unfiltered clear bitmap below the blur band
/// and the clipped top strip that carries sampling margin for the variable blur.
struct SharedRootBlurLayout: Equatable {
    let clearTop: CGFloat
    let stripSourceTop: CGFloat
    let stripSourceBottom: CGFloat
    let stripClipBottom: CGFloat
    let maskWhiteY: CGFloat
    let maskBlackY: CGFloat
}

extension ScrollEdgeBlur {
    static func sharedRootLayout(
        header: CGFloat,
        travel: CGFloat,
        imageHeight: CGFloat,
        scale: CGFloat,
        intensity: CGFloat
    ) -> SharedRootBlurLayout? {
        guard intensity > 0, imageHeight > 0, scale > 0 else { return nil }
        let pixel = 1 / scale
        let gradient = maskGradient(header: header, travel: travel)
        let clipBottom = min(imageHeight, ceil(gradient.black.y / pixel) * pixel)
        let margin = samplingMargin(intensity: intensity, scale: scale)
        let sourceTop = max(0, floor((travel - margin) / pixel) * pixel)
        let sourceBottom = min(imageHeight, ceil((clipBottom + margin) / pixel) * pixel)
        guard clipBottom > sourceTop, sourceBottom > sourceTop else { return nil }
        return SharedRootBlurLayout(
            clearTop: clipBottom,
            stripSourceTop: sourceTop,
            stripSourceBottom: sourceBottom,
            stripClipBottom: clipBottom,
            maskWhiteY: gradient.white.y - sourceTop,
            maskBlackY: gradient.black.y - sourceTop
        )
    }
}

/// Keeps the original bitmap pixel-exact below the progressive blur band.
/// Only the clipped top strip is filtered; the clear region is a separate,
/// unfiltered layer so Core Animation never resamples the whole document.
@MainActor
final class SharedRootBitmapView: NSView {
    private let image: CGImage
    private let scale: CGFloat
    let imageSize: CGSize
    private let clearClip = PassthroughFlippedView()
    private let clearImage = PassthroughFlippedView()
    private let stripClip = PassthroughFlippedView()
    private let stripImage = PassthroughFlippedView()
    private(set) var layout: SharedRootBlurLayout?
    private struct UpdateInputs: Equatable {
        let header: CGFloat
        let travel: CGFloat
        let intensity: CGFloat
    }
    private struct FilterInputs: Equatable {
        let width: CGFloat
        let height: CGFloat
        let maskBlackY: CGFloat
        let maskWhiteY: CGFloat
        let radius: CGFloat
    }
    private var lastUpdateInputs: UpdateInputs?
    private var activeFilterInputs: FilterInputs?

    var clearClipView: NSView { clearClip }
    var clearImageView: NSView { clearImage }
    var stripClipView: NSView { stripClip }
    var stripImageView: NSView { stripImage }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(image: CGImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
        self.imageSize = CGSize(
            width: CGFloat(image.width) / scale,
            height: CGFloat(image.height) / scale
        )
        super.init(frame: CGRect(origin: .zero, size: imageSize))
        wantsLayer = true
        clearClip.wantsLayer = true
        clearClip.layer?.masksToBounds = true
        clearImage.wantsLayer = true
        clearImage.layer?.contents = image
        clearImage.layer?.contentsGravity = .resize
        clearImage.layer?.contentsScale = scale
        clearClip.addSubview(clearImage)
        stripClip.wantsLayer = true
        stripClip.layer?.masksToBounds = true
        stripClip.isHidden = true
        stripImage.wantsLayer = true
        stripImage.layer?.contents = image
        stripImage.layer?.contentsGravity = .resize
        stripImage.layer?.contentsScale = scale
        stripClip.addSubview(stripImage)
        addSubview(clearClip)
        addSubview(stripClip)
        resetToFullImage()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func resetToFullImage() {
        layout = nil
        lastUpdateInputs = nil
        activeFilterInputs = nil
        clearClip.isHidden = false
        clearClip.frame = CGRect(origin: .zero, size: imageSize)
        clearImage.frame = CGRect(origin: .zero, size: imageSize)
        clearImage.layer?.filters = nil
        stripClip.isHidden = true
        stripImage.layer?.filters = nil
        stripImage.layer?.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func update(header: CGFloat, travel: CGFloat, intensity: CGFloat) {
        let inputs = UpdateInputs(header: header, travel: travel, intensity: intensity)
        if lastUpdateInputs == inputs, layout != nil { return }
        guard let layout = ScrollEdgeBlur.sharedRootLayout(
            header: header,
            travel: travel,
            imageHeight: imageSize.height,
            scale: scale,
            intensity: intensity
        ) else {
            resetToFullImage()
            return
        }
        lastUpdateInputs = inputs
        self.layout = layout
        let clearHeight = max(0, imageSize.height - layout.clearTop)
        clearClip.isHidden = clearHeight <= 0
        clearClip.frame = CGRect(
            x: 0,
            y: layout.clearTop,
            width: imageSize.width,
            height: clearHeight
        )
        clearImage.frame = CGRect(
            x: 0,
            y: -layout.clearTop,
            width: imageSize.width,
            height: imageSize.height
        )
        let stripClipHeight = max(0, layout.stripClipBottom - layout.stripSourceTop)
        let stripSourceHeight = max(0, layout.stripSourceBottom - layout.stripSourceTop)
        stripClip.isHidden = stripClipHeight <= 0 || stripSourceHeight <= 0
        stripClip.frame = CGRect(
            x: 0,
            y: layout.stripSourceTop,
            width: imageSize.width,
            height: stripClipHeight
        )
        stripImage.frame = CGRect(
            x: 0,
            y: 0,
            width: imageSize.width,
            height: stripSourceHeight
        )
        stripImage.layer?.contentsRect = CGRect(
            x: 0,
            y: layout.stripSourceTop / imageSize.height,
            width: 1,
            height: stripSourceHeight / imageSize.height
        )
        let filterInputs = FilterInputs(
            width: imageSize.width,
            height: stripSourceHeight,
            maskBlackY: layout.maskBlackY,
            maskWhiteY: layout.maskWhiteY,
            radius: ScrollEdgeBlur.maximumRadius * intensity
        )
        // During continuous scrolling the strip moves with the document while
        // the local gradient endpoints and radius stay constant. Reassigning a
        // new CIFilter to the layer on every scroll tick forces Core Animation to
        // rebuild the filter graph; only replace it when its actual inputs move.
        if activeFilterInputs != filterInputs || stripImage.layer?.filters == nil {
            let extent = CGRect(x: 0, y: 0, width: imageSize.width, height: stripSourceHeight)
            if let mask = CIFilter(name: "CISmoothLinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: layout.maskBlackY),
                "inputPoint1": CIVector(x: 0, y: layout.maskWhiteY),
                "inputColor0": CIColor.black,
                "inputColor1": CIColor.white
            ])?.outputImage?.cropped(to: extent),
               let filter = CIFilter(name: "CIMaskedVariableBlur", parameters: [
                "inputMask": mask,
                "inputRadius": ScrollEdgeBlur.maximumRadius * intensity
               ]) {
                stripImage.layer?.filters = [filter]
                activeFilterInputs = filterInputs
            } else {
                stripImage.layer?.filters = nil
                activeFilterInputs = nil
            }
        }
    }

    func clearBlur() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resetToFullImage()
        CATransaction.commit()
    }
}

/// Geometry captured when a shared root document is built. The document keeps
/// this grid height even if the live panel bounds change while a resize is
/// settling, so scrolling never translates bitmap and native plates by two
/// different scales.
struct SharedRootDocumentLayout: Equatable {
    let viewportSize: CGSize
    let documentSize: CGSize
    let gridHeight: CGFloat
    let scale: CGFloat

    func documentOriginY(for offset: Double) -> CGFloat {
        guard scale > 0, gridHeight > 0 else { return 0 }
        return (-CGFloat(offset) * gridHeight * scale).rounded() / scale
    }

    func travel(for offset: Double) -> CGFloat {
        -documentOriginY(for: offset)
    }

    var isUsable: Bool {
        viewportSize.width > 0 && viewportSize.height > 0
            && documentSize.width >= viewportSize.width - 0.001
            && documentSize.height >= viewportSize.height - 0.001
            && gridHeight > 0 && scale > 0
    }
}

@available(macOS 26.0, *)
private struct GridViewport: NSViewRepresentable {
    let surface: NSView

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.addSubview(surface)
        surface.autoresizingMask = [.width, .height]
        surface.frame = host.bounds
        return host
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

@available(macOS 26.0, *)
private struct NativeGridScrollView<Bar: View>: View {
    let surface: NSView
    let size: CGSize
    @ViewBuilder var bar: () -> Bar

    var body: some View {
        GridViewport(surface: surface)
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .top) {
                // Keep the search chrome mounted so its opacity can follow the
                // folder transition instead of popping in/out with the folder ID.
                bar().padding(.bottom, 12).frame(maxWidth: .infinity)
            }
    }
}

private final class HalfScreenBorderView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Cursor mapping for the eight half-screen resize directions.
enum HalfScreenResizeCursor {
    static func framePosition(for edges: HalfScreenResizeEdges) -> NSCursor.FrameResizePosition? {
        switch (edges.horizontalSign, edges.verticalSign) {
        case (0, 1): return .top
        case (0, -1): return .bottom
        case (-1, 0): return .left
        case (1, 0): return .right
        case (-1, 1): return .topLeft
        case (1, 1): return .topRight
        case (-1, -1): return .bottomLeft
        case (1, -1): return .bottomRight
        default: return nil
        }
    }

    static func cursor(for edges: HalfScreenResizeEdges) -> NSCursor {
        guard let position = framePosition(for: edges) else { return .arrow }
        return NSCursor.frameResize(position: position, directions: .all)
    }
}

@MainActor
protocol HalfScreenResizeLifecycleObserving: AnyObject {
    func halfScreenResizeDidBegin()
    func halfScreenResizeDidEnd()
}

/// Transparent host for the launchpad panel. In half-screen mode the window is
/// expanded around the visible panel so the whole container can scale without
/// clipping; the panel border resizes proportionally around the screen center,
/// while clicks in the transparent margin outside the resize slop dismiss.
@MainActor
final class LaunchpadHostView: NSView {
    let containerView: NSView
    var panelSize: CGSize? {
        didSet {
            guard panelSize != oldValue else { return }
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }
    /// Optional override for the container center in host coordinates.
    /// WindowServer may quantize a fractional borderless window frame; keeping
    /// the container centered on the intended screen center avoids the ~0.5pt
    /// shift caused by frame rounding.
    var panelCenterInHost: CGPoint? {
        didSet {
            guard panelCenterInHost != oldValue else { return }
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }
    var onTransparentClick: (() -> Void)?
    var onHalfScreenResize: ((CGSize, CGRect) -> Void)?
    var onHalfScreenResizeEnd: ((CGSize, CGRect) -> Void)?
    var visibleFrameProvider: (() -> CGRect?)?
    var allowsHalfScreenResize: (() -> Bool)?

    private var resizeSession: HalfScreenResizeSession?
    private var lastResizeSize: CGSize?
    private var hoverResizeEdges: HalfScreenResizeEdges?
    private var resizeTrackingArea: NSTrackingArea?
    private var isHandlingCursorUpdate = false
    private var isUpdatingHoverResize = false

    var isResizingHalfScreen: Bool { resizeSession != nil }
    var isShowingResizeCursor: Bool {
        resizeSession != nil || hoverResizeEdges != nil
    }

    init(containerView: NSView) {
        self.containerView = containerView
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(containerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    private var canResize: Bool {
        guard panelSize != nil else { return false }
        return allowsHalfScreenResize?() ?? true
    }

    private var panelFrameInHost: CGRect {
        if let panelSize, panelSize.width > 0, panelSize.height > 0 {
            if let panelCenterInHost {
                return CGRect(
                    x: panelCenterInHost.x - panelSize.width / 2,
                    y: panelCenterInHost.y - panelSize.height / 2,
                    width: panelSize.width,
                    height: panelSize.height
                )
            }
            return HalfScreenPanelMetrics.containerFrame(in: bounds, panelSize: panelSize)
        }
        return containerView.frame
    }

    override func layout() {
        super.layout()
        if let panelSize, panelSize.width > 0, panelSize.height > 0 {
            containerView.frame = panelFrameInHost
        } else {
            containerView.frame = bounds
        }
        window?.invalidateCursorRects(for: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let resizeTrackingArea {
            removeTrackingArea(resizeTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [
                .mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                .activeInKeyWindow, .inVisibleRect
            ],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        resizeTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard canResize else { return }
        let frame = panelFrameInHost
        guard frame.width > 0, frame.height > 0 else { return }
        let edge = HalfScreenPanelMetrics.resizeEdgeThickness
        let corner = min(
            HalfScreenPanelMetrics.resizeCornerLength,
            min(frame.width / 2, frame.height / 2)
        )
        let slop = HalfScreenPanelMetrics.resizeOuterSlop

        let topLeft = CGRect(
            x: frame.minX - slop,
            y: frame.maxY - corner,
            width: corner + slop,
            height: corner + slop
        )
        let topRight = CGRect(
            x: frame.maxX - corner,
            y: frame.maxY - corner,
            width: corner + slop,
            height: corner + slop
        )
        let bottomLeft = CGRect(
            x: frame.minX - slop,
            y: frame.minY - slop,
            width: corner + slop,
            height: corner + slop
        )
        let bottomRight = CGRect(
            x: frame.maxX - corner,
            y: frame.minY - slop,
            width: corner + slop,
            height: corner + slop
        )
        let top = CGRect(
            x: frame.minX + corner,
            y: frame.maxY - edge,
            width: max(0, frame.width - corner * 2),
            height: edge + slop
        )
        let bottom = CGRect(
            x: frame.minX + corner,
            y: frame.minY - slop,
            width: max(0, frame.width - corner * 2),
            height: edge + slop
        )
        let left = CGRect(
            x: frame.minX - slop,
            y: frame.minY + corner,
            width: edge + slop,
            height: max(0, frame.height - corner * 2)
        )
        let right = CGRect(
            x: frame.maxX - edge,
            y: frame.minY + corner,
            width: edge + slop,
            height: max(0, frame.height - corner * 2)
        )
        addCursorRect(topLeft, cursor: HalfScreenResizeCursor.cursor(for: .topLeft))
        addCursorRect(topRight, cursor: HalfScreenResizeCursor.cursor(for: .topRight))
        addCursorRect(bottomLeft, cursor: HalfScreenResizeCursor.cursor(for: .bottomLeft))
        addCursorRect(bottomRight, cursor: HalfScreenResizeCursor.cursor(for: .bottomRight))
        addCursorRect(top, cursor: HalfScreenResizeCursor.cursor(for: .top))
        addCursorRect(bottom, cursor: HalfScreenResizeCursor.cursor(for: .bottom))
        addCursorRect(left, cursor: HalfScreenResizeCursor.cursor(for: .left))
        addCursorRect(right, cursor: HalfScreenResizeCursor.cursor(for: .right))
    }

    func resizeEdges(atLocalPoint point: NSPoint) -> HalfScreenResizeEdges? {
        guard canResize else { return nil }
        return HalfScreenPanelMetrics.resizeEdges(at: point, in: panelFrameInHost)
    }

    private func localPoint(for event: NSEvent) -> NSPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func globalPointer(for event: NSEvent) -> CGPoint? {
        guard let window else { return nil }
        return window.convertPoint(toScreen: event.locationInWindow)
    }

    private func localPoint(forScreen point: CGPoint) -> NSPoint? {
        guard let window else { return nil }
        return convert(window.convertPoint(fromScreen: point), from: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if panelSize != nil {
            if canResize, resizeEdges(atLocalPoint: local) != nil {
                return self
            }
            if !panelFrameInHost.contains(local) {
                return self
            }
        }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let local = localPoint(for: event)
        if let edges = resizeEdges(atLocalPoint: local) {
            beginResize(edges: edges, event: event)
            return
        }
        guard panelSize != nil else {
            super.mouseDown(with: event)
            return
        }
        guard panelFrameInHost.contains(local) else {
            onTransparentClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard resizeSession != nil else {
            super.mouseDragged(with: event)
            return
        }
        if let pointer = globalPointer(for: event) {
            applyResize(at: pointer)
        }
        updateActiveResizeCursor()
    }

    override func mouseUp(with event: NSEvent) {
        guard let session = resizeSession else {
            super.mouseUp(with: event)
            return
        }
        let pointer = globalPointer(for: event)
        if let pointer {
            applyResize(at: pointer, force: true)
        }
        let finalSize = lastResizeSize
        resizeSession = nil
        lastResizeSize = nil
        if let finalSize,
           abs(finalSize.width - session.initialSize.width) >= 0.01 ||
           abs(finalSize.height - session.initialSize.height) >= 0.01 {
            onHalfScreenResizeEnd?(finalSize, session.visibleFrame)
        }
        notifyResizeDidEnd()
        if let pointer, let local = localPoint(forScreen: pointer) {
            updateHoverResize(at: local)
        } else {
            updateHoverResize(at: localPoint(for: event))
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard resizeSession == nil else { return }
        updateHoverResize(at: localPoint(for: event))
    }

    override func mouseEntered(with event: NSEvent) {
        guard resizeSession == nil else { return }
        updateHoverResize(at: localPoint(for: event))
    }

    override func mouseExited(with event: NSEvent) {
        guard resizeSession == nil else { return }
        if hoverResizeEdges != nil {
            hoverResizeEdges = nil
            window?.invalidateCursorRects(for: self)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if resizeSession != nil {
            updateActiveResizeCursor()
            return
        }
        isHandlingCursorUpdate = true
        defer { isHandlingCursorUpdate = false }
        updateHoverResize(at: localPoint(for: event), force: true)
    }

    func cancelHalfScreenResize() {
        guard resizeSession != nil || hoverResizeEdges != nil else { return }
        let wasResizing = resizeSession != nil
        resizeSession = nil
        lastResizeSize = nil
        hoverResizeEdges = nil
        if wasResizing { notifyResizeDidEnd() }
        window?.invalidateCursorRects(for: self)
    }

    private func beginResize(edges: HalfScreenResizeEdges, event: NSEvent) {
        guard let window,
              let pointer = globalPointer(for: event),
              let visibleFrame = visibleFrameProvider?() ?? window.screen?.visibleFrame,
              let size = panelSize,
              let session = HalfScreenResizeSession(
                  edges: edges,
                  initialSize: size,
                  initialPointer: pointer,
                  visibleFrame: visibleFrame
              ) else { return }
        resizeSession = session
        lastResizeSize = size
        hoverResizeEdges = edges
        (containerView as? HalfScreenResizeLifecycleObserving)?.halfScreenResizeDidBegin()
        updateActiveResizeCursor()
    }

    private func notifyResizeDidEnd() {
        (containerView as? HalfScreenResizeLifecycleObserving)?.halfScreenResizeDidEnd()
    }

    private func applyResize(at pointer: CGPoint, force: Bool = false) {
        guard let session = resizeSession else { return }
        let size = session.panelSize(for: pointer)
        if !force, let lastResizeSize,
           abs(size.width - lastResizeSize.width) < 0.01,
           abs(size.height - lastResizeSize.height) < 0.01 {
            return
        }
        lastResizeSize = size
        onHalfScreenResize?(size, session.visibleFrame)
    }

    private func updateActiveResizeCursor() {
        guard let session = resizeSession else { return }
        HalfScreenResizeCursor.cursor(for: session.edges).set()
    }

    private func updateHoverResize(at local: NSPoint, force: Bool = false) {
        guard resizeSession == nil else {
            updateActiveResizeCursor()
            return
        }
        // AppKit may deliver cursorUpdate from inside invalidateCursorRects.
        // Ignoring nested updates prevents an unbounded cursorUpdate/invalidate
        // cycle that aborts the process.
        guard !isUpdatingHoverResize else { return }
        isUpdatingHoverResize = true
        defer { isUpdatingHoverResize = false }
        let edges = resizeEdges(atLocalPoint: local)
        let previousEdges = hoverResizeEdges
        guard force || edges != previousEdges else {
            if edges != nil { updateHoverResizeCursor(edges) }
            return
        }
        hoverResizeEdges = edges
        if let edges {
            updateHoverResizeCursor(edges)
        } else {
            if panelSize != nil, !panelFrameInHost.contains(local) || previousEdges != nil {
                NSCursor.arrow.set()
            }
            // Synchronous invalidation during cursorUpdate re-enters cursor
            // tracking; only refresh cursor rects from outside that callback.
            if !isHandlingCursorUpdate {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    private func updateHoverResizeCursor(_ edges: HalfScreenResizeEdges?) {
        guard let edges else { return }
        HalfScreenResizeCursor.cursor(for: edges).set()
    }
}

/// Overlay hosting view that only intercepts hits in the search / chrome regions.
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    var pageCount = 0
    var currentPage = 0
    var isSearching = false
    weak var gridInput: NSView?
    var isHalfScreen = false
    var safeInsets: LaunchpadSafeInsets = .zero
    var folderCardMetrics: FolderCardMetrics?
    var searchChromeInteractive = true
    var onSelectPageAt: ((NSPoint) -> Void)?
    var shouldAcceptPageIndicatorInteraction: (() -> Bool)?
    private var isScrubbingPages = false
    private var isSwallowingBlockedPageGesture = false

    func resetPageGestureState() {
        isScrubbingPages = false
        isSwallowingBlockedPageGesture = false
    }

    private var pageIndicatorEnabled: Bool {
        if isHalfScreen && !isFolderOpen { return false }
        return LaunchpadPageIndicatorHitArea.isEnabled(pageCount: pageCount, isSearching: isSearching)
    }

    private var isFolderOpen: Bool {
        folderCardMetrics != nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if !isFolderOpen, searchChromeInteractive {
            if searchPadRect.contains(local) {
                return super.hitTest(point) ?? self
            }
        }
        if pageIndicatorEnabled, pageIndicatorRect.contains(local) {
            return self
        }
        return gridInput
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        isSwallowingBlockedPageGesture = false
        let point = convert(event.locationInWindow, from: nil)
        if !isFolderOpen, searchChromeInteractive {
            if searchPadRect.contains(point) {
                isScrubbingPages = false
                super.mouseDown(with: event)
                return
            }
        }
        if pageIndicatorEnabled, pageIndicatorRect.contains(point) {
            guard shouldAcceptPageIndicatorInteraction?() ?? true else {
                isScrubbingPages = false
                isSwallowingBlockedPageGesture = true
                return
            }
            isScrubbingPages = true
            onSelectPageAt?(point)
            return
        }
        isScrubbingPages = false
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isSwallowingBlockedPageGesture {
            return
        }
        guard isScrubbingPages else {
            super.mouseDragged(with: event)
            return
        }
        onSelectPageAt?(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        if isSwallowingBlockedPageGesture {
            isSwallowingBlockedPageGesture = false
            return
        }
        guard isScrubbingPages else {
            super.mouseUp(with: event)
            return
        }
        onSelectPageAt?(convert(event.locationInWindow, from: nil))
        isScrubbingPages = false
    }

    private var searchPadRect: NSRect {
        LaunchpadFieldHitArea.rect(in: bounds, safeInsets: safeInsets, flipped: isFlipped)
    }

    private var pageIndicatorRect: NSRect {
        LaunchpadPageIndicatorHitArea.rect(
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: safeInsets,
            cardMetrics: folderCardMetrics,
            flipped: isFlipped
        )
    }
}

/// Hit pad around the 320×38 glass field. Clicks here must not dismiss.
enum LaunchpadFieldHitArea {
    static var fieldSize: NSSize {
        let dimensions = LaunchpadSearchFieldSize.current.dimensions
        return NSSize(width: dimensions.width, height: dimensions.height)
    }
    static let topInset: CGFloat = 36
    static let horizontalSlop: CGFloat = 48
    static let verticalSlop: CGFloat = 32

    static var padSize: NSSize {
        NSSize(
            width: fieldSize.width + horizontalSlop * 2,
            height: fieldSize.height + verticalSlop * 2
        )
    }

    static func rect(
        in bounds: NSRect,
        safeInsets: LaunchpadSafeInsets = .zero,
        flipped: Bool = false
    ) -> NSRect {
        let pad = padSize
        let usableWidth = max(bounds.width - safeInsets.left - safeInsets.right, 1)
        let x = safeInsets.left + (usableWidth - pad.width) / 2
        let fromTop = topInset + safeInsets.top + fieldSize.height / 2 - pad.height / 2
        let y = flipped ? fromTop : bounds.height - fromTop - pad.height
        return NSRect(
            x: x,
            y: y,
            width: pad.width,
            height: pad.height
        )
    }

    static func rect(
        in bounds: NSRect,
        safeTopInset: CGFloat,
        flipped: Bool = false
    ) -> NSRect {
        rect(in: bounds, safeInsets: LaunchpadSafeInsets(top: safeTopInset), flipped: flipped)
    }
}

/// Hit testing for the page capsule. Layout numbers match `PageIndicator`.
enum LaunchpadPageIndicatorHitArea {
    static let dotWidth: CGFloat = 5
    static let activeDotWidth: CGFloat = 15
    static let dotHeight: CGFloat = 5
    static let spacing: CGFloat = 6
    static let horizontalPadding: CGFloat = 11
    static let verticalPadding: CGFloat = 7
    static let bottomInset: CGFloat = 36
    static let hitSlopX: CGFloat = 28
    static let hitSlopY: CGFloat = 24

    static func isEnabled(pageCount: Int, isSearching: Bool) -> Bool {
        pageCount > 1 && !isSearching
    }

    static func visualSize(pageCount: Int, currentPage: Int) -> NSSize {
        guard pageCount > 0 else { return .zero }
        var content: CGFloat = 0
        for index in 0..<pageCount {
            content += index == currentPage ? activeDotWidth : dotWidth
            if index + 1 < pageCount { content += spacing }
        }
        return NSSize(
            width: content + horizontalPadding * 2,
            height: dotHeight + verticalPadding * 2
        )
    }

    static func visualRect(
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeInsets: LaunchpadSafeInsets = .zero,
        cardMetrics: FolderCardMetrics? = nil,
        flipped: Bool = false
    ) -> NSRect {
        if let cardMetrics {
            return cardMetrics.pageIndicatorVisualRect(pageCount: pageCount, currentPage: currentPage, flipped: flipped)
        }
        let size = visualSize(pageCount: pageCount, currentPage: currentPage)
        let usableWidth = max(bounds.width - safeInsets.left - safeInsets.right, 1)
        let x = safeInsets.left + (usableWidth - size.width) / 2
        let totalBottomInset = bottomInset + safeInsets.bottom
        let y = flipped
            ? bounds.height - totalBottomInset - size.height
            : totalBottomInset
        return NSRect(
            x: x,
            y: y,
            width: size.width,
            height: size.height
        )
    }

    static func visualRect(
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeBottomInset: CGFloat,
        flipped: Bool = false
    ) -> NSRect {
        visualRect(
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: LaunchpadSafeInsets(bottom: safeBottomInset),
            cardMetrics: nil,
            flipped: flipped
        )
    }

    static func rect(
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeInsets: LaunchpadSafeInsets = .zero,
        cardMetrics: FolderCardMetrics? = nil,
        flipped: Bool = false
    ) -> NSRect {
        if let cardMetrics {
            return cardMetrics.pageIndicatorHitRect(pageCount: pageCount, currentPage: currentPage, flipped: flipped)
        }
        return visualRect(
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: safeInsets,
            cardMetrics: nil,
            flipped: flipped
        ).insetBy(dx: -hitSlopX, dy: -hitSlopY)
    }

    static func rect(
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeBottomInset: CGFloat,
        flipped: Bool = false
    ) -> NSRect {
        rect(
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: LaunchpadSafeInsets(bottom: safeBottomInset),
            cardMetrics: nil,
            flipped: flipped
        )
    }

    static func pageIndex(
        at point: NSPoint,
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeInsets: LaunchpadSafeInsets = .zero,
        cardMetrics: FolderCardMetrics? = nil,
        requireHitPad: Bool = true,
        flipped: Bool = false
    ) -> Int? {
        if let cardMetrics {
            return cardMetrics.pageIndicatorPageIndex(
                at: point,
                pageCount: pageCount,
                currentPage: currentPage,
                requireHitPad: requireHitPad,
                flipped: flipped
            )
        }
        guard pageCount > 1 else { return nil }
        if requireHitPad {
            let pad = rect(
                in: bounds,
                pageCount: pageCount,
                currentPage: currentPage,
                safeInsets: safeInsets,
                cardMetrics: nil,
                flipped: flipped
            )
            guard pad.contains(point) else { return nil }
        }
        let centers = dotCenters(
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: safeInsets,
            flipped: flipped
        )
        guard !centers.isEmpty else { return nil }
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, center) in centers.enumerated() {
            let distance = abs(center - point.x)
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        return best
    }

    static func pageIndex(
        at point: NSPoint,
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeBottomInset: CGFloat,
        requireHitPad: Bool = true,
        flipped: Bool = false
    ) -> Int? {
        pageIndex(
            at: point,
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: LaunchpadSafeInsets(bottom: safeBottomInset),
            requireHitPad: requireHitPad,
            flipped: flipped
        )
    }

    private static func dotCenters(
        in bounds: NSRect,
        pageCount: Int,
        currentPage: Int,
        safeInsets: LaunchpadSafeInsets = .zero,
        flipped: Bool = false
    ) -> [CGFloat] {
        let visual = visualRect(
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: safeInsets,
            flipped: flipped
        )
        var x = visual.minX + horizontalPadding
        var centers: [CGFloat] = []
        centers.reserveCapacity(pageCount)
        for index in 0..<pageCount {
            let width = index == currentPage ? activeDotWidth : dotWidth
            centers.append(x + width / 2)
            x += width + spacing
        }
        return centers
    }
}

@MainActor
final class LaunchpadContainerView: NSView, LaunchpadFolderCoordinating, HalfScreenResizeLifecycleObserving {
    private let store: AppStore
    private let backgroundView: DesktopBackgroundView
    private let halfScreenBackdropView: NSView = {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = HalfScreenPanelMetrics.cornerRadius
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = false
            }
            glass.wantsLayer = true
            glass.isHidden = true
            return glass
        }
        let visual = NSVisualEffectView()
        visual.appearance = NSAppearance(named: .darkAqua)
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.isHidden = true
        return visual
    }()
    private let halfScreenBorderView = HalfScreenBorderView()
    private let backdropView: FolderDepthBackdropView
    private let fullScreenDimView = PassthroughFlippedView()
    private let backgroundFolderHostView: FolderGlassHostView
    private let foregroundFolderHostView: FolderGlassHostView
    private let dragFolderHostView: FolderGlassHostView
    private let metalView: LaunchpadMetalView
    private let gridSurface = NSView()
    private let depthGroup = FolderDepthGroup(frame: .zero)
    private var splitDepthState = SplitDepthPresentationState()
    private var depthEdgeIntensity: CGFloat = 0
    private let overlayView: PassthroughHostingView<LaunchpadOverlayView>
    private let folderTitleView: FolderTitleView
    private let searchChromeFade = SearchChromeFadeModel()
    private var searchFadeTimer: Timer?
    private var searchFadeIdleTicks = 0
    private var searchFadeStalled = false
    private var lastDirectSearchFadeProgressTime: CFTimeInterval = 0
    private var pendingBackdropPlates: (folderID: String, plates: [FolderPlateModel])?
    private var folderMotionCompositeIsTransparent = false
    private var folderMotionCompositeUsesPerformanceTransform = false
    private var cancellables = Set<AnyCancellable>()
    private var halfScreenScale: CGFloat = 1

    // One translated document contains the native glass plates and the exact
    // Metal-rasterized icons/labels. The search field and blur never translate.
    private var sharedRootViewport: PassthroughFlippedView?
    private var sharedRootDocument: PassthroughFlippedView?
    private var sharedRootFolders: FolderGlassHostView?
    private var sharedRootPixels: SharedRootBitmapView?
    private var sharedRootFolderIDs: [String] = []
    private var sharedRootVisible = false
    private var sharedRootLayout: SharedRootDocumentLayout?
    private struct SharedRootOffsetState: Equatable {
        let offset: Double
        let safeTop: CGFloat
        let layout: SharedRootDocumentLayout
    }
    private var lastSharedRootOffsetState: SharedRootOffsetState?
    private var halfScreenResizeActive = false
    private var backgroundFolderSinkProgress: CGFloat = 0
    private var backgroundFolderSinkTransform = CATransform3DIdentity
    private var backgroundFolderGlassViewportActive = false
    private var backgroundFolderGlassViewportRect: CGRect?
    private static let glassViewportQuantum: CGFloat = 16
    private struct BackgroundFolderBlurMode: Equatable {
        let usesWholePlateScrollBlur: Bool
        let usesNativeGlassBlur: Bool
    }
    private var appliedBackgroundFolderBlurMode: BackgroundFolderBlurMode?
    private struct BackgroundFolderScrollBlurGeometry: Equatable {
        let boundsSize: CGSize
        let safeInsets: LaunchpadSafeInsets
        let fieldSizeRawValue: String
    }
    private struct BackgroundFolderScrollBlurState: Equatable {
        let header: CGFloat
        let intensity: CGFloat
    }
    private var backgroundFolderScrollBlurGeometry: BackgroundFolderScrollBlurGeometry?
    private var backgroundFolderScrollBlurHeader: CGFloat = 0
    private var backgroundFolderScrollBlurGridHeight: CGFloat = 0
    private var backgroundFolderScrollBlurState: BackgroundFolderScrollBlurState?
    private var backgroundFolderScrollBlurIsDepthBacked = false

    var isHalfScreenResizing: Bool { halfScreenResizeActive }
    var currentDepthRoute: SplitDepthRoute { splitDepthState.route }

    func halfScreenResizeDidBegin() {
        halfScreenResizeActive = true
    }

    func halfScreenResizeDidEnd() {
        guard halfScreenResizeActive else { return }
        halfScreenResizeActive = false
        metalView.resumeSharedRootDocumentAfterResize()
    }

    func installSharedRootDocument(_ image: CGImage, plates: [FolderPlateModel], height: CGFloat) {
        discardSharedRootDocument()
        let viewport = PassthroughFlippedView(frame: bounds)
        viewport.wantsLayer = true
        viewport.layer?.masksToBounds = true
        let doc = PassthroughFlippedView(frame: CGRect(x: 0, y: 0, width: bounds.width, height: height))
        doc.wantsLayer = true
        let scale = window?.backingScaleFactor ?? 2
        let pixels = SharedRootBitmapView(image: image, scale: scale)
        let folders = FolderGlassHostView(frame: doc.bounds)
        folders.usesWholePlateScrollBlur = true
        folders.usesNativeGlassBlur = false
        folders.needsLayout = true
        folders.layoutSubtreeIfNeeded()
        doc.addSubview(folders)
        doc.addSubview(pixels)
        viewport.addSubview(doc)
        viewport.isHidden = true
        addSubview(viewport, positioned: .below, relativeTo: overlayView)
        let seedImages = Dictionary(uniqueKeysWithValues: plates.map {
            ($0.id, backgroundFolderHostView.previewImages(for: $0.id))
        })
        folders.update(plates: plates, removeUnused: true, seedImagesByID: seedImages)
        sharedRootViewport = viewport
        sharedRootDocument = doc
        sharedRootPixels = pixels
        sharedRootFolders = folders
        sharedRootFolderIDs = plates.filter { !$0.members.isEmpty && $0.previewVisible }.map(\.id)
        let gridHeight = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            .verticalGrid?.gridHeight ?? 0
        sharedRootLayout = SharedRootDocumentLayout(
            viewportSize: bounds.size,
            documentSize: doc.frame.size,
            gridHeight: gridHeight,
            scale: scale
        )

        if let layout = sharedRootLayout {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            doc.frame.origin.y = layout.documentOriginY(for: store.targetPage)
            sharedRootFolders?.setGlassViewport(
                sharedRootGlassViewportRect(pageOffset: store.targetPage)
            )
            CATransaction.commit()
        }
    }

    private func sharedRootGlassViewportRect(pageOffset: Double) -> CGRect? {
        guard let viewport = sharedRootViewport, let doc = sharedRootDocument,
              let layout = sharedRootLayout else {
            return nil
        }
        let visibleRect = viewport.bounds.offsetBy(
            dx: -doc.frame.origin.x,
            dy: -doc.frame.origin.y
        )
        guard !visibleRect.isEmpty else { return nil }
        let intensity = ScrollEdgeBlur.intensity(
            offset: pageOffset,
            gridHeight: layout.gridHeight
        )
        let samplingMargin = ScrollEdgeBlur.samplingMargin(
            intensity: intensity,
            scale: layout.scale
        )
        let sourceTop = max(0, visibleRect.minY - samplingMargin)
        let cullingRect = CGRect(
            x: visibleRect.minX,
            y: sourceTop,
            width: visibleRect.width,
            height: visibleRect.maxY - sourceTop
        )
        return cullingRect.isEmpty ? nil : Self.conservativeGlassViewport(cullingRect)
    }

    func sharedRootDocumentReady() -> Bool {
        guard let sharedRootFolders, let viewport = sharedRootViewport,
              sharedRootPixels != nil,
              viewport.frame.size == bounds.size else { return false }
        return sharedRootFolderIDs.allSatisfy { sharedRootFolders.hasReadyPreviews(for: $0) }
    }

    func setSharedRootDocumentVisible(_ visible: Bool) {
        if !visible {
            // Clear even when already hidden so a discarded document can never
            // leave a stale blur filter behind for the next presentation.
            sharedRootPixels?.clearBlur()
            sharedRootFolders?.updateScrollEdgeBlur(header: 0, intensity: 0)
        }
        guard sharedRootVisible != visible else { return }
        guard !visible || (sharedRootViewport != nil && sharedRootViewport?.frame.size == bounds.size) else {
            return
        }
        lastSharedRootOffsetState = nil
        sharedRootVisible = visible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if visible {
            updateSharedRootDocumentOffset(store.targetPage)
            sharedRootViewport?.layer?.zPosition = 1
            overlayView.layer?.zPosition = 3
            halfScreenBorderView.layer?.zPosition = 4
        } else {
            overlayView.layer?.zPosition = 0
            halfScreenBorderView.layer?.zPosition = 0
        }
        sharedRootViewport?.isHidden = !visible
        backgroundFolderHostView.isHidden = visible
        // The viewport-sized MTKView remains the hit receiver via gridInput.
        // Only its compositor opacity changes; AppKit's input geometry stays put.
        metalView.layer?.opacity = visible ? 0 : Float(metalView.alphaValue)
        CATransaction.commit()
    }

    func updateSharedRootDocumentOffset(_ offset: Double) {
        guard sharedRootVisible, let doc = sharedRootDocument else { return }
        // Always use the grid height captured with this document. Recomputing
        // from the live bounds while a resize is in flight would translate the
        // old bitmap/native plates by a different scale than they were built at.
        guard let layout = sharedRootLayout, layout.isUsable else { return }
        let state = SharedRootOffsetState(
            offset: offset,
            safeTop: store.safeInsets.top,
            layout: layout
        )
        if lastSharedRootOffsetState == state { return }
        lastSharedRootOffsetState = state
        let travel = layout.travel(for: offset)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Snap the common document transform, not the model scroll offset.
        // Both native plates and cached bitmap move on the same physical pixel.
        doc.frame.origin.y = layout.documentOriginY(for: offset)
        sharedRootFolders?.setGlassViewport(sharedRootGlassViewportRect(pageOffset: offset))
        let header = LaunchpadFieldHitArea.topInset + store.safeInsets.top + LaunchpadFieldHitArea.fieldSize.height + 12
        let intensity = ScrollEdgeBlur.intensity(offset: offset, gridHeight: layout.gridHeight)
        // Only the clipped top strip is filtered. The clear bitmap below the
        // band stays unfiltered so its original pixels are never resampled.
        sharedRootPixels?.update(header: header, travel: travel, intensity: intensity)
        sharedRootFolders?.updateScrollEdgeBlur(header: intensity > 0 ? header : 0,
                                                intensity: intensity, offsetY: travel)
        CATransaction.commit()
    }

    func discardSharedRootDocument() {
        setSharedRootDocumentVisible(false)
        lastSharedRootOffsetState = nil
        sharedRootViewport?.removeFromSuperview()
        sharedRootViewport = nil
        sharedRootDocument = nil
        sharedRootFolders = nil
        sharedRootPixels = nil
        sharedRootFolderIDs = []
        sharedRootLayout = nil
    }

    var metal: LaunchpadMetalView { metalView }
    var background: DesktopBackgroundView { backgroundView }
    var isEditingFolderTitle: Bool { folderTitleView.hasActiveEditor }
    func blocksGridNavigationKey(_ keyCode: UInt16) -> Bool {
        metalView.isFolderCloseInputBlocked && [36, 76, 123, 124, 125, 126].contains(keyCode)
    }
    var onInteractiveDismissProgress: ((CGFloat) -> Void)?
    var onInteractiveDismissEnd: ((Bool) -> Void)?

    init(store: AppStore) {
        self.store = store
        backgroundView = DesktopBackgroundView(screen: NSScreen.main)
        backdropView = FolderDepthBackdropView()
        fullScreenDimView.wantsLayer = true
        fullScreenDimView.layer?.backgroundColor = NSColor.black.cgColor
        fullScreenDimView.alphaValue = 0.0
        fullScreenDimView.isHidden = true
        backgroundFolderHostView = FolderGlassHostView()
        backgroundFolderHostView.usesNativeGlassBlur = IconRenderQuality.current == .quality && !store.isHalfScreenMode
        foregroundFolderHostView = FolderGlassHostView()
        foregroundFolderHostView.reusableSinglePlateID = "opened-folder"
        foregroundFolderHostView.prewarmPlate(id: "opened-folder")
        dragFolderHostView = FolderGlassHostView()
        metalView = LaunchpadMetalView(store: store)
        overlayView = PassthroughHostingView(
            rootView: LaunchpadOverlayView(
                store: store,
                surface: gridSurface,
                searchFade: searchChromeFade
            )
        )
        folderTitleView = FolderTitleView(store: store)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        halfScreenBorderView.wantsLayer = true
        halfScreenBorderView.isHidden = true
        addSubview(halfScreenBackdropView)
        if #available(macOS 26.0, *), let glass = halfScreenBackdropView as? NSGlassEffectView {
            let probe = GlassAppearanceProbe(frame: glass.bounds)
            glass.contentView = probe
            probe.onChange = { [weak self] in self?.syncGlassInk() }
        }
        addSubview(backgroundView)
        addSubview(backgroundFolderHostView)
        addSubview(backdropView)
        addSubview(fullScreenDimView)
        addSubview(foregroundFolderHostView)
        addSubview(metalView)
        addSubview(dragFolderHostView)
        addSubview(overlayView)
        addSubview(folderTitleView)
        addSubview(halfScreenBorderView)
        applyPanelModeStyling()
        metalView.folderCoordinator = self
        backdropView.onReadyChange = { [weak self] isReady in
            guard let self else { return }
            self.handleBackdropPresentation(
                isReady: isReady,
                generation: self.backdropView.currentPresentationGeneration
            )
        }
        backdropView.onSubmissionResult = { [weak self] generation, result, _ in
            self?.handleBackdropSubmission(generation: generation, result: result)
        }
        metalView.onAppearanceCrossfadeProgress = { [weak self] progress, fromApp, toApp in
            guard let self else { return }
            self.backgroundFolderHostView.updateAppearanceCrossfade(
                progress: progress,
                fromAppearance: fromApp,
                toAppearance: toApp
            )
            self.foregroundFolderHostView.updateAppearanceCrossfade(
                progress: progress,
                fromAppearance: fromApp,
                toAppearance: toApp
            )
            self.dragFolderHostView.updateAppearanceCrossfade(
                progress: progress,
                fromAppearance: fromApp,
                toAppearance: toApp
            )
        }
        metalView.onAppearanceCrossfadeCompleted = { [weak self] toApp in
            guard let self else { return }
            self.backgroundFolderHostView.commitAppearanceCrossfade(toAppearance: toApp)
            self.foregroundFolderHostView.commitAppearanceCrossfade(toAppearance: toApp)
            self.dragFolderHostView.commitAppearanceCrossfade(toAppearance: toApp)
            if self.store.openedFolderID != nil, IconRenderQuality.current == .quality {
                self.metalView.syncFolderDepthBackdropIfNeeded()
            }
        }
        metalView.onInteractiveDismissProgress = { [weak self] progress in
            self?.onInteractiveDismissProgress?(progress)
        }
        metalView.onInteractiveDismissEnd = { [weak self] completed in
            self?.onInteractiveDismissEnd?(completed)
        }
        overlayView.shouldAcceptPageIndicatorInteraction = { [weak self] in
            guard let self else { return false }
            return !self.metalView.isFolderCloseInputBlocked
        }
        overlayView.onSelectPageAt = { [weak self] point in
            guard let self else { return }
            guard !self.metalView.isFolderCloseInputBlocked else { return }
            _ = self.store.selectPage(
                at: point,
                in: self.overlayView.bounds,
                scrubbing: true,
                flipped: self.overlayView.isFlipped
            )
        }
        syncPageIndicatorHitState()

        // Overlay chrome fades with presentation progress.
        overlayView.alphaValue = 0

        store.pageTarget.$value.dropFirst().sink { [weak self] offset in
            guard let self, self.store.usesVerticalGrid else { return }
            if self.sharedRootVisible, self.metalView.isSharedRootDocumentActive, !self.store.isSearching {
                self.metalView.currentPageOffset = offset
                self.updateSharedRootDocumentOffset(offset)
            } else {
                self.metalView.needsDisplay = true
            }
        }.store(in: &cancellables)

        store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.metalView.needsDisplay = true
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: self)
                self.syncOverlayAlpha()
                self.updateSearchChromeFade()
                self.syncPageIndicatorHitState()
            }
            .store(in: &cancellables)

        // Resign any field editor so SwiftUI can fade search ↔ folder title.
        // Remounting the hosting view would cancel that transition.
        store.$openedFolderID
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
                self.updateSearchChromeFade()
                self.resignSearchFocusIfNeeded()
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(presentationNote(_:)),
            name: .qlaunchpadPresentationChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(cacheClearRequested),
            name: .qlaunchpadCacheClearRequested,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(gridLayoutChangedNote),
            name: .qlaunchpadGridLayoutChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(renderQualityChangedNote),
            name: .qlaunchpadRenderQualityChanged,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        searchFadeTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func renderQualityChangedNote() {
        syncFolderBlurMode()
    }

    // MARK: - LaunchpadFolderCoordinating

    private func applyCurrentSplitDepthHierarchy() {
        guard depthGroup.superview === gridSurface else { return }
        SplitDepthHierarchy.install(
            split: splitDepthState.route == .split,
            surface: gridSurface,
            depthGroup: depthGroup,
            folderGroup: backgroundFolderHostView,
            backdrop: backdropView
        )
    }

    private func handleBackdropPresentation(isReady: Bool, generation: UInt64) {
        if isReady {
            if splitDepthState.backdropReady(generation: generation) {
                activateSplitDepthPath(generation: generation)
            }
        } else if splitDepthState.fail(generation: generation) {
            restoreLegacyDepthAfterFailure(reason: "backdropUnavailable")
        } else if !splitDepthState.wantsSplit {
            depthGroup.clear()
            pendingBackdropPlates = nil
        }
        syncFolderBlurMode()
        metalView.handleBackdropReady(isReady: isReady)
    }

    private func handleBackdropSubmission(
        generation: UInt64,
        result: FolderDepthBlurSubmissionResult
    ) {
        guard splitDepthState.submissionCompleted(
            generation: generation,
            result: result
        ) else { return }
        restoreLegacyDepthAfterFailure(reason: "mpsSubmissionFailed")
        syncFolderBlurMode()
        metalView.handleBackdropReady(isReady: false)
    }

    private func activateSplitDepthPath(generation: UInt64) {
        let progress = splitDepthState.progress
        withoutImplicitAnimations {
            applyCurrentSplitDepthHierarchy()
            backdropView.updateProgress(progress)
            depthGroup.update(
                progress: progress,
                edge: 0,
                header: 0,
                scale: window?.backingScaleFactor ?? 2
            )
        }
        folderDepthLogger.info(
            "folder.depth.split.presented generation=\(generation, privacy: .public) progress=\(Double(progress), privacy: .public)"
        )
        metalView.needsDisplay = true
    }

    private func restoreLegacyDepthAfterFailure(reason: String) {
        let progress = splitDepthState.progress
        var restored = false
        withoutImplicitAnimations {
            applyCurrentSplitDepthHierarchy()
            restored = backdropView.restoreSharpBitmapForParentBlur(progress: progress)
            depthGroup.update(
                progress: progress,
                edge: 0,
                header: 0,
                scale: window?.backingScaleFactor ?? 2
            )
        }
        folderDepthLogger.error(
            "folder.depth.split.fallback reason=\(reason, privacy: .public) progress=\(Double(progress), privacy: .public) sharpBitmap=\(restored, privacy: .public)"
        )
        pendingBackdropPlates = nil
        metalView.needsDisplay = true
        metalView.startDisplayLink()
    }

    private func syncFolderBlurMode(updatesGlassViewport: Bool = true) {
        // Half-screen depth is applied after compositing the glass and Metal layers.
        let quality = IconRenderQuality.current == .quality
        let half = store.isHalfScreenMode
        let depthActive = store.openedFolderID != nil || metalView.isFolderTransitionActive
            || metalView.isPreparingFolderOpen
        let mode = BackgroundFolderBlurMode(
            usesWholePlateScrollBlur: half,
            usesNativeGlassBlur: quality && !half
        )
        let modeChanged = appliedBackgroundFolderBlurMode != mode
        if modeChanged {
            backgroundFolderHostView.usesWholePlateScrollBlur = mode.usesWholePlateScrollBlur
            backgroundFolderHostView.usesNativeGlassBlur = mode.usesNativeGlassBlur
            appliedBackgroundFolderBlurMode = mode
        }
        if !quality || !half || !depthActive {
            let wasDepthFiltering = depthGroup.isFiltering || depthEdgeIntensity > 0
            depthGroup.clear()
            depthEdgeIntensity = 0
            if backgroundFolderHostView.depthOverscan != 0 {
                backgroundFolderHostView.depthOverscan = 0
            }
            if !depthActive {
                backgroundFolderScrollBlurIsDepthBacked = false
            }
            if wasDepthFiltering {
                updateBackgroundFolderScrollBlur()
            }
            if updatesGlassViewport, !quality || !half {
                updateBackgroundFolderGlassViewport()
            }
        }
        if modeChanged {
            if !depthGroup.isFiltering {
                updateBackgroundFolderScrollBlur()
            }
            if updatesGlassViewport {
                updateBackgroundFolderGlassViewport()
            }
        }
    }

    private func resetFolderPresentationVisuals(dismissBackdrop: Bool, clearDragPlates: Bool) {
        splitDepthState.reset()
        endFolderMotionComposite()
        applyCurrentSplitDepthHierarchy()
        depthGroup.clear()
        pendingBackdropPlates = nil
        if dismissBackdrop {
            backdropView.dismiss()
        } else {
            backdropView.hideVisuals()
        }
        resetBackgroundFolderPresentationState()
        foregroundFolderHostView.setAllPlatesHidden(true)
        if clearDragPlates {
            dragFolderHostView.removeAllPlates()
        }
    }

    private func resetBackgroundFolderPresentationState() {
        splitDepthState.reset()
        applyCurrentSplitDepthHierarchy()
        syncFolderBlurMode(updatesGlassViewport: false)
        depthGroup.clear()
        backgroundFolderHostView.resetSinkTransform()
        backgroundFolderSinkProgress = 0
        backgroundFolderSinkTransform = CATransform3DIdentity
        depthEdgeIntensity = 0
        backgroundFolderScrollBlurIsDepthBacked = false
        updateBackgroundFolderScrollBlur()
        updateBackgroundFolderGlassViewport()
    }

    private func updateBackgroundFolderScrollBlur(pageOffset: Double? = nil) {
        let geometry = BackgroundFolderScrollBlurGeometry(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            fieldSizeRawValue: LaunchpadSearchFieldSize.current.rawValue
        )
        if backgroundFolderScrollBlurGeometry != geometry {
            backgroundFolderScrollBlurGeometry = geometry
            backgroundFolderScrollBlurHeader =
                LaunchpadFieldHitArea.topInset + store.safeInsets.top
                + LaunchpadFieldHitArea.fieldSize.height + 12
            backgroundFolderScrollBlurGridHeight =
                GridMetrics(size: bounds.size, safeInsets: store.safeInsets).verticalGrid?.gridHeight ?? 0
        }
        let next: BackgroundFolderScrollBlurState
        if store.isHalfScreenMode {
            let intensity = metalView.nativeRootScrollEdgeBlurIntensity(
                pageOffset: pageOffset ?? metalView.currentPageOffset,
                gridHeight: backgroundFolderScrollBlurGridHeight
            )
            next = BackgroundFolderScrollBlurState(
                header: intensity > 0 ? backgroundFolderScrollBlurHeader : 0,
                intensity: intensity
            )
        } else {
            next = BackgroundFolderScrollBlurState(header: 0, intensity: 0)
        }
        guard backgroundFolderScrollBlurState != next else { return }
        backgroundFolderScrollBlurState = next
        backgroundFolderHostView.updateScrollEdgeBlur(
            header: next.header,
            intensity: next.intensity
        )
    }

    private func updateBackgroundFolderGlassViewport() {
        guard store.isHalfScreenMode, IconRenderQuality.current == .quality else {
            guard backgroundFolderGlassViewportActive else { return }
            backgroundFolderHostView.setGlassViewport(nil)
            backgroundFolderGlassViewportActive = false
            backgroundFolderGlassViewportRect = nil
            return
        }
        let hostBounds = backgroundFolderHostView.bounds
        guard hostBounds.width > 0, hostBounds.height > 0 else { return }

        let progress = min(1, max(0, backgroundFolderSinkProgress))
        let edge = min(1, max(0, depthEdgeIntensity))
        let scrollBlur = min(1, max(0, backgroundFolderHostView.scrollBlurIntensity))
        let center = CGPoint(x: hostBounds.midX, y: hostBounds.midY)
        let centered = CATransform3DConcat(
            CATransform3DConcat(
                CATransform3DMakeTranslation(-center.x, -center.y, 0),
                backgroundFolderSinkTransform
            ),
            CATransform3DMakeTranslation(center.x, center.y, 0)
        )
        let affine = CGAffineTransform(
            a: centered.m11,
            b: centered.m12,
            c: centered.m21,
            d: centered.m22,
            tx: centered.m41,
            ty: centered.m42
        )
        let inverseViewport = hostBounds.applying(affine.inverted())
        let sinkScale = max(abs(affine.a), abs(affine.d), 0.01)
        let blurMargin = 3 * ScrollEdgeBlur.maximumRadius * max(progress, edge, scrollBlur) / sinkScale
        let resolvedViewport = inverseViewport.insetBy(
            dx: -blurMargin,
            dy: -blurMargin
        )
        guard !resolvedViewport.isEmpty,
              resolvedViewport.width.isFinite,
              resolvedViewport.height.isFinite else {
            return
        }
        let cullingViewport = Self.conservativeGlassViewport(resolvedViewport)
        if backgroundFolderGlassViewportActive,
           backgroundFolderGlassViewportRect == cullingViewport {
            return
        }
        backgroundFolderHostView.setGlassViewport(cullingViewport)
        backgroundFolderGlassViewportActive = true
        backgroundFolderGlassViewportRect = cullingViewport
    }

    private static func conservativeGlassViewport(_ rect: CGRect) -> CGRect {
        let quantum = glassViewportQuantum
        let minX = floor(rect.minX / quantum) * quantum
        let minY = floor(rect.minY / quantum) * quantum
        let maxX = ceil(rect.maxX / quantum) * quantum
        let maxY = ceil(rect.maxY / quantum) * quantum
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    var isDepthBackdropActive: Bool {
        backdropView.isReady && !backdropView.isHidden
    }

    var isDepthBackdropBaking: Bool {
        backdropView.isBaking
    }

    var isDepthBackdropFailed: Bool {
        backdropView.bakeFailed
    }

    func updateFolderPlates(_ plates: [FolderPlateModel], backdropAlpha: Float) -> Set<String> {
        updateFolderPlates(plates, backdropAlpha: backdropAlpha, pageOffset: metalView.currentPageOffset)
    }

    func updateScrolledFolderPlates(_ plates: [FolderPlateModel], backdropAlpha: Float, pageOffset: Double) {
        _ = updateFolderPlates(plates, backdropAlpha: backdropAlpha, pageOffset: pageOffset)
    }

    private func updateFolderPlates(_ plates: [FolderPlateModel], backdropAlpha: Float, pageOffset: Double) -> Set<String> {
        syncFolderBlurMode(updatesGlassViewport: false)
        if !depthGroup.isFiltering,
           !(backgroundFolderHostView.hasMotionComposite
             && IconRenderQuality.current != .quality
             && folderMotionCompositeIsTransparent) {
            updateBackgroundFolderScrollBlur(pageOffset: pageOffset)
        }
        updateBackgroundFolderGlassViewport()
        let fgPlates = plates.filter { $0.id.hasPrefix("opened-folder") }
        let dragPlates = plates.filter { !$0.id.hasPrefix("opened-folder") && $0.isIsolated }
        let bgPlates = plates.filter { !$0.id.hasPrefix("opened-folder") && !$0.isIsolated }

        if let pending = pendingBackdropPlates,
           pending.folderID == metalView.activeFolderTransitionID,
           !fgPlates.isEmpty,
           metalView.isFolderTransitionActive {
            syncFolderBlurMode(updatesGlassViewport: false)
            backgroundFolderHostView.update(plates: pending.plates, removeUnused: true)
            if IconRenderQuality.current == .quality {
                _ = beginFolderMotionComposite(excluding: pending.folderID)
            } else {
                backgroundFolderHostView.setPlateHidden(true, for: pending.folderID)
            }
            pendingBackdropPlates = nil
        }

        let retainsDepthPlates = IconRenderQuality.current == .quality
            && isDepthBackdropActive
            && (store.openedFolderID != nil || metalView.isFolderTransitionActive)
        let shouldRemoveUnused = !retainsDepthPlates
        var bgSeedImages: [String: [String: CGImage]]?
        if let settling = metalView.settlingFolderPreviewSeeds, !settling.images.isEmpty {
            bgSeedImages = [settling.folderID: settling.images]
        }
        if !backgroundFolderHostView.hasMotionComposite,
           (!bgPlates.isEmpty || shouldRemoveUnused) {
            backgroundFolderHostView.update(
                plates: bgPlates,
                removeUnused: shouldRemoveUnused,
                seedImagesByID: bgSeedImages
            )
        }

        var fgSeedImages: [String: [String: CGImage]] = [:]
        if metalView.isFolderTransitionActive,
           let sourceID = metalView.activeFolderTransitionID {
            var seedImages: [String: CGImage] = metalView.activeFolderTransitionRetainedPreviews ?? [:]
            let sourcePreviews = backgroundFolderHostView.previewImages(for: sourceID)
            seedImages.merge(sourcePreviews) { current, _ in current }
            if !seedImages.isEmpty {
                fgSeedImages["opened-folder-" + sourceID] = seedImages
                fgSeedImages["opened-folder"] = seedImages
            }
        }
        let foregroundOwnedPreviewIDs = foregroundFolderHostView.update(
            plates: fgPlates,
            seedImagesByID: fgSeedImages,
            tracksPreviewOwnership: true
        )
        dragFolderHostView.update(plates: dragPlates, removeUnused: true)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if backdropAlpha > 0.005 {
            fullScreenDimView.frame = bounds
            fullScreenDimView.alphaValue = CGFloat(backdropAlpha)
            fullScreenDimView.isHidden = false
        } else {
            fullScreenDimView.alphaValue = 0
            fullScreenDimView.isHidden = true
        }
        CATransaction.commit()
        return foregroundOwnedPreviewIDs
    }

    func areClosingFolderPreviewsReady(for folderID: String) -> Bool {
        backgroundFolderHostView.hasReadyPreviews(for: folderID)
    }

    var hasMotionComposite: Bool {
        backgroundFolderHostView.hasMotionComposite
    }

    @discardableResult
    func beginFolderMotionComposite(excluding folderID: String) -> Bool {
        guard !backgroundFolderHostView.hasMotionComposite else { return false }
        let isPerformanceMode = IconRenderQuality.current != .quality
        backgroundFolderHostView.setPlateHidden(true, for: folderID)
        let began = backgroundFolderHostView.beginMotionComposite(excluding: folderID)
        if began, isPerformanceMode {
            backgroundFolderHostView.applySinkTransform(CATransform3DIdentity, progress: 0)
        }
        folderMotionCompositeIsTransparent = false
        folderMotionCompositeUsesPerformanceTransform = false
        return began
    }

    func endFolderMotionComposite() {
        folderMotionCompositeIsTransparent = false
        folderMotionCompositeUsesPerformanceTransform = false
        backgroundFolderHostView.endMotionComposite()
    }

    func lookupFolderPreviewImages(for folderID: String) -> [String: CGImage] {
        if sharedRootVisible, let sharedRootFolders {
            let images = sharedRootFolders.previewImages(for: folderID)
            if !images.isEmpty { return images }
        }
        return backgroundFolderHostView.previewImages(for: folderID)
    }

    func lookupForegroundFolderPreviewImages(for folderID: String) -> [String: CGImage] {
        let specific = foregroundFolderHostView.previewImages(for: "opened-folder-" + folderID)
        if !specific.isEmpty { return specific }
        return foregroundFolderHostView.previewImages(for: "opened-folder")
    }

    func updateFolderTitleTransition(_ state: FolderTitleTransitionState?) {
        folderTitleView.update(state: state)
    }

    func bakeFolderTransitionBackdrop(
        folderID: String,
        generation: UInt64,
        rootItems: [LaunchpadItem],
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool
    ) {
        guard let device = metalView.device else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let isAlreadyOpen = store.openedFolderID != nil
            && !metalView.isPreparingFolderOpen
            && !metalView.isFolderTransitionActive
        let splitDepthRequested = SplitDepthExperiment.shouldUse(
            isHalfScreen: store.isHalfScreenMode,
            isQuality: IconRenderQuality.current == .quality
        )
        let submissionToken = splitDepthState.begin(splitRequested: splitDepthRequested)
        applyCurrentSplitDepthHierarchy()
        let overscan = store.isHalfScreenMode
            ? FolderDepthBackdropView.requiredVerticalOverscan(viewportHeight: bounds.height) : 0
        backgroundFolderHostView.depthOverscan = overscan
        let gridHeight = GridMetrics(size: bounds.size, safeInsets: store.safeInsets).verticalGrid?.gridHeight ?? 0
        depthEdgeIntensity = ScrollEdgeBlur.intensity(offset: pageOffset, gridHeight: gridHeight)
        backdropView.bake(
            device: device,
            commandQueue: metalView.commandQueue,
            boundsSize: bounds.size,
            scale: scale,
            initialProgress: isAlreadyOpen ? 1.0 : 0.0,
            verticalOverscan: overscan,
            depthHandledByParent: store.isHalfScreenMode && !splitDepthRequested,
            defersReveal: splitDepthRequested,
            submissionToken: submissionToken,
            blurMode: splitDepthRequested ? .split : .legacy
        ) { [weak self] commandBuffer, targetTexture in
            guard let self, generation == self.metalView.folderTransitionGeneration else { return }
            let bgPlates = self.metalView.renderBackdropRootGrid(
                to: targetTexture,
                commandBuffer: commandBuffer,
                excluding: folderID,
                items: rootItems,
                pageOffset: pageOffset,
                canvasScale: canvasScale,
                canvasPan: canvasPan,
                canvasAdaptive: canvasAdaptive,
                verticalOverscan: overscan
            )
            if self.metalView.isFolderTransitionActive || !self.metalView.isPreparingFolderOpen {
                if !bgPlates.isEmpty {
                    self.syncFolderBlurMode()
                    self.backgroundFolderHostView.update(plates: bgPlates, removeUnused: true)
                    self.backgroundFolderHostView.setPlateHidden(true, for: folderID)
                }
            } else {
                self.pendingBackdropPlates = (folderID: folderID, plates: bgPlates)
            }
        }
    }

    func updateFolderTransitionProgress(_ progress: CGFloat) {
        splitDepthState.updateProgress(progress)
        backdropView.updateProgress(progress)
        syncFolderBlurMode(updatesGlassViewport: false)
        if store.isHalfScreenMode, IconRenderQuality.current == .quality {
            let isDepthBacked = isDepthBackdropActive
            withoutImplicitAnimations {
                if !isDepthBacked || !backgroundFolderScrollBlurIsDepthBacked {
                    updateBackgroundFolderScrollBlur()
                }
                backgroundFolderScrollBlurIsDepthBacked = isDepthBacked
                depthGroup.update(progress: progress, edge: 0, header: 0,
                                  scale: window?.backingScaleFactor ?? 2)
            }
        }
        let sink = FolderDepthBackdropView.sinkTransform(progress: progress)
        if backgroundFolderHostView.hasMotionComposite,
           IconRenderQuality.current != .quality {
            if !folderMotionCompositeUsesPerformanceTransform {
                backgroundFolderHostView.applySinkTransform(CATransform3DIdentity, progress: 0)
            }
            folderMotionCompositeUsesPerformanceTransform = true
            let local = min(max(progress, 0), 1)
            let motionProgress = min(local, 0.22)
            let fade = motionProgress / 0.22
            folderMotionCompositeIsTransparent = fade >= 1
            backgroundFolderHostView.updateMotionComposite(
                scale: 1 - 0.09 * motionProgress,
                opacity: Float(1 - fade)
            )
            backgroundFolderSinkProgress = 0
            backgroundFolderSinkTransform = CATransform3DIdentity
            updateBackgroundFolderGlassViewport()
        } else {
            let restoresPerformanceTransform =
                folderMotionCompositeUsesPerformanceTransform
                && backgroundFolderHostView.hasMotionComposite
            folderMotionCompositeIsTransparent = false
            folderMotionCompositeUsesPerformanceTransform = false
            if restoresPerformanceTransform {
                backgroundFolderHostView.updateMotionComposite(scale: 1, opacity: 1)
            }
            backgroundFolderHostView.applySinkTransform(sink.transform, progress: progress)
            backgroundFolderSinkProgress = min(1, max(0, progress))
            backgroundFolderSinkTransform = sink.transform
            updateBackgroundFolderGlassViewport()
        }
        updateSearchChromeFade(progress: progress)
    }

    func dismissFolderDepthBackdrop() {
        resetFolderPresentationVisuals(dismissBackdrop: true, clearDragPlates: false)
    }

    func folderTransitionWillSettle(generation: UInt64) {
        guard generation == metalView.folderTransitionGeneration, store.openedFolderID == nil else { return }
        resetFolderPresentationVisuals(dismissBackdrop: false, clearDragPlates: true)
    }

    func folderTransitionDidEnd(generation: UInt64) {
        guard generation == metalView.folderTransitionGeneration,
              !metalView.isFolderTransitionActive,
              store.openedFolderID == nil else { return }
        resetFolderPresentationVisuals(dismissBackdrop: true, clearDragPlates: true)
    }

    @objc private func presentationNote(_ note: Notification) {
        guard let showing = note.userInfo?["showing"] as? Bool else { return }
        // Half-screen presentation is driven by AppDelegate (panel fade + center
        // scale); the overlay alpha is animated alongside it.
        if store.panelMode.isHalfScreen { return }
        let style = (note.userInfo?["animationStyle"] as? String)
            .flatMap(LaunchpadAnimationStyle.init(rawValue:))
            ?? LaunchpadAnimationStyle.current
        setPresentationScale(1)
        guard style != .none else {
            overlayView.alphaValue = showing ? 1 : 0
            if !showing {
                backgroundView.alphaValue = 0
                backgroundFolderHostView.removeAllPlates()
                foregroundFolderHostView.setAllPlatesHidden(true)
                dragFolderHostView.removeAllPlates()
                resetBackgroundFolderPresentationState()
                backdropView.dismiss()
                fullScreenDimView.alphaValue = 0
                fullScreenDimView.isHidden = true
            }
            return
        }
        // Fade dismissal is performed on the containing NSPanel. Keeping these
        // child layers unchanged avoids multiplying two opacity animations.
        if !showing, style == .fade { return }
        let transitionDuration = (note.userInfo?["effectiveDuration"] as? CFTimeInterval)
            ?? (showing ? style.duration : style.dismissalDuration)
        let overlayDuration = min(transitionDuration, 0.32)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = overlayDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            overlayView.animator().alphaValue = showing ? 1 : 0
        }
        if !showing {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = transitionDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                backgroundView.animator().alphaValue = 0
                backdropView.animator().alphaValue = 0
                backgroundFolderHostView.animator().alphaValue = 0
            }
            foregroundFolderHostView.setAllPlatesHidden(true)
            dragFolderHostView.removeAllPlates()
            fullScreenDimView.alphaValue = 0
            fullScreenDimView.isHidden = true
        }
    }

    @objc private func cacheClearRequested() {
        metalView.cancelDeferredFolderPlateUpdates()
        endFolderMotionComposite()
        backgroundView.clearCacheAndReload()
        backgroundFolderHostView.removeAllPlates()
        backgroundFolderHostView.clearCache()
        foregroundFolderHostView.removeAllPlates()
        foregroundFolderHostView.clearCache()
        foregroundFolderHostView.prewarmPlate(id: "opened-folder")
        dragFolderHostView.removeAllPlates()
        dragFolderHostView.clearCache()
        resetBackgroundFolderPresentationState()
        backdropView.purgeTextures()
        backdropView.dismiss()
    }

    @objc private func gridLayoutChangedNote() {
        metalView.cancelDeferredFolderPlateUpdates()
        endFolderMotionComposite()
        backgroundFolderScrollBlurGeometry = nil
        backgroundFolderHostView.removeAllPlates()
        backgroundFolderHostView.clearCache()
        foregroundFolderHostView.removeAllPlates()
        foregroundFolderHostView.clearCache()
        foregroundFolderHostView.prewarmPlate(id: "opened-folder")
        dragFolderHostView.removeAllPlates()
        dragFolderHostView.clearCache()
        resetBackgroundFolderPresentationState()
        backdropView.purgeTextures()
        backdropView.dismiss()
        syncPageIndicatorHitState()
        guard store.presentation != .hidden || window?.isVisible == true else {
            metalView.releaseHiddenSwapchain()
            return
        }
        layoutSubtreeIfNeeded()
        metalView.restoreSwapchainIfNeeded(for: window?.screen)
        metalView.iconTextures.configure(for: GridLayoutPreset.current)
        metalView.syncDisplayedStateToStoreImmediately()
        if store.presentation == .visible {
            metalView.resumeResourcePrewarming()
        }
        metalView.needsDisplay = true
    }

    private func syncOverlayAlpha() {
        // Keep overlay in sync if presentationProgress is driven from Metal.
        if store.presentation == .visible {
            overlayView.alphaValue = 1
            backgroundView.alphaValue = store.panelMode.isHalfScreen ? 0 : 1
        }
    }

    private func syncPageIndicatorHitState() {
        overlayView.pageCount = store.pageCount
        overlayView.currentPage = store.currentPage
        overlayView.isSearching = store.isSearching
        overlayView.isHalfScreen = store.panelMode.isHalfScreen
        overlayView.safeInsets = store.safeInsets
        overlayView.searchChromeInteractive = store.isHalfScreenMode
            ? searchChromeFade.isInteractive
            : true
        if let folderID = store.openedFolderID, let folder = store.folder(withID: folderID) {
            overlayView.folderCardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: folder.appIDs.count
            )
        } else {
            overlayView.folderCardMetrics = nil
        }
    }

    private func updateSearchChromeFade(progress: CGFloat? = nil) {
        guard store.isHalfScreenMode else {
            stopSearchFadeTimer()
            searchFadeIdleTicks = 0
            searchFadeStalled = false
            overlayView.searchChromeInteractive = true
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isFolderOpen = store.openedFolderID != nil
        let hasTransition = metalView.folderTransition != nil || metalView.isPreparingFolderOpen
        if reduceMotion {
            stopSearchFadeTimer()
            searchFadeIdleTicks = 0
            searchFadeStalled = false
            searchChromeFade.sync(isFolderOpen: isFolderOpen, reduceMotion: true)
        } else if store.isFolderTransitionActive && (!searchFadeStalled || hasTransition) {
            if hasTransition {
                searchFadeStalled = false
                searchFadeIdleTicks = 0
            }
            let current: CGFloat
            if let progress {
                current = progress
            } else if let transition = metalView.folderTransition {
                current = transition.progress
            } else {
                // Pending open/close before the morph starts: keep the current
                // opacity so closing does not flash the search bar back in.
                current = searchChromeFade.progress
            }
            searchChromeFade.update(
                progress: current,
                isFolderOpen: isFolderOpen,
                reduceMotion: false
            )
            if progress != nil {
                lastDirectSearchFadeProgressTime = CACurrentMediaTime()
            }
            startSearchFadeTimer()
        } else {
            stopSearchFadeTimer()
            if !store.isFolderTransitionActive || hasTransition {
                searchFadeIdleTicks = 0
                searchFadeStalled = false
            }
            searchChromeFade.sync(isFolderOpen: isFolderOpen, reduceMotion: false)
        }
        overlayView.searchChromeInteractive = searchChromeFade.isInteractive
        resignSearchFocusIfNeeded()
    }

    private func startSearchFadeTimer() {
        guard searchFadeTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.store.isFolderTransitionActive {
                    if CACurrentMediaTime() - self.lastDirectSearchFadeProgressTime < 0.05 {
                        self.searchFadeIdleTicks = 0
                        return
                    }
                    let hasTransition = self.metalView.folderTransition != nil
                        || self.metalView.isPreparingFolderOpen
                    if hasTransition {
                        self.searchFadeIdleTicks = 0
                    } else {
                        self.searchFadeIdleTicks += 1
                        if self.searchFadeIdleTicks > 30 {
                            self.searchFadeIdleTicks = 0
                            self.searchFadeStalled = true
                            self.stopSearchFadeTimer()
                            self.updateSearchChromeFade()
                            return
                        }
                    }
                    self.updateSearchChromeFade()
                } else {
                    self.stopSearchFadeTimer()
                    self.updateSearchChromeFade()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        searchFadeTimer = timer
    }

    private func stopSearchFadeTimer() {
        searchFadeTimer?.invalidate()
        searchFadeTimer = nil
        lastDirectSearchFadeProgressTime = 0
    }

    private func resignSearchFocusIfNeeded() {
        guard SearchChromeFadePolicy.shouldResignFocus(isFolderOpen: store.openedFolderID != nil) else {
            return
        }
        if window?.firstResponder is IMESearchTextView {
            window?.makeFirstResponder(self)
        }
    }

    override func layout() {
        super.layout()
        if let viewport = sharedRootViewport, viewport.frame.size != bounds.size {
            metalView.invalidateSharedRootDocument()
        }
        if store.panelMode.isHalfScreen, gridSurface.superview != nil,
           gridSurface.frame != bounds {
            // SwiftUI owns the host's frame; update the surface itself in the
            // same layout pass so Metal and native plates never paint inside a
            // stale viewport size while the next SwiftUI pass is pending.
            withoutImplicitAnimations {
                gridSurface.frame = bounds
            }
        }
        halfScreenBackdropView.frame = bounds
        halfScreenBorderView.frame = bounds
        backgroundView.frame = bounds
        depthGroup.frame = bounds
        backdropView.frame = bounds
        backgroundFolderHostView.frame = bounds
        fullScreenDimView.frame = bounds
        foregroundFolderHostView.frame = bounds
        metalView.frame = bounds
        dragFolderHostView.frame = bounds
        overlayView.frame = bounds
        folderTitleView.frame = bounds
        updateBackgroundFolderScrollBlur()
        updateBackgroundFolderGlassViewport()
        if store.panelMode.isHalfScreen {
            applyHalfScreenScale()
        }

        if IconRenderQuality.current == .quality,
           let dev = metalView.device, bounds.width > 0, bounds.height > 0 {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let splitDepthRequested = SplitDepthExperiment.shouldUse(
                isHalfScreen: store.isHalfScreenMode,
                isQuality: IconRenderQuality.current == .quality
            )
            backdropView.prewarm(
                device: dev,
                commandQueue: metalView.commandQueue,
                boundsSize: bounds.size,
                scale: scale,
                blurMode: splitDepthRequested ? .split : .legacy
            )
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // metalView is a direct subview and receives viewDidChangeEffectiveAppearance() from AppKit.
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool { true }

    override func keyDown(with event: NSEvent) {
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            super.keyDown(with: event)
            return
        }
        if blocksGridNavigationKey(event.keyCode) {
            return
        }
        // Esc
        if event.keyCode == 53 {
            if store.openedFolderID != nil {
                store.exitFolder()
                return
            }
            if metalView.cancelActiveDrag() {
                return
            }
            NotificationCenter.default.post(name: .qlaunchpadDismiss, object: nil)
            return
        }
        // Fallback keyboard navigation when the search field is not first responder.
        if event.keyCode == 123 {
            store.moveKeyboardFocus(.left)
            return
        }
        if event.keyCode == 124 {
            store.moveKeyboardFocus(.right)
            return
        }
        if event.keyCode == 125 {
            store.moveKeyboardFocus(.down)
            return
        }
        if event.keyCode == 126 {
            store.moveKeyboardFocus(.up)
            return
        }
        super.keyDown(with: event)
    }

    func prepareForShow(
        on screen: NSScreen,
        animationStyle _: LaunchpadAnimationStyle
    ) {
        applyPanelModeStyling()
        metalView.updateDisplayScreen(screen)
        metalView.restoreSwapchainIfNeeded(for: screen)
        resetGridForPresentation()
        metalView.alphaValue = 0
        overlayView.alphaValue = 0
        if store.panelMode.isHalfScreen {
            backgroundView.alphaValue = 0
        } else {
            backgroundView.prepare(for: screen)
            backgroundView.prepareForPresentation()
        }
        window?.makeFirstResponder(self)
    }

    func prepareForHalfScreenShow(on screen: NSScreen) {
        applyPanelModeStyling()
        metalView.updateDisplayScreen(screen)
        metalView.restoreSwapchainIfNeeded(for: screen)
        resetGridForPresentation()
        metalView.alphaValue = 0
        overlayView.alphaValue = 0
        backgroundView.alphaValue = 0
        window?.makeFirstResponder(self)
    }

    func revealHalfScreenContent() {
        metalView.alphaValue = 1
        overlayView.alphaValue = 1
    }

    func prepareForInteractiveShow(on screen: NSScreen, style: LaunchpadAnimationStyle = LaunchpadAnimationStyle.current, initialProgress: CGFloat = 0.0) {
        applyPanelModeStyling()
        metalView.updateDisplayScreen(screen)
        metalView.restoreSwapchainIfNeeded(for: screen)
        resetGridForPresentation()
        metalView.alphaValue = 1
        let overlayAlpha = max(0, min(1, (initialProgress - 0.35) / 0.65))
        overlayView.alphaValue = overlayAlpha
        if store.panelMode.isHalfScreen {
            backgroundView.alphaValue = 0
        } else {
            backgroundView.prepare(for: screen)
            backgroundView.prepareForPresentation()
        }
        metalView.prepareForInteractivePresentation(style: style, initialProgress: initialProgress)
        window?.makeFirstResponder(self)
    }

    private func resetGridForPresentation() {
        overlayView.resetPageGestureState()
        splitDepthState.reset()
        applyCurrentSplitDepthHierarchy()
        endFolderMotionComposite()
        pendingBackdropPlates = nil
        if store.openedFolderID == nil {
            backdropView.dismiss()
            fullScreenDimView.alphaValue = 0
            fullScreenDimView.isHidden = true
            resetBackgroundFolderPresentationState()
            foregroundFolderHostView.setAllPlatesHidden(true)
            dragFolderHostView.removeAllPlates()
            folderTitleView.update(state: nil)
        }
        metalView.syncDisplayedStateToStoreImmediately()
        updateSearchChromeFade()
        syncPageIndicatorHitState()
        setPresentationScale(1)
    }

    func prepareForInteractiveDismiss(style: LaunchpadAnimationStyle = LaunchpadAnimationStyle.current) {
        metalView.prepareForInteractiveDismiss(style: style)
    }

    func setInteractivePresentationProgress(_ progress: CGFloat) {
        let p = min(1, max(0, progress))
        metalView.applyInteractivePresentationProgress(p)
        backgroundView.alphaValue = store.panelMode.isHalfScreen ? 0 : p
        let overlayAlpha = max(0, min(1, (p - 0.35) / 0.65))
        overlayView.alphaValue = overlayAlpha
        applyHalfScreenInteractiveProgress(p)
    }

    /// Half-screen gestures fade the whole panel (including its shadow and
    /// frosted backdrop) and apply a slight centered scale, matching the
    /// non-interactive half-screen show/dismiss animation.
    private func applyHalfScreenInteractiveProgress(_ progress: CGFloat) {
        guard store.panelMode.isHalfScreen else { return }
        let p = min(1, max(0, progress))
        overlayView.alphaValue = 1
        window?.alphaValue = p
        setHalfScreenPresentationScale(HalfScreenPanelMetrics.scale(for: p))
    }

    func animateInteractivePresentation(
        from start: CGFloat,
        to target: CGFloat,
        duration: CFTimeInterval,
        completion: @escaping () -> Void
    ) {
        metalView.animateInteractivePresentation(
            from: start,
            to: target,
            duration: duration,
            onUpdate: { [weak self] phase in
                guard let self else { return }
                self.backgroundView.alphaValue = self.store.panelMode.isHalfScreen ? 0 : phase
                let overlayAlpha = max(0, min(1, (phase - 0.35) / 0.65))
                self.overlayView.alphaValue = overlayAlpha
                self.applyHalfScreenInteractiveProgress(phase)
            },
            completion: completion
        )
    }

    func cancelInteractiveFinishing() {
        metalView.cancelInteractiveFinishing()
    }

    func revealPrimedMetalContent() {
        metalView.alphaValue = 1
    }

    func hideImmediately() {
        overlayView.resetPageGestureState()
        splitDepthState.reset()
        applyCurrentSplitDepthHierarchy()
        endFolderMotionComposite()
        pendingBackdropPlates = nil
        metalView.resetForHiddenState()
        metalView.clearDrawableIfAvailable()
        [backgroundView, metalView, overlayView].forEach { view in
            view.layer?.removeAllAnimations()
            view.alphaValue = 0
        }
        fullScreenDimView.layer?.removeAllAnimations()
        fullScreenDimView.alphaValue = 0
        fullScreenDimView.isHidden = true
        folderTitleView.update(state: nil)
        backdropView.layer?.removeAllAnimations()
        backdropView.dismiss()
        backdropView.alphaValue = 1
        backgroundFolderHostView.layer?.removeAllAnimations()
        backgroundFolderHostView.alphaValue = 1
        backgroundFolderHostView.removeAllPlates()
        foregroundFolderHostView.setAllPlatesHidden(true)
        dragFolderHostView.removeAllPlates()
        resetBackgroundFolderPresentationState()
        searchChromeFade.reset(
            isFolderOpen: store.openedFolderID != nil,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        overlayView.searchChromeInteractive = searchChromeFade.isInteractive
        setPresentationScale(1)
    }

    func syncHiddenRootState() {
        splitDepthState.reset()
        applyCurrentSplitDepthHierarchy()
        endFolderMotionComposite()
        pendingBackdropPlates = nil
        metalView.syncDisplayedStateToStoreImmediately()
        folderTitleView.update(state: nil)
        if store.openedFolderID == nil {
            backdropView.dismiss()
        }
        updateSearchChromeFade()
        syncPageIndicatorHitState()
        metalView.releaseHiddenSwapchain()
    }

    /// Applies the half-screen chrome (internal liquid glass, rounded corners,
    /// thin border) or restores the fullscreen wallpaper presentation.
    private func syncGlassInk() {
        let light: Bool
        if #available(macOS 26.0, *), let glass = halfScreenBackdropView as? NSGlassEffectView {
            let appearance = glass.contentView?.effectiveAppearance ?? glass.effectiveAppearance
            light = appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        } else {
            light = false
        }
        folderTitleView.updateInk(store.isHalfScreenMode && light)
        guard store.halfScreenLightGlass != light else { return }
        store.halfScreenLightGlass = light
        metalView.needsDisplay = true
    }

    private func updateGridHost() {
        guard #available(macOS 26.0, *) else { return }
        let native = store.isHalfScreenMode
        guard native != (overlayView.gridInput != nil) else { return }
        metalView.cancelDeferredFolderPlateUpdates()
        overlayView.gridInput = native ? metalView : nil
        let foreground: [NSView] = [fullScreenDimView,
                                foregroundFolderHostView, metalView, dragFolderHostView]
        if native {
            gridSurface.wantsLayer = true
            gridSurface.frame = bounds
            depthGroup.frame = bounds
            gridSurface.addSubview(depthGroup)
            SplitDepthHierarchy.install(
                split: splitDepthState.route == .split,
                surface: gridSurface,
                depthGroup: depthGroup,
                folderGroup: backgroundFolderHostView,
                backdrop: backdropView
            )
            for view in foreground { gridSurface.addSubview(view) }
        } else {
            splitDepthState.reset()
            depthGroup.clear()
            depthGroup.removeFromSuperview()
            for view in [backgroundFolderHostView, backdropView] + foreground {
                addSubview(view, positioned: .below, relativeTo: overlayView)
            }
        }
        needsLayout = true
    }

    func applyPanelModeStyling() {
        updateGridHost()
        syncFolderBlurMode()
        syncGlassInk()
        let isHalfScreen = store.panelMode.isHalfScreen
        if metalView.framebufferOnly == isHalfScreen { metalView.framebufferOnly = !isHalfScreen }
        halfScreenBackdropView.isHidden = !isHalfScreen
        halfScreenBorderView.isHidden = !isHalfScreen
        backgroundView.isHidden = isHalfScreen
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isHalfScreen {
            // Scale the whole container layer (backdrop, rounded mask, border,
            // icons and search chrome) as one surface. The window has a
            // transparent margin so the scaled rounded panel is never clipped.
            layer.sublayerTransform = CATransform3DIdentity
            layer.cornerRadius = HalfScreenPanelMetrics.cornerRadius
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
            halfScreenBorderView.layer?.cornerRadius = HalfScreenPanelMetrics.cornerRadius
            halfScreenBorderView.layer?.cornerCurve = .continuous
            halfScreenBorderView.layer?.borderWidth = HalfScreenPanelMetrics.borderWidth
            halfScreenBorderView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            halfScreenBorderView.layer?.masksToBounds = true
            applyHalfScreenScaleLocked()
        } else {
            layer.removeAnimation(forKey: "halfScreenPresentationScale")
            layer.sublayerTransform = CATransform3DIdentity
            layer.cornerRadius = 0
            layer.masksToBounds = false
            halfScreenBorderView.layer?.borderWidth = 0
            halfScreenScale = 1
            layer.anchorPoint = CGPoint(x: 0, y: 0)
            layer.position = CGPoint(x: frame.minX, y: frame.minY)
            layer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
    }

    func setHalfScreenPresentationScale(_ scale: CGFloat) {
        layer?.removeAnimation(forKey: "halfScreenPresentationScale")
        halfScreenScale = scale
        applyHalfScreenScale()
    }

    private func applyHalfScreenScale() {
        guard layer != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyHalfScreenScaleLocked()
        CATransaction.commit()
    }

    private func applyHalfScreenScaleLocked() {
        guard let layer else { return }
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: frame.midX, y: frame.midY)
        layer.transform = CATransform3DMakeScale(halfScreenScale, halfScreenScale, 1)
    }

    private func setPresentationScale(_ scale: CGFloat) {
        halfScreenScale = scale
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if store.panelMode.isHalfScreen {
            applyHalfScreenScaleLocked()
        } else {
            layer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        }
        CATransaction.commit()
    }

    func animateWallpaperIn(duration: CFTimeInterval = 0.64) {
        guard !store.panelMode.isHalfScreen else { return }
        backgroundView.animateWallpaperIn(duration: duration)
    }

    func showWallpaperImmediately() {
        guard !store.panelMode.isHalfScreen else { return }
        backgroundView.showWallpaperImmediately()
    }
}

// MARK: - Search chrome transition

/// Search chrome belongs to the root grid. Its opacity follows the same
/// transition weight as the root grid/blur so it fades out as a folder opens
/// and fades back in as the root returns. Progress is the single source of
/// truth, so reversing a transition mid-flight stays continuous.
enum SearchChromeFadePolicy {
    static let interactiveThreshold: CGFloat = 0.05

    static func opacity(
        progress: CGFloat,
        isFolderOpen: Bool,
        reduceMotion: Bool
    ) -> CGFloat {
        if reduceMotion {
            return isFolderOpen ? 0 : 1
        }
        return ScrollEdgeBlur.rootTransitionWeight(progress: progress)
    }

    static func isInteractive(opacity: CGFloat) -> Bool {
        opacity > interactiveThreshold
    }

    static func acceptsFocus(isFolderOpen: Bool) -> Bool {
        !isFolderOpen
    }

    static func shouldResignFocus(isFolderOpen: Bool) -> Bool {
        isFolderOpen
    }
}

@MainActor
final class SearchChromeFadeModel: ObservableObject {
    @Published private(set) var opacity: CGFloat = 1
    @Published private(set) var isInteractive = true
    @Published private(set) var acceptsFocus = true
    private(set) var progress: CGFloat = 0
    private var isFolderOpen = false

    func update(progress: CGFloat, isFolderOpen: Bool, reduceMotion: Bool) {
        self.progress = min(1, max(0, progress))
        self.isFolderOpen = isFolderOpen
        apply(
            opacity: SearchChromeFadePolicy.opacity(
                progress: self.progress,
                isFolderOpen: isFolderOpen,
                reduceMotion: reduceMotion
            )
        )
    }

    func sync(isFolderOpen: Bool, reduceMotion: Bool) {
        self.isFolderOpen = isFolderOpen
        progress = isFolderOpen ? 1 : 0
        apply(
            opacity: SearchChromeFadePolicy.opacity(
                progress: progress,
                isFolderOpen: isFolderOpen,
                reduceMotion: reduceMotion
            )
        )
    }

    func reset(isFolderOpen: Bool, reduceMotion: Bool) {
        sync(isFolderOpen: isFolderOpen, reduceMotion: reduceMotion)
    }

    private func apply(opacity: CGFloat) {
        let clamped = min(1, max(0, opacity))
        if abs(self.opacity - clamped) > 0.0001 {
            self.opacity = clamped
        }
        let interactive = SearchChromeFadePolicy.isInteractive(opacity: clamped)
        if isInteractive != interactive {
            isInteractive = interactive
        }
        let focus = SearchChromeFadePolicy.acceptsFocus(isFolderOpen: isFolderOpen)
        if acceptsFocus != focus {
            acceptsFocus = focus
        }
    }
}

// MARK: - SwiftUI overlay

struct LaunchpadOverlayView: View {
    @ObservedObject var store: AppStore
    let surface: NSView
    @ObservedObject var searchFade: SearchChromeFadeModel
    @ObservedObject private var language = LocalizationManager.shared
    @AppStorage(LaunchpadSearchFieldSize.defaultsKey)
    private var searchFieldSizeRaw = LaunchpadSearchFieldSize.defaultSize.rawValue

    private var fieldPadSize: NSSize {
        _ = searchFieldSizeRaw
        return LaunchpadFieldHitArea.padSize
    }

    private var searchBar: some View {
        SearchField(
            store: store,
            acceptsFocus: store.isHalfScreenMode ? searchFade.acceptsFocus : true
        )
        .opacity(store.isHalfScreenMode ? searchFade.opacity : 1)
        .allowsHitTesting(store.isHalfScreenMode ? searchFade.isInteractive : true)
        .accessibilityHidden(store.isHalfScreenMode && !searchFade.isInteractive)
        .transition(.opacity)
        .background {
            Color.clear
                .frame(
                    width: fieldPadSize.width,
                    height: fieldPadSize.height
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    NotificationCenter.default.post(
                        name: .qlaunchpadFocusSearch,
                        object: nil
                    )
                }
                .accessibilityHidden(true)
        }
        .padding(.top, LaunchpadFieldHitArea.topInset + store.safeInsets.top)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if #available(macOS 26.0, *), store.isHalfScreenMode {
                    NativeGridScrollView(surface: surface, size: geo.size) { searchBar }
                }
                // Top Search Bar & bottom PageIndicator for root grid
                VStack(spacing: 0) {
                    if store.isHalfScreenMode {
                        if #available(macOS 26.0, *) {
                            // Half-screen grid hosts the search bar in its own
                            // overlay so it can fade independently.
                        } else {
                            searchBar
                        }
                    } else if store.openedFolderID == nil {
                        searchBar
                    }
                    Spacer(minLength: 0)
                    if store.openedFolderID == nil && !store.panelMode.isHalfScreen {
                        PageIndicator(store: store)
                            .padding(.bottom, LaunchpadPageIndicatorHitArea.bottomInset + store.safeInsets.bottom)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(
                    store.isHalfScreenMode ? nil : .easeOut(duration: 0.30),
                    value: store.openedFolderID
                )

                if let folderID = store.openedFolderID,
                   !store.isFolderTransitionActive,
                   let folder = store.folder(withID: folderID),
                   store.pageCount > 1 {
                    let metrics = FolderCardMetrics(
                        boundsSize: geo.size,
                        safeInsets: store.safeInsets,
                        itemCount: folder.appIDs.count
                    )
                    PageIndicator(store: store)
                        .position(metrics.pageIndicatorCenter(flipped: true))
                        .transition(.opacity)
                }

                if store.isDraggingFolderApp {
                    FolderRemovalDropZone(isTargeted: store.isFolderRemovalTargeted)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 76 + store.safeInsets.bottom)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.leading, store.safeInsets.left)
            .padding(.trailing, store.safeInsets.right)
            .animation(.easeOut(duration: 0.18), value: store.isDraggingFolderApp)
            .animation(.easeOut(duration: 0.14), value: store.isFolderRemovalTargeted)
        }
        .ignoresSafeArea()
        .environment(\.locale, language.locale)
    }
}

private struct FolderRemovalDropZone: View {
    let isTargeted: Bool

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.up.forward.app")
                .font(.system(size: 16, weight: .semibold))
            Text(L10n.tr("launchpad.removeFromFolder"))
                .font(.system(size: 15, weight: .semibold))
        }
        .foregroundStyle(.white.opacity(isTargeted ? 1 : 0.82))
        .frame(width: 240, height: 54)
        .background {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(isTargeted ? 0.20 : 0.09))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(isTargeted ? 0.62 : 0.22), lineWidth: 1)
                }
        }
        .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
        .scaleEffect(isTargeted ? 1.06 : 1)
    }
}

// MARK: - Liquid glass search field


private struct SearchField: View {
    @ObservedObject var store: AppStore
    var acceptsFocus = true
    @AppStorage(LaunchpadSearchFieldSize.defaultsKey)
    private var searchFieldSizeRaw = LaunchpadSearchFieldSize.defaultSize.rawValue
    @State private var isFocused = false
    /// Bumped to request first-responder; survives overlay reuse across presentations.
    @State private var focusRequestID = 0

    private var ink: Color { store.usesBlackText ? .black : .white }

    private var fieldSize: LaunchpadSearchFieldSize {
        LaunchpadSearchFieldSize(rawValue: searchFieldSizeRaw) ?? .standard
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ink.opacity(0.72))
                .symbolRenderingMode(.hierarchical)

            // AppKit field: custom placeholder color + native IME marked-text handling.
            // SwiftUI `prompt` color is unreliable; overlay placeholders cover preedit.
            AppKitSearchTextField(
                text: Binding(
                    get: { store.searchText },
                    set: { store.updateSearch($0) }
                ),
                isFocused: $isFocused,
                focusRequestID: focusRequestID,
                placeholder: L10n.tr("launchpad.search"),
                isDark: !store.usesBlackText,
                fieldSize: fieldSize,
                acceptsFocus: acceptsFocus
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onReceive(NotificationCenter.default.publisher(for: .qlaunchpadFocusSearch)) { _ in
                // Focus only when user explicitly clicks search or types
                focusRequestID &+= 1
            }

            Button {
                if !store.searchText.isEmpty {
                    store.updateSearch("")
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.45))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
            .opacity(store.searchText.isEmpty ? 0 : 1)
            .allowsHitTesting(!store.searchText.isEmpty)
            .accessibilityHidden(store.searchText.isEmpty)
            .help(L10n.tr("launchpad.clearSearch"))

            Button {
                NotificationCenter.default.post(name: .qlaunchpadOpenSettings, object: nil)
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.68))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .padding(14)
            .contentShape(Rectangle())
            .padding(-14)
            .help(L10n.tr("launchpad.openSettings"))
            .accessibilityLabel(L10n.tr("launchpad.openSettings"))
        }
        .launchpadGlassField(isEmphasized: !store.searchText.isEmpty, fieldSize: fieldSize)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.tr("launchpad.searchApps"))
    }
}

private extension View {
    func launchpadGlassField(
        isEmphasized: Bool,
        fieldSize: LaunchpadSearchFieldSize
    ) -> some View {
        modifier(
            LaunchpadGlassFieldChrome(
                isEmphasized: isEmphasized,
                fieldSize: fieldSize
            )
        )
    }
}

/// Clear liquid glass chip. Rim brightens when typing, not merely because
/// the field holds first-responder (search is auto-focused on open).
private struct LaunchpadGlassFieldChrome: ViewModifier {
    var isEmphasized: Bool
    var fieldSize: LaunchpadSearchFieldSize
    private var width: CGFloat { fieldSize.dimensions.width }
    private var height: CGFloat { fieldSize.dimensions.height }
    private var cornerRadius: CGFloat { fieldSize.cornerRadius }

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .frame(width: width, height: height)
            .background { glassBackground }
            .overlay { glassStroke }
            .shadow(
                color: Color.black.opacity(isEmphasized ? 0.20 : 0.12),
                radius: isEmphasized ? 18 : 14,
                y: 6
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(.easeOut(duration: 0.16), value: isEmphasized)
    }

    @ViewBuilder
    private var glassBackground: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            shape
                .fill(.clear)
                .glassEffect(.clear.interactive(true), in: shape)
        } else if #available(macOS 15.0, *) {
            ZStack {
                shape.fill(.ultraThinMaterial).opacity(0.55)
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.14),
                            Color.white.opacity(0.04),
                            Color.white.opacity(0.02)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                shape.stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.45),
                            Color.white.opacity(0.06),
                            Color.clear
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
            }
        } else {
            ZStack {
                shape.fill(.ultraThinMaterial).opacity(0.5)
                shape.fill(Color.white.opacity(0.05))
            }
        }
    }

    private var glassStroke: some View {
        let baseColor = Color.white
        return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [
                        baseColor.opacity(isEmphasized ? 0.46 : 0.22),
                        baseColor.opacity(0.06)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: isEmphasized ? 1 : 0.8
            )
    }
}

// MARK: - AppKit search field (placeholder color + IME)

/// Native single-line `NSTextView` so the IME field editor can report marked text
/// directly. `NSTextField`'s shared field editor only reliably reports committed
/// text, which is too late for responsive pinyin search.
private struct AppKitSearchTextField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var focusRequestID: Int
    var placeholder: String
    var isDark: Bool
    var fieldSize: LaunchpadSearchFieldSize = .standard
    var acceptsFocus = true

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> IMESearchTextView {
        let view = IMESearchTextView(frame: .zero)
        view.explicitIsDark = isDark
        view.acceptsFocus = acceptsFocus
        view.applyFieldSize(fieldSize)
        view.setSearchText(text)
        view.placeholder = placeholder
        view.delegate = context.coordinator
        view.onTextChange = { [weak coordinator = context.coordinator] value in
            coordinator?.updateSearchText(value)
        }
        return view
    }

    func updateNSView(_ field: IMESearchTextView, context: Context) {
        context.coordinator.parent = self
        field.explicitIsDark = isDark
        field.acceptsFocus = acceptsFocus
        field.applyFieldSize(fieldSize)

        if !acceptsFocus, field.window?.firstResponder === field {
            field.window?.makeFirstResponder(nil)
        }

        // Never replace the text while IME marked text is active.
        if !field.hasMarkedText(), field.string != text {
            field.setSearchText(text)
        }
        field.placeholder = placeholder
        field.needsDisplay = true

        if focusRequestID != context.coordinator.lastFocusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            guard acceptsFocus else { return }
            DispatchQueue.main.async {
                guard field.acceptsFocus,
                      field.superview != nil,
                      let window = field.window else { return }
                if window.firstResponder !== field {
                    window.makeFirstResponder(field)
                }
                field.setSelectedRange(NSRange(location: field.string.utf16.count, length: 0))
                context.coordinator.parent.isFocused = true
            }
        }
    }

    static func dismantleNSView(_ view: IMESearchTextView, coordinator: Coordinator) {
        if view.window?.firstResponder === view {
            view.window?.makeFirstResponder(nil)
        }
        view.removeFromSuperview()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AppKitSearchTextField
        var lastFocusRequestID = -1

        init(_ parent: AppKitSearchTextField) {
            self.parent = parent
        }

        func textDidBeginEditing(_ notification: Notification) {
            parent.isFocused = true
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.isFocused = false
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            updateSearchText(editor.string)
        }

        fileprivate func updateSearchText(_ value: String) {
            if parent.text != value {
                parent.text = value
            }
        }
    }
}

private final class IMESearchTextView: NSTextView {
    var placeholder = "Search"
    var onTextChange: ((String) -> Void)?
    var acceptsFocus = true
    private var fieldSize: LaunchpadSearchFieldSize = .standard
    var explicitIsDark: Bool? {
        didSet {
            if oldValue != explicitIsDark {
                updateColors()
            }
        }
    }

    private var isDarkMode: Bool {
        if let explicit = explicitIsDark {
            return explicit
        }
        let appearance = window?.effectiveAppearance ?? effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var currentTextColor: NSColor {
        isDarkMode
            ? NSColor.white.withAlphaComponent(0.95)
            : NSColor.black.withAlphaComponent(0.88)
    }

    private var currentPlaceholderColor: NSColor {
        isDarkMode
            ? NSColor.white.withAlphaComponent(0.55)
            : NSColor.black.withAlphaComponent(0.48)
    }

    private var currentInsertionPointColor: NSColor {
        isDarkMode ? .white : .black
    }

    override var acceptsFirstResponder: Bool { acceptsFocus }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configureAppearance()
    }

    override init(frame frameRect: NSRect) {
        // Let AppKit create and connect the text storage, layout manager, and
        // container. A hand-built TextKit 1 stack can leave a lazy attribute
        // run in an invalid state on newer AppKit versions.
        super.init(frame: frameRect)
        configureAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureAppearance() {
        isRichText = false
        isEditable = true
        isSelectable = true
        drawsBackground = false
        isHorizontallyResizable = false
        isVerticallyResizable = false
        maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        minSize = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = true
        textContainerInset = .zero
        font = NSFont.systemFont(ofSize: fieldSize.fontSize, weight: .medium)
        backgroundColor = .clear
        allowsUndo = true
        updateColors()
    }

    func applyFieldSize(_ size: LaunchpadSearchFieldSize) {
        guard fieldSize != size else { return }
        fieldSize = size
        font = NSFont.systemFont(ofSize: size.fontSize, weight: .medium)
        updateColors()
        needsLayout = true
        needsDisplay = true
    }

    func updateColors() {
        textColor = currentTextColor
        insertionPointColor = currentInsertionPointColor
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font as Any,
            .foregroundColor: currentTextColor as Any
        ]
        typingAttributes = attributes
        if let textStorage, textStorage.length > 0 {
            textStorage.addAttributes(
                attributes,
                range: NSRange(location: 0, length: textStorage.length)
            )
        }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    func setSearchText(_ value: String) {
        guard !hasMarkedText() else { return }
        guard string != value else { return }

        // Replace the whole value with one fully attributed string. This keeps
        // externally synchronized values valid before AppKit lays them out,
        // without changing the storage during a draw pass.
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font as Any,
            .foregroundColor: currentTextColor as Any
        ]
        textStorage?.setAttributedString(
            NSAttributedString(string: value, attributes: attributes)
        )
        typingAttributes = attributes
    }

    override func layout() {
        super.layout()
        // NSTextView defaults to a top-aligned text container. Center the
        // single-line editor in the glass search field so the glyphs and
        // insertion caret align with the surrounding toolbar buttons.
        let lineHeight = max(font?.boundingRectForFont.height ?? 19, 1)
        textContainerInset = NSSize(
            width: 0,
            height: max(0, (bounds.height - lineHeight) * 0.5)
        )
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        super.insertText(insertString, replacementRange: replacementRange)
        onTextChange?(string)
        needsDisplay = true
    }

    override func setMarkedText(
        _ markedText: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        super.setMarkedText(
            markedText,
            selectedRange: selectedRange,
            replacementRange: replacementRange
        )
        // NSTextView may not send textDidChange while composition is active.
        // Report the value only after AppKit has finished mutating its storage.
        onTextChange?(string)
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // Keep single-line container width in sync with the view.
        if let textContainer, textContainer.containerSize.width != newSize.width {
            textContainer.containerSize = NSSize(
                width: max(newSize.width, 1),
                height: textContainer.containerSize.height
            )
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: fieldSize.fontSize, weight: .medium),
            .foregroundColor: currentPlaceholderColor
        ]
        let size = placeholder.size(withAttributes: attributes)
        let y = max(0, (bounds.height - size.height) / 2)
        placeholder.draw(at: NSPoint(x: 0, y: y), withAttributes: attributes)
    }
}

// MARK: - Page indicator

private struct PageIndicator: View {
    @ObservedObject var store: AppStore

    var body: some View {
        let pageCount = store.pageCount
        let currentPage = store.currentPage
        // Hide when searching or single page.
        if pageCount > 1 && !store.isSearching {
            HStack(spacing: LaunchpadPageIndicatorHitArea.spacing) {
                ForEach(0..<pageCount, id: \.self) { page in
                    Capsule(style: .continuous)
                        .fill(page == currentPage ? Color.white : Color.white.opacity(0.32))
                        .frame(
                            width: page == currentPage
                                ? LaunchpadPageIndicatorHitArea.activeDotWidth
                                : LaunchpadPageIndicatorHitArea.dotWidth,
                            height: LaunchpadPageIndicatorHitArea.dotHeight
                        )
                        .accessibilityLabel(L10n.tr("launchpad.page", page + 1))
                        .accessibilityAddTraits(page == currentPage ? .isSelected : [])
                        .accessibilityAction {
                            store.goToPage(page)
                        }
                }
            }
            .allowsHitTesting(false)
            .padding(.horizontal, LaunchpadPageIndicatorHitArea.horizontalPadding)
            .padding(.vertical, LaunchpadPageIndicatorHitArea.verticalPadding)
            .background {
                if #available(macOS 26.0, *) {
                    Capsule(style: .continuous)
                        .fill(.clear)
                        .glassEffect(.clear, in: Capsule(style: .continuous))
                        .opacity(0.58)
                } else {
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                        .opacity(0.3)
                        .overlay(Capsule(style: .continuous).fill(Color.white.opacity(0.02)))
                }
            }
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            .contentShape(Capsule(style: .continuous))
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: currentPage)
            .transition(.opacity.combined(with: .scale(scale: 0.92)))
        }
    }
}
