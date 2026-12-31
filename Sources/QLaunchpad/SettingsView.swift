import AppKit
import QLaunchpadCore
import SwiftUI
import UniformTypeIdentifiers

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case appearance
    case layout
    case shortcuts
    case applications
    case about

    var id: Self { self }

    var title: String { L10n.tr("settings.tab.\(rawValue)") }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .layout: "square.grid.3x3"
        case .shortcuts: "keyboard"
        case .applications: "square.grid.2x2"
        case .about: "info.circle"
        }
    }
}

private extension LaunchpadPanelMode {
    var localizedTitle: String {
        switch self {
        case .fullscreen: L10n.tr("panel.mode.fullscreen")
        case .halfScreen: L10n.tr("panel.mode.half-screen")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var language = LocalizationManager.shared
    @State private var selection: SettingsTab = .general

    var body: some View {
        HStack(spacing: 0) {
            List(SettingsTab.allCases, selection: $selection) { tab in
                Label(tab.title, systemImage: tab.symbol)
                    .tag(tab)
                    .font(.body.weight(.medium))
                    .padding(.vertical, 5)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .top) {
                Color.clear.frame(height: 28)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
            .frame(width: 175)

            Divider()

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: selection.symbol)
                        .foregroundStyle(.secondary)
                    Text(selection.title)
                        .font(.headline)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 38)

                Divider()

                Group {
                    switch selection {
                    case .general:
                        GeneralSettingsView(store: store)
                    case .appearance:
                        AppearanceSettingsView(store: store)
                    case .layout:
                        LayoutSettingsView(store: store)
                    case .shortcuts:
                        ShortcutsSettingsView()
                    case .applications:
                        ApplicationSettingsView(store: store)
                    case .about:
                        AboutSettingsView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 580, minHeight: 560)
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.locale, language.locale)
    }
}

// MARK: - 1. 通用 (General)

private struct GeneralSettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var language = LocalizationManager.shared
    @ObservedObject private var iconManager = QLaunchpadSelfIconManager.shared
    @AppStorage(QLaunchpadPreferences.showMenuBarIconKey)
    private var showMenuBarIcon = QLaunchpadPreferences.defaultShowMenuBarIcon
    @AppStorage(QLaunchpadPreferences.showDockIconKey)
    private var showDockIcon = QLaunchpadPreferences.defaultShowDockIcon
    @AppStorage(HalfScreenPanelMetrics.automaticSizeKey) private var automaticPanelSize = true
    @AppStorage(HalfScreenPreferences.canvasKey) private var halfScreenCanvas = false
    @State private var launchAtLogin = false
    @State private var launchAtLoginNeedsApproval = false
    @State private var didClearCache = false

    var body: some View {
        Form {
            Section(L10n.tr("settings.section.language")) {
                Picker(selection: $language.selection) {
                    ForEach(AppLanguage.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                } label: {
                    SettingsRowLabel(
                        title: L10n.tr("settings.language"),
                        detail: language.selection == .system
                            ? L10n.tr("settings.language.following", language.effectiveLanguage.displayName)
                            : nil
                    )
                }
            }

            Section(L10n.tr("settings.section.panel")) {
                Picker(selection: Binding(
                    get: { store.panelMode },
                    set: { store.setPanelMode($0) }
                )) {
                    ForEach(LaunchpadPanelMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                } label: {
                    SettingsRowLabel(
                        title: L10n.tr("settings.panel.mode"),
                        detail: L10n.tr("settings.panel.mode.detail")
                    )
                }

                if store.panelMode.isHalfScreen {
                    Toggle(L10n.tr("settings.panel.automatic"), isOn: $automaticPanelSize)
                        .toggleStyle(.switch)
                        .onChange(of: automaticPanelSize) { _, _ in post(.qlaunchpadHalfScreenGeometryChanged) }
                    if !automaticPanelSize {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L10n.tr("settings.panel.width"))
                                Spacer()
                                Text("\(Int((store.halfScreenWidthFraction * 100).rounded()))%")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.halfScreenWidthFraction) },
                                    set: { store.setHalfScreenWidthFraction(CGFloat($0)) }
                                ),
                                in: Double(HalfScreenPanelMetrics.minimumWidthFraction)...Double(HalfScreenPanelMetrics.maximumWidthFraction)
                            )
                            settingsCaption(L10n.tr("settings.panel.width.detail"))
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L10n.tr("settings.panel.height"))
                                Spacer()
                                Text("\(Int((store.halfScreenHeightFraction * 100).rounded()))%")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.halfScreenHeightFraction) },
                                    set: { store.setHalfScreenHeightFraction(CGFloat($0)) }
                                ),
                                in: Double(HalfScreenPanelMetrics.minimumHeightFraction)...Double(HalfScreenPanelMetrics.maximumHeightFraction)
                            )
                            settingsCaption(L10n.tr("settings.panel.height.detail"))
                        }
                    }
                    Toggle(L10n.tr("grid.infiniteCanvas"), isOn: $halfScreenCanvas)
                        .toggleStyle(.switch)
                        .onChange(of: halfScreenCanvas) { _, _ in post(.qlaunchpadGridLayoutChanged) }
                    if !halfScreenCanvas {
                        SettingsActionRow(
                            title: L10n.tr("settings.panel.grid.columns"),
                            detail: L10n.tr("settings.panel.grid.detail")
                        ) {
                            Stepper(
                                "\(store.halfScreenGridConfiguration.columns)",
                                value: Binding(
                                    get: { store.halfScreenGridConfiguration.columns },
                                    set: { store.setHalfScreenGridColumns($0) }
                                ),
                                in: HalfScreenGridConfiguration.minimumColumns...HalfScreenGridConfiguration.maximumColumns
                            )
                            .labelsHidden()
                            .frame(width: 90)
                        }

                        SettingsActionRow(
                            title: L10n.tr("settings.panel.grid.rows"),
                            detail: L10n.tr("settings.panel.grid.detail")
                        ) {
                            Stepper(
                                "\(store.halfScreenGridConfiguration.rows)",
                                value: Binding(
                                    get: { store.halfScreenGridConfiguration.rows },
                                    set: { store.setHalfScreenGridRows($0) }
                                ),
                                in: HalfScreenGridConfiguration.minimumRows...HalfScreenGridConfiguration.maximumRows
                            )
                            .labelsHidden()
                            .frame(width: 90)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L10n.tr("settings.panel.grid.iconSize"))
                                Spacer()
                                Text("\(Int(store.halfScreenGridConfiguration.iconPointSize.rounded())) pt")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.halfScreenGridConfiguration.iconPointSize) },
                                    set: { store.setHalfScreenGridIconPointSize(CGFloat($0)) }
                                ),
                                in: Double(HalfScreenGridConfiguration.minimumIconPointSize)...Double(HalfScreenGridConfiguration.maximumIconPointSize),
                                step: 4
                            )
                            settingsCaption(L10n.tr("settings.panel.grid.detail"))
                        }
                    }
                }
            }

            Section(L10n.tr("settings.section.startup")) {
                SettingsToggleRow(
                    title: L10n.tr("settings.launchAtLogin"),
                    detail: launchAtLoginNeedsApproval
                        ? L10n.tr("settings.launchAtLogin.approval")
                        : L10n.tr("settings.launchAtLogin.detail"),
                    isOn: launchAtLoginBinding
                )

                SettingsToggleRow(
                    title: L10n.tr("settings.dockIcon"),
                    detail: L10n.tr("settings.dockIcon.detail"),
                    isOn: $showDockIcon
                )
                .onChange(of: showDockIcon) { _, _ in post(.qlaunchpadAppearanceChanged) }

                if showDockIcon {
                    SettingsActionRow(
                        title: L10n.tr("settings.appIcon.title"),
                        detail: L10n.tr("settings.appIcon.generalDetail")
                    ) {
                        Picker("", selection: Binding(
                            get: { iconManager.currentPreset },
                            set: { iconManager.applyPreset($0) }
                        )) {
                            ForEach(AppIconPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 140)
                    }
                }

                Toggle(L10n.tr("settings.menuBarIcon"), isOn: $showMenuBarIcon)
                    .toggleStyle(.switch)
                    .onChange(of: showMenuBarIcon) { _, _ in post(.qlaunchpadAppearanceChanged) }
            }

            Section(L10n.tr("settings.section.maintenance")) {
                SettingsActionRow(
                    title: L10n.tr("settings.cache.clear"),
                    detail: L10n.tr("settings.cache.detail")
                ) {
                    Button(L10n.tr("common.clear")) {
                        post(.qlaunchpadCacheClearRequested)
                        didClearCache = true
                    }
                    .buttonStyle(.bordered)
                }
                if didClearCache {
                    Text(L10n.tr("settings.cache.cleared"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshLaunchAtLogin)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLaunchAtLogin()
        }
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { setLaunchAtLogin($0) }
        )
    }

    private func refreshLaunchAtLogin() {
        launchAtLoginNeedsApproval = LaunchAtLogin.needsApproval
        launchAtLogin = LaunchAtLogin.isEnabled || launchAtLoginNeedsApproval
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.setEnabled(enabled)
            refreshLaunchAtLogin()
            if enabled, LaunchAtLogin.needsApproval {
                post(.qlaunchpadDismiss)
                LaunchAtLogin.openSystemSettings()
            }
        } catch {
            refreshLaunchAtLogin()
            presentSettingsAlert(
                title: L10n.tr("error.loginItem.title"),
                message: L10n.tr("error.loginItem.message", error.localizedDescription)
            )
        }
    }
}

