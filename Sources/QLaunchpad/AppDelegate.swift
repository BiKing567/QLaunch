import AppKit
import QLaunchpadCore
import SwiftUI

final class LaunchpadPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            NotificationCenter.default.post(name: .qlaunchpadDismiss, object: nil)
            return
        }
        if event.modifierFlags.contains(.command), event.keyCode == 43 {
            NotificationCenter.default.post(name: .qlaunchpadOpenSettings, object: nil)
            return
        }
        super.keyDown(with: event)
    }

    /// Fade the panel without the default AppKit window animation glitches.
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval {
        0.22
    }
}

extension Notification.Name {
    static let qlaunchpadOpenSettings = Notification.Name("QLaunchpadOpenSettings")
    static let qlaunchpadAppearanceChanged = Notification.Name("QLaunchpadAppearanceChanged")
    static let qlaunchpadHotKeyRecordingChanged = Notification.Name("QLaunchpadHotKeyRecordingChanged")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// Window level just underneath the macOS Dock so the Dock remains visible
    /// and interactive above the Launchpad window.
    private static let dockSubLevel = NSWindow.Level(Int(CGWindowLevelForKey(.dockWindow)) - 1)

    private let store = AppStore()
    private var launchpadPanel: LaunchpadPanel!
    private var containerView: LaunchpadContainerView!
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var showMenuItem: NSMenuItem?
    private var mainShowMenuItem: NSMenuItem?
    private var statusMenu: NSMenu?
    private var previousFrontmostApplication: NSRunningApplication?
    private var dismissingForAppLaunch = false
    private var localHotKeyMonitor: Any?
    private var isAnimating = false
    private var isInteractiveOpening = false
    private var isInteractiveDismissing = false
    private var isInteractiveFinishing = false
    private var interactiveTakeoverBaseProgress: CGFloat?
    private var presentationGeneration: UInt = 0
    private var activeAnimationStyle: LaunchpadAnimationStyle = .fly
    private var launchReason: LaunchpadLaunchReason = .user
    private var ignoreReopenUntil: Date?
    /// Ignore Dock reopen until the first homepage icons are on screen.
    private var ignoreLaunchReopen = false
    private var isExternalDockDragActive = false
    private var externalDockDragGeneration: UInt64 = 0
    private var isAppUninstallExecuting = false
    /// Session-only half-screen panel size chosen by edge/corner resizing.
    /// Reopening keeps the requested size; each screen placement constrains it
    /// to that screen's visible frame with the presentation margin reserved.
    private var halfScreenSizeSession = HalfScreenPanelSizeSession()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The login-item Apple Event is only reliable while launch is in flight.
        launchReason = LaunchpadLaunchProbe.currentReason()
        // Tile the Dock *before* didFinishLaunching. Flipping
        // .accessory → .regular later makes Dock snapshot whatever
        // low-res Icon Services has at that instant.
        applyDockIconPreference()
        // Overlap the filesystem scan with panel / Metal setup.
        store.load()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildLaunchpadPanel()
        QLaunchpadSelfIconManager.shared.restoreSavedIconOnLaunch()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(layoutDidChangeExternally(_:)),
            name: .qlaunchpadLayoutDidChange,
            object: nil
        )
        installHotKey()
        installHotCorner()
        installTrackpadGesture()
        installMainMenu()
        installStatusItem()
        capturePreviousFrontmostApplication()
        let defaultObservers: [(Notification.Name, Selector)] = [
            (.qlaunchpadDismiss, #selector(dismissRequested(_:))),
            (.qlaunchpadOpenSettings, #selector(openSettings)),
            (NSApplication.didChangeScreenParametersNotification, #selector(screensChanged)),
            (.qlaunchpadAppearanceChanged, #selector(appearanceChanged)),
            (.qlaunchpadBackgroundChanged, #selector(backgroundChanged)),
            (.qlaunchpadLanguageChanged, #selector(languageChanged)),
            (.qlaunchpadGridLayoutChanged, #selector(gridLayoutChanged)),
            (.qlaunchpadHotKeyRecordingChanged, #selector(hotKeyRecordingChanged(_:))),
            (.qlaunchpadHotCornerChanged, #selector(hotCornerChanged)),
            (.qlaunchpadTrackpadGestureChanged, #selector(trackpadGestureChanged)),
            (.qlaunchpadShowSystemDockChanged, #selector(showSystemDockChanged)),
            (.qlaunchpadPanelModeWillChange, #selector(panelModeWillChange(_:))),
            (.qlaunchpadPanelModeChanged, #selector(panelModeChanged)),
            (.qlaunchpadHalfScreenGeometryChanged, #selector(halfScreenGeometryChanged)),
            (NSWindow.didBecomeKeyNotification, #selector(appWindowDidBecomeKey(_:))),
        ]
        for (name, selector) in defaultObservers {
            NotificationCenter.default.addObserver(self, selector: selector, name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidActivateApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        // 提前武装应用内更新器，自动检查不依赖是否打开关于页。
        _ = Updater.shared

        // User-initiated starts (first install and later Finder / Spotlight /
        // `open -a`) present the launchpad. A login-item start stays in the
        // background so it does not interrupt the desktop coming up.
        if launchReason.shouldPresentLaunchpad, launchpadPanel != nil {
            ignoreLaunchReopen = true
            showLaunchpad()
        } else if let container = containerView {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.store.waitUntilLoaded()
                await container.metal.prepareFirstPageIcons()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        LaunchpadHotKeyCenter.shared.uninstall()
        LaunchpadHotCornerCenter.shared.uninstall()
        LaunchpadTrackpadGestureCenter.shared.uninstall()
        if let localHotKeyMonitor { NSEvent.removeMonitor(localHotKeyMonitor) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(
            self,
            name: .qlaunchpadLayoutDidChange,
            object: nil
        )
    }

    @objc private func layoutDidChangeExternally(_ note: Notification) {
        let domain = note.object as? String
        guard domain == Bundle.main.bundleIdentifier else { return }
        DispatchQueue.main.async { [weak self] in
            self?.store.reloadPersistedLayout()
        }
    }

    /// A regular Dock application receives this callback when its Dock icon is
    /// clicked. Treat the click as a toggle for the Launchpad panel.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        // The same launch can deliver reopen immediately after
        // applicationDidFinishLaunching. Ignore that echo so a user start
        // that already presented the launchpad is not toggled closed.
        if ignoreLaunchReopen { return true }
        if !store.isHalfScreenMode, let ignoreReopenUntil, Date() < ignoreReopenUntil {
            return true
        }
        toggleLaunchpad()
        return true
    }

    private var currentTargetScreen: NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    /// Half-screen stays below the menu bar and Dock; fullscreen keeps the
    /// existing overlay level behavior.
    private var preferredPanelLevel: NSWindow.Level {
        if store.panelMode.isHalfScreen {
            return .floating
        }
        return store.showSystemDock ? Self.dockSubLevel : .screenSaver + 1
    }

    private func panelFrame(for screen: NSScreen) -> NSRect {
        if store.panelMode.isHalfScreen {
            let visible = screen.visibleFrame
            if let frame = halfScreenSizeSession.panelFrame(in: visible) {
                return frame
            }
            let grid = store.halfScreenGridConfiguration
            let minimumHeight = GridLayoutPreset.current.isInfiniteCanvas ? 260 : 148 + grid.rows * 54
            if UserDefaults.standard.object(forKey: HalfScreenPanelMetrics.automaticSizeKey) as? Bool ?? true {
                return HalfScreenPanelMetrics.automaticFrame(in: visible, minimumHeight: CGFloat(minimumHeight))
            }
            if let frame = HalfScreenPreferences.resizedFrame(in: visible) {
                return frame
            }
            let height = CGFloat(minimumHeight) / max(1, visible.height)
            return HalfScreenPanelMetrics.frame(
                in: visible,
                widthFraction: store.halfScreenWidthFraction,
                heightFraction: max(height, store.halfScreenHeightFraction)
            )
        }
        return screen.frame
    }

    private func positionPanel(on screen: NSScreen, display: Bool) {
        let panel = panelFrame(for: screen)
        let half = store.isHalfScreenMode
        let frame = half ? HalfScreenPanelMetrics.windowFrame(for: panel) : panel
        let host = launchpadPanel.contentView as? LaunchpadHostView
        if half {
            host?.panelSize = panel.size
            launchpadPanel.setFrame(frame, display: false)
            if let host {
                let actualOrigin = launchpadPanel.frame.origin
                host.panelCenterInHost = CGPoint(
                    x: panel.midX - actualOrigin.x,
                    y: panel.midY - actualOrigin.y
                )
            }
        } else {
            host?.panelSize = nil
            host?.panelCenterInHost = nil
            launchpadPanel.setFrame(frame, display: false)
        }
        host?.layoutSubtreeIfNeeded()
        if display { launchpadPanel.displayIfNeeded() }
    }

    private func applyHalfScreenResize(size: CGSize, visibleFrame: CGRect) {
        guard store.panelMode.isHalfScreen,
              let panel = launchpadPanel,
              let host = panel.contentView as? LaunchpadHostView else { return }
        halfScreenSizeSession.record(size: size, in: visibleFrame)
        guard let panelFrame = halfScreenSizeSession.panelFrame(in: visibleFrame),
              let container = containerView else { return }
        HalfScreenResizeFrameCommit.apply(
            panelFrame: panelFrame,
            host: host,
            window: panel,
            container: container,
            metalView: container.metal
        )
    }

    private func persistHalfScreenResize(size: CGSize, visibleFrame: CGRect) {
        guard store.panelMode.isHalfScreen else { return }
        HalfScreenPreferences.saveResizedSize(size, in: visibleFrame)
        store.syncHalfScreenPreferencesAfterResize()
    }

    private func updateSafeInsets(for screen: NSScreen) {
        if store.panelMode.isHalfScreen {
            store.safeInsets = .zero
        } else if store.showSystemDock {
            store.safeInsets = LaunchpadSafeInsets.current(for: screen)
        } else {
            store.safeInsets = .zero
        }
    }

    @objc private func showSystemDockChanged() {
        guard let screen = launchpadPanel?.screen ?? currentTargetScreen else { return }
        updateSafeInsets(for: screen)
        if isExternalDockDragActive {
            launchpadPanel?.level = Self.dockSubLevel
        } else {
            launchpadPanel?.level = preferredPanelLevel
        }
        containerView?.needsLayout = true
        containerView?.metal.needsDisplay = true
    }

    @objc private func panelModeWillChange(_ note: Notification) {
        guard let raw = note.userInfo?["from"] as? String,
              let mode = LaunchpadPanelMode(rawValue: raw) else { return }
        containerView?.metal.saveCanvasState(for: mode)
    }

    @objc private func panelModeChanged() {
        containerView?.applyPanelModeStyling()
        containerView?.metal.restoreCanvasState(for: store.panelMode)
        if launchpadPanel?.isVisible == true,
           let screen = launchpadPanel.screen ?? currentTargetScreen {
            updateSafeInsets(for: screen)
            if !store.isHalfScreenMode {
                containerView?.background.prepare(for: screen)
                containerView?.background.showWallpaperImmediately()
            }
            launchpadPanel.hasShadow = store.panelMode.isHalfScreen
            launchpadPanel.level = preferredPanelLevel
            positionPanel(on: screen, display: true)
            containerView?.metal.updateDisplayScreen(screen)
            containerView?.needsLayout = true
            containerView?.metal.needsDisplay = true
        }
        NotificationCenter.default.post(name: .qlaunchpadGridLayoutChanged, object: nil)
    }

    @objc private func halfScreenGeometryChanged() {
        // Explicit settings changes (automatic size or fraction sliders)
        // replace any session resize override.
        if halfScreenSizeSession.requestedSize != nil,
           HalfScreenPreferences.hasResizedGeometry(),
           UserDefaults.standard.object(forKey: HalfScreenPanelMetrics.automaticSizeKey) as? Bool == false {
            return
        }
        halfScreenSizeSession.reset()
        refreshHalfScreenGeometry()
    }

    private func refreshHalfScreenGeometry() {
        guard store.panelMode.isHalfScreen,
              launchpadPanel?.isVisible == true,
              let screen = launchpadPanel.screen ?? currentTargetScreen else { return }
        positionPanel(on: screen, display: true)
        containerView?.needsLayout = true
        containerView?.metal.needsDisplay = true
    }

    private func handleExternalDockDragChanged(_ active: Bool, didAcceptDrop: Bool = false) {
        externalDockDragGeneration &+= 1
        let gen = externalDockDragGeneration
        isExternalDockDragActive = active
        if active {
            if !store.showSystemDock {
                launchpadPanel?.level = Self.dockSubLevel
            }
        } else {
            if launchpadPanel?.isVisible == true && store.presentation != .hidden {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.externalDockDragGeneration == gen else { return }
                    let frontmost = NSWorkspace.shared.frontmostApplication
                    guard DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                        isExternalDockDragActive: self.isExternalDockDragActive,
                        panelVisible: self.launchpadPanel?.isVisible == true,
                        presentation: self.store.presentation,
                        didAcceptDrop: didAcceptDrop,
                        frontmostProcessIdentifier: frontmost?.processIdentifier,
                        frontmostBundleIdentifier: frontmost?.bundleIdentifier
                    ) else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    self.launchpadPanel?.makeKey()
                }
            }
            if store.showSystemDock || !didAcceptDrop {
                launchpadPanel?.level = preferredPanelLevel
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self,
                          self.externalDockDragGeneration == gen,
                          !self.isExternalDockDragActive,
                          !self.store.showSystemDock else { return }
                    self.launchpadPanel?.level = self.preferredPanelLevel
                }
            }
        }
    }

    @objc private func screensChanged() {
        guard let screen = launchpadPanel?.screen ?? currentTargetScreen else { return }
        updateSafeInsets(for: screen)
        containerView?.metal.updateDisplayScreen(screen)
        if launchpadPanel.isVisible {
            positionPanel(on: screen, display: true)
            containerView?.needsLayout = true
            containerView?.metal.needsDisplay = true
        }
    }

    private func buildLaunchpadPanel() {
        guard let screen = NSScreen.main else { return }
        let panel = LaunchpadPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = preferredPanelLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.alphaValue = 0
        panel.animationBehavior = .utilityWindow
        panel.delegate = self

        let container = LaunchpadContainerView(store: store)
        let host = LaunchpadHostView(containerView: container)
        host.onTransparentClick = { [weak self] in self?.dismissLaunchpad() }
        host.onHalfScreenResize = { [weak self] size, visibleFrame in
            self?.applyHalfScreenResize(size: size, visibleFrame: visibleFrame)
        }
        host.onHalfScreenResizeEnd = { [weak self] size, visibleFrame in
            self?.persistHalfScreenResize(size: size, visibleFrame: visibleFrame)
        }
        host.allowsHalfScreenResize = { [weak self] in
            guard let self else { return false }
            return self.store.isHalfScreenMode
                && self.store.presentation == .visible
                && !self.isAnimating
                && !self.isInteractiveOpening
                && !self.isInteractiveDismissing
                && !self.isInteractiveFinishing
        }
        panel.contentView = host
        containerView = container
        launchpadPanel = panel
        container.metal.onExternalDockDragChanged = { [weak self] active, didAcceptDrop in
            self?.handleExternalDockDragChanged(active, didAcceptDrop: didAcceptDrop)
        }
        container.metal.onUninstallExecutionChanged = { [weak self] executing in
            self?.handleAppUninstallExecutionChanged(executing)
        }
    }

    private func handleAppUninstallExecutionChanged(_ executing: Bool) {
        isAppUninstallExecuting = executing
        if executing {
            if !store.showSystemDock && !store.panelMode.isHalfScreen {
                launchpadPanel?.level = .normal
            }
            return
        }

        if isExternalDockDragActive {
            launchpadPanel?.level = Self.dockSubLevel
        } else {
            launchpadPanel?.level = preferredPanelLevel
        }
        if launchpadPanel?.isVisible == true && store.presentation != .hidden {
            NSApp.activate(ignoringOtherApps: true)
            if let sheet = launchpadPanel?.attachedSheet {
                sheet.makeKey()
            } else {
                launchpadPanel?.makeKey()
            }
        }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard (notification.object as? NSWindow) === launchpadPanel,
              let screen = launchpadPanel.screen else { return }
        containerView?.metal.updateDisplayScreen(screen)
        guard store.panelMode.isHalfScreen,
              launchpadPanel.isVisible,
              let host = launchpadPanel.contentView as? LaunchpadHostView,
              !host.isResizingHalfScreen else { return }
        updateSafeInsets(for: screen)
        positionPanel(on: screen, display: true)
        containerView?.needsLayout = true
        containerView?.metal.needsDisplay = true
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === launchpadPanel else { return }
        guard !isExternalDockDragActive else { return }
        guard !isAppUninstallExecuting, launchpadPanel?.attachedSheet == nil else { return }

        // While an interactive gesture is active, never dismiss the panel
        guard !isInteractiveOpening, !isInteractiveDismissing else {
            return
        }

        // Opening Settings also makes the Launchpad resign key. Wait until
        // AppKit has finished ordering the new window or attached sheet before
        // deciding whether the Launchpad should be dismissed.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard !self.isExternalDockDragActive else { return }
            guard !self.isAppUninstallExecuting else { return }
            guard !self.isInteractiveOpening, !self.isInteractiveDismissing else { return }
            let keyWindow = NSApp.keyWindow
            let isLaunchpadSheet = self.launchpadPanel.attachedSheet != nil
                || keyWindow?.sheetParent === self.launchpadPanel
            guard self.launchpadPanel.isVisible,
                  self.store.presentation != .hidden,
                  self.settingsWindow?.isKeyWindow != true,
                  !isLaunchpadSheet else { return }
            self.dismissLaunchpad()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        window.contentView = nil
        settingsWindow = nil
        syncSettingsWindowLevel()
        if launchpadPanel?.isVisible == true, store.presentation != .hidden {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard !self.isExternalDockDragActive else { return }
                guard self.launchpadPanel?.isVisible == true, self.store.presentation != .hidden else { return }
                NSApp.activate(ignoringOtherApps: true)
                self.launchpadPanel?.makeKey()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.launchpadPanel?.isVisible != true,
                      !self.hasVisibleAuxiliaryWindow(),
                      NSApp.isActive else { return }
                self.restorePreviousApplicationFocus()
            }
        }
    }

    /// Settings already took key from the overlay, so `windowDidResignKey`
    /// will not fire again when the user opens a browser, the updater, or
    /// System Settings. Hide the fullscreen overlay so those windows are
    /// not covered.
    func applicationDidResignActive(_ notification: Notification) {
        guard !isExternalDockDragActive else { return }
        guard !isAppUninstallExecuting, launchpadPanel?.attachedSheet == nil else { return }
        guard !isInteractiveOpening, !isInteractiveDismissing else { return }
        if settingsWindow?.isVisible == true || store.showSystemDock || store.panelMode.isHalfScreen {
            dismissLaunchpad()
        }
    }

    /// Updater and other in-app windows stay at the normal level. If one
    /// becomes key while the overlay is up, hide the overlay so it is visible.
    @objc private func appWindowDidBecomeKey(_ notification: Notification) {
        guard !isExternalDockDragActive else { return }
        guard let window = notification.object as? NSWindow,
              window !== launchpadPanel,
              window !== settingsWindow,
              window.sheetParent !== launchpadPanel,
              window.sheetParent !== settingsWindow,
              window.level <= .normal else { return }
        dismissLaunchpad()
    }

    private func installHotKey() {
        let center = LaunchpadHotKeyCenter.shared
        center.onPressed = { [weak self] in
            self?.toggleLaunchpad()
        }
        center.install()
        installLaunchpadKeyMonitor()
    }

    private func installHotCorner() {
        let center = LaunchpadHotCornerCenter.shared
        center.onTrigger = { [weak self] in
            guard let self else { return }
            guard !self.isExternalDockDragActive else { return }
            guard !self.isAppUninstallExecuting, self.launchpadPanel?.attachedSheet == nil else { return }
            if !self.store.isPresented && self.launchpadPanel?.isVisible != true {
                self.showLaunchpad()
            }
        }
        center.install()
    }

    @objc private func hotCornerChanged() {
        LaunchpadHotCornerCenter.shared.reloadWindows()
    }

    private func installTrackpadGesture() {
        let center = LaunchpadTrackpadGestureCenter.shared
        center.onInteractiveEvent = { [weak self] event in
            guard let self else { return }
            if self.store.isHalfScreenMode && self.dismissingForAppLaunch { return }
            switch event {
            case .began(let isOpening):
                if self.store.isHalfScreenMode && self.isAnimating && !self.isInteractiveFinishing && !isOpening {
                    self.dismissLaunchpad()
                    return
                }
                if self.isInteractiveFinishing {
                    self.interruptInteractiveFinishing()
                } else if self.isAnimating {
                    return
                }

                if isOpening {
                    if self.store.presentation != .visible {
                        self.beginInteractiveOpen()
                    }
                } else {
                    if self.store.presentation == .visible || self.launchpadPanel?.isVisible == true {
                        self.beginInteractiveDismiss()
                    }
                }
            case .changed(let isOpening, let progress):
                if isOpening {
                    if !self.isInteractiveOpening && !self.isInteractiveDismissing && self.store.presentation != .visible {
                        if self.isInteractiveFinishing {
                            self.interruptInteractiveFinishing()
                        }
                        if !self.isAnimating {
                            self.beginInteractiveOpen()
                        }
                    }
                    if self.isInteractiveOpening {
                        let base = self.interactiveTakeoverBaseProgress ?? 0.0
                        let p = max(0, min(1, base + progress * (1.0 - base)))
                        self.containerView.setInteractivePresentationProgress(p)
                    }
                } else {
                    if !self.isInteractiveOpening && !self.isInteractiveDismissing && (self.store.presentation == .visible || self.launchpadPanel?.isVisible == true) {
                        if self.isInteractiveFinishing {
                            self.interruptInteractiveFinishing()
                        }
                        if !self.isAnimating {
                            self.beginInteractiveDismiss()
                        }
                    }
                    if self.isInteractiveDismissing {
                        let base = self.interactiveTakeoverBaseProgress ?? 1.0
                        let p = max(0, min(1, base * (1.0 - progress)))
                        self.containerView.setInteractivePresentationProgress(p)
                    }
                }
            case .ended(let isOpening, let completed):
                if isOpening {
                    if self.isInteractiveOpening {
                        self.finishInteractivePresentation(to: completed ? 1.0 : 0.0)
                    }
                } else {
                    if self.isInteractiveDismissing {
                        self.finishInteractivePresentation(to: completed ? 0.0 : 1.0)
                    }
                }
            case .cancelled(let isOpening):
                if isOpening {
                    if self.isInteractiveOpening {
                        self.finishInteractivePresentation(to: 0.0)
                    }
                } else {
                    if self.isInteractiveDismissing {
                        self.finishInteractivePresentation(to: 1.0)
                    }
                }
            }
        }
        center.onPinchIn = { [weak self] in
            guard let self else { return }
            if self.isInteractiveFinishing {
                self.interruptInteractiveFinishing()
            } else if self.isAnimating {
                return
            }
            if !self.store.isPresented && self.launchpadPanel?.isVisible != true {
                self.showLaunchpad()
            }
        }
        center.onPinchOut = { [weak self] in
            guard let self else { return }
            guard !self.isExternalDockDragActive else { return }
            guard !self.isAppUninstallExecuting, self.launchpadPanel?.attachedSheet == nil else { return }
            if self.store.presentation == .dismissing {
                return
            }
            if self.isInteractiveFinishing {
                self.interruptInteractiveFinishing()
            } else if self.isAnimating {
                return
            }
            if self.store.isPresented || self.launchpadPanel?.isVisible == true {
                self.dismissLaunchpad()
            }
        }
        center.install()

        containerView.onInteractiveDismissProgress = { [weak self] progress in
            guard let self else { return }
            guard !self.isAnimating else { return }
            if !self.isInteractiveDismissing {
                self.beginInteractiveDismiss()
            }
            self.containerView.setInteractivePresentationProgress(progress)
        }

        containerView.onInteractiveDismissEnd = { [weak self] completed in
            guard let self else { return }
            self.finishInteractivePresentation(to: completed ? 0.0 : 1.0)
        }
    }

    @objc private func trackpadGestureChanged() {
        LaunchpadTrackpadGestureCenter.shared.reloadPreference()
    }

    @objc private func systemDidWake() {
        LaunchpadTrackpadGestureCenter.shared.reloadPreference()
        LaunchpadHotCornerCenter.shared.reloadWindows()
    }

    /// In-panel navigation only. The toggle shortcut is a Carbon system hotkey.
    private func installLaunchpadKeyMonitor() {
        localHotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard self.launchpadPanel.isVisible else { return event }
            // A sheet or Settings window may be key while Launchpad remains
            // visible. Let that window handle Return/arrows normally.
            guard self.launchpadPanel.isKeyWindow else { return event }

            // Do not steal arrows/Return while an IME candidate window is active.
            if let editor = self.launchpadPanel.firstResponder as? NSTextView,
               editor.hasMarkedText() {
                return event
            }
            if !modifiers.intersection([.command, .control, .option]).isEmpty {
                return event
            }

            if self.containerView.isEditingFolderTitle {
                return event
            }
            if self.containerView.blocksGridNavigationKey(event.keyCode) {
                return nil
            }

            // Typing an ASCII letter or number anywhere on the launchpad starts
            // a search. Commit the first character before requesting focus so it
            // cannot be lost while SwiftUI installs the native field editor.
            // A folder replaces the search field with its title — do not steal
            // those keys back into search.
            if self.store.openedFolderID == nil,
               !(self.launchpadPanel.firstResponder is NSTextView),
               let characters = self.searchCharacters(from: event) {
                self.store.updateSearch(self.store.searchText + characters)
                NotificationCenter.default.post(name: .qlaunchpadFocusSearch, object: nil)
                return nil
            }

            switch event.keyCode {
            case 53: // Escape
                if self.store.openedFolderID != nil {
                    self.store.exitFolder()
                    return nil
                }
                if self.containerView.metal.cancelActiveDrag() {
                    return nil
                }
                self.dismissLaunchpad()
                return nil
            case 123: // Left
                self.store.moveKeyboardFocus(.left)
                return nil
            case 124: // Right
                self.store.moveKeyboardFocus(.right)
                return nil
            case 125: // Down
                self.store.moveKeyboardFocus(.down)
                return nil
            case 126: // Up
                self.store.moveKeyboardFocus(.up)
                return nil
            case 36, 76: // Return / keypad Enter
                switch self.store.focusedItem {
                case .app(let app):
                    self.openAppFromLaunchpad(app)
                    return nil
                case .folder(let folder):
                    self.store.enterFolder(folder.id)
                    return nil
                case nil:
                    break
                }
            default:
                break
            }
            return event
        }
    }

    private func searchCharacters(from event: NSEvent) -> String? {
        guard let characters = event.characters, !characters.isEmpty else { return nil }
        let isASCIIAlphaNumeric = characters.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
        }
        return isASCIIAlphaNumeric ? characters : nil
    }

    private func openAppFromLaunchpad(_ app: AppInfo) {
        store.recordAppLaunch(app)
        beginDismissal(openingAppID: app.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            QLaunchAppLauncher.open(app)
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "QLaunch")
        let showItem = NSMenuItem(
            title: L10n.tr("menu.show"),
            action: #selector(toggleLaunchpad),
            keyEquivalent: ""
        )
        showItem.target = self
        mainShowMenuItem = showItem
        appMenu.addItem(showItem)

        let settingsItem = NSMenuItem(
            title: L10n.tr("menu.settings"),
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.tr("menu.quit"),
            action: #selector(quitApplication),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
        updateStatusMenu()
    }

    private func capturePreviousFrontmostApplication() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != currentPID {
            previousFrontmostApplication = frontmost
        }
    }

    @objc private func workspaceDidActivateApplication(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        if app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousFrontmostApplication = app
        }
    }

    private func hasVisibleAuxiliaryWindow() -> Bool {
        NSApp.windows.contains { window in
            window !== launchpadPanel
                && window.isVisible
                && window.canBecomeKey
        }
    }

    private func restorePreviousApplicationFocus() {
        let target = previousFrontmostApplication
        previousFrontmostApplication = nil
        if let target,
           !target.isTerminated,
           target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           target.activate() {
            return
        }
        NSApp.hide(nil)
    }

    private func installStatusItem() {
        guard statusItem == nil, showMenuBarIconPreference else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        if let icon = QLaunchpadAppIcon.menuBarImage {
            item.button?.image = icon
        } else {
            item.button?.image = NSImage(
                systemSymbolName: "square.grid.2x2.fill",
                accessibilityDescription: "QLaunch"
            )
        }
        item.button?.image?.isTemplate = true
        item.button?.toolTip = "QLaunch"
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let menu = NSMenu()
        let showItem = NSMenuItem(
            title: L10n.tr("menu.show"),
            action: #selector(toggleLaunchpad),
            keyEquivalent: ""
        )
        showItem.target = self
        showMenuItem = showItem
        menu.addItem(showItem)

        let settingsItem = NSMenuItem(
            title: L10n.tr("menu.settings"),
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.tr("menu.quit"),
            action: #selector(quitApplication),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        menu.addItem(quitItem)
        statusMenu = menu
        // Do not assign the menu to NSStatusItem. That would make left-click
        // open the menu as well; the button action separates left and right.
        item.menu = nil
    }

    private func removeStatusItem() {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
        showMenuItem = nil
        statusMenu = nil
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true

        if isRightClick {
            statusMenu?.popUp(
                positioning: nil,
                at: NSPoint(x: sender.bounds.midX, y: sender.bounds.minY),
                in: sender
            )
        } else {
            toggleLaunchpad()
        }
    }

    private var showMenuBarIconPreference: Bool {
        UserDefaults.standard.object(forKey: QLaunchpadPreferences.showMenuBarIconKey) as? Bool
            ?? QLaunchpadPreferences.defaultShowMenuBarIcon
    }

    private var showDockIconPreference: Bool {
        UserDefaults.standard.object(forKey: QLaunchpadPreferences.showDockIconKey) as? Bool
            ?? QLaunchpadPreferences.defaultShowDockIcon
    }

    @objc private func appearanceChanged() {
        if showMenuBarIconPreference {
            installStatusItem()
        } else {
            removeStatusItem()
        }
        applyDockIconPreference()
        updateStatusMenu()
    }

    @objc private func backgroundChanged() {
        containerView?.background.reloadForPreferenceChange()
    }

    @objc private func languageChanged() {
        installMainMenu()
        if showMenuBarIconPreference {
            removeStatusItem()
            installStatusItem()
        }
        settingsWindow?.title = L10n.tr("settings.window.title")
        updateStatusMenu()
    }

    private func applyDockIconPreference() {
        NSApp.setActivationPolicy(showDockIconPreference ? .regular : .accessory)
        QLaunchpadSelfIconManager.shared.restoreSavedIconOnLaunch()
    }

    @objc private func hotKeyRecordingChanged(_ note: Notification) {
        let recording = note.userInfo?["recording"] as? Bool ?? false
        LaunchpadHotKeyCenter.shared.setSuspended(recording)
    }

    @objc private func gridLayoutChanged() {
        store.applyGridLayoutChange()
        // Grid edits keep a user-resized session size; automatic mode still
        // recalculates normally when no resize override exists.
        refreshHalfScreenGeometry()
    }

    @objc private func toggleLaunchpad() {
        guard !isExternalDockDragActive else { return }
        guard !isAppUninstallExecuting, launchpadPanel?.attachedSheet == nil else { return }
        if store.isHalfScreenMode && store.presentation == .dismissing {
            showLaunchpad()
            return
        }
        if isInteractiveFinishing {
            interruptInteractiveFinishing()
        }
        if store.presentation == .dismissing {
            return
        }
        if isAnimating && !store.isHalfScreenMode {
            return
        }
        if store.isPresented || launchpadPanel.isVisible {
            dismissLaunchpad()
        } else {
            showLaunchpad()
        }
        updateStatusMenu()
    }

    // MARK: - Interactive Trackpad Presentation

    private func interruptInteractiveFinishing() {
        guard isInteractiveFinishing else { return }
        interactiveTakeoverBaseProgress = store.presentationProgress
        presentationGeneration &+= 1
        containerView.cancelInteractiveFinishing()
        resetPresentationFlags()
    }

    private func resetPresentationFlags() {
        isAnimating = false
        isInteractiveFinishing = false
        isInteractiveOpening = false
        isInteractiveDismissing = false
    }

    private func prepareLaunchpadPanel(for screen: NSScreen) {
        (launchpadPanel?.contentView as? LaunchpadHostView)?.cancelHalfScreenResize()
        updateSafeInsets(for: screen)
        launchpadPanel.level = preferredPanelLevel
        positionPanel(on: screen, display: false)
        launchpadPanel.animationBehavior = .none
        launchpadPanel.hasShadow = store.panelMode.isHalfScreen
        launchpadPanel.backgroundColor = .clear
        launchpadPanel.isOpaque = false
        containerView?.applyPanelModeStyling()
        containerView?.metal.updateDisplayScreen(screen)
    }

    private func beginInteractiveOpen() {
        guard !isAnimating, !isInteractiveOpening, !isInteractiveDismissing else { return }
        guard store.presentation != .visible else { return }
        guard let screen = currentTargetScreen else { return }

        let animationStyle: LaunchpadAnimationStyle = store.isHalfScreenMode ? .fade : .current
        activeAnimationStyle = animationStyle
        isInteractiveOpening = true
        presentationGeneration &+= 1
        let baseProgress = interactiveTakeoverBaseProgress ?? 0.0
        if store.isHalfScreenMode, interactiveTakeoverBaseProgress != nil, launchpadPanel.isVisible {
            store.beginPresenting()
            containerView.setInteractivePresentationProgress(baseProgress)
            return
        }
        capturePreviousFrontmostApplication()
        store.beginPresenting()
        store.presentationProgress = baseProgress

        prepareLaunchpadPanel(for: screen)
        containerView.prepareForInteractiveShow(on: screen, style: animationStyle, initialProgress: baseProgress)

        if store.panelMode.isHalfScreen {
            // Initialize opacity/scale before ordering the panel front so the
            // half-screen backdrop cannot flash at full opacity.
            launchpadPanel.alphaValue = baseProgress
            containerView.setHalfScreenPresentationScale(
                HalfScreenPanelMetrics.scale(for: baseProgress)
            )
        } else {
            launchpadPanel.alphaValue = 1
        }
        if NSApp.isHidden {
            NSApp.unhideWithoutActivation()
        }
        NSApp.activate(ignoringOtherApps: true)
        launchpadPanel.orderFrontRegardless()
        launchpadPanel.makeKey()
        containerView.setInteractivePresentationProgress(baseProgress)
    }

    private func beginInteractiveDismiss() {
        guard !isExternalDockDragActive else { return }
        guard !isAppUninstallExecuting, launchpadPanel?.attachedSheet == nil else { return }
        guard !isAnimating, !isInteractiveOpening, !isInteractiveDismissing else { return }
        guard store.presentation == .visible || launchpadPanel?.isVisible == true else { return }

        dismissingForAppLaunch = false
        let animationStyle: LaunchpadAnimationStyle = store.isHalfScreenMode ? .fade : .current
        activeAnimationStyle = animationStyle
        containerView.prepareForInteractiveDismiss(style: animationStyle)

        isInteractiveDismissing = true
        presentationGeneration &+= 1
        store.beginDismissing()
    }

    private func finishInteractivePresentation(to target: CGFloat) {
        guard isInteractiveOpening || isInteractiveDismissing else { return }
        interactiveTakeoverBaseProgress = nil
        isInteractiveOpening = false
        isInteractiveDismissing = false
        isInteractiveFinishing = true
        isAnimating = true
        let generation = presentationGeneration
        let currentProgress = store.presentationProgress
        if target <= 0.001 {
            store.beginDismissing()
        } else {
            store.beginPresenting()
            store.presentationProgress = currentProgress
        }
        let distance = abs(target - currentProgress)
        let duration = store.isHalfScreenMode
            ? HalfScreenPanelMetrics.duration(from: currentProgress, opening: target > 0)
            : max(0.12, min(0.30, CFTimeInterval(distance * 0.32)))
        if store.isHalfScreenMode {
            LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = target > 0 && !dismissingForAppLaunch
            syncSettingsWindowLevel()
        }

        containerView.animateInteractivePresentation(
            from: currentProgress,
            to: target,
            duration: duration
        ) { [weak self] in
            guard let self, self.presentationGeneration == generation else { return }
            self.isInteractiveFinishing = false
            self.isAnimating = false
            if target >= 0.999 {
                guard NSApp.isActive else {
                    self.completeDismissal(generation: generation)
                    return
                }
                self.store.markVisible()
                LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = true
                self.containerView.showWallpaperImmediately()
                if self.store.isHalfScreenMode {
                    self.ignoreLaunchReopen = false
                    self.store.loadIfNeeded()
                } else {
                    self.containerView.setInteractivePresentationProgress(1.0)
                }
                NSApp.activate(ignoringOtherApps: true)
                self.launchpadPanel.makeKey()
                self.syncSettingsWindowLevel()
                self.updateStatusMenu()
            } else {
                self.completeDismissal(generation: generation)
            }
        }
    }

    // MARK: - Show / hide with correct fade

    private func showLaunchpad() {
        if store.isHalfScreenMode && store.presentation == .dismissing {
            guard !dismissingForAppLaunch else { return }
            interruptInteractiveFinishing()
            presentationGeneration &+= 1
            let progress = store.presentationProgress
            store.beginPresenting()
            store.presentationProgress = progress
            LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = true
            NSApp.activate(ignoringOtherApps: true)
            launchpadPanel.makeKey()
            beginHalfScreenContentPresentation(generation: presentationGeneration)
            return
        }
        if isInteractiveFinishing {
            interruptInteractiveFinishing()
        }
        interactiveTakeoverBaseProgress = nil

        guard !isAnimating else { return }
        guard let screen = currentTargetScreen else { return }

        if store.panelMode.isHalfScreen {
            showHalfScreenLaunchpad(on: screen)
            return
        }

        isAnimating = true
        presentationGeneration &+= 1
        let generation = presentationGeneration
        let animationStyle = LaunchpadAnimationStyle.current
        activeAnimationStyle = animationStyle
        capturePreviousFrontmostApplication()

        store.beginPresenting()
        LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = true
        containerView.metal.beginPresentationHold()

        prepareLaunchpadPanel(for: screen)
        containerView.prepareForShow(on: screen, animationStyle: animationStyle)

        launchpadPanel.alphaValue = 1
        if NSApp.isHidden {
            NSApp.unhideWithoutActivation()
        }
        launchpadPanel.orderFrontRegardless()
        if animationStyle == .none {
            containerView.showWallpaperImmediately()
        }
        NSApp.activate(ignoringOtherApps: true)
        launchpadPanel.makeKey()
        syncSettingsWindowLevel()

        containerView.metal.submitFirstPresentationFrame(style: animationStyle) { [weak self] in
            self?.beginContentPresentation(
                generation: generation,
                animationStyle: animationStyle
            )
        }
    }

    private func beginContentPresentation(
        generation: UInt,
        animationStyle: LaunchpadAnimationStyle
    ) {
        guard generation == presentationGeneration,
              store.presentation == .presenting,
              launchpadPanel.isVisible else { return }

        if animationStyle != .none {
            containerView.animateWallpaperIn(duration: animationStyle.duration)
        }

        // The GPU has replaced any retained drawable with this presentation's
        // transparent start frame, so revealing Metal cannot flash old icons.
        containerView.revealPrimedMetalContent()

        NotificationCenter.default.post(
            name: .qlaunchpadPresentationChanged,
            object: nil,
            userInfo: [
                "showing": true,
                "animationStyle": animationStyle.rawValue
            ]
        )
        // Refresh the catalog after the open animation if needed. The first-page bake
        // already waited for the initial scan so this pass does not block UI.
        DispatchQueue.main.asyncAfter(deadline: .now() + animationStyle.duration) { [weak self] in
            guard let self,
                  generation == self.presentationGeneration,
                  self.store.isPresented,
                  self.launchpadPanel.isVisible else { return }
            self.store.loadIfNeeded()
        }
        ignoreLaunchReopen = false
        ignoreReopenUntil = Date().addingTimeInterval(0.8)
        isAnimating = false
        updateStatusMenu()
    }

    // MARK: - Half-screen presentation

    private func showHalfScreenLaunchpad(on screen: NSScreen) {
        isAnimating = true
        presentationGeneration &+= 1
        let generation = presentationGeneration
        activeAnimationStyle = .fade
        capturePreviousFrontmostApplication()

        store.beginPresenting()
        LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = true
        containerView.metal.beginPresentationHold()

        prepareLaunchpadPanel(for: screen)
        containerView.layoutSubtreeIfNeeded()
        containerView.prepareForHalfScreenShow(on: screen)
        launchpadPanel.alphaValue = 0
        containerView.setHalfScreenPresentationScale(HalfScreenPanelMetrics.presentationScale)

        if NSApp.isHidden {
            NSApp.unhideWithoutActivation()
        }
        launchpadPanel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        launchpadPanel.makeKey()
        syncSettingsWindowLevel()

        containerView.metal.submitFirstPresentationFrame(style: .fade) { [weak self] in
            self?.beginHalfScreenContentPresentation(generation: generation)
        }
    }

    private func beginHalfScreenContentPresentation(generation: UInt) {
        guard generation == presentationGeneration,
              store.presentation == .presenting,
              launchpadPanel.isVisible else { return }

        containerView.revealHalfScreenContent()
        NotificationCenter.default.post(
            name: .qlaunchpadPresentationChanged,
            object: nil,
            userInfo: [
                "showing": true,
                "animationStyle": LaunchpadAnimationStyle.fade.rawValue,
                "effectiveDuration": HalfScreenPanelMetrics.fadeInDuration
            ]
        )
        ignoreLaunchReopen = false
        isInteractiveOpening = true
        finishInteractivePresentation(to: 1)
    }

    @objc private func dismissLaunchpad() {
        beginDismissal(openingAppID: nil)
    }

    @objc private func dismissRequested(_ note: Notification) {
        beginDismissal(openingAppID: note.userInfo?["openingAppID"] as? String)
    }

    private func beginDismissal(openingAppID: String?) {
        guard !isExternalDockDragActive else { return }
        // Ignore when already dismissed or mid-dismiss.
        if store.presentation == .dismissing || store.presentation == .hidden {
            if !isAnimating && !isInteractiveFinishing && launchpadPanel.isVisible {
                completeDismissal(generation: presentationGeneration)
            }
            return
        }
        if isInteractiveFinishing {
            interruptInteractiveFinishing()
        }
        interactiveTakeoverBaseProgress = nil
        guard !isAnimating || store.isHalfScreenMode else { return }
        guard store.isPresented || launchpadPanel.isVisible else {
            return
        }

        if store.panelMode.isHalfScreen {
            beginHalfScreenDismissal(openingAppID: openingAppID)
            return
        }

        ignoreLaunchReopen = false
        resetPresentationFlags()
        dismissingForAppLaunch = (openingAppID != nil)
        isAnimating = true
        presentationGeneration &+= 1
        let generation = presentationGeneration
        let animationStyle = activeAnimationStyle
        let dismissalDuration = animationStyle.dismissalDuration
            * CFTimeInterval(store.presentationProgress)
        store.beginDismissing()
        syncSettingsWindowLevel()

        var presentationInfo: [String: Any] = [
            "showing": false,
            "animationStyle": animationStyle.rawValue,
            "effectiveDuration": dismissalDuration
        ]
        if let openingAppID {
            presentationInfo["openingAppID"] = openingAppID
        }
        NotificationCenter.default.post(
            name: .qlaunchpadPresentationChanged,
            object: nil,
            userInfo: presentationInfo
        )

        if dismissalDuration <= 0.0001 {
            completeDismissal(generation: generation)
        } else if animationStyle == .fade {
            // Fade the composited panel as one surface so wallpaper, Metal
            // icons, labels and SwiftUI chrome disappear in exact sync.
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = dismissalDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                launchpadPanel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.completeDismissal(generation: generation)
                }
            })
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + dismissalDuration + 0.02) {
                self.completeDismissal(generation: generation)
            }
        }
    }

    private func beginHalfScreenDismissal(openingAppID: String?) {
        ignoreLaunchReopen = false
        resetPresentationFlags()
        dismissingForAppLaunch = (openingAppID != nil)
        isAnimating = true
        presentationGeneration &+= 1
        let generation = presentationGeneration
        activeAnimationStyle = .fade
        store.beginDismissing()
        syncSettingsWindowLevel()

        var presentationInfo: [String: Any] = [
            "showing": false,
            "animationStyle": LaunchpadAnimationStyle.fade.rawValue,
            "effectiveDuration": HalfScreenPanelMetrics.fadeOutDuration
        ]
        if let openingAppID {
            presentationInfo["openingAppID"] = openingAppID
        }
        NotificationCenter.default.post(
            name: .qlaunchpadPresentationChanged,
            object: nil,
            userInfo: presentationInfo
        )

        if store.presentationProgress <= 0.001 {
            completeDismissal(generation: generation)
            return
        }
        isInteractiveDismissing = true
        finishInteractivePresentation(to: 0)
    }

    private func completeDismissal(generation: UInt) {
        guard generation == presentationGeneration else { return }
        let launchedApp = dismissingForAppLaunch
        dismissingForAppLaunch = false
        interactiveTakeoverBaseProgress = nil
        containerView.hideImmediately()
        launchpadPanel.animationBehavior = .none
        launchpadPanel.alphaValue = 0
        launchpadPanel.orderOut(nil)
        (launchpadPanel.contentView as? LaunchpadHostView)?.cancelHalfScreenResize()
        if !store.panelMode.isHalfScreen {
            containerView.background.refreshAfterHide()
        }
        store.markHidden()
        containerView.syncHiddenRootState()
        LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = false
        resetPresentationFlags()
        syncSettingsWindowLevel()
        updateStatusMenu()
        if !launchedApp,
           settingsWindow?.isVisible != true,
           !hasVisibleAuxiliaryWindow(),
           NSApp.isActive {
            restorePreviousApplicationFocus()
        }
    }

    @objc private func quitApplication() {
        NSApp.terminate(nil)
    }

    private func updateStatusMenu() {
        let visible = launchpadPanel?.isVisible == true && store.presentation != .hidden && store.presentation != .dismissing
        let title = L10n.tr(visible ? "menu.hide" : "menu.show")
        showMenuItem?.title = title
        mainShowMenuItem?.title = title
    }

    @objc private func openSettings() {
        showSettingsWindow()
    }

    private func showSettingsWindow() {
        if let settingsWindow {
            syncSettingsWindowLevel()
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 530, height: 550),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("settings.window.title")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 530, height: 550)
        // Keep Settings above the Launchpad panel when it is opened from the
        // main window. Drop back to `.normal` once the overlay is gone so
        // updater and other app windows are not trapped underneath.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: SettingsView(store: store))
        window.center()
        settingsWindow = window
        syncSettingsWindowLevel()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Settings must sit above the fullscreen overlay, but that same level
    /// hides updater / browser windows once the overlay should go away.
    private func syncSettingsWindowLevel() {
        guard let settingsWindow else { return }
        settingsWindow.level = store.isPresented ? NSWindow.Level(Int(NSWindow.Level.screenSaver.rawValue) + 2) : .normal
    }
}
