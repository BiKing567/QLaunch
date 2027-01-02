import AppKit
import CoreImage

/// The sharp Metal backdrop and independent glass folders share one fast
/// full-screen depth blur.
/// The open card, its title and the dimming layer remain outside this view.
@MainActor
final class FolderDepthGroup: NSView {
    private struct State: Equatable {
        let layer: ObjectIdentifier
        let radius: CGFloat
    }

    private var state: State?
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
        state = nil
    }

    func update(progress: CGFloat, edge _: CGFloat, header _: CGFloat, scale: CGFloat) {
        let p = min(1, max(0, progress))
        let limit = ScrollEdgeBlur.maximumRadius * scale
        let rawRadius = limit * p
        let radius = p == 1
            ? limit
            : rawRadius < 0.5
                ? rawRadius
                : min(limit, (rawRadius * 2).rounded() / 2)
        guard let layer, radius > 0, !bounds.isEmpty else {
            clear()
            return
        }
        let layerID = ObjectIdentifier(layer)
        let next = State(layer: layerID, radius: radius)
        guard next != state else { return }
        if filter != nil, state?.layer == layerID {
            layer.setValue(radius, forKeyPath: "filters.folderDepth.inputRadius")
        } else {
            guard install("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]) else { return }
        }
        state = next
    }

    private func install(_ name: String, parameters: [String: Any]) -> Bool {
        guard let layer, let effect = CIFilter(name: name, parameters: parameters) else { return false }
        effect.name = "folderDepth"
        layer.filters = [effect]
        filter = effect
        return true
    }
}