// MARK: - 2. 外观与动效 (Appearance & Effects)

private struct AppearanceSettingsView: View {
    @ObservedObject var store: AppStore
    @AppStorage(LaunchpadBackgroundPreferences.modeKey)
    private var backgroundMode = LaunchpadBackgroundMode.defaultMode.rawValue
    @AppStorage(LaunchpadBackgroundPreferences.customImagePathKey)
    private var customBackgroundPath = ""
    @AppStorage(LaunchpadBackgroundPreferences.blurAmountKey)
    private var backgroundBlurAmount = LaunchpadBackgroundPreferences.defaultBlurAmount
    @AppStorage(LaunchpadAnimationStyle.defaultsKey)
    private var presentationAnimationStyle = LaunchpadAnimationStyle.fly.rawValue
    @AppStorage(IconRenderQuality.defaultsKey)
    private var iconRenderQuality = IconRenderQuality.defaultQuality.rawValue

    var body: some View {
        Form {
            Section(L10n.tr("settings.section.background")) {
                Picker(selection: $backgroundMode) {
                    ForEach(LaunchpadBackgroundMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                } label: {
                    SettingsRowLabel(
                        title: L10n.tr("settings.background.mode"),
                        detail: LaunchpadBackgroundMode(rawValue: backgroundMode)?.detail
                    )
                }
                .onChange(of: backgroundMode) { _, _ in post(.qlaunchpadBackgroundChanged) }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.tr("settings.background.blur"))
                        Spacer()
                        Text("\(Int(backgroundBlurAmount.rounded()))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: $backgroundBlurAmount,
                        in: LaunchpadBackgroundPreferences.minimumBlurAmount...LaunchpadBackgroundPreferences.maximumBlurAmount
                    )
                    .onChange(of: backgroundBlurAmount) { _, _ in post(.qlaunchpadBackgroundChanged) }
                    settingsCaption(L10n.tr("settings.background.blur.detail"))
                }

                if LaunchpadBackgroundMode(rawValue: backgroundMode) == .custom {
                    HStack(alignment: .top, spacing: 10) {
                        SettingsRowLabel(
                            title: customBackgroundName,
                            detail: L10n.tr("settings.background.custom.instructions")
                        )
                        Spacer()
                        Button(L10n.tr("common.choose")) {
                            chooseCustomBackground()
                        }
                        .buttonStyle(.bordered)
                    }

                    if customBackgroundPath.isEmpty {
                        Text(L10n.tr("settings.background.custom.missing"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !FileManager.default.fileExists(atPath: customBackgroundPath) {
                        Text(L10n.tr("settings.background.custom.unavailable"))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            Section(L10n.tr("settings.section.animation")) {
                Picker(selection: $presentationAnimationStyle) {
                    ForEach(LaunchpadAnimationStyle.allCases) { style in
                        Text(style.title).tag(style.rawValue)
                    }
                } label: {
                    SettingsRowLabel(
                        title: L10n.tr("settings.animation"),
                        detail: L10n.tr("settings.animation.detail")
                    )
                }
            }

            Section(L10n.tr("settings.section.quality")) {
                Picker(selection: $iconRenderQuality) {
                    ForEach(IconRenderQuality.allCases) { quality in
                        Text(quality.title).tag(quality.rawValue)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("settings.renderQuality"))
                        if store.isApplyingRenderQuality {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(L10n.tr("settings.renderQuality.applying"))
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else if let quality = IconRenderQuality(rawValue: iconRenderQuality) {
                            settingsCaption(quality.detail)
                        }
                    }
                }
                .disabled(store.isApplyingRenderQuality)
                .onChange(of: iconRenderQuality) { _, newValue in
                    UserDefaults.standard.set(newValue, forKey: IconRenderQuality.defaultsKey)
                    post(.qlaunchpadRenderQualityChanged)
                }
            }

            Section(L10n.tr("settings.section.appIcon")) {
                AppIconGalleryView()
            }
        }
        .formStyle(.grouped)
    }

    private var customBackgroundName: String {
        guard !customBackgroundPath.isEmpty else {
            return L10n.tr("settings.background.custom.choose")
        }
        return URL(fileURLWithPath: customBackgroundPath).lastPathComponent
    }

    private func chooseCustomBackground() {
        presentOpenFilePanel(allowedContentTypes: [.image]) { url in
            Self.applyCustomBackground(at: url)
        }
    }

    private static func applyCustomBackground(at url: URL) {
        let modeWasCustom = LaunchpadBackgroundPreferences.mode == .custom
        UserDefaults.standard.set(url.path, forKey: LaunchpadBackgroundPreferences.customImagePathKey)
        UserDefaults.standard.set(LaunchpadBackgroundMode.custom.rawValue, forKey: LaunchpadBackgroundPreferences.modeKey)
        if modeWasCustom {
            post(.qlaunchpadBackgroundChanged)
        }
    }
}

private struct AppIconGalleryView: View {
    @ObservedObject private var iconManager = QLaunchpadSelfIconManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(AppIconPreset.allCases) { preset in
                        AppIconCard(
                            preset: preset,
                            isSelected: iconManager.currentPreset == preset,
                            hasCustomIcon: iconManager.hasCustomIcon,
                            image: iconManager.image(for: preset, isDark: colorScheme == .dark)
                        ) {
                            if preset == .custom && !iconManager.hasCustomIcon {
                                chooseCustomAppIcon()
                            } else {
                                iconManager.applyPreset(preset)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 4)
            }

            HStack(spacing: 10) {
                Button(L10n.tr("settings.appIcon.chooseCustom")) { chooseCustomAppIcon() }
                Button(L10n.tr("settings.appIcon.pasteFromClipboard")) { pasteCustomAppIcon() }
                if iconManager.currentPreset != .default || iconManager.hasCustomIcon {
                    Button(L10n.tr("settings.appIcon.resetDefault")) { iconManager.resetToDefault() }
                }
                Spacer()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Text(L10n.tr("settings.appIcon.hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
    }

    private func chooseCustomAppIcon() {
        presentOpenFilePanel(
            prompt: L10n.tr("common.choose"),
            allowedContentTypes: [.image]
        ) { url in
            _ = iconManager.setCustomIcon(from: url)
        }
    }

    private func pasteCustomAppIcon() {
        let pb = NSPasteboard.general
        if let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let img = images.first {
            _ = iconManager.setCustomIcon(from: img)
            return
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first,
           let img = NSImage(contentsOf: first) {
            _ = iconManager.setCustomIcon(from: img)
            return
        }
        presentSettingsAlert(title: L10n.tr("error.icon.clipboardNoImage"))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      let img = NSImage(contentsOf: url) else { return }
                DispatchQueue.main.async { _ = iconManager.setCustomIcon(from: img) }
            }
            return true
        }
        if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                guard let img = object as? NSImage else { return }
                DispatchQueue.main.async { _ = iconManager.setCustomIcon(from: img) }
            }
            return true
        }
        return false
    }
}

private struct AppIconCard: View {
    let preset: AppIconPreset
    let isSelected: Bool
    let hasCustomIcon: Bool
    let image: NSImage?
    let action: () -> Void

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    if preset == .custom && !hasCustomIcon {
                        cardShape
                            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                            .foregroundStyle(.secondary)
                            .frame(width: 58, height: 58)
                            .background(cardShape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.5)))
                            .overlay(
                                Image(systemName: "photo.badge.plus")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.secondary)
                            )
                    } else if let image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 58, height: 58)
                            .clipShape(cardShape)
                            .shadow(color: Color.black.opacity(0.12), radius: 3, x: 0, y: 1.5)
                    } else {
                        cardShape
                            .fill(Color.gray.opacity(0.2))
                            .frame(width: 58, height: 58)
                    }

