import AppKit
import Combine
import CoreServices
import Foundation
import os
import QLaunchpadCore

private let layoutLogger = Logger(subsystem: "com.biking567.qlaunch", category: "layout")

enum QLaunchpadPreferences {
    static let showMenuBarIconKey = "showMenuBarIcon"
    static let showDockIconKey = "showDockIcon"
    static let loopPagesKey = "loopPages"
    static let showDockInLaunchpadKey = "showDockInLaunchpad"
    static let selfAppIconPresetKey = "selfAppIconPreset"

    // Default to a Dock-visible app. The menu bar icon is opt-in.
    static let defaultShowMenuBarIcon = false
    static let defaultShowDockIcon = true
    static let defaultLoopPages = true
    static let defaultShowDockInLaunchpad = false
}

extension LaunchpadSafeInsets {
    public static func current(for screen: NSScreen?) -> LaunchpadSafeInsets {
        guard let screen else { return .zero }
        let frame = screen.frame
        let visible = screen.visibleFrame
        return LaunchpadSafeInsets(
            top: max(0, frame.maxY - visible.maxY),
            left: max(0, visible.minX - frame.minX),
            bottom: max(0, visible.minY - frame.minY),
            right: max(0, frame.maxX - visible.maxX)
        )
    }
}

enum LaunchpadHotKeyPreferences {
    static let keyCodeKey = "launchpadHotKeyCode"
    static let modifiersKey = "launchpadHotKeyModifiers"
    static let defaultKeyCode = 49 // Space
    static let defaultModifiers = Int(NSEvent.ModifierFlags.command.rawValue)
    static let shortcutModifierMask: NSEvent.ModifierFlags = [
        .command, .option, .control, .shift
    ]

    static var keyCode: UInt16 {
        UInt16(UserDefaults.standard.object(forKey: keyCodeKey) as? Int ?? defaultKeyCode)
    }

    static var modifiers: NSEvent.ModifierFlags {
        let rawValue = UserDefaults.standard.object(forKey: modifiersKey) as? Int
            ?? defaultModifiers
        return NSEvent.ModifierFlags(rawValue: UInt(rawValue))
            .intersection(shortcutModifierMask)
    }

    static func displayName(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String {
        let modifierName = [
            (NSEvent.ModifierFlags.control, "⌃"),
            (NSEvent.ModifierFlags.option, "⌥"),
            (NSEvent.ModifierFlags.shift, "⇧"),
            (NSEvent.ModifierFlags.command, "⌘")
        ]
        .filter { modifiers.contains($0.0) }
        .map(\.1)
        .joined()

        let keyName: String
        switch keyCode {
        case 49: keyName = "Space"
        case 36: keyName = "Return"
        case 48: keyName = "Tab"
        case 51: keyName = "Delete"
        case 53: keyName = "Esc"
        case 123: keyName = "←"
        case 124: keyName = "→"
        case 125: keyName = "↓"
        case 126: keyName = "↑"
        case 122: keyName = "F1"
        case 120: keyName = "F2"
        case 99: keyName = "F3"
        case 118: keyName = "F4"
        case 96: keyName = "F5"
        case 97: keyName = "F6"
        case 98: keyName = "F7"
        case 100: keyName = "F8"
        case 101: keyName = "F9"
        case 109: keyName = "F10"
        case 103: keyName = "F11"
        case 111: keyName = "F12"
        default:
            keyName = [
                0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
                8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y",
                17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
                24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
                32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K",
                41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 50: "`"
            ][Int(keyCode)] ?? "Key \(keyCode)"
        }
        return modifierName + keyName
    }
}

struct AppInfo: Identifiable, Hashable, Sendable {
    let id: String
    /// Displayed name (`appName.display`), including any custom override.
    let name: String
    let appName: AppName
    let note: String
    let url: URL
    /// Pre-normalized once because icon cache lookups run for every visible item
    /// on every frame.
    let resourceSourcePath: String
    let bundleIdentifier: String
    /// Search metadata generated once while the application catalog is built.
    /// Full pinyin and initials include polyphone variants so 音乐 matches
    /// both `yy` / `yinyue` and the Unihan default `yl` / `yinle`.
    let pinyin: PinyinSearchMetadata
    /// Fixed search fields normalized once for catalog-wide query updates.
    let searchTarget: AppSearchTarget
    let installedAt: Date?
    let lastUsedAt: Date?

    init(
        id: String,
        name: String,
        url: URL,
        bundleIdentifier: String,
        pinyin: PinyinSearchMetadata? = nil,
        customName: String? = nil,
        note: String = "",
        installedAt: Date? = nil,
        lastUsedAt: Date? = nil
    ) {
        let resolvedName = AppName(
            original: name,
            custom: customName,
            originalPinyin: pinyin
        )
        self.id = id
        self.name = resolvedName.display
        self.appName = resolvedName
        self.note = note
        self.url = url
        self.resourceSourcePath = url.standardizedFileURL.path
        self.bundleIdentifier = bundleIdentifier
        self.pinyin = resolvedName.pinyin
        let hasCustomName = resolvedName.custom != nil
        self.searchTarget = AppSearchTarget(
            name: resolvedName.display,
            bundleIdentifier: bundleIdentifier,
            pinyin: resolvedName.pinyin,
            alternateName: hasCustomName ? resolvedName.original : nil,
            alternatePinyin: hasCustomName ? resolvedName.originalPinyin : .empty
        )
        self.installedAt = installedAt
        self.lastUsedAt = lastUsedAt
    }
}

enum QLaunchAppLauncher {
    static func open(_ app: AppInfo) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        // Multiple copies can share a bundle identifier. Always launch the
        // selected bundle instead of substituting another running copy.
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(
            at: app.url,
            configuration: configuration,
            completionHandler: nil
        )
    }
}

typealias AppFolder = QLaunchpadCore.AppFolder

enum LaunchpadItem: Identifiable, Hashable {
    case app(AppInfo)
    case folder(AppFolder)

    var id: String {
        switch self {
        case .app(let app): app.id
        case .folder(let folder): folder.id
        }
    }
}

enum AppScanner {
    static var defaultRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            home.appendingPathComponent("Applications")
        ]
    }

    /// Real bundles for system apps whose `/Applications` entries are only
    /// cryptex symlinks. Kept as a fallback when that front-door link is missing.
    static var implicitRoots: [URL] {
        [
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications"),
            URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications")
        ]
    }

    static func scan(
        additionalRoots: [URL] = [],
        recordPath: ((String) -> Void)? = nil
    ) -> [AppInfo] {
        struct Candidate {
            let url: URL
            let bundleIdentifier: String
            let displayName: String
            let fileName: String
        }

        var recordedPaths = Set<String>()
        func record(_ path: String) {
            guard recordedPaths.insert(path).inserted else { return }
            recordPath?(path)
        }

        let roots = defaultRoots + implicitRoots + additionalRoots
        for root in roots {
            record(root.standardizedFileURL.path)
        }
        let appURLs = collectApplicationURLs(from: roots, recordPath: record)
        for url in appURLs {
            record(
                url.appendingPathComponent("Contents/Info.plist")
                    .standardizedFileURL.path
            )
        }

        var candidates: [Candidate] = []
        var seenPaths = Set<String>()

        for url in appURLs {
            let standardizedPath = url.standardizedFileURL.path
            guard seenPaths.insert(standardizedPath).inserted else { continue }
            guard let identity = bundleIdentity(at: url) else { continue }
            // Skip background-only / agent helpers without a UI when possible.
            if identity.isBackgroundOnly {
                continue
            }
            candidates.append(
                Candidate(
                    url: url,
                    bundleIdentifier: identity.identifier,
                    displayName: identity.displayName,
                    fileName: url.deletingPathExtension().lastPathComponent
                )
            )
        }

        let candidatesByIdentifier = Dictionary(grouping: candidates, by: \.bundleIdentifier)
        let apps = candidates.map { candidate -> AppInfo in
            let siblings = candidatesByIdentifier[candidate.bundleIdentifier] ?? [candidate]
            let sameNameSiblings = siblings.filter { $0.displayName == candidate.displayName }
            let useFileName = sameNameSiblings.count > 1
                && Set(sameNameSiblings.map(\.fileName)).count > 1

            // Keep the old bundle ID for the first path so existing hidden-app
            // and folder preferences continue to resolve after an extra copy
            // of the app is discovered.
            let primaryPath = siblings.min {
                $0.url.standardizedFileURL.path < $1.url.standardizedFileURL.path
            }?.url.standardizedFileURL.path
            let id: String
            if siblings.count == 1 || candidate.url.standardizedFileURL.path == primaryPath {
                id = candidate.bundleIdentifier
            } else {
                id = "\(candidate.bundleIdentifier)#\(candidate.url.standardizedFileURL.path)"
            }

            let dates = AppUsageMetadata.dates(for: candidate.url)
            return AppInfo(
                id: id,
                name: useFileName ? candidate.fileName : candidate.displayName,
                url: candidate.url,
                bundleIdentifier: candidate.bundleIdentifier,
                installedAt: dates.installedAt,
                lastUsedAt: dates.lastUsedAt
            )
        }

        return apps.sorted {
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return $0.url.path < $1.url.path
        }
    }

    /// `FileManager.enumerator` does not yield symbolic-link packages, so
    /// `/Applications/Safari.app` (a cryptex symlink) is invisible to it.
    /// Walk with `contentsOfDirectory` and resolve `.app` links ourselves.
    private static func collectApplicationURLs(
        from roots: [URL],
        recordPath: ((String) -> Void)? = nil
    ) -> [URL] {
        let fileManager = FileManager.default
        var urls: [URL] = []
        var seenDirectories = Set<String>()
        var seenApps = Set<String>()
        var stack: [URL] = []

        for root in roots {
            let resolved = root.resolvingSymlinksInPath().standardizedFileURL
            guard fileManager.fileExists(atPath: resolved.path) else { continue }
            if resolved.pathExtension == "app" {
                if seenApps.insert(resolved.path).inserted {
                    urls.append(resolved)
                }
            } else {
                stack.append(resolved)
            }
        }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey
        ]
        while let directory = stack.popLast() {
            let directoryPath = directory.standardizedFileURL.path
            guard seenDirectories.insert(directoryPath).inserted else { continue }
            recordPath?(directoryPath)
            // Do not pass `.skipsHiddenFiles`: `/Applications/Safari.app` is a
            // cryptex symlink that reports `isHidden == true` and would be dropped.
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: []
            ) else { continue }

            for entry in entries {
                let values = try? entry.resourceValues(forKeys: keys)
                let isSymlink = values?.isSymbolicLink == true
                let resolved = (isSymlink ? entry.resolvingSymlinksInPath() : entry)
                    .standardizedFileURL
                // Preserve the previous hidden-file behavior for ordinary
                // bundles. Hidden symbolic-link apps are inspected because
                // cryptex front doors such as Safari report themselves hidden.
                if values?.isHidden == true, !isSymlink { continue }
                if entry.pathExtension == "app" || resolved.pathExtension == "app" {
                    if seenApps.insert(resolved.path).inserted {
                        urls.append(resolved)
                    }
                    continue
                }
                if values?.isHidden == true { continue }
                if isSymlink { continue }
                if values?.isPackage == true { continue }
                if values?.isDirectory == true {
                    stack.append(resolved)
                }
            }
        }
        return urls
    }

    private static func nonEmptyTrimmed(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func bundleIdentity(at url: URL) -> (
        identifier: String,
        displayName: String,
        isBackgroundOnly: Bool
    )? {
        let fileName = url.deletingPathExtension().lastPathComponent
        if let bundle = Bundle(url: url), let identifier = nonEmptyTrimmed(bundle.bundleIdentifier) {
            let displayName = nonEmptyTrimmed(bundle.object(forInfoDictionaryKey: "CFBundleDisplayName"))
                ?? nonEmptyTrimmed(bundle.object(forInfoDictionaryKey: "CFBundleName"))
                ?? (fileName.isEmpty ? identifier : fileName)
            let backgroundOnly = bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool ?? false
            return (identifier, displayName, backgroundOnly)
        }

        // Cryptex / stub bundles sometimes fail `Bundle(url:)` even though
        // Info.plist is readable after resolving the symlink.
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        guard let identifier = nonEmptyTrimmed(info?["CFBundleIdentifier"]) else { return nil }
        let displayName = nonEmptyTrimmed(info?["CFBundleDisplayName"])
            ?? nonEmptyTrimmed(info?["CFBundleName"])
            ?? (fileName.isEmpty ? identifier : fileName)
        let backgroundOnly: Bool
        if let flag = info?["LSBackgroundOnly"] as? Bool {
            backgroundOnly = flag
        } else if let flag = info?["LSBackgroundOnly"] as? NSNumber {
            backgroundOnly = flag.boolValue
        } else {
            backgroundOnly = false
        }
        return (identifier, displayName, backgroundOnly)
    }
}

enum AppUsageMetadata {
    static func dates(for url: URL) -> (installedAt: Date?, lastUsedAt: Date?) {
        let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        let installedAt = values?.addedToDirectoryDate ?? values?.creationDate
        return (installedAt, spotlightLastUsed(url: url))
    }

    private static func spotlightLastUsed(url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}

// MARK: - Presentation state (fade / scale window)

enum LaunchpadPresentation: Equatable {
    case hidden
    case presenting
    case visible
    case dismissing
}

/// Icon raster + Metal filter + residency profile for Launchpad sprites.
enum IconRenderQuality: String, CaseIterable, Identifiable {
    /// 4× float16 + binomial; full catalog resident for max smoothness.
    case quality
    /// 2× 8-bit sRGB; full catalog resident for smooth paging.
    case performance
    /// Same bake as performance, but page-window lazy load / prune for low RAM.
    case lowMemory

    static let defaultsKey = "iconRenderQuality"
    static let defaultQuality: Self = .performance

    var id: Self { self }

    var title: String {
        L10n.tr("renderQuality.\(rawValue).title")
    }

    var detail: String {
        L10n.tr("renderQuality.\(rawValue).detail")
    }

    /// Source pixels per layout point when baking icon textures.
    var rasterScale: CGFloat {
        switch self {
        case .quality: 4
        case .performance, .lowMemory: 2
        }
    }

