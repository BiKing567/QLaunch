import AppKit
import CoreGraphics
import QLaunchpadCore

final class AppIconSource: @unchecked Sendable {
    static let shared = AppIconSource()
    // Serial: NSGraphicsContext / AppKit / CG icon drawing is not safe across concurrent workers.
    static let rasterQueue = DispatchQueue(label: "com.biking567.qlaunch.icon-raster", qos: .userInitiated)

    private init() {}

    func image(
        for app: AppInfo,
        size: CGFloat = 512,
        appearance: NSAppearance? = nil,
        customIconStore: CustomIconStore = .shared
    ) -> NSImage {
        let isDark = appearance.map { CustomAppIconRenderer.isDarkAppearanceName($0.name.rawValue) }
        if let custom = customIconStore.renderedImage(for: app, isDark: isDark, size: size) {
            return custom
        }
        let source = NSWorkspace.shared.icon(forFile: app.url.path)
        return (source.copy() as? NSImage) ?? source
    }

    func cachedCGImage(
        for app: AppInfo,
        appearanceName: String,
        minPixelSize: Int,
        customIconStore: CustomIconStore = .shared
    ) -> CGImage? {
        if let custom = customIconStore.renderedCGImage(
            for: app,
            appearanceName: appearanceName,
            pixelSize: max(minPixelSize, 512)
        ) {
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
        allowFallback: Bool = true,
        customIconStore: CustomIconStore = .shared
    ) -> CGImage? {
        let isDark = appearance.map { CustomAppIconRenderer.isDarkAppearanceName($0.name.rawValue) }
            ?? CustomIconStore.currentSystemIsDark()
        if let custom = customIconStore.renderedCGImage(for: app, isDark: isDark, pixelSize: 512) {
            return custom
        }
        return AppIconImageProvider.shared.cgImage(
            for: app,
            appearanceName: appearance?.name.rawValue,
            allowCreate: allowFallback
        )
    }

    func hasCustomIcon(for app: AppInfo) -> Bool {
        CustomIconStore.shared.hasCustomIcon(for: app)
    }

    func iconRevision(for app: AppInfo) -> UInt64 {
        CustomIconStore.shared.iconRevision(for: app)
    }
}