                    if isSelected {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(Color.accentColor, lineWidth: 2.5)
                            .frame(width: 64, height: 64)
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white, Color.accentColor)
                                    .shadow(radius: 2)
                                    .offset(x: 4, y: -4)
                            }
                    }
                }
                .frame(width: 66, height: 66)

                Text(preset.title)
                    .font(.caption)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LayoutSettingsView: View {
    @ObservedObject var store: AppStore
    @AppStorage("showLabels") private var showLabels = true
    @AppStorage(AppLabelSize.defaultsKey)
    private var appLabelSize = AppLabelSize.defaultSize.rawValue
    @AppStorage(LaunchpadSearchFieldSize.defaultsKey)
    private var searchFieldSize = LaunchpadSearchFieldSize.defaultSize.rawValue
    @AppStorage(QLaunchpadPreferences.loopPagesKey)
    private var loopPages = QLaunchpadPreferences.defaultLoopPages
    @AppStorage(QLaunchpadPreferences.showDockInLaunchpadKey)
    private var showDockInLaunchpad = QLaunchpadPreferences.defaultShowDockInLaunchpad
    @AppStorage(GridLayoutPreset.defaultsKey)
    private var gridLayoutPreset = GridLayoutPreset.defaultPreset.rawValue
    @AppStorage(IconSizeTier.defaultsKey)
    private var iconSizeTier = IconSizeTier.current.rawValue
    @State private var importStatusMessage: String?

    var body: some View {
        Form {
            Section(L10n.tr("settings.section.gridAndDisplay")) {
                Picker(L10n.tr("settings.layout"), selection: $gridLayoutPreset) {
                    ForEach(GridLayoutPreset.menuGroups.indices, id: \.self) { groupIndex in
                        if groupIndex > 0 {
                            Divider()
                        }
                        ForEach(GridLayoutPreset.menuGroups[groupIndex]) { preset in
                            Text(preset.title).tag(preset.rawValue)
                        }
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: gridLayoutPreset) { _, _ in post(.qlaunchpadGridLayoutChanged) }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.tr("settings.iconSize"))
                        Spacer()
                        Text(IconSizeTier(rawValue: iconSizeTier)?.localizedTitle ?? "")
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(iconSizeTier) },
                            set: { newValue in
                                let target = Int(newValue.rounded())
                                if iconSizeTier != target {
                                    iconSizeTier = target
                                    post(.qlaunchpadGridLayoutChanged)
                                }
                            }
                        ),
                        in: 1...5,
                        step: 1
                    ) {
                        Text(L10n.tr("settings.iconSize"))
                    } minimumValueLabel: {
                        Text("64 pt").font(.caption2).foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Text("192 pt").font(.caption2).foregroundStyle(.secondary)
                    }
                    settingsCaption(L10n.tr("settings.iconSize.detail"))
                }

                Toggle(L10n.tr("settings.showAppNames"), isOn: $showLabels)
                    .toggleStyle(.switch)

                Picker(L10n.tr("settings.appLabelSize"), selection: $appLabelSize) {
                    ForEach(AppLabelSize.allCases) { size in
                        Text(L10n.tr("settings.appLabelSize.\(size.rawValue)")).tag(size.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!showLabels)
                .onChange(of: appLabelSize) { _, _ in
                    post(.qlaunchpadSettingsChanged)
                }

                Picker(L10n.tr("settings.searchFieldSize"), selection: $searchFieldSize) {
                    ForEach(LaunchpadSearchFieldSize.allCases) { size in
                        Text(L10n.tr("settings.searchFieldSize.\(size.rawValue)")).tag(size.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: searchFieldSize) { _, _ in
                    post(.qlaunchpadSettingsChanged)
                }

                SettingsToggleRow(
                    title: L10n.tr("settings.loopPages"),
                    detail: L10n.tr("settings.loopPages.detail"),
                    isOn: $loopPages
                )

                SettingsToggleRow(
                    title: L10n.tr("settings.showDockInLaunchpad"),
                    detail: L10n.tr("settings.showDockInLaunchpad.detail"),
                    isOn: $showDockInLaunchpad
                )
                .onChange(of: showDockInLaunchpad) { _, newValue in
                    store.showSystemDock = newValue
                }
            }

            Section(L10n.tr("settings.section.layoutProfiles")) {
                HStack(spacing: 8) {
                    LayoutProfilePopUp(
                        profiles: store.layoutProfiles,
                        selection: layoutSelectorSelection
                    )
                    .frame(maxWidth: .infinity, minHeight: 22)
                    .disabled(store.isLoading || store.apps.isEmpty)

                    Button(L10n.tr("common.new")) { promptCreateLayoutProfile() }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoading)

                    Button(L10n.tr("common.delete")) { promptDeleteLayoutProfile() }
                        .buttonStyle(.bordered)
                        .disabled(
                            store.isLoading
                                || store.apps.isEmpty
                                || !store.canDeleteActiveLayoutProfile
                        )
                }

                if store.layoutMode.isUser {
                    Picker(
                        L10n.tr("layout.pagination.title"),
                        selection: Binding(
                            get: { store.paginationType },
                            set: { store.setPaginationType($0) }
                        )
                    ) {
                        Text(L10n.tr("layout.pagination.continuous")).tag(LaunchpadLayoutPaginationType.continuous)
                        Text(L10n.tr("layout.pagination.customPages")).tag(LaunchpadLayoutPaginationType.customPages)
                    }
                    .pickerStyle(.segmented)
                }
            }

            Section(L10n.tr("settings.section.importExport")) {
                SettingsActionRow(
                    title: L10n.tr("settings.layoutFile"),
                    detail: L10n.tr("settings.layoutFile.detail")
                ) {
                    Button(L10n.tr("common.export")) { exportLayoutFile() }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoading || store.apps.isEmpty)
                    Button(L10n.tr("common.import")) { importLayoutFile() }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoading || store.apps.isEmpty)
                }

                SettingsActionRow(
                    title: L10n.tr("settings.macosSystemLayout"),
                    detail: L10n.tr("settings.macosSystemLayout.detail")
                ) {
                    Button(L10n.tr("common.importPlain")) { importMacOSSystemLayout() }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoading || store.apps.isEmpty)
                }

                if let importStatusMessage {
                    Text(importStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var layoutSelectorSelection: Binding<String> {
        Binding(
            get: { store.layoutSelectorID },
            set: { newID in
                do {
                    try store.selectLayoutSelector(newID)
                } catch {
                    presentSettingsAlert(title: L10n.tr("error.layout.switch"), message: profileErrorMessage(error))
                }
            }
        )
    }

    private var layoutBackupDirectoryLabel: String {
        let domain = Bundle.main.bundleIdentifier ?? (kCFPreferencesCurrentApplication as String)
        let folderName = LaunchpadPreferenceStore.layoutBackupFileURL(domain: domain)
            .deletingLastPathComponent()
            .lastPathComponent
        return L10n.tr("settings.appSupportPath", folderName)
    }

    private func promptCreateLayoutProfile() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))

        let field = NSTextField(string: suggestedNewLayoutName())
        field.placeholderString = L10n.tr("layout.name")
        field.frame = NSRect(x: 0, y: 32, width: 260, height: 24)
        field.isEditable = true
        field.bezelStyle = .roundedBezel
        container.addSubview(field)

        let segmented = NSSegmentedControl(
            labels: [
                L10n.tr("layout.pagination.continuous"),
                L10n.tr("layout.pagination.customPages")
            ],
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        segmented.selectedSegment = store.paginationType == .customPages ? 1 : 0
        segmented.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        container.addSubview(segmented)

        presentConfirmationAlert(
            title: L10n.tr("layout.create.title"),
            message: L10n.tr("layout.create.detail"),
            confirmTitle: L10n.tr("common.create"),
            accessoryView: container
        ) {
            do {
                let pagination: LaunchpadLayoutPaginationType = segmented.selectedSegment == 1 ? .customPages : .continuous
                try self.store.createLayoutProfile(named: field.stringValue, paginationType: pagination)
            } catch {
                presentSettingsAlert(title: L10n.tr("error.layout.create"), message: self.profileErrorMessage(error))
            }
        }
        DispatchQueue.main.async {
            field.currentEditor()?.selectAll(nil)
        }
    }

    private func promptDeleteLayoutProfile() {
        guard store.canDeleteActiveLayoutProfile else { return }
        presentConfirmationAlert(
            title: L10n.tr("layout.delete.title", localizedProfileName(id: store.activeLayoutProfileID, name: store.activeLayoutProfileName)),
            message: L10n.tr("layout.delete.detail"),
            confirmTitle: L10n.tr("common.delete")
        ) {
            do {
                try self.store.deleteLayoutProfile(self.store.activeLayoutProfileID)
            } catch {
                presentSettingsAlert(title: L10n.tr("error.layout.delete"), message: self.profileErrorMessage(error))
            }
        }
    }

    private func profileErrorMessage(_ error: Error) -> String {
        if let error = error as? LaunchpadLayoutProfileError {
            return L10n.profileError(error)
        }
        return layoutErrorMessage(error)
    }

    private func localizedProfileName(id: String, name: String) -> String {
        id == LaunchpadLayoutProfileStore.defaultProfileID ? L10n.tr("layout.profile.default") : name
    }

    private func suggestedNewLayoutName() -> String {
        let base = L10n.tr("layout.profile.new")
        let taken = Set(store.layoutProfiles.map(\.name))
        guard taken.contains(base) else { return base }
        var index = 2
        while taken.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    private func exportLayoutFile() {
        guard !store.isLoading, !store.apps.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = L10n.tr("layout.export.title")
        panel.nameFieldStringValue = "QLaunch-layout.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        presentSettingsFilePanel(panel) { url in
            guard let url else { return }
            do {
                let data = try LaunchpadLayoutDocument.makeEncoder(pretty: true).encode(store.exportLayout())
                try data.write(to: url, options: .atomic)
            } catch {
                presentSettingsAlert(title: L10n.tr("error.layout.export"), message: layoutErrorMessage(error))
            }
        }
    }

    private func importLayoutFile() {
        guard !store.isLoading, !store.apps.isEmpty else { return }
        importStatusMessage = nil
        presentOpenFilePanel(
            title: L10n.tr("layout.import.title"),
            prompt: L10n.tr("common.open"),
            allowedContentTypes: [.json]
        ) { url in
            do {
                let data = try Data(contentsOf: url)
                try LaunchpadLayoutImporter.validateJSONSize(data)
                let document = try LaunchpadLayoutDocument.decode(from: data)
                try LaunchpadLayoutImporter.validate(document)
                confirmAndApplyImport(
                    document,
                    confirmTitleKey: "layout.import.confirm.title",
                    confirmDetailKey: "layout.import.confirm.detail",
                    resultKey: "layout.import.result"
                )
            } catch {
                presentSettingsAlert(title: L10n.tr("error.layout.read"), message: layoutErrorMessage(error))
            }
        }
    }

    private func importMacOSSystemLayout() {
        guard !store.isLoading, !store.apps.isEmpty else { return }
        importStatusMessage = nil
        do {
            let document = try MacOSLaunchpadReader.readLayoutDocument()
            confirmAndApplyImport(
                document,
                confirmTitleKey: "layout.importSystem.confirm.title",
                confirmDetailKey: "layout.importSystem.confirm.detail",
                resultKey: "layout.importSystem.result"
            )
        } catch {
            presentSettingsAlert(title: L10n.tr("error.macosLayout.read"), message: layoutErrorMessage(error))
        }
    }

    private func confirmAndApplyImport(
        _ document: LaunchpadLayoutDocument,
        confirmTitleKey: String,
        confirmDetailKey: String,
        resultKey: String
    ) {
        presentConfirmationAlert(
            title: L10n.tr(confirmTitleKey),
            message: L10n.tr(confirmDetailKey, layoutBackupDirectoryLabel),
            confirmTitle: L10n.tr("common.importPlain")
        ) {
            do {
                let report = try self.store.applyLayout(document, mode: .merge)
                self.importStatusMessage = L10n.tr(
                    resultKey,
                    report.importedRootItems,
                    report.skippedUnknown.count,
                    report.appendedLeftover.count
                )
            } catch {
                self.importStatusMessage = nil
                presentSettingsAlert(title: L10n.tr("error.layout.import"), message: layoutErrorMessage(error))
            }
        }
    }
}

