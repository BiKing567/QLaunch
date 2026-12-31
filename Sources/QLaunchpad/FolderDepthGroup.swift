import AppKit
import CoreImage

/// The sharp Metal backdrop and independent glass folders share one filter.
/// The open card, its title and the dimming layer remain outside this view.
@MainActor
final class FolderDepthGroup: NSView {
    private struct State: Equatable {
        let progress: CGFloat
        let edge: CGFloat
        let header: CGFloat
        let size: CGSize
        let scale: CGFloat
    }

    private var state: State?
    private var gradient: CIFilter?
    private var filter: CIFilter?
    var isFiltering: Bool { state != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func clear() {
        guard state != nil else { return }
        layer?.filters = nil
        filter = nil
        gradient = nil
        state = nil
    }

    func update(progress: CGFloat, edge: CGFloat, header: CGFloat, scale: CGFloat) {
        let p = min(1, max(0, progress))
        guard let layer, p > 0 || edge > 0, !bounds.isEmpty else {
            clear()
            return
        }
        let next = State(progress: p, edge: edge, header: header, size: bounds.size, scale: scale)
        guard next != state else { return }
        let radius = ScrollEdgeBlur.maximumRadius * scale
        if edge > 0 {
            let extent = CGRect(x: 0, y: 0, width: bounds.width * scale, height: bounds.height * scale)
            let blur = UnifiedBackdropBlur(startY: ScrollEdgeBlur.startY(header: header),
                                           endY: ScrollEdgeBlur.endY(header: header),
                                           rootIntensity: edge, maximumRadius: radius)
            let range = blur.intensityRange(progress: p)
            if gradient == nil || state?.size != bounds.size || state?.scale != scale || state?.header != header {
                gradient = CIFilter(name: "CISmoothLinearGradient", parameters: [
                    "inputPoint0": CIVector(x: 0, y: extent.height - blur.startY * scale),
                    "inputPoint1": CIVector(x: 0, y: extent.height - blur.endY * scale)
                ])
            }
            gradient?.setValue(CIColor(red: range.top, green: range.top, blue: range.top), forKey: "inputColor0")
            gradient?.setValue(CIColor(red: p, green: p, blue: p), forKey: "inputColor1")
            guard let mask = gradient?.outputImage?.cropped(to: extent) else { return }
            if state?.edge == edge, state?.scale == scale, filter != nil {
                layer.setValue(mask, forKeyPath: "filters.folderDepth.inputMask")
            } else {
                install("CIMaskedVariableBlur", parameters: ["inputMask": mask, kCIInputRadiusKey: radius])
            }
        } else if state?.edge == 0, filter != nil {
            layer.setValue(radius * p, forKeyPath: "filters.folderDepth.inputRadius")
        } else {
            gradient = nil
            install("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * p])
        }
        state = next
    }

    private func install(_ name: String, parameters: [String: Any]) {
        guard let effect = CIFilter(name: name, parameters: parameters) else { return }
        effect.name = "folderDepth"
        filter = effect
        layer?.filters = [effect]
    }
}
