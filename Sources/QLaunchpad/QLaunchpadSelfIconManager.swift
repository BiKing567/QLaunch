import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QLaunchpadCore
import UniformTypeIdentifiers

extension Notification.Name {
    static let qlaunchpadSelfIconChanged = Notification.Name("com.biking567.qlaunch.selfIconChanged")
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

    private var customRawCGImage: CGImage?
    private var customRenderedLight: NSImage?
    private var customRenderedDark: NSImage?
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
        if currentPreset == .system || currentPreset == .rocket || (currentPreset == .custom && hasCustomIcon) {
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
        let dir = appSupport.appendingPathComponent("com.biking567.qlaunch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("self_app_icon.png")
        migrateLegacyCustomIconIfNeeded(to: url, appSupport: appSupport)
        return url
    }

    private func migrateLegacyCustomIconIfNeeded(to url: URL, appSupport: URL) {
        let migrationKey = "didMigrateLegacySelfIcon"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            let legacyURL = appSupport.appendingPathComponent("com.qzrzz.qlaunchpad/self_app_icon.png")
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                try? FileManager.default.copyItem(at: legacyURL, to: url)
            }
        }
        UserDefaults.standard.set(true, forKey: migrationKey)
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
            let dark = isDark ?? isSystemDarkMode
            if dark, let cached = customRenderedDark {
                return cached
            }
            if !dark, let cached = customRenderedLight {
                return cached
            }
            if customRawCGImage == nil,
               let source = CGImageSourceCreateWithURL(customIconFileURL as CFURL, nil),
               let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                customRawCGImage = cg
            }
            if let rawCG = customRawCGImage,
               let renderedCG = CustomAppIconRenderer.render(rawCG, pixelSize: 1024, isDark: dark) {
                let nsImg = NSImage(cgImage: renderedCG, size: NSSize(width: 1024, height: 1024))
                if dark {
                    customRenderedDark = nsImg
                } else {
                    customRenderedLight = nsImg
                }
                return nsImg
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
        guard let normalizedCG = encodeRawDisplayP3CGImage(image) else {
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

        clearCustomIconCaches()
        customRawCGImage = normalizedCG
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
        clearCustomIconCaches()
        hasCustomIcon = false
        applyPreset(.default)
    }

    private func clearCustomIconCaches() {
        customRawCGImage = nil
        customRenderedLight = nil
        customRenderedDark = nil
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

        // Never write a Finder custom icon (`Icon\r` + `com.apple.FinderInfo`)
        // onto a signed `.app` bundle: that immediately invalidates the code
        // signature and causes macOS TCC to forget permissions on every launch.
        if isPackagedApp {
            let legacyFinderIconPath = (bundlePath as NSString).appendingPathComponent("Icon\r")
            if FileManager.default.fileExists(atPath: legacyFinderIconPath) {
                NSWorkspace.shared.setIcon(nil, forFile: bundlePath, options: [])
            }
        }

        if preset == .default {
            if isPackagedApp {
                // Restore Assets.car CFBundleIconName rendering for Dock
                NSApp.applicationIconImage = nil
            } else {
                NSApp.applicationIconImage = defaultAppIcon
            }
        } else if let img = image(for: preset) {
            NSApp.applicationIconImage = img
        }
        // Apply the new image to the Dock tile immediately instead of waiting
        // for the next activation or app relaunch.
        NSApp?.dockTile.display()
    }

    private func encodeRawDisplayP3CGImage(_ image: NSImage, maxDimension: CGFloat = 1024) -> CGImage? {
        var proposedRect = CGRect(origin: .zero, size: image.size)
        let sourceCG: CGImage?
        if let cg = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            sourceCG = cg
        } else if let tiffData = image.tiffRepresentation,
                  let source = CGImageSourceCreateWithData(tiffData as CFData, nil) {
            sourceCG = CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else {
            sourceCG = nil
        }
        guard let cg = sourceCG, cg.width > 0, cg.height > 0 else { return nil }

        let origW = CGFloat(cg.width)
        let origH = CGFloat(cg.height)
        let scale = min(1.0, maxDimension / max(origW, origH))
        let targetW = max(1, Int((origW * scale).rounded()))
        let targetH = max(1, Int((origH * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: IconPixelHelpers.displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }
}