    /// `true` = page-window cache + async miss; `false` = full-catalog resident.
    var usesLazyTextureLoading: Bool {
        switch self {
        case .quality, .performance: false
        case .lowMemory: true
        }
    }

    /// Fragment path: 1 = binomial (quality), 0 = bilinear (performance / low memory).
    var shaderQualityMode: Float {
        switch self {
        case .quality: 1
        case .performance, .lowMemory: 0
        }
    }

    /// Quality keeps a float16 drawable. Performance and low memory present 8-bit Display P3.
    var usesUnorm8Drawable: Bool {
        switch self {
        case .quality: false
        case .performance, .lowMemory: true
        }
    }

    /// Triple buffer for fluent animation; double buffer to drop one 4K surface.
    var maximumDrawableCount: Int { self == .lowMemory ? 2 : 3 }

    static var current: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let quality = Self(rawValue: rawValue) else {
            return defaultQuality
        }
        return quality
    }
}

enum LaunchpadAnimationStyle: String, CaseIterable, Identifiable {
    case fly
    case classic
    case zoom
    case fade
    case none

    static let defaultsKey = "presentationAnimationStyle"

    var id: Self { self }

    var title: String {
        L10n.tr("animation.\(rawValue)")
    }

    var duration: CFTimeInterval {
        switch self {
        case .fly: 1.2
        case .classic: 0.33
        case .zoom: 0.57
        case .fade: 0.24
        case .none: 0
        }
    }

    var dismissalDuration: CFTimeInterval {
        switch self {
        case .fly: 0.48
        case .classic: 0.26
        case .zoom: 0.22
        case .fade: 0.25
        case .none: 0
        }
    }

    static var current: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let style = Self(rawValue: rawValue) else {
            return .fly
        }
        return style
    }
}

enum GridNavigationDirection {
    case left
    case right
    case up
    case down
}

// MARK: - App store + paging

@MainActor
final class AppStore: ObservableObject {
    @Published var halfScreenLightGlass = false
    var usesBlackText: Bool { isHalfScreenMode && halfScreenLightGlass }
    @Published private(set) var apps: [AppInfo] = []
    /// Stable-ID lookup used heavily by folder previews and texture planning.
    /// `apps` is only replaced by catalog scans; reordering does not invalidate
    /// the values stored here.
    private var appsByID: [String: AppInfo] = [:] {
        didSet { openFolderItems = nil }
    }
    private var openFolderItems: [LaunchpadItem]?
    @Published private(set) var filteredApps: [AppInfo] = []
    @Published private(set) var launchpadItems: [LaunchpadItem] = []
    @Published private(set) var folders: [AppFolder] = [] {
        didSet {
            openFolderItems = nil
            (foldersByID, folderIDByAppID) = Self.buildFolderIndexes(for: folders)
        }
    }
    /// O(1) lookup tables kept in sync with `folders`.
    private var foldersByID: [String: AppFolder] = [:]
    private var folderIDByAppID: [String: String] = [:]
    @Published private(set) var openedFolderID: String? {
        didSet { openFolderItems = nil }
    }
    private(set) var lastClosedFolderPageOffset: Double?
    @Published private(set) var isDraggingFolderApp = false
    @Published private(set) var isFolderRemovalTargeted = false
    @Published private(set) var isFolderTransitionActive = false
    @Published private(set) var searchText = ""
    @Published private(set) var isLoading = true
    @Published private(set) var isApplyingRenderQuality = false
    @Published private(set) var keyboardFocusID: String?
    @Published private(set) var isKeyboardNavigationActive = false
    @Published private(set) var hiddenAppIDs: Set<String>
    @Published private(set) var customApplicationSourcePaths: [String]
    @Published private(set) var layoutProfiles: [LaunchpadLayoutProfile]
    @Published private(set) var activeLayoutProfileID: String
    @Published private(set) var paginationType: LaunchpadLayoutPaginationType = .continuous
    @Published private(set) var customPages: [LaunchpadCustomPage] = []
    @Published private(set) var panelMode: LaunchpadPanelMode
    @Published private(set) var halfScreenPages: [LaunchpadCustomPage] = []
    @Published private(set) var halfScreenWidthFraction: CGFloat
    @Published private(set) var halfScreenHeightFraction: CGFloat
    @Published private(set) var halfScreenGridConfiguration: HalfScreenGridConfiguration
    @Published private(set) var layoutMode: LaunchpadLayoutMode
    @Published var showHiddenAppsInSearch: Bool {
        didSet {
            UserDefaults.standard.set(showHiddenAppsInSearch, forKey: LaunchpadPersistence.showHiddenAppsKey)
            refreshFilteredApps(resetPage: true)
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }
    @Published var showSystemDock: Bool {
        didSet {
            UserDefaults.standard.set(showSystemDock, forKey: QLaunchpadPreferences.showDockInLaunchpadKey)
            NotificationCenter.default.post(name: .qlaunchpadShowSystemDockChanged, object: nil)
        }
    }
    @Published var safeInsets: LaunchpadSafeInsets = .zero

    /// Continuous page position (0 = first page). Driven by scroll + spring settle.
    ///
    /// Not `@Published`: Metal reads this every frame during a drag, and
    /// publishing would rebuild the SwiftUI overlay on every pointer sample.
    /// Integer page chrome observes `targetPage` / explicit `objectWillChange`.
    var pageOffset: Double = 0

    /// Half-screen scrolling updates the viewport without invalidating every
    /// observer of the app catalog, search field and folder controls.
    final class PageTarget: ObservableObject {
        @Published fileprivate(set) var value: Double = 0
    }
    let pageTarget = PageTarget()

    /// Ordinary page changes also update page indicators and hit regions.
    private(set) var targetPage: Double {
        get { pageTarget.value }
        set {
            objectWillChange.send()
            pageTarget.value = newValue
        }
    }

    /// 0…1 presentation progress for window fade / content scale-in.
    ///
    /// Metal updates this once per display-link tick. SwiftUI does not render
    /// from it, so publishing every change only invalidates all AppStore views
    /// (and used to make PageIndicator rebuild the automatic layout each frame).
    var presentationProgress: CGFloat = 0

    @Published private(set) var presentation: LaunchpadPresentation = .hidden

    /// Horizontal page velocity in pages/second (trackpad momentum).
    private(set) var pageVelocity: Double = 0

    /// `true` while the user is actively scrolling (finger / wheel phase).
    @Published private(set) var isPageGestureActive = false

    var pageCapacity: Int {
        let preset = GridLayoutPreset.current
        if openedFolderID != nil {
            let cols = min(preset.columns, 7)
            let maxRows = min(preset.rows, 4)
            return max(1, cols * maxRows)
        }
        return preset.columns * preset.exportedRows(itemCount: activeDisplayItems.count)
    }

    var rootPageCapacity: Int {
        rootPageCapacity(itemCount: launchpadItems.count)
    }

    private func rootPageCapacity(itemCount: Int) -> Int {
        let preset = GridLayoutPreset.current
        return preset.columns * preset.exportedRows(itemCount: itemCount)
    }

    func setApplyingRenderQuality(_ applying: Bool) {
        if isApplyingRenderQuality != applying {
            isApplyingRenderQuality = applying
        }
    }
    private var scrollAccumulated: Double = 0
    private var lastScrollTime: CFTimeInterval = 0
    /// Locked for the whole trackpad gesture so noisy Y samples cannot reverse X.
    private var scrollAxis: LaunchpadPageSnap.PageScrollAxis = .undecided
    private var scrollAxisAccumX: Double = 0
    private var scrollAxisAccumY: Double = 0
    private var lastDiscreteWheelAcceptedAt: CFTimeInterval = -.infinity
    private let discreteWheelCooldown: CFTimeInterval = 0.8
    /// Un-rubber-banded page at mouse-down. Pointer X maps 1:1 onto this origin.
    private var pagePanOrigin: Double = 0
    /// Initial page when trackpad gesture began.
    private var pageScrollOrigin: Double = 0
    /// The renderer owns adaptive infinite-canvas geometry because it depends
    /// on the live viewport. Keyboard navigation reads the same column count.
    private var infiniteCanvasNavigationColumns = InfiniteCanvasMetrics.columns
    /// Root-grid page captured when a folder opens, restored when it closes.
    private var pageBeforeFolder: Double?
    /// Root-grid page captured when search starts, restored when search clears.
    private var pageBeforeSearch: Double?
    private var scanTask: Task<Void, Never>?
    private var lastCatalogSnapshot: ApplicationCatalogSnapshot?
    private var lastCatalogRoots: [String] = []
    private var lastCatalogLayoutGeneration: UInt64 = 0
    private var customAppNames: [String: String] = [:]
    private var appNotes: [String: String] = [:]
    private var layoutGeneration: UInt64 = 0
    /// Bumped by import / external reload so Metal can drop an in-flight drag.
    private(set) var dragGeneration: UInt64 = 0
    /// Blocked icon-drags while an automatic layout is active. The hint is
    /// shown on the second attempt so a single accidental drag stays quiet.
    private var autoLayoutReorderHintAttempts = 0

    /// Points of scroll delta that equal one full page turn.
    private let pageScrollUnit: Double = 320
    private let scrollAxisLockPoints: Double = 8

    private var itemOrderIDs: [String]
    private var recentLaunchDates: [String: Date]
    private var iconColorByAppID: [String: LaunchpadIconColor] = [:]
    private var iconColorTask: Task<Void, Never>?
    /// Fully materialized automatic layouts. Getters and render paths only read
    /// this dictionary; filtering and sorting are performed by detached tasks.
    private var autoLayoutItemsByKind: [LaunchpadAutoLayoutKind: [LaunchpadItem]] = [:]
    private var autoLayoutFallbackItems: [LaunchpadItem] = []
    private var autoLayoutGeneration: [LaunchpadAutoLayoutKind: UInt64] = [:]
    private var autoLayoutTasks: [LaunchpadAutoLayoutKind: Task<Void, Never>] = [:]
    /// Layouts whose last complete value remains readable until it can be
    /// refreshed outside a presentation animation (currently recent launches).
    private var deferredAutoLayoutKinds = Set<LaunchpadAutoLayoutKind>()

    private struct DragLayoutSnapshot {
        let itemOrderIDs: [String]
        let activePages: [LaunchpadCustomPage]
        let folders: [AppFolder]
    }

    struct DragSessionCommitResult {
        let pagesPruned: Bool
        let oldPageCount: Int
        let newPageCount: Int
        let activePageIndexDelta: Int
        let pageShiftByPageID: [String: Int]
    }
    private var dragLayoutSnapshot: DragLayoutSnapshot?
    private(set) var isDragSessionActive = false
    private(set) var tentativePageID: String?

    private static var preferenceDomain: String {
        let domain = Bundle.main.bundleIdentifier ?? (kCFPreferencesCurrentApplication as String)
        if domain == LaunchpadPreferenceStore.releaseDomain || domain == LaunchpadPreferenceStore.developmentDomain {
            return domain
        }
        return LaunchpadPreferenceStore.releaseDomain
    }

    init(cachedEntries: [CachedAppEntry]? = nil) {
        let layout = LaunchpadPreferenceStore.readLayout(domain: Self.preferenceDomain)
        LaunchpadPreferenceStore.writeThroughToStandardDefaults(layout)
        hiddenAppIDs = Set(layout.hiddenIDs)
        itemOrderIDs = layout.itemOrder
        let initialFolders = (try? LaunchpadPreferenceStore.decodeFolders(layout.foldersData)) ?? []
        folders = initialFolders
        (foldersByID, folderIDByAppID) = Self.buildFolderIndexes(for: initialFolders)
        paginationType = layout.paginationType
        let profileIndex = LaunchpadLayoutProfileStore.loadIndex(domain: Self.preferenceDomain)
        layoutProfiles = profileIndex.profiles
        activeLayoutProfileID = profileIndex.activeID

        let defaults = UserDefaults.standard
        customAppNames = (defaults.dictionary(forKey: LaunchpadPersistence.customAppNamesKey) as? [String: String]) ?? [:]
        appNotes = (defaults.dictionary(forKey: LaunchpadPersistence.appNotesKey) as? [String: String]) ?? [:]
        customApplicationSourcePaths = defaults.stringArray(forKey: LaunchpadPersistence.customSourcesKey) ?? []
        showHiddenAppsInSearch = defaults.bool(forKey: LaunchpadPersistence.showHiddenAppsKey)
        showSystemDock = defaults.bool(forKey: QLaunchpadPreferences.showDockInLaunchpadKey)
        layoutMode = LaunchpadLayoutMode(
            storageValue: defaults.string(forKey: LaunchpadPersistence.layoutModeKey)
        )
        if let rawDates = defaults.dictionary(forKey: LaunchpadPersistence.recentLaunchDatesKey) as? [String: Double] {
            recentLaunchDates = rawDates.mapValues { Date(timeIntervalSince1970: $0) }
        } else {
            recentLaunchDates = [:]
        }

        panelMode = LaunchpadPanelMode.current
        halfScreenWidthFraction = HalfScreenPreferences.widthFraction()
        halfScreenHeightFraction = HalfScreenPreferences.heightFraction()
        halfScreenGridConfiguration = HalfScreenPreferences.gridConfiguration()
        customPages = decodeCustomPages(
            from: layout.pagesData,
            paginationType: paginationType,
            order: itemOrderIDs
        )
        if let halfScreenData = defaults.data(forKey: HalfScreenPagination.pagesKey),
           let savedHalfScreenPages = try? HalfScreenPagination.decode(halfScreenData) {
            halfScreenPages = savedHalfScreenPages
        }

        // Restore cached catalog snapshot before building items so initial
        // presentation does not see an empty catalog with only folders.
        let cachedEntries = cachedEntries ?? AppCatalogCacheStore.loadEntries(domain: Self.preferenceDomain)
        if !cachedEntries.isEmpty {
            let validApps: [AppInfo] = cachedEntries.compactMap { entry in
                guard FileManager.default.fileExists(atPath: entry.path) else { return nil }
                return AppInfo(
                    id: entry.id,
                    name: entry.name,
                    url: URL(fileURLWithPath: entry.path),
                    bundleIdentifier: entry.bundleIdentifier,
                    customName: customAppNames[entry.id],
                    note: appNotes[entry.id] ?? "",
                    installedAt: entry.installedAt,
                    lastUsedAt: entry.lastUsedAt
                )
            }
            if !validApps.isEmpty {
                self.apps = validApps
                self.appsByID = validApps.reduce(into: [:]) { index, app in
                    index[app.id] = app
                }
            }
        }

        rebuildLaunchpadItems()
        if panelMode.isHalfScreen {
            ensureHalfScreenPages()
        }
    }

    deinit {
        scanTask?.cancel()
        iconColorTask?.cancel()
        autoLayoutTasks.values.forEach { $0.cancel() }
    }

    var isHalfScreenMode: Bool { panelMode.isHalfScreen }

    /// Root pages for the active panel mode. Fullscreen keeps its own custom
    /// pages; half-screen keeps a separately persisted page list.
    var activeRootPages: [LaunchpadCustomPage] {
        get { isHalfScreenMode ? halfScreenPages : customPages }
        set {
            if isHalfScreenMode {
                halfScreenPages = newValue
            } else {
                customPages = newValue
            }
        }
    }

    var halfScreenPageCapacity: Int { halfScreenGridConfiguration.pageCapacity }

    var isRootCustomPaging: Bool {
        !GridLayoutPreset.current.isInfiniteCanvas
            && layoutMode.isUser
            && (isHalfScreenMode || paginationType == .customPages)
    }

    var isCustomPagingActive: Bool {
        openedFolderID == nil && !isSearching && isRootCustomPaging
    }

    var usesVerticalGrid: Bool {
        isHalfScreenMode && openedFolderID == nil && !GridLayoutPreset.current.isInfiniteCanvas
    }

    var verticalLimit: Double {
        let count = isSearching ? filteredApps.count : displayItems.count
        return HalfScreenGridMetrics.limit(count: count, columns: halfScreenGridConfiguration.columns,
                                           rows: halfScreenGridConfiguration.rows)
    }

    func scrollVertically(by distance: Double) {
        guard usesVerticalGrid, distance.isFinite else { return }
        if isKeyboardNavigationActive { isKeyboardNavigationActive = false }
        setVerticalOffset(pageOffset + distance)
    }

    private func setVerticalOffset(_ value: Double) {
        let offset = min(verticalLimit, max(0, value))
        pageOffset = offset
        if targetPage != offset { pageTarget.value = offset }
    }

    var rootPageCount: Int {
        if usesVerticalGrid && !isCustomPagingActive {
            return max(1, Int(ceil(verticalLimit)) + 1)
        }
        if GridLayoutPreset.current.isInfiniteCanvas {
            return 1
        }
        if isRootCustomPaging {
            return max(1, activeRootPages.count)
        }
        return max(1, Int(ceil(Double(max(launchpadItems.count, 1)) / Double(rootPageCapacity))))
    }

    var pageCount: Int {
        if openedFolderID != nil {
            return max(1, Int(ceil(Double(max(activeDisplayItems.count, 1)) / Double(pageCapacity))))
        }
        return rootPageCount
    }

    var currentPage: Int {
        min(max(Int(pageOffset.rounded()), 0), max(pageCount - 1, 0))
    }

    var loopPages: Bool {
        UserDefaults.standard.object(forKey: QLaunchpadPreferences.loopPagesKey) as? Bool
            ?? QLaunchpadPreferences.defaultLoopPages
    }

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isPresented: Bool {
        presentation == .visible || presentation == .presenting
    }

    var focusedItem: LaunchpadItem? {
        guard let keyboardFocusID else { return nil }
        return activeDisplayItems.first { $0.id == keyboardFocusID }
    }

    var hiddenApps: [AppInfo] {
        apps.filter { hiddenAppIDs.contains($0.id) }
    }

    var canDeleteActiveLayoutProfile: Bool {
        layoutMode.isUser && LaunchpadLayoutProfileStore.canDelete(activeLayoutProfileID)
    }

    var activeLayoutProfileName: String {
        layoutProfiles.first { $0.id == activeLayoutProfileID }?.name
            ?? LaunchpadLayoutProfileStore.defaultProfileName
    }

    var allowsUserLayoutEditing: Bool {
        layoutMode.isUser && !isSearching
    }

    var layoutSelectorID: String {
        switch layoutMode {
        case .user:
            return LaunchpadLayoutSelectorID.user(activeLayoutProfileID)
        case .auto(let kind):
            return LaunchpadLayoutSelectorID.auto(kind)
        }
    }

    /// Top-level items shown by Launchpad. Search intentionally remains a flat
    /// app list so a result can always be launched without opening a folder.
    var displayItems: [LaunchpadItem] {
        if isSearching {
            return filteredApps.map(LaunchpadItem.app)
        }
        switch layoutMode {
        case .user:
            return launchpadItems
        case .auto(let kind):
            // Never sort from a getter. While a new materialization is pending,
            // preserve a complete deterministic list using scanner order.
            return autoLayoutItemsByKind[kind] ?? autoLayoutFallbackItems
        }
    }

    /// Items shown by the current Launchpad view. A folder is a page whose
    /// contents use the same grid as the root view; it is not a separate panel.
    var activeDisplayItems: [LaunchpadItem] {
        guard let openedFolderID,
              let folder = folder(withID: openedFolderID) else {
            return displayItems
        }
        if let openFolderItems { return openFolderItems }
        let items = folder.appIDs.compactMap { app(withID: $0).map(LaunchpadItem.app) }
        openFolderItems = items
        return items
    }

    /// Folder order as it appears in the root grid, used by context-menu
    /// submenus so their order always matches the visible pages.
    var orderedFolders: [AppFolder] {
        launchpadItems.compactMap { item in
            if case .folder(let folder) = item { return folder }
            return nil
        }
    }

    func app(withID id: String) -> AppInfo? {
        appsByID[id]
    }

    func note(for appID: String) -> String {
        appNotes[appID] ?? ""
    }

    func setCustomName(_ rawName: String, for appID: String) {
        guard let current = appsByID[appID] ?? apps.first(where: { $0.id == appID }) else { return }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == current.appName.original {
            customAppNames.removeValue(forKey: appID)
        } else {
            customAppNames[appID] = trimmed
        }
        UserDefaults.standard.set(customAppNames, forKey: LaunchpadPersistence.customAppNamesKey)
        replaceAppInfo(for: appID)
    }

    func setNote(_ rawNote: String, for appID: String) {
        guard appsByID[appID] != nil || apps.contains(where: { $0.id == appID }) else { return }
        let trimmed = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            appNotes.removeValue(forKey: appID)
        } else {
            appNotes[appID] = trimmed
        }
        UserDefaults.standard.set(appNotes, forKey: LaunchpadPersistence.appNotesKey)
        replaceAppInfo(for: appID)
    }

