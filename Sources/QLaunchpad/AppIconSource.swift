import AppKit
import CoreGraphics
import QLaunchpadCore

final class AppIconSource: @unchecked Sendable {
    static let shared = AppIconSource()
    // Serial: NSGraphicsContext / AppKit / CG icon drawing is not safe across concurrent workers.
    static let rasterQueue = DispatchQueue(label: "com.qzrzz.qlaunchpad.icon-raster", qos: .userInitiated)

    private init() {}

    func image(for app: AppInfo, size: CGFloat = 512, appearance: NSAppearance? = nil) -> NSImage {
        if let custom = CustomIconStore.shared.image(for: app) {
            return custom
        }
        let source = NSWorkspace.shared.icon(forFile: app.url.path)
        return (source.copy() as? NSImage) ?? source
    }

    func cachedCGImage(
        for app: AppInfo,
        appearanceName: String,
        minPixelSize: Int
    ) -> CGImage? {
        if let custom = CustomIconStore.shared.cgImage(for: app),
           custom.width >= minPixelSize,
           custom.height >= minPixelSize {
            return custom
        }
        return AppIconImageProvider.shared.cachedCGImage(
            for: app,
            appearanceName: appearanceName,
            minPixelSize: minPixelSize
        )
    }

    func cgImage(
        for app: AppInfo,
        appearance: NSAppearance? = nil,
        allowFallback: Bool = true
    ) -> CGImage? {
        if let custom = CustomIconStore.shared.cgImage(for: app) {
            return custom
        }
        return AppIconImageProvider.shared.cgImage(for: app, allowCreate: allowFallback)
    }

    func hasCustomIcon(for app: AppInfo) -> Bool {
        CustomIconStore.shared.hasCustomIcon(for: app)
    }

    func iconRevision(for app: AppInfo) -> UInt64 {
        CustomIconStore.shared.iconRevision(for: app)
    }
}