// MARK: - 4. 快捷键与手势 (Shortcuts & Gestures)

private struct ShortcutsSettingsView: View {
    @AppStorage(HotCornerPreferences.positionKey)
    private var hotCornerPosition = HotCornerPreferences.defaultPosition.rawValue
    @AppStorage(TrackpadGesturePreferences.enabledKey)
    private var trackpadPinchEnabled = TrackpadGesturePreferences.defaultEnabled
    @AppStorage(TrackpadGesturePreferences.takeOverSystemGestureKey)
    private var trackpadTakeOverEnabled = TrackpadGesturePreferences.defaultTakeOverSystemGesture

    var body: some View {
        Form {
            Section(L10n.tr("settings.section.keyboard")) {
                HotKeyRecorderRow()
                LabeledContent(L10n.tr("settings.keyboard.close"), value: "Esc")
                LabeledContent(L10n.tr("settings.keyboard.select"), value: L10n.tr("settings.keyboard.arrows"))
                LabeledContent(L10n.tr("settings.keyboard.open"), value: "Return")
            }

            Section(L10n.tr("settings.section.hotCorner")) {
                Picker(
                    selection: Binding(
                        get: { HotCornerPosition(rawValue: hotCornerPosition) ?? .none },
                        set: {
                            hotCornerPosition = $0.rawValue
                            post(.qlaunchpadHotCornerChanged)
                        }
                    )
                ) {
                    ForEach(HotCornerPosition.allCases) { corner in
                        Text(corner.title).tag(corner)
                    }
                } label: {
                    SettingsRowLabel(
                        title: L10n.tr("settings.hotCorner.position"),
                        detail: L10n.tr("settings.hotCorner.detail")
                    )
                }
            }

            Section(L10n.tr("settings.section.trackpad")) {
                SettingsToggleRow(
                    title: L10n.tr("settings.trackpadPinch"),
                    detail: L10n.tr("settings.trackpadPinch.detail"),
                    isOn: Binding(
                        get: { trackpadPinchEnabled },
                        set: {
                            trackpadPinchEnabled = $0
                            post(.qlaunchpadTrackpadGestureChanged)
                        }
                    )
                )

                if trackpadPinchEnabled {
                    SettingsToggleRow(
                        title: L10n.tr("settings.trackpadPinch.takeOver"),
                        detail: L10n.tr("settings.trackpadPinch.takeOver.detail"),
                        isOn: Binding(
                            get: { trackpadTakeOverEnabled },
                            set: { setTrackpadTakeOver($0) }
                        )
                    )

                    if TrackpadGesturePreferences.isSystemLaunchpadGestureEnabled {
                        VStack(alignment: .leading, spacing: 8) {
                            noticeRow("exclamationmark.triangle.fill", tint: .orange, key: "settings.trackpadPinch.conflictNotice")

                            HStack(spacing: 8) {
                                Button {
                                    setTrackpadTakeOver(true)
                                } label: {
                                    Label(L10n.tr("settings.trackpadPinch.takeOverAction"), systemImage: "sparkles")
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    TrackpadGesturePreferences.openSystemTrackpadSettings()
                                } label: {
                                    Label(L10n.tr("settings.trackpadPinch.openSettings"), systemImage: "arrow.up.forward.app")
                                }
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    } else {
                        HStack(alignment: .center, spacing: 6) {
                            noticeRow("checkmark.circle.fill", tint: .green, key: "settings.trackpadPinch.takenOverNotice")
                            Spacer()
                            Button(L10n.tr("settings.trackpadPinch.restoreAction")) {
                                setTrackpadTakeOver(false)
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    }

                    noticeRow("info.circle", tint: .blue, key: "settings.trackpadPinch.desktopConflictNotice")
                        .padding(.vertical, 2)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func noticeRow(_ symbol: String, tint: Color, key: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(tint)
            settingsCaption(L10n.tr(key))
        }
    }

    private func setTrackpadTakeOver(_ enabled: Bool) {
        trackpadTakeOverEnabled = enabled
        if enabled {
            _ = TrackpadGesturePreferences.takeOverSystemPinchGesture()
        } else {
            TrackpadGesturePreferences.restoreSystemPinchGesture()
        }
        post(.qlaunchpadTrackpadGestureChanged)
    }
}

// MARK: - 5. 应用管理 (Applications)

private struct MoleVersionProcessResult: Sendable {
    let exitCode: Int32
    let output: String
    let launchError: String?
}

private final class MoleVersionProcessOutputBox: @unchecked Sendable {
    var stdout = Data()
    var stderr = Data()
}

private struct MoleLocalVersionRead: Sendable {
    let executable: String?
    let info: AppUninstallerCore.MoleInstalledInfo?
}

private enum MoleVersionStatus: Equatable {
    case checking(installed: AppUninstallerCore.MoleInstalledInfo?)
    case notInstalled
    case upToDate(installed: AppUninstallerCore.MoleInstalledInfo, latest: String)
    case updateAvailable(installed: AppUninstallerCore.MoleInstalledInfo, latest: String)
    case checkFailed(installed: AppUninstallerCore.MoleInstalledInfo?, reason: String)
    case updating(installed: AppUninstallerCore.MoleInstalledInfo, latest: String)
    case updateFailed(
        installed: AppUninstallerCore.MoleInstalledInfo,
        latest: String,
        reason: String
    )
}

@MainActor
private final class MoleVersionCheckState: ObservableObject {
    static let shared = MoleVersionCheckState()

    @Published private(set) var status: MoleVersionStatus = .checking(installed: nil)
    private var hasChecked = false
    private var task: Task<Void, Never>?
    private var generation: UInt = 0

    private nonisolated static let enrichedPATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    var currentInstalled: AppUninstallerCore.MoleInstalledInfo? {
        switch status {
        case .checking(let installed):
            return installed
        case .notInstalled:
            return nil
        case .upToDate(let installed, _),
             .updateAvailable(let installed, _),
             .updating(let installed, _),
             .updateFailed(let installed, _, _):
            return installed
        case .checkFailed(let installed, _):
            return installed
        }
    }

    func checkIfNeeded() {
        guard !hasChecked else { return }
        checkVersion()
    }

    func checkVersion() {
        if case .updating = status { return }
        hasChecked = true
        let previousInstalled = currentInstalled
        status = .checking(installed: previousInstalled)

        generation &+= 1
        let token = generation
        task?.cancel()

        task = Task { [weak self] in
            let localRead = await Task.detached(priority: .userInitiated) {
                Self.readLocalVersion()
            }.value

            guard let self, !Task.isCancelled, token == self.generation else { return }

            guard let installed = localRead.info else {
                if localRead.executable == nil {
                    self.status = .notInstalled
                } else {
                    self.status = .checkFailed(
                        installed: nil,
                        reason: L10n.tr("settings.apps.mole.error.versionUnreadable")
                    )
                }
                return
            }

            let latest = await Task.detached(priority: .userInitiated) {
                await Self.fetchLatestVersion()
            }.value

            guard !Task.isCancelled, token == self.generation else { return }

            guard let latest else {
                self.status = .checkFailed(
                    installed: installed,
                    reason: L10n.tr("settings.apps.mole.error.remoteUnavailable")
                )
                return
            }

            switch AppUninstallerCore.compareMoleVersions(
                installed: installed.version,
                latest: latest
            ) {
            case .upToDate:
                self.status = .upToDate(installed: installed, latest: latest)
            case .updateAvailable(let newLatest):
                self.status = .updateAvailable(installed: installed, latest: newLatest)
            }
        }
    }

    func update() {
        guard case .updateAvailable(let installed, let latest) = status else { return }
        startUpdate(installed: installed, latest: latest)
    }

    func retryUpdate() {
        guard case .updateFailed(let installed, let latest, _) = status else { return }
        startUpdate(installed: installed, latest: latest)
    }

    private func startUpdate(
        installed: AppUninstallerCore.MoleInstalledInfo,
        latest: String
    ) {
        status = .updating(installed: installed, latest: latest)

        generation &+= 1
        let token = generation
        task?.cancel()

        let notFoundReason = L10n.tr("settings.apps.mole.error.notFound")
        let unreadableReason = L10n.tr("settings.apps.mole.error.versionUnreadable")
        let exitCodeFormat: (Int32) -> String = { code in
            L10n.tr("settings.apps.mole.error.exitCode", Int(code))
        }

        task = Task { [weak self] in
            let localRead = await Task.detached(priority: .userInitiated) {
                Self.readLocalVersion()
            }.value

            guard let self, !Task.isCancelled, token == self.generation else { return }
            guard let executable = localRead.executable else {
                self.status = .updateFailed(
                    installed: installed,
                    latest: latest,
                    reason: notFoundReason
                )
                return
            }

            let result = await Task.detached(priority: .userInitiated) {
                Self.runProcess(executable: executable, arguments: ["update"])
            }.value

            guard !Task.isCancelled, token == self.generation else { return }

            let refreshed = await Task.detached(priority: .userInitiated) {
                Self.readLocalVersion()
            }.value

            guard !Task.isCancelled, token == self.generation else { return }

            let refreshedInfo = refreshed.info ?? localRead.info
            if result.exitCode == 0 {
                guard let refreshedInfo else {
                    self.status = .updateFailed(
                        installed: installed,
                        latest: latest,
                        reason: unreadableReason
                    )
                    return
                }
                switch AppUninstallerCore.compareMoleVersions(
                    installed: refreshedInfo.version,
                    latest: latest
                ) {
                case .upToDate:
                    self.status = .upToDate(installed: refreshedInfo, latest: latest)
                case .updateAvailable(let newLatest):
                    self.status = .updateAvailable(
                        installed: refreshedInfo,
                        latest: newLatest
                    )
                }
            } else {
                let reason = Self.failureReason(
                    exitCode: result.exitCode,
                    result: result,
                    exitCodeFormat: exitCodeFormat
                )
                self.status = .updateFailed(
                    installed: refreshedInfo ?? installed,
                    latest: latest,
                    reason: reason
                )
            }
        }
    }

    private nonisolated static func readLocalVersion() -> MoleLocalVersionRead {
        guard let executable = AppUninstallerCore.findMoleExecutable(
            pathEnvironment: enrichedPATH
        ) else {
            return MoleLocalVersionRead(executable: nil, info: nil)
        }
        let result = runProcess(executable: executable, arguments: ["--version"])
        guard result.launchError == nil,
              let info = AppUninstallerCore.parseInstalledVersion(result.output) else {
            return MoleLocalVersionRead(executable: executable, info: nil)
        }
        return MoleLocalVersionRead(executable: executable, info: info)
    }

    private nonisolated static func runProcess(
        executable: String,
        arguments: [String]
    ) -> MoleVersionProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = enrichedPATH
        environment["HOME"] = NSHomeDirectory()
        environment["TERM"] = "xterm-256color"
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return MoleVersionProcessResult(
                exitCode: -1,
                output: error.localizedDescription,
                launchError: error.localizedDescription
            )
        }

        let box = MoleVersionProcessOutputBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()

        let outString = String(decoding: box.stdout, as: UTF8.self)
        let errString = String(decoding: box.stderr, as: UTF8.self)
        let combined: String
        if errString.isEmpty {
            combined = outString
        } else if outString.isEmpty {
            combined = errString
        } else {
            combined = outString + "\n" + errString
        }

        return MoleVersionProcessResult(
            exitCode: process.terminationStatus,
            output: combined,
            launchError: nil
        )
    }

    private nonisolated static func fetchLatestVersion() async -> String? {
        if let data = await fetchData(
            from: "https://api.github.com/repos/tw93/mole/releases/latest",
            accept: "application/vnd.github+json"
        ), let version = AppUninstallerCore.parseGitHubLatestVersion(from: data) {
            return version
        }
        if let data = await fetchData(
            from: "https://formulae.brew.sh/api/formula/mole.json",
            accept: "application/json"
        ), let version = AppUninstallerCore.parseHomebrewFormulaVersion(from: data) {
            return version
        }
        return nil
    }

    private nonisolated static func fetchData(
        from urlString: String,
        accept: String
    ) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("QLaunch", forHTTPHeaderField: "User-Agent")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private nonisolated static func failureReason(
        exitCode: Int32,
        result: MoleVersionProcessResult,
        exitCodeFormat: (Int32) -> String
    ) -> String {
        if let launchError = result.launchError, !launchError.isEmpty {
            return launchError
        }
        let clean = AppUninstallerCore.stripANSI(result.output)
        let lines = clean
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let last = lines.last {
            return last.count > 200 ? String(last.prefix(200)) + "…" : last
        }
        return exitCodeFormat(exitCode)
    }
}

private struct MoleVersionSectionRow: View {
    @ObservedObject var state: MoleVersionCheckState

    var body: some View {
        SettingsActionRow(
            title: L10n.tr("settings.apps.mole.title"),
            detail: detailText,
            detailColor: detailColor
        ) {
            actions
        }
    }

    private var channelSuffix: String {
        guard let channel = state.currentInstalled?.installChannel, !channel.isEmpty else {
            return ""
        }
        return " · \(channel)"
    }

    private var detailText: String {
        switch state.status {
        case .checking(let installed):
            if let installed {
                return L10n.tr("settings.apps.mole.checkingWithVersion", installed.version)
                    + channelSuffix
            }
            return L10n.tr("settings.apps.mole.checking")
        case .notInstalled:
            return L10n.tr("settings.apps.mole.notInstalled.detail")
        case .upToDate(let installed, _):
            return L10n.tr("settings.apps.mole.upToDate", installed.version) + channelSuffix
        case .updateAvailable(let installed, let latest):
            return L10n.tr(
                "settings.apps.mole.updateAvailable",
                installed.version,
                latest
            ) + channelSuffix
        case .checkFailed(let installed, _):
            if let installed {
                return L10n.tr("settings.apps.mole.checkFailed", installed.version) + channelSuffix
            }
            return L10n.tr("settings.apps.mole.checkFailedNoVersion")
        case .updating:
            return L10n.tr("settings.apps.mole.updating")
        case .updateFailed(_, let latest, let reason):
            return L10n.tr("settings.apps.mole.updateFailed", latest, reason)
        }
    }

    private var detailColor: Color? {
        if case .updateAvailable = state.status { return .accentColor }
        return nil
    }

    @ViewBuilder
    private var actions: some View {
        switch state.status {
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .notInstalled:
            Button(L10n.tr("settings.apps.mole.recheck")) {
                state.checkVersion()
            }
            .buttonStyle(.bordered)
            Button(L10n.tr("settings.apps.mole.website")) {
                if let url = URL(string: "https://mole.fit") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.bordered)
        case .upToDate:
            Button(L10n.tr("settings.apps.mole.checkUpdates")) {
                state.checkVersion()
            }
            .buttonStyle(.bordered)
        case .updateAvailable:
            Button(L10n.tr("settings.apps.mole.update")) {
                state.update()
            }
            .buttonStyle(.borderedProminent)
            Button(L10n.tr("settings.apps.mole.checkUpdates")) {
                state.checkVersion()
            }
            .buttonStyle(.bordered)
        case .checkFailed:
            Button(L10n.tr("settings.apps.mole.retry")) {
                state.checkVersion()
            }
            .buttonStyle(.bordered)
        case .updating:
            ProgressView()
                .controlSize(.small)
            Button(L10n.tr("settings.apps.mole.update")) {}
                .buttonStyle(.borderedProminent)
                .disabled(true)
            Button(L10n.tr("settings.apps.mole.checkUpdates")) {}
                .buttonStyle(.bordered)
                .disabled(true)
        case .updateFailed:
            Button(L10n.tr("settings.apps.mole.retryUpdate")) {
                state.retryUpdate()
            }
            .buttonStyle(.borderedProminent)
            Button(L10n.tr("settings.apps.mole.checkUpdates")) {
                state.checkVersion()
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct ApplicationSettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var moleState = MoleVersionCheckState.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedSource: String?
    @State private var customIconRevision: UInt64 = 0

    var body: some View {
        Form {
            Section {
                LabeledContent(L10n.tr("settings.apps.count"), value: "\(store.apps.count)")
            }

            Section {
                MoleVersionSectionRow(state: moleState)
            }

            Section(L10n.tr("settings.apps.sources")) {
                ApplicationSourceList(
                    items: sourceItems,
                    selection: $selectedSource,
                    isLoading: store.isLoading,
                    onAdd: addSource,
                    onRemove: removeSelectedSource,
                    onRescan: { store.load(force: true) },
                    onReveal: revealSource
                )
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.tr("settings.apps.hidden")) {
                Toggle(L10n.tr("settings.apps.showHidden"), isOn: $store.showHiddenAppsInSearch)
            }

            Section {
                if store.hiddenApps.isEmpty {
                    emptySection("settings.apps.empty", hintKey: "settings.apps.hideHint")
                } else {
                    ForEach(store.hiddenApps) { app in
                        appRow(
                            image: AppIconSource.shared.image(
                                for: app,
                                size: 64,
                                appearance: NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
                            ),
                            app: app,
                            actionTitle: L10n.tr("settings.apps.unhide")
                        ) { store.unhide(app) }
                    }
                }
            }

            Section(L10n.tr("settings.apps.customIcons")) {
                SettingsActionRow(
                    title: L10n.tr("settings.apps.customIcons.title"),
                    detail: L10n.tr("settings.apps.customIcons.detail")
                ) {
                    Button(L10n.tr("settings.apps.customIcons.openFolder")) {
                        let url = CustomIconStore.shared.customIconsDirectoryURL
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
                    }
                    .buttonStyle(.bordered)
                    if !customIconApps.isEmpty {
                        Button(L10n.tr("settings.apps.customIcons.resetAll")) {
                            CustomIconStore.shared.resetAllCustomIcons()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            Section {
                if customIconApps.isEmpty {
                    emptySection("settings.apps.customIcons.empty", hintKey: "settings.apps.customIcons.hint")
                } else {
                    ForEach(customIconApps) { app in
                        appRow(
                            image: AppIconSource.shared.image(
                                for: app,
                                size: 64,
                                appearance: NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
                            ),
                            app: app,
                            actionTitle: L10n.tr("context.resetIcon")
                        ) { CustomIconStore.shared.resetCustomIcon(for: app) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            moleState.checkIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .qlaunchpadCustomIconsChanged)) { _ in
            customIconRevision &+= 1
        }
    }

    private func emptySection(_ titleKey: String, hintKey: String) -> some View {
        VStack(spacing: 5) {
            Text(L10n.tr(titleKey)).font(.body.weight(.medium))
            Text(L10n.tr(hintKey)).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 90)
    }

    private func appRow(
        image: NSImage,
        app: AppInfo,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.body.weight(.medium))
                Text(app.url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(actionTitle, action: action).buttonStyle(.borderless)
        }
        .frame(minHeight: 44)
    }

    private var sourceItems: [ApplicationSourceItem] {
        ApplicationSourceItem.systemDefaults() + ApplicationSourceItem.custom(
            paths: store.customApplicationSourcePaths
        )
    }

    private var customIconApps: [AppInfo] {
        _ = customIconRevision
        let keys = CustomIconStore.shared.customizedKeys()
        guard !keys.isEmpty else { return [] }
        return store.apps.filter { app in
            keys.contains(app.id) || keys.contains(app.bundleIdentifier)
        }
    }

    private func addSource() {
        presentOpenFilePanel(
            title: L10n.tr("panel.chooseAppFolder"),
            prompt: L10n.tr("common.add"),
            canChooseFiles: false,
            canChooseDirectories: true
        ) { url in
            store.addApplicationSource(url)
            selectedSource = url.standardizedFileURL.path
        }
    }

    private func removeSelectedSource() {
        guard let selectedSource,
              sourceItems.first(where: { $0.id == selectedSource })?.isRemovable == true,
              let index = store.customApplicationSourcePaths.firstIndex(of: selectedSource) else { return }
        store.removeApplicationSource(at: IndexSet(integer: index))
        self.selectedSource = nil
    }

    private func revealSource(_ item: ApplicationSourceItem) {
        let url = URL(fileURLWithPath: item.iconPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSSound.beep()
            return
        }
        post(.qlaunchpadDismiss)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

// MARK: - 6. 关于 (About)

private struct AboutLinkItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let url: String
    let resourceName: String
    let systemFallback: String
    let tint: Color

    init(_ id: String, _ title: String, _ subtitle: String, _ url: String, _ resourceName: String, _ systemFallback: String, _ tint: Color) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.url = url
        self.resourceName = resourceName
        self.systemFallback = systemFallback
        self.tint = tint
    }
}

/// 关于页（版本、检查更新、作者与社区链接、版权）。
private struct AboutSettingsView: View {
    @ObservedObject private var updater = Updater.shared
    @ObservedObject private var iconManager = QLaunchpadSelfIconManager.shared
    @Environment(\.colorScheme) private var colorScheme

    private static let githubURL = "https://github.com/qzrzz/QLaunch"
    private static let myGithubURL = "https://github.com/BiKing567/QLaunch"
    private static let emailAddress = "biking567@biking567.top"
    private static let communityLinks: [AboutLinkItem] = [
        AboutLinkItem("xiaohongshu", L10n.tr("about.xiaohongshu"), "ML", "https://xhslink.cn/o/5gJIISqUXw2", "RemixXiaohongshu", "book.fill", .red),
        AboutLinkItem("bilibili", L10n.tr("about.bilibili"), "BiKing567", "https://space.bilibili.com/434571339", "RemixBilibili", "play.tv.fill", .cyan),
        AboutLinkItem("email", "Email", emailAddress, "mailto:\(emailAddress)", "RemixEmail", "envelope.fill", .teal)
    ]

    private var versionLabel: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(short) (\(build))"
    }

    private var appIcon: NSImage {
        iconManager.image(for: iconManager.currentPreset, isDark: colorScheme == .dark) ?? iconManager.defaultAppIcon
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                hero
                versionCard
                authorAndCommunityCard
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var hero: some View {
        VStack(spacing: 14) {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: Color.black.opacity(0.12), radius: 4, x: 0, y: 2)

            Text("QLaunch").font(.title.weight(.bold))

            Text(L10n.tr("about.tagline"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    private var versionCard: some View {
        aboutCard(header: L10n.tr("about.updates")) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.purple)
                        .frame(width: 22)

                    Text(versionLabel).font(.body).textSelection(.enabled)

                    Spacer(minLength: 12)

                    Button(L10n.tr("about.checkUpdates")) {
                        if NSEvent.modifierFlags.contains(.option) {
                            updater.simulateUpdateAvailableForTesting()
                        } else {
                            updater.checkForUpdates()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!updater.isCheckEnabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                aboutDivider()

                HStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.blue)
                        .frame(width: 22)

                    SettingsRowLabel(
                        title: L10n.tr("about.autoUpdates"),
                        detail: L10n.tr("about.autoUpdates.detail")
                    )

                    Spacer(minLength: 12)

                    Toggle(L10n.tr("about.autoUpdates"), isOn: $updater.automaticallyChecksForUpdates)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
        }
    }

    private var authorAndCommunityCard: some View {
        aboutCard(header: L10n.tr("about.authorCommunity")) {
            VStack(spacing: 0) {
                aboutRow(
                    icon: templateIcon("RemixGithub", systemFallback: "chevron.left.forwardslash.chevron.right", tint: .primary),
                    title: "Github",
                    subtitle: "qzrzz/QLaunch · BiKing567/QLaunch",
                    trailingSymbol: "chevron.down",
                    helpText: "qzrzz/QLaunch · BiKing567/QLaunch",
                    action: showGithubMenu
                )

                ForEach(Self.communityLinks) { item in
                    aboutDivider()
                    aboutRow(
                        icon: templateIcon(item.resourceName, systemFallback: item.systemFallback, tint: item.tint),
                        title: item.title,
                        subtitle: item.subtitle,
                        trailingSymbol: "arrow.up.right",
                        helpText: L10n.tr("about.openLink", item.url)
                    ) { openURL(item.url) }
                }
            }
        }
    }

    private func showGithubMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionMenuItem(title: L10n.tr("about.github.original")) { [self] in openURL(Self.githubURL) })
        menu.addItem(ActionMenuItem(title: L10n.tr("about.github.my")) { [self] in openURL(Self.myGithubURL) })

        if let event = NSApp.currentEvent,
           let window = NSApp.keyWindow ?? NSApp.mainWindow,
           let view = window.contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func templateIcon(_ resourceName: String, systemFallback: String, tint: Color) -> some View {
        Group {
            if let image = QLaunchpadAppIcon.resourceImage(named: resourceName, template: true, pointSize: 18) {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(tint)
            } else {
                Image(systemName: systemFallback)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 22, height: 22)
    }

    private func aboutRow<Icon: View>(
        icon: Icon,
        title: String,
        subtitle: String,
        trailingSymbol: String,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            icon

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            Button(action: action) {
                Image(systemName: trailingSymbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .frame(width: 28, height: 28)
            .help(helpText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
    }

    private func aboutCard<Content: View>(header: String, @ViewBuilder content: () -> Content) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            Text(header)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            content()
                .background(cardShape.fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(cardShape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))
        }
    }

    private func aboutDivider() -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor).opacity(0.45))
            .frame(height: 1)
            .padding(.leading, 14 + 22 + 12)
    }

    private func openURL(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        post(.qlaunchpadDismiss)
        NSWorkspace.shared.open(url)
    }
}

// MARK: - 7. 通用辅助组件与函数

private func post(_ name: Notification.Name) {
    NotificationCenter.default.post(name: name, object: nil)
}

private func settingsCaption(_ text: String, color: Color = .secondary) -> some View {
    Text(text)
        .font(.caption)
        .foregroundStyle(color)
        .fixedSize(horizontal: false, vertical: true)
}

private struct SettingsRowLabel: View {
    let title: String
    var detail: String? = nil
    var detailColor: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail {
                if let detailColor {
                    settingsCaption(detail, color: detailColor)
                } else {
                    settingsCaption(detail)
                }
            }
        }
    }
}

private struct SettingsToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsRowLabel(title: title, detail: detail)
        }
        .toggleStyle(.switch)
    }
}

private struct SettingsActionRow<Actions: View>: View {
    let title: String
    let detail: String
    var detailColor: Color? = nil
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack {
            SettingsRowLabel(title: title, detail: detail, detailColor: detailColor)
            Spacer()
            actions()
        }
    }
}

private func presentSettingsAlert(title: String, message: String = "") {
    let alert = NSAlert()
    alert.messageText = title
    if !message.isEmpty { alert.informativeText = message }
    alert.addButton(withTitle: L10n.tr("common.ok"))
    presentSettingsAlert(alert)
}

private func presentConfirmationAlert(
    title: String,
    message: String,
    confirmTitle: String,
    cancelTitle: String = L10n.tr("common.cancel"),
    accessoryView: NSView? = nil,
    onConfirm: @escaping () -> Void
) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: confirmTitle)
    alert.addButton(withTitle: cancelTitle)
    alert.accessoryView = accessoryView
    presentSettingsAlert(alert) { response in
        guard response == .alertFirstButtonReturn else { return }
        onConfirm()
    }
}

private func settingsHostWindow() -> NSWindow? {
    if let settings = NSApp.windows.first(where: {
        $0.isVisible && $0.sheetParent == nil && $0.contentView is NSHostingView<SettingsView>
    }) {
        return settings
    }
    if let key = NSApp.keyWindow {
        let root = key.sheetParent ?? key
        if !(root is NSPanel), root.isVisible {
            return root
        }
    }
    if let main = NSApp.mainWindow {
        let root = main.sheetParent ?? main
        if !(root is NSPanel), root.isVisible {
            return root
        }
    }
    return NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil && !($0 is NSPanel) })
}

private func restoreSettingsWindowFocus(_ window: NSWindow?) {
    DispatchQueue.main.async {
        guard let target = window ?? settingsHostWindow(),
              target.isVisible,
              target.attachedSheet == nil else {
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        target.makeKeyAndOrderFront(nil)
    }
}

private func presentSettingsAlert(_ alert: NSAlert, completion: ((NSApplication.ModalResponse) -> Void)? = nil) {
    if let window = settingsHostWindow() {
        presentAlertSheet(alert, on: window, retriesRemaining: 10, completion: completion)
        return
    }
    let response = alert.runModal()
    completion?(response)
    restoreSettingsWindowFocus(nil)
}

private func presentAlertSheet(
    _ alert: NSAlert,
    on window: NSWindow,
    retriesRemaining: Int,
    completion: ((NSApplication.ModalResponse) -> Void)?
) {
    if window.attachedSheet != nil {
        if retriesRemaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                presentAlertSheet(alert, on: window, retriesRemaining: retriesRemaining - 1, completion: completion)
            }
            return
        }
        let response = alert.runModal()
        completion?(response)
        restoreSettingsWindowFocus(window)
        return
    }
    alert.beginSheetModal(for: window) { response in
        alert.window.orderOut(nil)
        DispatchQueue.main.async {
            completion?(response)
            restoreSettingsWindowFocus(window)
        }
    }
}

private func presentOpenFilePanel(
    title: String? = nil,
    prompt: String? = nil,
    allowedContentTypes: [UTType] = [],
    canChooseFiles: Bool = true,
    canChooseDirectories: Bool = false,
    completion: @escaping (URL) -> Void
) {
    let panel = NSOpenPanel()
    if let title { panel.title = title }
    if let prompt { panel.prompt = prompt }
    panel.allowedContentTypes = allowedContentTypes
    panel.canChooseFiles = canChooseFiles
    panel.canChooseDirectories = canChooseDirectories
    panel.allowsMultipleSelection = false
    presentSettingsFilePanel(panel) { url in
        guard let url else { return }
        completion(url)
    }
}

private func presentSettingsFilePanel(_ panel: NSSavePanel, completion: @escaping (URL?) -> Void) {
    if let window = settingsHostWindow() {
        panel.beginSheetModal(for: window) { response in
            let selectedURL = (response == .OK ? panel.url : nil)
            panel.orderOut(nil)
            DispatchQueue.main.async {
                completion(selectedURL)
                restoreSettingsWindowFocus(window)
            }
        }
        return
    }
    panel.level = NSWindow.Level(rawValue: Int(NSWindow.Level.screenSaver.rawValue) + 3)
    let selectedURL = (panel.runModal() == .OK ? panel.url : nil)
    completion(selectedURL)
    restoreSettingsWindowFocus(nil)
}

private func layoutErrorMessage(_ error: Error) -> String {
    if let error = error as? MacOSLaunchpadError {
        return error == .databaseNotFound ? L10n.tr("error.macosLayout.notFound") : error.localizedDescription
    }
    if error is DecodingError {
        return L10n.tr("error.layout.malformed")
    }
    guard let error = error as? LaunchpadLayoutError else {
        return error.localizedDescription
    }
    let key: String = switch error {
    case .invalidKind: "error.layout.invalidKind"
    case .unsupportedSchemaVersion: "error.layout.unsupportedVersion"
    case .malformed(let reason): reason == "application catalog is empty" ? "error.layout.catalogEmpty" : "error.layout.malformed"
    case .limitExceeded(let limit): limit == "json" ? "error.layout.tooLarge" : "error.layout.limitExceeded"
    case .duplicateID: "error.layout.duplicate"
    case .nestedFolder: "error.layout.nestedFolder"
    case .itemHiddenOverlap: "error.layout.hiddenOverlap"
    case .strictUnresolved: "error.layout.unresolved"
    }
    return L10n.tr(key)
}

private struct LayoutProfilePopUp: NSViewRepresentable {
    let profiles: [LaunchpadLayoutProfile]
    @Binding var selection: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.autoenablesItems = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        button.removeAllItems()
        if button.menu == nil {
            button.menu = NSMenu()
        }
        guard let menu = button.menu else { return }

        let userHeader = NSMenuItem(title: L10n.tr("layout.user"), action: nil, keyEquivalent: "")
        userHeader.isEnabled = false
        menu.addItem(userHeader)
        for profile in profiles {
            let title = profile.id == LaunchpadLayoutProfileStore.defaultProfileID
                ? L10n.tr("layout.profile.default") : profile.name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = LaunchpadLayoutSelectorID.user(profile.id)
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let autoHeader = NSMenuItem(title: L10n.tr("layout.auto"), action: nil, keyEquivalent: "")
        autoHeader.isEnabled = false
        menu.addItem(autoHeader)
        for kind in LaunchpadAutoLayoutKind.allCases {
            let item = NSMenuItem(title: kind.localizedTitle, action: nil, keyEquivalent: "")
            item.representedObject = LaunchpadLayoutSelectorID.auto(kind)
            menu.addItem(item)
        }

        if let index = menu.items.firstIndex(where: { ($0.representedObject as? String) == selection }) {
            button.selectItem(at: index)
        }
    }

    final class Coordinator: NSObject {
        var selection: Binding<String>

        init(selection: Binding<String>) {
            self.selection = selection
        }

        @objc func changed(_ sender: NSPopUpButton) {
            guard let id = sender.selectedItem?.representedObject as? String else { return }
            selection.wrappedValue = id
            if selection.wrappedValue != id,
               let index = sender.itemArray.firstIndex(where: {
                   ($0.representedObject as? String) == selection.wrappedValue
               }) {
                sender.selectItem(at: index)
            }
        }
    }
}

private struct HotKeyRecorderRow: View {
    @AppStorage(LaunchpadHotKeyPreferences.keyCodeKey)
    private var keyCode = LaunchpadHotKeyPreferences.defaultKeyCode
    @AppStorage(LaunchpadHotKeyPreferences.modifiersKey)
    private var modifiers = LaunchpadHotKeyPreferences.defaultModifiers
    @ObservedObject private var hotKeys = LaunchpadHotKeyCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.tr("settings.keyboard.toggle"))
                Spacer()
                HotKeyRecorder(
                    keyCode: $keyCode,
                    modifiers: $modifiers
                )
                .frame(width: 132, height: 26)
            }
            if hotKeys.showsRegistrationError {
                settingsCaption(L10n.tr("settings.keyboard.registerFailed"), color: .red)
            } else {
                settingsCaption(L10n.tr("settings.keyboard.detail"))
            }
        }
    }
}

