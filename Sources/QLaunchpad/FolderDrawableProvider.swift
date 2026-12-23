import Metal
import QuartzCore

// Only drawable acquisition crosses queues; layer configuration stays on the main actor.
private struct FolderDrawableRequest: @unchecked Sendable {
    let layer: CAMetalLayer

    func nextDrawable() -> CAMetalDrawable? {
        autoreleasepool { layer.nextDrawable() }
    }
}

/// Acquires folder animation drawables without blocking the main run loop.
@MainActor
final class FolderDrawableProvider {
    private let queue = DispatchQueue(
        label: "com.biking567.qlaunch.folder-drawable",
        qos: .userInteractive
    )
    private var readyDrawable: CAMetalDrawable?
    private var inFlightGeneration: UInt64?
    private var pendingReady: (@MainActor () -> Void)?
    private var generation: UInt64 = 0
    private struct LayerDescriptor: Equatable {
        let identity: ObjectIdentifier
        let size: CGSize
        let format: MTLPixelFormat

        init(layer: CAMetalLayer) {
            self.identity = ObjectIdentifier(layer)
            self.size = layer.drawableSize
            self.format = layer.pixelFormat
        }

        var isDrawableSizeValid: Bool {
            size.width >= 1 && size.height >= 1
        }
    }

    private var expectedDescriptor: LayerDescriptor?

    private func syncDescriptor(for layer: CAMetalLayer) -> LayerDescriptor? {
        let descriptor = LayerDescriptor(layer: layer)
        if descriptor != expectedDescriptor {
            invalidate()
            expectedDescriptor = descriptor
        }
        return descriptor.isDrawableSizeValid ? descriptor : nil
    }

    func takeOrRequest(
        from layer: CAMetalLayer,
        ready: @escaping @MainActor () -> Void
    ) -> CAMetalDrawable? {
        guard let descriptor = syncDescriptor(for: layer) else { return nil }
        if let drawable = readyDrawable {
            readyDrawable = nil
            if drawable.texture.width == Int(descriptor.size.width.rounded()),
               drawable.texture.height == Int(descriptor.size.height.rounded()),
               drawable.texture.pixelFormat == descriptor.format {
                requestNext(layer: layer, ready: nil)
                return drawable
            }
        }
        requestNext(layer: layer, ready: ready)
        return nil
    }

    func prefetch(
        from layer: CAMetalLayer,
        ready: (@MainActor () -> Void)? = nil
    ) {
        guard syncDescriptor(for: layer) != nil else { return }
        if readyDrawable != nil { return }
        requestNext(layer: layer, ready: ready)
    }

    private func requestNext(
        layer: CAMetalLayer,
        ready: (@MainActor () -> Void)?
    ) {
        if let ready {
            self.pendingReady = ready
        }
        guard inFlightGeneration != generation else { return }
        inFlightGeneration = generation
        let requestGeneration = generation
        let fallbackReady = ready
        let request = FolderDrawableRequest(layer: layer)
        queue.async { [weak self] in
            let drawable = request.nextDrawable()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.inFlightGeneration == requestGeneration {
                    self.inFlightGeneration = nil
                }
                if requestGeneration == self.generation {
                    self.readyDrawable = drawable
                    let callback = self.pendingReady
                    self.pendingReady = nil
                    if drawable != nil { callback?() }
                } else {
                    if drawable != nil { fallbackReady?() }
                }
            }
        }
    }

    func invalidate() {
        guard readyDrawable != nil || expectedDescriptor != nil else { return }
        // Keep a pending acquisition exclusive until its callback returns.
        generation &+= 1
        readyDrawable = nil
        pendingReady = nil
        expectedDescriptor = nil
    }
}
