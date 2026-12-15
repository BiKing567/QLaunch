import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension Notification.Name {
    static let qlaunchpadSelfIconChanged = Notification.Name("com.qzrzz.qlaunchpad.selfIconChanged")
}

enum AppIconPreset: String, CaseIterable, Identifiable {
    case `default` = "default"
    case system = "system"
    case rocket = "rocket"
    case custom = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: L10n.tr("settings.appIcon.default")
        case .system: L10n.tr("settings.appIcon.system")
        case .rocket: L10n.tr("settings.appIcon.rocket")
        case .custom: L10n.tr("settings.appIcon.custom")
        }
    }

    var resourceName: String? {
        switch self {
        case .default: "QLaunchpadAppIcon"
        case .system: "AppIcon-System"
        case .rocket: "AppIcon-Rocket"
        case .custom: nil
        }
    }
}

@MainActor
final class QLaunchpadSelfIconManager: ObservableObject {
    static let shared = QLaunchpadSelfIconManager()

    @Published private(set) var currentPreset: AppIconPreset = .default
    @Published private(set) var hasCustomIcon: Bool = false

    private var customIconCache: NSImage?
    private var adaptiveIconCache: [AppIconPreset: AdaptiveIconSet] = [:]

    private struct AdaptiveIconSet {
        let light: NSImage?
        let dark: NSImage?
        let dynamic: NSImage
    }

    private init() {
        let savedRaw = UserDefaults.standard.string(forKey: QLaunchpadPreferences.selfAppIconPresetKey) ?? AppIconPreset.default.rawValue
        self.currentPreset = AppIconPreset(rawValue: savedRaw) ?? .default
        self.hasCustomIcon = FileManager.default.fileExists(atPath: customIconFileURL.path)
        setupAppearanceObservers()
    }