private struct HotKeyRecorder: NSViewRepresentable {
    @Binding var keyCode: Int
    @Binding var modifiers: Int

    func makeNSView(context: Context) -> HotKeyRecorderNSView {
        let view = HotKeyRecorderNSView()
        view.keyCode = UInt16(clamping: keyCode)
        view.modifiers = NSEvent.ModifierFlags(rawValue: UInt(modifiers))
        view.onChange = { keyCode, modifiers in
            self.keyCode = Int(keyCode)
            self.modifiers = Int(modifiers.rawValue)
        }
        return view
    }

    func updateNSView(_ nsView: HotKeyRecorderNSView, context: Context) {
        nsView.keyCode = UInt16(clamping: keyCode)
        nsView.modifiers = NSEvent.ModifierFlags(rawValue: UInt(modifiers))
        nsView.needsDisplay = true
    }
}

private final class HotKeyRecorderNSView: NSView {
    var keyCode: UInt16 = UInt16(LaunchpadHotKeyPreferences.defaultKeyCode)
    var modifiers = NSEvent.ModifierFlags(rawValue: UInt(LaunchpadHotKeyPreferences.defaultModifiers))
    var onChange: ((UInt16, NSEvent.ModifierFlags) -> Void)?

    private var isRecording = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        setRecording(true)
        window?.makeFirstResponder(self)
    }

    override func cancelOperation(_ sender: Any?) {
        endRecording()
    }

    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == 53 {
            endRecording()
            return
        }

        let shortcutModifiers = event.modifierFlags
            .intersection(LaunchpadHotKeyPreferences.shortcutModifierMask)
        guard !shortcutModifiers.isEmpty else { return }

        keyCode = event.keyCode
        modifiers = shortcutModifiers
        onChange?(keyCode, modifiers)
        endRecording()
    }

    private func endRecording() {
        if isRecording { setRecording(false) }
        window?.makeFirstResponder(nil)
    }

    override func resignFirstResponder() -> Bool {
        if isRecording { setRecording(false) }
        return super.resignFirstResponder()
    }

    private func setRecording(_ active: Bool) {
        isRecording = active
        NotificationCenter.default.post(
            name: .qlaunchpadHotKeyRecordingChanged,
            object: nil,
            userInfo: ["recording": active]
        )
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let background = NSColor.controlBackgroundColor.withAlphaComponent(0.8)
        background.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()

        let border = isRecording ? NSColor.controlAccentColor : NSColor.separatorColor
        border.setStroke()
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        path.lineWidth = isRecording ? 2 : 1
        path.stroke()

        let title = isRecording
            ? L10n.tr("settings.keyboard.record")
            : LaunchpadHotKeyPreferences.displayName(keyCode: keyCode, modifiers: modifiers)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let size = title.size(withAttributes: attributes)
        title.draw(
            at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
            withAttributes: attributes
        )
    }
}

private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(performAction), keyEquivalent: "")
        self.target = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func performAction() {
        handler()
    }
}