    private func replaceAppInfo(for appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        let current = apps[index]
        let updated = AppInfo(
            id: current.id,
            name: current.appName.original,
            url: current.url,
            bundleIdentifier: current.bundleIdentifier,
            pinyin: current.appName.originalPinyin,
            customName: customAppNames[appID],
            note: appNotes[appID] ?? "",
            installedAt: current.installedAt,
            lastUsedAt: current.lastUsedAt
        )
        apps[index] = updated
        appsByID[appID] = updated
        if current.name != updated.name || current.url.path != updated.url.path {
            invalidateAllAutoLayouts()
        } else {
            rebindAutoLayoutItemsToCurrentCatalog()
            rebuildAutoLayoutFallbackItems()
        }
        reconcileLaunchpadItems()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    private static func buildFolderIndexes(
        for folders: [AppFolder]
    ) -> (byID: [String: AppFolder], folderIDByAppID: [String: String]) {
        var byID: [String: AppFolder] = [:]
        byID.reserveCapacity(folders.count)
        var byAppID: [String: String] = [:]
        for folder in folders {
            byID[folder.id] = folder
            for appID in folder.appIDs where byAppID[appID] == nil {
                byAppID[appID] = folder.id
            }
        }
        return (byID, byAppID)
    }

    func folder(withID id: String) -> AppFolder? {
        foldersByID[id]
    }

    func folderContaining(appID: String) -> AppFolder? {
        folderIDByAppID[appID].flatMap { foldersByID[$0] }
    }

    func setFolderDragState(isDragging: Bool, removalTargeted: Bool = false) {
        let targeted = isDragging && removalTargeted
        guard isDraggingFolderApp != isDragging
                || isFolderRemovalTargeted != targeted else { return }
        isDraggingFolderApp = isDragging
        isFolderRemovalTargeted = targeted
    }

    func setFolderTransitionActive(_ active: Bool) {
        guard isFolderTransitionActive != active else { return }
        isFolderTransitionActive = active
    }

    private var lastScanTime: Date?

    func loadIfNeeded(minimumInterval: TimeInterval = 60) {
        if let lastScanTime, Date().timeIntervalSince(lastScanTime) < minimumInterval {
            return
        }
        load()
    }

    func load(force: Bool = false) {
        // A detached scan cannot be stopped reliably once it has started.
        // Ignore duplicate requests instead of allowing two filesystem scans
        // to run at the same time. Import / external reload must not cancel
        // or nil this task — they only bump `layoutGeneration`.
        guard scanTask == nil else { return }

        lastScanTime = Date()
        let additionalRoots = customApplicationSourcePaths.map { URL(fileURLWithPath: $0) }
        let currentRoots = (AppScanner.defaultRoots + AppScanner.implicitRoots + additionalRoots)
            .map { $0.standardizedFileURL.path }

        if !force,
           !apps.isEmpty,
           lastCatalogRoots == currentRoots,
           let snapshot = lastCatalogSnapshot,
           snapshot.matchesDisk() {
            let persistedLayoutChanged = layoutGeneration != lastCatalogLayoutGeneration
            if persistedLayoutChanged {
                let hiddenBeforeReload = hiddenAppIDs
                adoptPersistedLayout()
                reconcileLaunchpadItems()
                if hiddenAppIDs != hiddenBeforeReload {
                    invalidateAllAutoLayouts()
                }
                refreshFilteredApps(resetPage: false)
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            }
            lastCatalogLayoutGeneration = layoutGeneration
            isLoading = false
            return
        }

        isLoading = true
        let generationAtStart = layoutGeneration
        scanTask = Task { @MainActor [weak self] in
            let scanResult = await Task.detached(priority: .utility) {
                () -> (apps: [AppInfo], snapshot: ApplicationCatalogSnapshot) in
                var snapshot = ApplicationCatalogSnapshot()
                let apps = AppScanner.scan(additionalRoots: additionalRoots) { path in
                    snapshot.record(path)
                }
                return (apps, snapshot)
            }.value
            guard let self else { return }
            let result = scanResult.apps.map { scanned -> AppInfo in
                AppInfo(
                    id: scanned.id,
                    name: scanned.appName.original,
                    url: scanned.url,
                    bundleIdentifier: scanned.bundleIdentifier,
                    pinyin: scanned.appName.originalPinyin,
                    customName: self.customAppNames[scanned.id],
                    note: self.appNotes[scanned.id] ?? "",
                    installedAt: scanned.installedAt,
                    lastUsedAt: scanned.lastUsedAt
                )
            }
            let catalogChanged = apps != result
            let shouldSaveCache = catalogChanged || !FileManager.default.fileExists(atPath: AppCatalogCacheStore.cacheFileURL(domain: Self.preferenceDomain).path)
            if shouldSaveCache {
                let entries = result.map { app in
                    CachedAppEntry(
                        id: app.id,
                        name: app.appName.original,
                        path: app.url.standardizedFileURL.path,
                        bundleIdentifier: app.bundleIdentifier,
                        installedAt: app.installedAt,
                        lastUsedAt: app.lastUsedAt
                    )
                }
                let domain = Self.preferenceDomain
                Task.detached(priority: .utility) {
                    AppCatalogCacheStore.saveEntries(entries, domain: domain)
                }
            }
            let affectedAutoLayouts: Set<LaunchpadAutoLayoutKind> = catalogChanged
                ? autoLayoutsAffectedByCatalogChange(from: apps, to: result)
                : []
            let persistedLayoutChanged = layoutGeneration != generationAtStart
            let hiddenBeforeReload = hiddenAppIDs
            if catalogChanged {
                apps = result
                appsByID = result.reduce(into: [:]) { index, app in
                    index[app.id] = app
                }
                rebindAutoLayoutItemsToCurrentCatalog()
                rebuildAutoLayoutFallbackItems()
            }
            if persistedLayoutChanged {
                layoutLogger.debug("layout.scan.generationAdvanced readLayout=true")
                adoptPersistedLayout()
            }
            if case .auto(.iconColor) = layoutMode {
                ensureIconColors()
            }
            if catalogChanged || persistedLayoutChanged {
                reconcileLaunchpadItems()
                if hiddenAppIDs != hiddenBeforeReload {
                    invalidateAllAutoLayouts()
                } else if !affectedAutoLayouts.isEmpty {
                    invalidateAutoLayouts(affectedAutoLayouts)
                }
                // A scan also runs when the Launchpad is shown again. Keep the
                // current page while refreshing the catalog; the non-reset path
                // still clamps it if the refreshed catalog has fewer pages.
                refreshFilteredApps(resetPage: false)
            }
            lastCatalogSnapshot = scanResult.snapshot
            lastCatalogRoots = currentRoots
            lastCatalogLayoutGeneration = layoutGeneration
            isLoading = false
            scanTask = nil
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }

    /// Wait for the first catalog. A later rescan does not block presentation.
    func waitUntilLoaded() async {
        if !apps.isEmpty { return }
        if let scanTask {
            await scanTask.value
            return
        }
        if !isLoading { return }
        load()
        await scanTask?.value
    }

    func exportLayout(includeCatalog: Bool = true, includePaths: Bool = true) -> LaunchpadLayoutDocument {
        let preset = GridLayoutPreset.fullscreenCurrent
        let known = knownApps()
        let knownIDs = Set(known.map(\.id))
        let reconciled = LaunchpadLayoutReconciler.reconcile(
            apps: known,
            folders: folders,
            order: itemOrderIDs,
            hidden: hiddenAppIDs
        )
        let cleanHidden = hiddenAppIDs.filter { knownIDs.contains($0) }
        let exportPages: [LaunchpadCustomPage]
        if paginationType == .customPages {
            let capacity = fullscreenRootPageCapacity(itemCount: reconciled.order.count)
            exportPages = customPages.isEmpty
                ? LaunchpadCustomPageReconciler.chunkItems(reconciled.order, capacity: capacity)
                : LaunchpadCustomPageReconciler.reconcile(
                    pages: customPages,
                    rootItemIDs: reconciled.order,
                    capacity: capacity
                )
        } else {
            exportPages = []
        }
        return LaunchpadLayoutExporter.makeDocument(
            apps: known,
            folders: reconciled.folders,
            order: reconciled.order,
            hidden: Array(cleanHidden),
            paginationType: paginationType,
            pages: exportPages,
            grid: { itemCount in
                let exportedRows = preset.exportedRows(itemCount: itemCount)
                return LaunchpadLayoutGrid(
                    preset: preset.rawValue,
                    columns: preset.columns,
                    rows: exportedRows,
                    pageCapacity: preset.columns * exportedRows
                )
            },
            includeCatalog: includeCatalog,
            includePaths: includePaths,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            filterUnknownOrderApps: true
        )
    }

    func applyLayout(
        _ document: LaunchpadLayoutDocument,
        mode: LaunchpadLayoutImportMode,
        writeBackup: Bool = true
    ) throws -> LaunchpadLayoutReport {
        cancelActiveDrag()
        guard !isLoading, !apps.isEmpty else {
            throw LaunchpadLayoutError.malformed("application catalog is empty")
        }
        let (applied, report) = try LaunchpadLayoutImporter.apply(
            document: document,
            mode: mode,
            strict: false,
            scanned: knownApps(),
            currentHidden: hiddenAppIDs
        )
        if writeBackup {
            writeLayoutBackupFailOpen()
        }
        let hiddenBeforeImport = hiddenAppIDs
        paginationType = applied.paginationType
        if let importedPages = applied.pages, paginationType == .customPages {
            customPages = LaunchpadCustomPageReconciler.reconcileGUIImport(
                pages: importedPages,
                rootItemIDs: applied.order,
                appendedLeftover: report.appendedLeftover,
                capacity: fullscreenRootPageCapacity(itemCount: applied.order.count)
            )
            itemOrderIDs = customPages.flatMap(\.itemIDs)
        } else if paginationType == .customPages {
            customPages = LaunchpadCustomPageReconciler.chunkItems(
                applied.order,
                capacity: fullscreenRootPageCapacity(itemCount: applied.order.count)
            )
            itemOrderIDs = customPages.flatMap(\.itemIDs)
        } else {
            customPages = []
            itemOrderIDs = applied.order
        }
        let pagesData = paginationType == .customPages
            ? try? LaunchpadPreferenceStore.encodePages(customPages)
            : nil
        let foldersData = try LaunchpadPreferenceStore.encodeFolders(applied.folders)
        LaunchpadPreferenceStore.writeLayout(
            domain: Self.preferenceDomain,
            LaunchpadPersistedLayout(
                itemOrder: itemOrderIDs,
                foldersData: foldersData,
                hiddenIDs: Array(applied.hidden),
                paginationType: paginationType,
                pagesData: pagesData
            )
        )
        folders = applied.folders
        hiddenAppIDs = applied.hidden
        layoutMode = .user
        if hiddenAppIDs != hiddenBeforeImport {
            invalidateAllAutoLayouts()
        }
        persistLayoutMode()
        rebuildLaunchpadItems()
        if isHalfScreenMode || !halfScreenPages.isEmpty {
            reconcileHalfScreenPages(with: itemOrderIDs)
            persistHalfScreenPages()
        }
        layoutGeneration += 1
        if let openedFolderID, folder(withID: openedFolderID) == nil {
            exitFolder()
        }
        refreshFilteredApps(resetPage: false)
        layoutLogger.info(
            "layout.import imported=\(report.importedRootItems) folders=\(report.importedFolders) skipped=\(report.skippedUnknown.count)"
        )
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return report
    }

    func selectLayoutProfile(_ id: String) throws {
        cancelActiveDrag()
        guard layoutProfiles.contains(where: { $0.id == id }) else {
            throw LaunchpadLayoutProfileError.profileNotFound(id)
        }
        if id == activeLayoutProfileID {
            if !layoutMode.isUser {
                setLayoutMode(.user)
            }
            return
        }
        try snapshotActiveLayoutProfile()
        let document = try LaunchpadLayoutProfileStore.readDocument(
            in: layoutProfilesDirectory,
            profileID: id
        )
        _ = try applyLayout(document, mode: .merge, writeBackup: false)
        activeLayoutProfileID = id
        try persistLayoutProfileIndex()
    }

    func selectLayoutSelector(_ id: String) throws {
        let parsed = LaunchpadLayoutSelectorID.parse(id)
        if let profileID = parsed.profileID {
            try selectLayoutProfile(profileID)
            return
        }
        if let kind = parsed.autoKind {
            setLayoutMode(.auto(kind))
            return
        }
        throw LaunchpadLayoutProfileError.invalidProfileID(id)
    }

    func setLayoutMode(_ mode: LaunchpadLayoutMode) {
        guard mode != layoutMode else { return }
        if case .auto(let kind) = mode,
           autoLayoutItemsByKind[kind] == nil {
            // Switching between automatic orders must keep the last complete
            // flat list on screen until the detached sort publishes its result.
            // Falling back to scanner order here caused a visible intermediate
            // reorder (and could expose icons whose lazy textures were not ready).
            let currentItems = displayItems
            let currentAppIDs = currentItems.compactMap { item -> String? in
                guard case .app(let app) = item else { return nil }
                return app.id
            }
            let visibleAppIDs = Set(
                apps.lazy
                    .filter { !self.hiddenAppIDs.contains($0.id) }
                    .map(\.id)
            )
            if currentAppIDs.count == currentItems.count,
               currentAppIDs.count == visibleAppIDs.count,
               Set(currentAppIDs) == visibleAppIDs {
                autoLayoutFallbackItems = currentItems
            }
        }
        if !mode.isUser {
            leaveOpenedFolder(animateTransition: false)
        }
        layoutMode = mode
        persistLayoutMode()
        if case .auto(.iconColor) = mode {
            ensureIconColors()
        }
        if case .auto(let kind) = mode {
            scheduleAutoLayoutIfNeeded(kind)
        }
        autoLayoutReorderHintAttempts = 0
        cancelActiveDrag()
        layoutGeneration += 1
        refreshFilteredApps(resetPage: true)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// First blocked drag stays silent. The second returns the hint copy.
    func noteBlockedAutoLayoutReorder() -> String? {
        guard case .auto(let kind) = layoutMode, !isSearching else { return nil }
        autoLayoutReorderHintAttempts += 1
        guard autoLayoutReorderHintAttempts == 2 else { return nil }
        return kind.localizedDragHintMessage
    }

    func recordAppLaunch(_ app: AppInfo) {
        recentLaunchDates[app.id] = Date()
        // Keep the current order stable throughout dismissal. The refreshed
        // recent layout is materialized after the window has become hidden.
        invalidateAutoLayouts(
            [.recentlyUsed],
            keepStaleCache: true,
            scheduleCurrent: false
        )
        persistRecentLaunches()
    }

    func createLayoutProfile(
        named name: String,
        paginationType: LaunchpadLayoutPaginationType = .continuous
    ) throws {
        guard let name = LaunchpadLayoutProfileStore.normalizedName(name) else {
            throw LaunchpadLayoutProfileError.emptyName
        }
        try snapshotActiveLayoutProfile()
        let profile = LaunchpadLayoutProfile(
            id: UUID().uuidString,
            name: name,
            paginationType: paginationType
        )
        self.paginationType = paginationType
        if paginationType == .customPages && customPages.isEmpty {
            customPages = LaunchpadCustomPageReconciler.chunkItems(
                itemOrderIDs,
                capacity: fullscreenRootPageCapacity(itemCount: itemOrderIDs.count)
            )
        } else if paginationType == .continuous {
            customPages = []
        }
        try LaunchpadLayoutProfileStore.writeDocument(
            exportLayout(),
            in: layoutProfilesDirectory,
            profileID: profile.id
        )
        layoutProfiles.append(profile)
        activeLayoutProfileID = profile.id
        layoutMode = .user
        persistLayoutMode()
        try persistLayoutProfileIndex()
        persistLayout()
        rebuildLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func setPaginationType(_ newType: LaunchpadLayoutPaginationType) {
        cancelActiveDrag()
        guard allowsUserLayoutEditing, paginationType != newType else { return }
        paginationType = newType
        if newType == .customPages {
            customPages = LaunchpadCustomPageReconciler.chunkItems(
                itemOrderIDs,
                capacity: fullscreenRootPageCapacity(itemCount: itemOrderIDs.count)
            )
        } else {
            itemOrderIDs = customPages.flatMap(\.itemIDs)
            customPages = []
        }
        if let profileIndex = layoutProfiles.firstIndex(where: { $0.id == activeLayoutProfileID }) {
            layoutProfiles[profileIndex].paginationType = newType
            try? persistLayoutProfileIndex()
        }
        persistLayout()
        rebuildLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    // MARK: Half-screen mode

    func setPanelMode(_ mode: LaunchpadPanelMode) {
        guard panelMode != mode else { return }
        cancelActiveDrag()
        let previousMode = panelMode
        NotificationCenter.default.post(
            name: .qlaunchpadPanelModeWillChange,
            object: nil,
            userInfo: ["from": previousMode.rawValue]
        )
        panelMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        if mode.isHalfScreen {
            ensureHalfScreenPages()
        }
        pageOffset = 0
        targetPage = 0
        pageVelocity = 0
        resetPageScrollGesture()
        keyboardFocusID = nil
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadPanelModeChanged, object: nil)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func setHalfScreenWidthFraction(_ value: CGFloat) {
        let clamped = HalfScreenPanelMetrics.clampedWidthFraction(value)
        guard halfScreenWidthFraction != clamped else { return }
        halfScreenWidthFraction = clamped
        HalfScreenPreferences.setWidthFraction(clamped)
        NotificationCenter.default.post(name: .qlaunchpadHalfScreenGeometryChanged, object: nil)
    }

    func setHalfScreenHeightFraction(_ value: CGFloat) {
        let clamped = HalfScreenPanelMetrics.clampedHeightFraction(value)
        guard halfScreenHeightFraction != clamped else { return }
        halfScreenHeightFraction = clamped
        HalfScreenPreferences.setHeightFraction(clamped)
        NotificationCenter.default.post(name: .qlaunchpadHalfScreenGeometryChanged, object: nil)
    }

    func syncHalfScreenPreferencesAfterResize() {
        halfScreenWidthFraction = HalfScreenPreferences.widthFraction()
        halfScreenHeightFraction = HalfScreenPreferences.heightFraction()
    }

    func setHalfScreenGridConfiguration(_ configuration: HalfScreenGridConfiguration) {
        guard halfScreenGridConfiguration != configuration else { return }
        halfScreenGridConfiguration = configuration
        HalfScreenPreferences.setGridConfiguration(configuration)
        if isHalfScreenMode {
            reconcileHalfScreenPages(with: fullscreenDisplayOrder())
            persistHalfScreenPages()
        }
        NotificationCenter.default.post(name: .qlaunchpadGridLayoutChanged, object: nil)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func setHalfScreenGridColumns(_ columns: Int) {
        var configuration = halfScreenGridConfiguration
        configuration.columns = columns
        setHalfScreenGridConfiguration(HalfScreenGridConfiguration(
            columns: configuration.columns,
            rows: configuration.rows,
            iconPointSize: configuration.iconPointSize
        ))
    }

    func setHalfScreenGridRows(_ rows: Int) {
        var configuration = halfScreenGridConfiguration
        configuration.rows = rows
        setHalfScreenGridConfiguration(HalfScreenGridConfiguration(
            columns: configuration.columns,
            rows: configuration.rows,
            iconPointSize: configuration.iconPointSize
        ))
    }

    func setHalfScreenGridIconPointSize(_ pointSize: CGFloat) {
        var configuration = halfScreenGridConfiguration
        configuration.iconPointSize = pointSize
        setHalfScreenGridConfiguration(HalfScreenGridConfiguration(
            columns: configuration.columns,
            rows: configuration.rows,
            iconPointSize: configuration.iconPointSize
        ))
    }

    /// Generate half-screen pages from the fullscreen order on first use, then
    /// keep them reconciled with the shared catalog.
    func ensureHalfScreenPages() {
        guard isHalfScreenMode else { return }
        reconcileHalfScreenPages(with: fullscreenDisplayOrder())
        persistHalfScreenPages()
    }

    private func fullscreenDisplayOrder() -> [String] {
        if paginationType == .customPages, !customPages.isEmpty {
            return customPages.flatMap(\.itemIDs)
        }
        return itemOrderIDs
    }

    private func reconcileHalfScreenPages(with rootOrder: [String]) {
        guard !apps.isEmpty else { return }
        let capacity = halfScreenPageCapacity
        if halfScreenPages.isEmpty {
            halfScreenPages = HalfScreenPagination.initialPages(
                fullscreenOrder: rootOrder,
                capacity: capacity
            )
        } else {
            halfScreenPages = HalfScreenPagination.reconcile(
                pages: halfScreenPages,
                fullscreenOrder: rootOrder,
                capacity: capacity
            )
        }
    }

    private func persistHalfScreenPages() {
        guard !apps.isEmpty else { return }
        guard let data = try? HalfScreenPagination.encode(halfScreenPages) else { return }
        UserDefaults.standard.set(data, forKey: HalfScreenPagination.pagesKey)
    }

    private func fullscreenRootPageCapacity(itemCount: Int) -> Int {
        let preset = GridLayoutPreset.fullscreenCurrent
        return preset.columns * preset.exportedRows(itemCount: itemCount)
    }

    func deleteLayoutProfile(_ id: String) throws {
        guard LaunchpadLayoutProfileStore.canDelete(id) else {
            throw LaunchpadLayoutProfileError.defaultProfileProtected
        }
        guard layoutProfiles.contains(where: { $0.id == id }) else {
            throw LaunchpadLayoutProfileError.profileNotFound(id)
        }
        if activeLayoutProfileID == id {
            try selectLayoutProfile(LaunchpadLayoutProfileStore.defaultProfileID)
        }
        try LaunchpadLayoutProfileStore.removeDocument(
            in: layoutProfilesDirectory,
            profileID: id
        )
        layoutProfiles.removeAll { $0.id == id }
        try persistLayoutProfileIndex()
    }

    func reloadPersistedLayout() {
        cancelActiveDrag()
        layoutGeneration += 1
        let hiddenBeforeReload = hiddenAppIDs
        adoptPersistedLayout()
        if apps.isEmpty {
            rebuildLaunchpadItems()
        } else {
            reconcileLaunchpadItems(persist: false)
        }
        if isHalfScreenMode {
            ensureHalfScreenPages()
        }
        if let openedFolderID, folder(withID: openedFolderID) == nil {
            exitFolder()
        }
        if hiddenAppIDs != hiddenBeforeReload {
            invalidateAllAutoLayouts()
        }
        refreshFilteredApps(resetPage: false)
        layoutLogger.info("layout.reload from distributed notification")
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func updateSearch(_ text: String) {
        let willSearch = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Capture before `searchText` changes — `currentPage` is then clamped
        // to the result list, which starts at page 0.
        if !isSearching && willSearch {
            pageBeforeSearch = usesVerticalGrid ? pageOffset : Double(currentPage)
        }
        searchText = text
        isKeyboardNavigationActive = false
        if !willSearch, pageBeforeSearch != nil {
            refreshFilteredApps(resetPage: false)
            restorePageAfterSearch()
        } else {
            refreshFilteredApps(resetPage: true)
        }
    }

    private func restorePageAfterSearch() {
        let saved = pageBeforeSearch
        pageBeforeSearch = nil
        pageVelocity = 0
        resetPageScrollGesture()
        let lastPage = Double(max(pageCount - 1, 0))
        let page = min(max(saved ?? 0, 0), usesVerticalGrid ? verticalLimit : lastPage)
        pageOffset = page
        targetPage = page
        ensureKeyboardFocus(onPage: currentPage)
    }

    func enterFolder(_ folderID: String) {
        guard layoutMode.isUser, folder(withID: folderID) != nil else { return }
        // Capture before `openedFolderID` changes — `currentPage` is clamped
        // to the folder's page count once the folder is open.
        if openedFolderID == nil {
            pageBeforeFolder = usesVerticalGrid ? pageOffset : Double(currentPage)
        }
        lastClosedFolderPageOffset = nil
        if !isSearching, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            isFolderTransitionActive = true
        }
        openedFolderID = folderID
        pageBeforeSearch = nil
        searchText = ""
        refreshFilteredApps(resetPage: true)
        pageOffset = 0
        targetPage = 0
        pageVelocity = 0
        resetPageScrollGesture()
        keyboardFocusID = activeDisplayItems.compactMap { item in
            if case .app(let app) = item { return app }
            return nil
        }.first?.id
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func renameFolder(_ folderID: String, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = trimmedName.isEmpty ? L10n.tr("launchpad.folder") : trimmedName
        guard folders[index].name != normalizedName else { return }

        folders[index].name = normalizedName
        if let slot = launchpadItems.firstIndex(where: { $0.id == folderID }) {
            launchpadItems[slot] = .folder(folders[index])
        }
        persistFolders()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func exitFolder() {
        guard leaveOpenedFolder() != nil else { return }
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Close the open folder and put the root grid back on the page it left.
    @discardableResult
    private func leaveOpenedFolder(animateTransition: Bool = true) -> String? {
        guard let folderID = openedFolderID else { return nil }
        if animateTransition {
            lastClosedFolderPageOffset = pageOffset
            if !isSearching, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                isFolderTransitionActive = true
            }
        } else {
            lastClosedFolderPageOffset = nil
            isFolderTransitionActive = false
        }
        openedFolderID = nil
        isDraggingFolderApp = false
        isFolderRemovalTargeted = false
        restoreRootPageAfterFolder()
        resetPageScrollGesture()
        ensureKeyboardFocus(onPage: currentPage)
        isKeyboardNavigationActive = false
        return folderID
    }

    private func restoreRootPageAfterFolder() {
        let saved = pageBeforeFolder
        pageBeforeFolder = nil
        pageVelocity = 0
        let lastPage = Double(max(pageCount - 1, 0))
        let page = min(max(saved ?? 0, 0), usesVerticalGrid ? verticalLimit : lastPage)
        pageOffset = page
        targetPage = page
    }

    func applyGridLayoutChange() {
        cancelActiveDrag()
        if isHalfScreenMode {
            reconcileHalfScreenPages(with: fullscreenDisplayOrder())
            persistHalfScreenPages()
        } else if paginationType == .customPages {
            reconcileCustomPages(with: itemOrderIDs)
            persistLayout()
        }
        pageOffset = 0
        targetPage = 0
        pageVelocity = 0
        resetPageScrollGesture()
        keyboardFocusID = nil
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func hide(_ app: AppInfo) {
        guard hiddenAppIDs.insert(app.id).inserted else { return }
        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func unhide(_ app: AppInfo) {
        guard hiddenAppIDs.remove(app.id) != nil else { return }
        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func addApplicationSource(_ url: URL) {
        let path = url.standardizedFileURL.path
        let defaultPaths = Set(AppScanner.defaultRoots.map(\.standardizedFileURL.path))
        guard !defaultPaths.contains(path) else { return }
        guard !customApplicationSourcePaths.contains(path) else { return }
        customApplicationSourcePaths.append(path)
        persistApplicationSources()
        load()
    }

    func removeApplicationSource(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where customApplicationSourcePaths.indices.contains(index) {
            customApplicationSourcePaths.remove(at: index)
        }
        persistApplicationSources()
        load()
    }

    // MARK: Keyboard focus

    func setInfiniteCanvasNavigationColumns(_ columns: Int) {
        infiniteCanvasNavigationColumns = min(
            max(columns, 1),
            InfiniteCanvasMetrics.columns
        )
    }

    func focusApp(id: String) {
        guard activeDisplayItems.contains(where: { $0.id == id }) else { return }
        keyboardFocusID = id
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func focusFirstAppOnCurrentPage() {
        if isCustomPagingActive {
            keyboardFocusID = items(onPage: currentPage).first?.id
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return
        }
        let items = activeDisplayItems
        guard !items.isEmpty else {
            keyboardFocusID = nil
            return
        }
        let start = min(currentPage * pageCapacity, items.count - 1)
        keyboardFocusID = items[start].id
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func moveKeyboardFocus(_ direction: GridNavigationDirection) {
        if usesVerticalGrid {
            let ids = isCustomPagingActive ? halfScreenPages.flatMap(\.itemIDs) : displayItems.map(\.id)
            guard !ids.isEmpty else { return }
            let columns = halfScreenGridConfiguration.columns
            let rows = halfScreenGridConfiguration.rows
            var index = min(ids.count - 1, Int(ceil(pageOffset * Double(rows))) * columns)
            if isKeyboardNavigationActive, let id = keyboardFocusID, let previous = ids.firstIndex(of: id) {
                index = previous
                switch direction {
                case .up: if index >= columns { index -= columns }
                case .down: if index + columns < ids.count { index += columns }
                case .left: index = max(0, index - 1)
                case .right: index = min(ids.count - 1, index + 1)
                }
            }
            keyboardFocusID = ids[index]
            isKeyboardNavigationActive = true
            let row = Double(index / columns)
            let top = pageOffset * Double(rows)
            setVerticalOffset(min(row, max(top, row + 1 - Double(rows))) / Double(rows))
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return
        }
        let isCustom = isCustomPagingActive
        let allItems = isCustom ? [] : activeDisplayItems
        let pageItems: [LaunchpadItem]
        let navigationColumns: Int
        let local: Int

        if isCustom {
            pageItems = items(onPage: currentPage)
            guard !pageItems.isEmpty else {
                keyboardFocusID = nil
                isKeyboardNavigationActive = false
                return
            }
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                keyboardFocusID = pageItems.first?.id
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
                return
            }
            local = keyboardFocusID.flatMap { id in pageItems.firstIndex { $0.id == id } } ?? 0
            navigationColumns = GridMetrics.columns
        } else {
            guard !allItems.isEmpty else {
                keyboardFocusID = nil
                isKeyboardNavigationActive = false
                return
            }
            // A page gesture can finish visually before the page-settle callback
            // updates the focus item. Switch focus to the displayed page first.
            let displayedPage = currentPage
            let pageStart = displayedPage * pageCapacity
            let focusIndex = keyboardFocusID.flatMap { id in allItems.firstIndex { $0.id == id } }
            let focusIsOnDisplayedPage = focusIndex.map { $0 / pageCapacity == displayedPage } ?? false
            if !isKeyboardNavigationActive || !focusIsOnDisplayedPage {
                isKeyboardNavigationActive = true
                keyboardFocusID = allItems[min(pageStart, allItems.count - 1)].id
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
                return
            }
            let pageEnd = min(pageStart + pageCapacity, allItems.count)
            pageItems = Array(allItems[pageStart..<pageEnd])
            local = (focusIndex ?? pageStart) - pageStart
            navigationColumns = if openedFolderID != nil {
                min(GridLayoutPreset.current.columns, 7)
            } else if GridLayoutPreset.current.isInfiniteCanvas {
                infiniteCanvasNavigationColumns
            } else {
                GridMetrics.columns
            }
        }

        let row = local / navigationColumns
        let column = local % navigationColumns
        var targetPageIndex = currentPage
        var targetID: String?

        func pageSlice(_ page: Int) -> ArraySlice<LaunchpadItem> {
            if isCustom {
                return items(onPage: page)[...]
            }
            let start = page * pageCapacity
            guard start < allItems.count else { return [] }
            return allItems[start..<min(start + pageCapacity, allItems.count)]
        }

        func stepHorizontal(_ delta: Int) {
            let nextCol = column + delta
            let nextLocal = local + delta
            if (0..<navigationColumns).contains(nextCol), pageItems.indices.contains(nextLocal) {
                targetID = pageItems[nextLocal].id
                return
            }
            let canAdvance = delta < 0 ? currentPage > 0 : currentPage + 1 < pageCount
            guard canAdvance || (loopPages && pageCount > 1) else { return }
            let destPage = delta < 0
                ? (currentPage > 0 ? currentPage - 1 : pageCount - 1)
                : (currentPage + 1 < pageCount ? currentPage + 1 : 0)
            let destItems = pageSlice(destPage)
            guard !destItems.isEmpty else { return }
            let destCol = delta < 0 ? navigationColumns - 1 : 0
            let slot = min(row * navigationColumns + destCol, destItems.count - 1)
            targetID = destItems[destItems.startIndex + slot].id
            targetPageIndex = destPage
        }

        func stepVertical(_ delta: Int) {
            if delta < 0, row == 0 { return }
            let target = local + delta * navigationColumns
            if pageItems.indices.contains(target) {
                targetID = pageItems[target].id
            }
        }

        switch direction {
        case .left: stepHorizontal(-1)
        case .right: stepHorizontal(1)
        case .up: stepVertical(-1)
        case .down: stepVertical(1)
        }

        if let targetID {
            keyboardFocusID = targetID
        }
        if targetPageIndex != currentPage {
            goToPage(targetPageIndex)
        } else {
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }

    // MARK: Paging

    /// Discrete page step (keyboard / indicator).
    /// Logical offset updates immediately; Metal springs the visual position.
    func goToPage(_ page: Int, animated: Bool = true) {
        if usesVerticalGrid {
            setVerticalOffset(Double(page))
            return
        }
        let clamped = min(max(page, 0), pageCount - 1)
        targetPage = Double(clamped)
        pageVelocity = 0
        resetPageScrollGesture()
        pageOffset = targetPage
        ensureKeyboardFocus(onPage: clamped)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Pick a page from a click or scrub in view coordinates.
    @discardableResult
    func selectPage(
        at point: NSPoint,
        in bounds: NSRect,
        scrubbing: Bool = false,
        flipped: Bool = false
    ) -> Bool {
        guard LaunchpadPageIndicatorHitArea.isEnabled(
            pageCount: pageCount,
            isSearching: isSearching
        ) else { return false }
        let cardMetrics: FolderCardMetrics? = openedFolderID != nil ? FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: safeInsets,
            itemCount: activeDisplayItems.count
        ) : nil
        guard let page = LaunchpadPageIndicatorHitArea.pageIndex(
            at: point,
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            safeInsets: safeInsets,
            cardMetrics: cardMetrics,
            requireHitPad: !scrubbing,
            flipped: flipped
        ) else { return false }
        if page == currentPage { return true }
        goToPage(page)
        return true
    }

    func movePage(byPages delta: Int) {
        if usesVerticalGrid {
            scrollVertically(by: Double(delta))
            return
        }
        let proposed = currentPage + delta
        if loopPages && pageCount > 1 {
            let wrapped = ((proposed % pageCount) + pageCount) % pageCount
            goToPage(wrapped)
        } else {
            goToPage(proposed)
        }
    }

    // MARK: Mouse drag pan (empty area)

    /// Begin a click-drag page pan on empty background.
    func beginPagePan() {
        beginPageGesture(isScroll: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    private func beginPageGesture(isScroll: Bool) {
        isKeyboardNavigationActive = false
        isPageGestureActive = true
        pageVelocity = 0
        lastScrollTime = CACurrentMediaTime()
        scrollAccumulated = 0
        scrollAxis = .undecided
        scrollAxisAccumX = 0
        scrollAxisAccumY = 0
        if isScroll {
            lastDiscreteWheelAcceptedAt = -.infinity
            pageScrollOrigin = pageOffset
        } else {
            pagePanOrigin = pageOffset
        }
    }

    /// Map a 1:1 pointer translation onto the page (same rubber-band as scroll).
    /// `translationPages` is `(startX - currentX) / width`; positive → next page.
    func updatePagePan(translationPages: Double) {
        let now = CACurrentMediaTime()
        let dt = now - lastScrollTime
        let proposed = pagePanOrigin + translationPages
        if usesVerticalGrid {
            setVerticalOffset(proposed)
            return
        }
        let previousPage = currentPage
        let newOffset = clampedPageOffset(proposed)
        let moved = newOffset - pageOffset
        pageOffset = newOffset
        isPageGestureActive = true
        scrollAccumulated = translationPages

        // Skip velocity on duplicate same-frame samples (mouse event + display link).
        if dt >= 1.0 / 240.0 {
            lastScrollTime = now
            let clampedDt = min(dt, 1.0 / 20.0)
            let instant = moved / clampedDt
            pageVelocity = pageVelocity * 0.25 + instant * 0.75
        }

        if currentPage != previousPage {
            objectWillChange.send()
        }
    }

    /// End pan and snap to a page (velocity-biased, mouse-drag thresholds).
    func endPagePan() {
        isPageGestureActive = false
        if usesVerticalGrid { return }
        settleMousePagePan(withVelocity: pageVelocity)
    }

    /// Continuous trackpad / mouse-wheel paging with phase awareness.
    func handleScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        isPrecise: Bool
    ) {
        if isKeyboardNavigationActive {
            isKeyboardNavigationActive = false
        }

        let began = phase.contains(.began)
        let changed = phase.contains(.changed)
        let ended = phase.contains(.ended) || phase.contains(.cancelled)
        let isPureMomentum = phase.isEmpty && !momentumPhase.isEmpty

        let isDiscreteWheel = LaunchpadPageSnap.isDiscreteWheel(
            isPrecise: isPrecise,
            phaseIsEmpty: phase.isEmpty,
            momentumPhaseIsEmpty: momentumPhase.isEmpty
        )
        if isDiscreteWheel {
            guard let pageDelta = LaunchpadPageSnap.mouseWheelPageDelta(
                deltaX: Double(deltaX),
                deltaY: Double(deltaY)
            ) else { return }

            if isPrecise {
                let now = CACurrentMediaTime()
                guard LaunchpadPageSnap.acceptsDiscreteWheel(
                    now: now,
                    lastAcceptedAt: lastDiscreteWheelAcceptedAt,
                    cooldown: discreteWheelCooldown
                ) else {
                    return
                }
                lastDiscreteWheelAcceptedAt = now
            } else {
                lastDiscreteWheelAcceptedAt = -.infinity
            }

            let target = LaunchpadPageSnap.discreteTargetPage(
                currentPage: pageOffset,
                pageDelta: pageDelta,
                pageCount: pageCount,
                loopPages: loopPages
            )
            resetPageScrollGesture()
            applySettledPage(target)
            return
        }

        // Launchpad snaps on finger lift. Ignore post-lift inertia events and
        // never let a prior gesture's momentum cancellation abort a new touch.
        if isPureMomentum {
            return
        }

        if began {
            beginPageGesture(isScroll: true)
        } else if changed && !isPageGestureActive {
            beginPageGesture(isScroll: true)
        }

        guard isPageGestureActive else {
            return
        }

        // Lock axis once, then ignore the other axis for the rest of the gesture.
        // Per-event "whichever is larger" lets vertical noise reverse paging.
        let axisBefore = scrollAxis
        scrollAxisAccumX += Double(deltaX)
        scrollAxisAccumY += Double(deltaY)
        scrollAxis = LaunchpadPageSnap.resolveScrollAxis(
            current: scrollAxis,
            accumX: scrollAxisAccumX,
            accumY: scrollAxisAccumY,
            lockPoints: scrollAxisLockPoints,
            ended: ended
        )

        let justLocked = axisBefore == .undecided && scrollAxis != .undecided
        let trackedDelta: Double
        switch scrollAxis {
        case .undecided:
            trackedDelta = 0
        case .horizontal:
            trackedDelta = justLocked ? scrollAxisAccumX : Double(deltaX)
        case .vertical:
            trackedDelta = justLocked ? scrollAxisAccumY : Double(deltaY)
        }

        let now = CACurrentMediaTime()
        let dt = max(1.0 / 240.0, min(now - lastScrollTime, 1.0 / 20.0))
        if began && abs(trackedDelta) <= 0.01 {
            lastScrollTime = now
        }

        if isPageGestureActive, abs(trackedDelta) > 0.01 {
            lastScrollTime = now
            let pageDelta = -trackedDelta / pageScrollUnit
            applyLivePageDelta(pageDelta)
            let instant = pageDelta / dt
            pageVelocity = pageVelocity * 0.55 + instant * 0.45
            if targetPage != pageOffset {
                targetPage = pageOffset
            }
        }

        if ended {
            settlePage(withVelocity: pageVelocity)
        }
    }

    private func applyLivePageDelta(_ pageDelta: Double) {
        pageOffset = clampedPageOffset(pageOffset + pageDelta)
        scrollAccumulated += pageDelta
    }

    private func resetPageScrollGesture() {
        if isPageGestureActive {
            isPageGestureActive = false
        }
        scrollAccumulated = 0
        scrollAxis = .undecided
        scrollAxisAccumX = 0
        scrollAxisAccumY = 0
        pageScrollOrigin = pageOffset
    }

    /// Snap to nearest page, biased by flick velocity (Launchpad-style).
    /// Logical `pageOffset` jumps to the target; the Metal layer springs visually.
    func settlePage(withVelocity velocity: Double = 0) {
        applySettledPage(
            LaunchpadPageSnap.settledPage(
                offset: pageOffset,
                origin: pageScrollOrigin,
                accumulatedDelta: scrollAccumulated,
                velocity: velocity,
                pageCount: pageCount,
                loopPages: loopPages,
                flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
                commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
            )
        )
    }

    /// Mouse empty-area pan: lower commit / flick thresholds than trackpad.
    private func settleMousePagePan(withVelocity velocity: Double) {
        applySettledPage(
            LaunchpadPageSnap.settledPage(
                offset: pageOffset,
                origin: pagePanOrigin,
                accumulatedDelta: scrollAccumulated,
                velocity: velocity,
                pageCount: pageCount,
                loopPages: loopPages,
                flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
                commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
            )
        )
    }

    private func applySettledPage(_ page: Double) {
        if targetPage != page {
            targetPage = page
        }
        pageOffset = page
        pageVelocity = 0
        resetPageScrollGesture()
        ensureKeyboardFocus(onPage: Int(targetPage))
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Legacy helper used by metal settle timer fallback.
    func settlePage() {
        settlePage(withVelocity: pageVelocity)
    }

    func movePage(by delta: Double) {
        let minPage = 0.0
        let maxPage = Double(max(pageCount - 1, 0))
        pageOffset = min(max(pageOffset + delta, minPage - 0.15), maxPage + 0.15)
        targetPage = pageOffset
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    private func rubberBand(_ overflow: Double) -> Double {
        // Classic rubber-band: diminishing return past the edge.
        let c = 0.55
        return (1 - 1 / (overflow * c + 1)) * 0.35
    }

    private func clampedPageOffset(_ proposed: Double) -> Double {
        let minPage = 0.0
        let maxPage = Double(max(pageCount - 1, 0))
        if proposed < minPage {
            return minPage - rubberBand(minPage - proposed)
        }
        if proposed > maxPage {
            return maxPage + rubberBand(proposed - maxPage)
        }
        return proposed
    }

    private func ensureKeyboardFocus(onPage page: Int) {
        if isCustomPagingActive {
            let pageItems = items(onPage: page)
            guard !pageItems.isEmpty else {
                keyboardFocusID = nil
                return
            }
            if let id = keyboardFocusID, pageItems.contains(where: { $0.id == id }) {
                return
            }
            keyboardFocusID = pageItems.first?.id
            return
        }
        let items = activeDisplayItems
        guard !items.isEmpty else {
            keyboardFocusID = nil
            return
        }
        if let id = keyboardFocusID,
           let index = items.firstIndex(where: { $0.id == id }),
           index / pageCapacity == page {
            return
        }
        let start = min(page * pageCapacity, items.count - 1)
        keyboardFocusID = items[start].id
    }

    // MARK: Centralized Queries

    func item(withID id: String) -> LaunchpadItem? {
        if let folder = folder(withID: id) { return .folder(folder) }
        if let app = app(withID: id) { return .app(app) }
        return nil
    }

    func rootItems(onPage page: Int) -> [LaunchpadItem] {
        if isRootCustomPaging {
            let pages = activeRootPages
            guard pages.indices.contains(page) else { return [] }
            return pages[page].itemIDs.compactMap { item(withID: $0) }
        }
        let items = launchpadItems
        let start = page * rootPageCapacity
        guard start < items.count else { return [] }
        let end = min(start + rootPageCapacity, items.count)
        return Array(items[start..<end])
    }

    func items(onPage page: Int) -> [LaunchpadItem] {
        if openedFolderID != nil {
            let items = activeDisplayItems
            let start = page * pageCapacity
            guard start < items.count else { return [] }
            let end = min(start + pageCapacity, items.count)
            return Array(items[start..<end])
        }
        return rootItems(onPage: page)
    }

    /// Root custom pages layout query: returns (page, slot) in the root custom pages layout.
    func rootGridPosition(for itemID: String) -> (page: Int, slot: Int)? {
        if isRootCustomPaging {
            for (pageIndex, page) in activeRootPages.enumerated() {
                if let slot = page.itemIDs.firstIndex(of: itemID) {
                    return (page: pageIndex, slot: slot)
                }
            }
        }
        let items = launchpadItems
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
        let cap = rootPageCapacity
        return (page: index / cap, slot: index % cap)
    }

    /// Root custom pages layout query: returns global slot index on the root grid using rootPageCapacity.
    func rootGridSlotIndex(for itemID: String) -> Int? {
        guard let pos = rootGridPosition(for: itemID) else { return nil }
        return pos.page * rootPageCapacity + pos.slot
    }

    /// Current view query: returns (page, slot) in the currently active view (search, infinite canvas, folder, or root).
    func gridPosition(for itemID: String) -> (page: Int, slot: Int)? {
        if isSearching || openedFolderID != nil {
            let items = activeDisplayItems
            guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
            return (page: index / pageCapacity, slot: index % pageCapacity)
        }
        if GridLayoutPreset.current.isInfiniteCanvas {
            let items = activeDisplayItems
            guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
            return (page: 0, slot: index)
        }
        return rootGridPosition(for: itemID)
    }

    /// Current view query: returns the visual slot index in the currently active view.
    func gridSlotIndex(for itemID: String) -> Int? {
        guard let pos = gridPosition(for: itemID) else { return nil }
        if isSearching || openedFolderID != nil {
            return pos.page * pageCapacity + pos.slot
        }
        if GridLayoutPreset.current.isInfiniteCanvas {
            return pos.slot
        }
        return pos.page * rootPageCapacity + pos.slot
    }

    func item(atPage page: Int, slot: Int) -> LaunchpadItem? {
        if openedFolderID != nil || isSearching {
            guard slot >= 0 && slot < pageCapacity else { return nil }
            let index = page * pageCapacity + slot
            let items = activeDisplayItems
            guard items.indices.contains(index) else { return nil }
            return items[index]
        }
        guard slot >= 0 && slot < rootPageCapacity else { return nil }
        if isRootCustomPaging {
            let pages = activeRootPages
            guard pages.indices.contains(page) else { return nil }
            let customPage = pages[page]
            guard slot < customPage.itemIDs.count else { return nil }
            return item(withID: customPage.itemIDs[slot])
        }
        let index = page * rootPageCapacity + slot
        let items = launchpadItems
        guard items.indices.contains(index) else { return nil }
        return items[index]
    }

    // MARK: Drag Session

    func beginDragSession() {
        guard dragLayoutSnapshot == nil else { return }
        dragLayoutSnapshot = DragLayoutSnapshot(
            itemOrderIDs: itemOrderIDs,
            activePages: activeRootPages,
            folders: folders
        )
        isDragSessionActive = true
        tentativePageID = nil
    }

    func appendTentativePage() {
        guard isCustomPagingActive else { return }
        guard tentativePageID == nil else { return }
        let newPage = LaunchpadCustomPage()
        tentativePageID = newPage.id
        var pages = activeRootPages
        pages.append(newPage)
        activeRootPages = pages
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func previewMoveItem(id: String, toPage targetPage: Int, targetSlot: Int) {
        guard isCustomPagingActive else { return }
        var pages = activeRootPages
        guard pages.indices.contains(targetPage) else { return }
        guard let sourcePos = rootGridPosition(for: id) else { return }
        let sourcePage = sourcePos.page
        let sourceSlot = sourcePos.slot

        let clampedTargetSlot = min(max(0, targetSlot), pages[targetPage].itemIDs.count)
        if sourcePage == targetPage && sourceSlot == clampedTargetSlot { return }

        pages[sourcePage].itemIDs.remove(at: sourceSlot)
        let insertionIndex = min(clampedTargetSlot, pages[targetPage].itemIDs.count)
        pages[targetPage].itemIDs.insert(id, at: insertionIndex)
        activeRootPages = pages
        cascadeCustomPageOverflow(startingAt: targetPage)
    }

    func previewMoveItems(_ selectedIDs: [String], toPage targetPage: Int, targetSlot: Int) {
        guard isCustomPagingActive, !selectedIDs.isEmpty else { return }
        var pages = activeRootPages
        guard pages.indices.contains(targetPage) else { return }

        let set = Set(selectedIDs)
        var orderedSelected: [String] = []
        for p in 0..<pages.count {
            let extracted = pages[p].itemIDs.filter { set.contains($0) }
            orderedSelected.append(contentsOf: extracted)
            pages[p].itemIDs.removeAll { set.contains($0) }
        }
        guard !orderedSelected.isEmpty else { return }

        let insertionIndex = min(max(0, targetSlot), pages[targetPage].itemIDs.count)
        pages[targetPage].itemIDs.insert(contentsOf: orderedSelected, at: insertionIndex)
        activeRootPages = pages
        cascadeCustomPageOverflow(startingAt: targetPage)
    }

    private func cascadeCustomPageOverflow(startingAt page: Int) {
        var pages = activeRootPages
        LaunchpadCustomPageReconciler.cascadeOverflow(
            pages: &pages,
            startingAt: page,
            capacity: rootPageCapacity
        )
        activeRootPages = pages
        if !isHalfScreenMode {
            itemOrderIDs = pages.flatMap(\.itemIDs)
        }
        rebuildLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    private func reconcileCustomPages(with rootOrder: [String]) {
        customPages = LaunchpadCustomPageReconciler.reconcile(
            pages: customPages,
            rootItemIDs: rootOrder,
            capacity: fullscreenRootPageCapacity(itemCount: rootOrder.count)
        )
        itemOrderIDs = customPages.flatMap(\.itemIDs)
    }

    @discardableResult
    func endDragSession(committed: Bool) -> DragSessionCommitResult? {
        guard isDragSessionActive else { return nil }
        isDragSessionActive = false
        defer {
            dragLayoutSnapshot = nil
            tentativePageID = nil
        }
        guard let snapshot = dragLayoutSnapshot else { return nil }

        if !committed {
            itemOrderIDs = snapshot.itemOrderIDs
            activeRootPages = snapshot.activePages
            folders = snapshot.folders
            rebuildLaunchpadItems()
            clampPageOffsetToCatalogBounds()
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return nil
        }

        var result: DragSessionCommitResult?
        if isCustomPagingActive {
            let pages = activeRootPages
            let activeID = pages.indices.contains(currentPage) ? pages[currentPage].id : nil
            let oldPages = pages
            let oldIndex = currentPage
            let (pruned, newIndex) = LaunchpadCustomPageReconciler.pruneEmptyPages(
                pages: pages,
                activePageID: activeID,
                fallbackIndex: currentPage
            )
            activeRootPages = pruned
            if !isHalfScreenMode {
                itemOrderIDs = pruned.flatMap(\.itemIDs)
            }
            if usesVerticalGrid {
                halfScreenPages = HalfScreenPagination.packed(pruned, capacity: halfScreenPageCapacity)
                setVerticalOffset(pageOffset)
            } else {
                targetPage = Double(newIndex)
                pageOffset = Double(newIndex)
            }

            if pruned.count != oldPages.count {
                var shifts: [String: Int] = [:]
                for (newIdx, page) in pruned.enumerated() {
                    if let oldIdx = oldPages.firstIndex(where: { $0.id == page.id }) {
                        shifts[page.id] = newIdx - oldIdx
                    }
                }
                result = DragSessionCommitResult(
                    pagesPruned: true,
                    oldPageCount: oldPages.count,
                    newPageCount: pruned.count,
                    activePageIndexDelta: newIndex - oldIndex,
                    pageShiftByPageID: shifts
                )
            }
        }

        persistLayout()
        rebuildLaunchpadItems()
        clampPageOffsetToCatalogBounds()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return result
    }

    // MARK: Reorder

    func moveItem(from source: Int, to destination: Int) {
        guard allowsUserLayoutEditing,
              launchpadItems.indices.contains(source),
              launchpadItems.indices.contains(destination),
              source != destination else {
            return
        }

        var ids = launchpadItems.map(\.id)
        let item = ids.remove(at: source)
        ids.insert(item, at: min(destination, ids.endIndex))
        itemOrderIDs = ids
        if !isDragSessionActive {
            persistItemOrder()
        }
        reconcileLaunchpadItems(persist: !isDragSessionActive)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Move a selection as one ordered block. The destination is an index in
    /// the current list, including the selected items.
    func moveItems(_ selectedIDs: Set<String>, to destination: Int, folderID: String?) {
        guard allowsUserLayoutEditing, !selectedIDs.isEmpty else { return }
        if let folderID {
            guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
            let ids = folders[index].appIDs
            guard ids.contains(where: { selectedIDs.contains($0) }) else { return }
            let block = ids.filter { selectedIDs.contains($0) }
            var remaining = ids.filter { !selectedIDs.contains($0) }
            let insertion = max(0, min(destination - ids.prefix(destination).filter { selectedIDs.contains($0) }.count, remaining.count))
            remaining.insert(contentsOf: block, at: insertion)
            guard remaining != ids else { return }
            folders[index].appIDs = remaining
            persistFolders()
        } else {
            let ids = launchpadItems.map(\.id)
            guard ids.contains(where: { selectedIDs.contains($0) }) else { return }
            let block = ids.filter { selectedIDs.contains($0) }
            var remaining = ids.filter { !selectedIDs.contains($0) }
            let insertion = max(0, min(destination - ids.prefix(destination).filter { selectedIDs.contains($0) }.count, remaining.count))
            remaining.insert(contentsOf: block, at: insertion)
            guard remaining != ids else { return }
            itemOrderIDs = remaining
            if !isDragSessionActive {
                persistItemOrder()
            }
        }
        reconcileLaunchpadItems(persist: !isDragSessionActive)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func moveApps(_ appIDs: [String], toFolder targetID: String) {
        guard allowsUserLayoutEditing,
              let target = folders.first(where: { $0.id == targetID }) else { return }
        let moving = appIDs.filter { app(withID: $0) != nil && !target.appIDs.contains($0) }
        guard !moving.isEmpty else { return }
        let movingSet = Set(moving)
        for index in folders.indices {
            folders[index].appIDs.removeAll { movingSet.contains($0) }
        }
        let emptied = Set(folders.filter(\.appIDs.isEmpty).map(\.id))
        folders.removeAll { emptied.contains($0.id) }
        itemOrderIDs.removeAll { movingSet.contains($0) || emptied.contains($0) }
        guard let targetIndex = folders.firstIndex(where: { $0.id == targetID }) else { return }
        folders[targetIndex].appIDs.append(contentsOf: moving)
        if let openedFolderID, emptied.contains(openedFolderID) { leaveOpenedFolder() }
        commitFolderAndOrderChange()
    }

    private func placeHalfScreenFolder(_ folder: AppFolder, replacing targets: Set<String>) {
        guard isCustomPagingActive, isHalfScreenMode else { return }
        for index in halfScreenPages.indices {
            if let slot = halfScreenPages[index].itemIDs.firstIndex(where: targets.contains) {
                halfScreenPages[index].itemIDs[slot] = folder.id
                return
            }
        }
    }

    @discardableResult
    func createFolder(with selectedAppIDs: [String]) -> AppFolder? {
        guard allowsUserLayoutEditing, !isSearching, openedFolderID == nil,
              selectedAppIDs.count >= 2 else { return nil }
        let selected = Set(selectedAppIDs)
        let ordered = launchpadItems.compactMap { item -> String? in
            if case .app = item, selected.contains(item.id) { return item.id }
            return nil
        }
        guard ordered.count >= 2, ordered.count == selected.count else { return nil }
        let firstIndex = launchpadItems.firstIndex(where: { selected.contains($0.id) }) ?? 0
        let folder = AppFolder(name: L10n.tr("launchpad.folder"), appIDs: ordered)
        folders.append(folder)
        itemOrderIDs = launchpadItems.map(\.id).filter { !selected.contains($0) }
        itemOrderIDs.insert(folder.id, at: min(firstIndex, itemOrderIDs.count))
        placeHalfScreenFolder(folder, replacing: selected)
        commitFolderAndOrderChange()
        return folder
    }

    func moveAppInsideFolder(folderID: String, from source: Int, to destination: Int) {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }),
              folders[folderIndex].appIDs.indices.contains(source),
              folders[folderIndex].appIDs.indices.contains(destination),
              source != destination else { return }

        let appID = folders[folderIndex].appIDs.remove(at: source)
        folders[folderIndex].appIDs.insert(appID, at: destination)
        commitFolderAndOrderChange(persistOrder: false)
    }

    /// Merge the source folder into the target. The target remains the owning
    /// folder and keeps its root-grid position and name.
    @discardableResult
    func mergeFolder(sourceID: String, into targetID: String) -> Bool {
        guard allowsUserLayoutEditing,
              sourceID != targetID,
              let source = folders.first(where: { $0.id == sourceID }),
              let targetIndex = folders.firstIndex(where: { $0.id == targetID }) else {
            return false
        }

        var existing = Set(folders[targetIndex].appIDs)
        folders[targetIndex].appIDs.append(contentsOf: source.appIDs.filter { existing.insert($0).inserted })
        folders.removeAll { $0.id == sourceID }
        itemOrderIDs.removeAll { $0 == sourceID }
        if openedFolderID == sourceID { leaveOpenedFolder() }
        commitFolderAndOrderChange()
        return true
    }

    /// Replace a folder at its current root position with its member apps.
    @discardableResult
    func dissolveFolder(_ folderID: String) -> [String]? {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }) else { return nil }
        let members = folders[folderIndex].appIDs
        let rootIndex = itemOrderIDs.firstIndex(of: folderID)
            ?? launchpadItems.firstIndex(where: { $0.id == folderID })
            ?? itemOrderIDs.endIndex
        folders.remove(at: folderIndex)
        itemOrderIDs.removeAll { $0 == folderID || members.contains($0) }
        itemOrderIDs.insert(contentsOf: members, at: min(rootIndex, itemOrderIDs.endIndex))
        if openedFolderID == folderID { leaveOpenedFolder() }
        commitFolderAndOrderChange()
        return members
    }

    /// Move an app from its current location into a folder. This supports both
    /// root apps and apps currently residing in another folder.
    @discardableResult
    func moveAppToFolder(appID: String, folderID: String) -> Bool {
        guard allowsUserLayoutEditing,
              let targetIndex = folders.firstIndex(where: { $0.id == folderID }),
              !folders[targetIndex].appIDs.contains(appID),
              app(withID: appID) != nil else { return false }

        if let sourceIndex = folders.firstIndex(where: { $0.appIDs.contains(appID) }) {
            folders[sourceIndex].appIDs.removeAll { $0 == appID }
        } else {
            itemOrderIDs.removeAll { $0 == appID }
        }

        // Removing an empty source folder may shift the target's array index, so
        // resolve it again before appending.
        let emptyFolderIDs = Set(folders.filter(\.appIDs.isEmpty).map(\.id))
        folders.removeAll { emptyFolderIDs.contains($0.id) }
        itemOrderIDs.removeAll { emptyFolderIDs.contains($0) }
        guard let refreshedTarget = folders.firstIndex(where: { $0.id == folderID }) else {
            return false
        }
        folders[refreshedTarget].appIDs.append(appID)
        if let openedFolderID, emptyFolderIDs.contains(openedFolderID) {
            leaveOpenedFolder()
        }
        commitFolderAndOrderChange()
        return true
    }

    /// Remove an app to the root, immediately after its former folder.
    @discardableResult
    func removeAppFromFolder(appID: String, folderID: String) -> Bool {
        removeAppsFromFolder([appID], folderID: folderID)
    }

    /// Place selected members beside their folder on the root grid, preserving
    /// the order they had inside the folder.
    @discardableResult
    func removeAppsFromFolder(_ appIDs: [String], folderID: String) -> Bool {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }) else { return false }
        let selected = Set(appIDs)
        let removed = folders[folderIndex].appIDs.filter { selected.contains($0) }
        guard !removed.isEmpty else { return false }
        let removedSet = Set(removed)

        let folderRootIndex = itemOrderIDs.firstIndex(of: folderID)
            ?? launchpadItems.firstIndex(where: { $0.id == folderID })
            ?? itemOrderIDs.endIndex
        folders[folderIndex].appIDs.removeAll { removedSet.contains($0) }
        itemOrderIDs.removeAll { removedSet.contains($0) }
        if folders[folderIndex].appIDs.isEmpty {
            folders.remove(at: folderIndex)
            itemOrderIDs.removeAll { $0 == folderID }
            itemOrderIDs.insert(contentsOf: removed, at: min(folderRootIndex, itemOrderIDs.endIndex))
            if openedFolderID == folderID { leaveOpenedFolder() }
        } else {
            let currentFolderIndex = itemOrderIDs.firstIndex(of: folderID)
                ?? min(folderRootIndex, itemOrderIDs.endIndex)
            itemOrderIDs.insert(contentsOf: removed, at: min(currentFolderIndex + 1, itemOrderIDs.endIndex))
        }

        commitFolderAndOrderChange()
        return true
    }

    /// Combine two top-level app items into one folder. The target app stays
    /// first, matching the usual Launchpad/iOS folder creation behavior.
    @discardableResult
    func createFolder(draggedAppID: String, targetAppID: String) -> AppFolder? {
        guard allowsUserLayoutEditing,
              draggedAppID != targetAppID,
              launchpadItems.contains(where: { $0.id == draggedAppID && isApp($0) }),
              launchpadItems.contains(where: { $0.id == targetAppID && isApp($0) }) else {
            return nil
        }

        let folder = AppFolder(name: L10n.tr("launchpad.folder"), appIDs: [targetAppID, draggedAppID])
        folders.append(folder)
        let targetIndex = itemOrderIDs.firstIndex(of: targetAppID)
            ?? launchpadItems.firstIndex(where: { $0.id == targetAppID })
            ?? itemOrderIDs.endIndex
        let draggedIndex = itemOrderIDs.firstIndex(of: draggedAppID)
        let insertionIndex = targetIndex - ((draggedIndex ?? targetIndex) < targetIndex ? 1 : 0)
        itemOrderIDs.removeAll { $0 == draggedAppID || $0 == targetAppID }
        itemOrderIDs.insert(folder.id, at: min(max(insertionIndex, 0), itemOrderIDs.endIndex))
        placeHalfScreenFolder(folder, replacing: [targetAppID])
        commitFolderAndOrderChange()
        return folder
    }

    private func commitFolderAndOrderChange(persistOrder: Bool = true) {
        persistFolders()
        if persistOrder {
            persistItemOrder()
        }
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Move a top-level app into an existing folder. Nested folders are not
    /// created; dragging a folder remains a top-level reorder operation.
    func moveAppIntoFolder(appID: String, folderID: String) {
        guard !isSearching,
              launchpadItems.contains(where: { $0.id == appID && isApp($0) }) else { return }
        _ = moveAppToFolder(appID: appID, folderID: folderID)
    }

    // MARK: Presentation

    func beginPresenting() {
        presentation = .presenting
        presentationProgress = 0
        isKeyboardNavigationActive = false
        focusFirstAppOnCurrentPage()
    }

    func markVisible() {
        presentation = .visible
        presentationProgress = 1
    }

    func beginDismissing() {
        presentation = .dismissing
    }

    func markHidden() {
        cancelActiveDrag()
        presentation = .hidden
        presentationProgress = 0
        isKeyboardNavigationActive = false
        leaveOpenedFolder(animateTransition: false)
        isFolderTransitionActive = false
        lastClosedFolderPageOffset = nil
        isDraggingFolderApp = false
        isFolderRemovalTargeted = false
        // Clear search when closed so next open shows full grid.
        if !searchText.isEmpty {
            updateSearch("")
        }
        // Work deliberately deferred by an app launch starts only after the
        // dismissal animation has completed.
        for kind in deferredAutoLayoutKinds {
            scheduleAutoLayoutIfNeeded(kind)
        }
    }

    private func refreshFilteredApps(resetPage: Bool) {
        let matcher = AppSearchMatcher(query: searchText)
        // Pinyin input may contain spaces, apostrophes, hyphens, or other
        // syllable separators; the matcher compacts it before checking metadata.
        let rankedApps = apps.enumerated().compactMap { index, app -> (Int, Int, AppInfo)? in
            let isHidden = hiddenAppIDs.contains(app.id)
            if isHidden && (matcher.isEmpty || !showHiddenAppsInSearch) {
                return nil
            }

            guard !matcher.isEmpty else { return (0, index, app) }
            guard let rank = matcher.rank(app.searchTarget, note: note(for: app.id)) else {
                return nil
            }
            return (rank.rawValue, index, app)
        }
        filteredApps = rankedApps
            .sorted { lhs, rhs in
                lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
            }
            .map(\.2)

        if resetPage {
            pageOffset = 0
            targetPage = 0
            pageVelocity = 0
        } else {
            let lastPage = Double(max(pageCount - 1, 0))
            pageOffset = min(pageOffset, lastPage)
            targetPage = min(targetPage, lastPage)
        }
        keyboardFocusID = activeDisplayItems.first?.id
    }

    private func persistHiddenApps() {
        persistLayout()
    }

    private func persistApplicationSources() {
        UserDefaults.standard.set(customApplicationSourcePaths, forKey: LaunchpadPersistence.customSourcesKey)
    }

    private func isApp(_ item: LaunchpadItem) -> Bool {
        if case .app = item { return true }
        return false
    }

    private func knownApps() -> [LaunchpadKnownApp] {
        apps.map {
            LaunchpadKnownApp(
                id: $0.id,
                bundleIdentifier: $0.bundleIdentifier,
                name: $0.name,
                path: $0.url.standardizedFileURL.path
            )
        }
    }

    private func adoptPersistedLayout() {
        let layout = LaunchpadPreferenceStore.readLayout(domain: Self.preferenceDomain)
        LaunchpadPreferenceStore.writeThroughToStandardDefaults(layout)
        itemOrderIDs = layout.itemOrder
        hiddenAppIDs = Set(layout.hiddenIDs)
        folders = (try? LaunchpadPreferenceStore.decodeFolders(layout.foldersData)) ?? []
        paginationType = layout.paginationType
        customPages = decodeCustomPages(
            from: layout.pagesData,
            paginationType: paginationType,
            order: itemOrderIDs
        )
        if let halfScreenData = UserDefaults.standard.data(forKey: HalfScreenPagination.pagesKey),
           let savedHalfScreenPages = try? HalfScreenPagination.decode(halfScreenData) {
            halfScreenPages = savedHalfScreenPages
        }
    }

    private func decodeCustomPages(
        from pagesData: Data?,
        paginationType: LaunchpadLayoutPaginationType,
        order: [String]
    ) -> [LaunchpadCustomPage] {
        if let pagesData,
           let decoded = try? LaunchpadPreferenceStore.decodePages(pagesData) {
            return decoded
        }
        guard paginationType == .customPages else { return [] }
        return LaunchpadCustomPageReconciler.chunkItems(
            order,
            capacity: fullscreenRootPageCapacity(itemCount: order.count)
        )
    }

    private func writeLayoutBackupFailOpen() {
        do {
            try LaunchpadPreferenceStore.writeLayoutBackup(
                domain: Self.preferenceDomain,
                document: exportLayout(includeCatalog: true, includePaths: true)
            )
        } catch {
            layoutLogger.warning("layout.backup.failed \(error.localizedDescription, privacy: .public)")
        }
    }

    private func cancelActiveDrag() {
        if isDragSessionActive {
            endDragSession(committed: false)
        }
        isDraggingFolderApp = false
        isFolderRemovalTargeted = false
        dragGeneration += 1
    }

    private func reconcileLaunchpadItems(persist: Bool = true) {
        guard !apps.isEmpty else { return }
        let result = LaunchpadLayoutReconciler.reconcile(
            apps: knownApps(),
            folders: folders,
            order: itemOrderIDs,
            hidden: hiddenAppIDs
        )
        folders = result.folders
        if isHalfScreenMode {
            reconcileHalfScreenPages(with: result.order)
        }
        if paginationType == .customPages {
            reconcileCustomPages(with: result.order)
        } else {
            itemOrderIDs = result.order
        }
        if persist {
            persistLayout()
        }
        rebuildLaunchpadItems()
    }

    private func clampPageOffsetToCatalogBounds() {
        if usesVerticalGrid {
            setVerticalOffset(pageOffset)
            return
        }
        let lastPage = Double(max(pageCount - 1, 0))
        if pageOffset > lastPage || targetPage > lastPage {
            pageOffset = min(max(pageOffset, 0), lastPage)
            targetPage = min(max(targetPage, 0), lastPage)
            pageVelocity = 0
            ensureKeyboardFocus(onPage: Int(targetPage))
        }
    }

    private func rebuildLaunchpadItems() {
        launchpadItems = itemOrderIDs.compactMap { item(withID: $0) }
        clampPageOffsetToCatalogBounds()
    }

    private func persistLayout() {
        // An empty catalog is the first-scan window, not a real layout. Persisting
        // a reconcile of `apps = []` would write an empty grid over a live import.
        guard !apps.isEmpty else { return }
        guard let foldersData = try? LaunchpadPreferenceStore.encodeFolders(folders) else { return }
        let pagesData = paginationType == .customPages
            ? try? LaunchpadPreferenceStore.encodePages(customPages)
            : nil
        LaunchpadPreferenceStore.writeLayout(
            domain: Self.preferenceDomain,
            LaunchpadPersistedLayout(
                itemOrder: itemOrderIDs,
                foldersData: foldersData,
                hiddenIDs: hiddenAppIDs.sorted(),
                paginationType: paginationType,
                pagesData: pagesData
            )
        )
        if !halfScreenPages.isEmpty {
            persistHalfScreenPages()
        }
    }

    private func persistFolders() {
        persistLayout()
    }

    private func persistItemOrder() {
        persistLayout()
    }

    /// Materialize one automatic layout away from the main actor. The generation
    /// check makes cancellation race-safe when catalog metadata changes while a
    /// localized comparison sort is still running.
    private func scheduleAutoLayoutIfNeeded(_ kind: LaunchpadAutoLayoutKind) {
        guard autoLayoutItemsByKind[kind] == nil || deferredAutoLayoutKinds.contains(kind),
              autoLayoutTasks[kind] == nil,
              !apps.isEmpty else { return }
        if kind == .iconColor,
           apps.contains(where: { !hiddenAppIDs.contains($0.id) && iconColorByAppID[$0.id] == nil }) {
            ensureIconColors()
            return
        }

        let generation = autoLayoutGeneration[kind, default: 0]
        let catalog = apps
        let hidden = hiddenAppIDs
        let launchDates = recentLaunchDates
        let colors = iconColorByAppID
        autoLayoutTasks[kind] = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> [String]? in
                guard !Task.isCancelled else { return nil }
                let visible = catalog.filter { !hidden.contains($0.id) }
                guard !Task.isCancelled else { return nil }
                let sortable = visible.map { app in
                    let lastUsedAt: Date?
                    switch (launchDates[app.id], app.lastUsedAt) {
                    case let (recorded?, spotlight?): lastUsedAt = max(recorded, spotlight)
                    case let (recorded?, nil): lastUsedAt = recorded
                    case let (nil, spotlight?): lastUsedAt = spotlight
                    case (nil, nil): lastUsedAt = nil
                    }
                    return LaunchpadAutoLayoutApp(
                        id: app.id,
                        name: app.name,
                        path: app.url.path,
                        lastUsedAt: lastUsedAt,
                        installedAt: app.installedAt,
                        color: colors[app.id]
                    )
                }
                guard !Task.isCancelled else { return nil }
                let ids = LaunchpadAutoLayoutSorter.sortedIDs(
                    sortable,
                    kind: kind,
                    cancellationCheck: { Task.isCancelled }
                )
                return Task.isCancelled ? nil : ids
            }
            let sortedIDs = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, !Task.isCancelled, let sortedIDs else { return }
            guard self.autoLayoutGeneration[kind, default: 0] == generation else { return }
            self.autoLayoutTasks[kind] = nil
            self.deferredAutoLayoutKinds.remove(kind)
            let currentByID = Dictionary(uniqueKeysWithValues: self.apps.map { ($0.id, $0) })
            self.autoLayoutItemsByKind[kind] = sortedIDs.compactMap { id in
                currentByID[id].map(LaunchpadItem.app)
            }
            if self.layoutMode == .auto(kind), self.isPresented {
                // The cache itself is intentionally not @Published: send one
                // invalidation only when the complete replacement is ready.
                self.objectWillChange.send()
                // The grid is rendered by MTKView rather than SwiftUI. Wake it
                // at the same time so the newly sorted order is visible now,
                // without waiting for an unrelated input or display event.
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            }
        }
    }

    private func invalidateAutoLayouts(
        _ kinds: Set<LaunchpadAutoLayoutKind>,
        keepStaleCache: Bool = false,
        scheduleCurrent: Bool = true
    ) {
        for kind in kinds {
            autoLayoutGeneration[kind, default: 0] &+= 1
            autoLayoutTasks.removeValue(forKey: kind)?.cancel()
            if keepStaleCache {
                deferredAutoLayoutKinds.insert(kind)
            } else {
                autoLayoutItemsByKind.removeValue(forKey: kind)
                deferredAutoLayoutKinds.remove(kind)
            }
        }
        if scheduleCurrent,
           case .auto(let currentKind) = layoutMode,
           kinds.contains(currentKind) {
            scheduleAutoLayoutIfNeeded(currentKind)
        }
    }

    /// Determine which ordering keys changed. Metadata that only affects search
    /// still refreshes cached AppInfo payloads but performs no automatic sort.
    private func autoLayoutsAffectedByCatalogChange(
        from previous: [AppInfo],
        to current: [AppInfo]
    ) -> Set<LaunchpadAutoLayoutKind> {
        let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let currentByID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        guard Set(previousByID.keys) == Set(currentByID.keys) else {
            return Set(LaunchpadAutoLayoutKind.allCases)
        }

        var affected: Set<LaunchpadAutoLayoutKind> = []
        for (id, app) in currentByID {
            guard let old = previousByID[id] else {
                return Set(LaunchpadAutoLayoutKind.allCases)
            }
            // Every mode falls back to name/path for deterministic ties.
            if old.name != app.name || old.url.path != app.url.path {
                return Set(LaunchpadAutoLayoutKind.allCases)
            }
            if old.lastUsedAt != app.lastUsedAt {
                affected.insert(.recentlyUsed)
            }
            if old.installedAt != app.installedAt {
                affected.formUnion([.installDateAscending, .installDateDescending])
            }
        }
        return affected
    }

    /// Preserve every cached order while replacing its AppInfo payload with the
    /// newest scan result. This is O(n) and performs no comparisons or sorting.
    private func rebindAutoLayoutItemsToCurrentCatalog() {
        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        var reboundByKind: [LaunchpadAutoLayoutKind: [LaunchpadItem]] = [:]
        reboundByKind.reserveCapacity(autoLayoutItemsByKind.count)
        for (kind, items) in autoLayoutItemsByKind {
            let rebound = items.compactMap { item -> LaunchpadItem? in
                guard let app = byID[item.id] else { return nil }
                return .app(app)
            }
            reboundByKind[kind] = rebound
        }
        autoLayoutItemsByKind = reboundByKind
    }

    private func rebuildAutoLayoutFallbackItems() {
        autoLayoutFallbackItems = apps
            .filter { !hiddenAppIDs.contains($0.id) }
            .map(LaunchpadItem.app)
    }

    private func invalidateAllAutoLayouts() {
        // Materialize the unsorted placeholder once as part of the mutation;
        // getters remain allocation-free while the detached sort is pending.
        rebuildAutoLayoutFallbackItems()
        invalidateAutoLayouts(Set(LaunchpadAutoLayoutKind.allCases))
    }

    private func persistLayoutMode() {
        UserDefaults.standard.set(layoutMode.storageValue, forKey: LaunchpadPersistence.layoutModeKey)
    }

    private func persistRecentLaunches() {
        let payload = recentLaunchDates.mapValues(\.timeIntervalSince1970)
        UserDefaults.standard.set(payload, forKey: LaunchpadPersistence.recentLaunchDatesKey)
    }

    private func ensureIconColors() {
        guard iconColorTask == nil else { return }
        let missing = apps.filter { !hiddenAppIDs.contains($0.id) && iconColorByAppID[$0.id] == nil }
        guard !missing.isEmpty else { return }
        let snapshot = missing.map { (id: $0.id, url: $0.url) }
        iconColorTask = Task { [weak self] in
            let samples = await Task.detached(priority: .userInitiated) {
                snapshot.map { item in
                    (item.id, IconColorAnalyzer.sample(url: item.url))
                }
            }.value
            guard let self else { return }
            self.iconColorTask = nil
            for (id, color) in samples {
                self.iconColorByAppID[id] = color
            }
            self.invalidateAutoLayouts([.iconColor])
        }
    }

    private var layoutProfilesDirectory: URL {
        LaunchpadLayoutProfileStore.layoutsDirectory(domain: Self.preferenceDomain)
    }

    private func snapshotActiveLayoutProfile() throws {
        try LaunchpadLayoutProfileStore.writeDocument(
            exportLayout(),
            in: layoutProfilesDirectory,
            profileID: activeLayoutProfileID
        )
    }

    private func persistLayoutProfileIndex() throws {
        try LaunchpadLayoutProfileStore.saveIndex(
            LaunchpadLayoutProfileIndex(
                activeID: activeLayoutProfileID,
                profiles: layoutProfiles
            ),
            in: layoutProfilesDirectory
        )
    }

}