    private func setupAppearanceObservers() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppearanceChange()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppearanceChange()
            }
        }
    }

    private func handleAppearanceChange() {
        if currentPreset == .system || currentPreset == .rocket {
            applyToSystem(preset: currentPreset)
        }
        objectWillChange.send()
        NotificationCenter.default.post(name: .qlaunchpadSelfIconChanged, object: nil)
    }

    /// Whether macOS is currently operating in Dark Mode
    var isSystemDarkMode: Bool {
        if let app = NSApp {
            return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    var customIconFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = appSupport.appendingPathComponent("com.qzrzz.qlaunchpad", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("self_app_icon.png")
    }

    /// The default application icon
    var defaultAppIcon: NSImage {
        if let bundle = QLaunchpadResources.bundle,
           let url = bundle.url(forResource: "QLaunchpadAppIcon", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return NSApplication.shared.applicationIconImage
    }

    /// Returns the system-style launcher icon, adapting automatically to light/dark appearance
    func systemIcon(isDark: Bool? = nil) -> NSImage {
        adaptiveIcon(for: .system, resourceBase: "AppIcon-System", isDark: isDark)
    }

    /// Returns the classic Launchpad launcher icon, adapting automatically to light/dark appearance
    func rocketIcon(isDark: Bool? = nil) -> NSImage {
        adaptiveIcon(for: .rocket, resourceBase: "AppIcon-Rocket", isDark: isDark)
    }

    private func adaptiveIcon(for preset: AppIconPreset, resourceBase: String, isDark: Bool?) -> NSImage {
        let iconSet: AdaptiveIconSet
        if let cached = adaptiveIconCache[preset] {
            iconSet = cached
        } else {
            guard let bundle = QLaunchpadResources.bundle else { return defaultAppIcon }
            let lightURL = bundle.url(forResource: "\(resourceBase)-Light", withExtension: "png")
                ?? bundle.url(forResource: resourceBase, withExtension: "png")
            let darkURL = bundle.url(forResource: "\(resourceBase)-Dark", withExtension: "png")
                ?? bundle.url(forResource: resourceBase, withExtension: "png")
            let light = lightURL.flatMap { NSImage(contentsOf: $0) }
            let dark = darkURL.flatMap { NSImage(contentsOf: $0) }
            let dynamic = NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { [weak self] rect in
                let appearance = NSAppearance.currentDrawing()
                let resolvedDark: Bool
                if let match = appearance.bestMatch(from: [.darkAqua, .aqua]) {
                    resolvedDark = (match == .darkAqua)
                } else {
                    resolvedDark = self?.isSystemDarkMode ?? false
                }
                let target = resolvedDark ? (dark ?? light) : (light ?? dark)
                target?.draw(in: rect)
                return true
            }
            iconSet = AdaptiveIconSet(light: light, dark: dark, dynamic: dynamic)
            adaptiveIconCache[preset] = iconSet
        }

        let dark = isDark ?? isSystemDarkMode
        if dark, let darkImg = iconSet.dark {
            return darkImg
        }
        if !dark, let lightImg = iconSet.light {
            return lightImg
        }
        return iconSet.dynamic
    }

    /// Retrieves the image for a specific preset, optionally specifying the appearance mode
    func image(for preset: AppIconPreset, isDark: Bool? = nil) -> NSImage? {
        switch preset {
        case .default:
            return defaultAppIcon

        case .custom:
            if let customIconCache {
                return customIconCache
            }
            if let img = NSImage(contentsOf: customIconFileURL) {
                customIconCache = img
                return img
            }
            return defaultAppIcon

        case .system:
            return systemIcon(isDark: isDark)

        case .rocket:
            return rocketIcon(isDark: isDark)
        }
    }

    /// Applies the chosen preset to the running process and persistent preferences
    func applyPreset(_ preset: AppIconPreset) {
        currentPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: QLaunchpadPreferences.selfAppIconPresetKey)
        applyToSystem(preset: preset)
        NotificationCenter.default.post(name: .qlaunchpadSelfIconChanged, object: nil)
    }

    /// Sets a user-provided image as the custom icon and applies it
    func setCustomIcon(from image: NSImage) -> Bool {
        guard let normalizedCG = normalizeToSquareCGImage(image) else {
            return false
        }
        let destURL = customIconFileURL
        let tempURL = destURL.deletingLastPathComponent().appendingPathComponent("temp_\(UUID().uuidString).png")

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(destination, normalizedCG, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        _ = try? FileManager.default.removeItem(at: destURL)
        do {
            try FileManager.default.moveItem(at: tempURL, to: destURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        customIconCache = NSImage(contentsOf: destURL)
        hasCustomIcon = true
        applyPreset(.custom)
        return true
    }

    /// Sets a user-provided image file as the custom icon
    func setCustomIcon(from url: URL) -> Bool {
        guard let img = NSImage(contentsOf: url) else { return false }
        return setCustomIcon(from: img)
    }

    /// Clears the custom icon file and resets to default
    func resetToDefault() {
        try? FileManager.default.removeItem(at: customIconFileURL)
        customIconCache = nil
        hasCustomIcon = false
        applyPreset(.default)
    }

    /// Restores the saved icon on application launch
    func restoreSavedIconOnLaunch() {
        let savedRaw = UserDefaults.standard.string(forKey: QLaunchpadPreferences.selfAppIconPresetKey) ?? AppIconPreset.default.rawValue
        let preset = AppIconPreset(rawValue: savedRaw) ?? .default
        currentPreset = preset
        applyToSystem(preset: preset)
    }

    private func applyToSystem(preset: AppIconPreset) {
        let isPackagedApp = Bundle.main.bundleURL.pathExtension == "app"
        let bundlePath = Bundle.main.bundlePath

        if preset == .default {
            if isPackagedApp {
                // Restore Assets.car CFBundleIconName rendering for Dock
                NSApp.applicationIconImage = nil
                NSWorkspace.shared.setIcon(nil, forFile: bundlePath, options: [])
            } else {
                NSApp.applicationIconImage = defaultAppIcon
            }
        } else if let img = image(for: preset) {
            NSApp.applicationIconImage = img
            if isPackagedApp {
                NSWorkspace.shared.setIcon(img, forFile: bundlePath, options: [])
            }
        }
    }

    private func normalizeToSquareCGImage(_ image: NSImage, targetSize: CGFloat = 1024) -> CGImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let pxW = Int(targetSize)
        let pxH = Int(targetSize)

        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: IconPixelHelpers.displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        ctx.interpolationQuality = .high

        let aspect = size.width / size.height
        let drawWidth: CGFloat
        let drawHeight: CGFloat
        if aspect >= 1.0 {
            drawWidth = targetSize
            drawHeight = targetSize / aspect
        } else {
            drawHeight = targetSize
            drawWidth = targetSize * aspect
        }
        let drawX = (targetSize - drawWidth) * 0.5
        let drawY = (targetSize - drawHeight) * 0.5
        let drawRect = CGRect(x: drawX, y: drawY, width: drawWidth, height: drawHeight)

        var proposedRect = CGRect(origin: .zero, size: size)
        if let cg = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            ctx.draw(cg, in: drawRect)
            return ctx.makeImage()
        }
        return nil
    }
}
