import AppKit
import Metal
import XCTest
@testable import QLaunchpad
import QLaunchpadCore

@MainActor
final class SplitDepthContainerTests: XCTestCase {
    private struct DefaultsSnapshot {
        private let defaults = UserDefaults.standard
        private let values: [(key: String, value: Any?)]

        init(keys: [String]) {
            values = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        }

        func restore() {
            for entry in values {
                if let value = entry.value {
                    defaults.set(value, forKey: entry.key)
                } else {
                    defaults.removeObject(forKey: entry.key)
                }
            }
        }
    }

    func testHalfScreenQualityRoutesOpenAndCloseAccordingToSplitDepthFlag() throws {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fixedHome = environment["CFFIXED_USER_HOME"] ?? ""
        let isScratchHome: (String) -> Bool = {
            $0.hasPrefix("/private/tmp/") || $0.hasPrefix("/tmp/")
        }
        guard isScratchHome(home), isScratchHome(fixedHome) else {
            throw XCTSkip(
                "Run with HOME and CFFIXED_USER_HOME pointing at an isolated scratch directory"
            )
        }
        guard Bundle.main.bundleIdentifier != LaunchpadPreferenceStore.releaseDomain,
              Bundle.main.bundleIdentifier != LaunchpadPreferenceStore.developmentDomain else {
            throw XCTSkip("Refusing to modify a production preference domain")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable")
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            throw XCTSkip("Folder transitions are disabled by Reduce Motion")
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("Display unavailable")
        }
        let calculatorPath = "/System/Applications/Calculator.app"
        guard FileManager.default.fileExists(atPath: calculatorPath) else {
            throw XCTSkip("Calculator.app unavailable for synthetic catalog entries")
        }

        let splitEnabled = environment[SplitDepthExperiment.environmentKey] == "1"
        let expectedOpenRoute: SplitDepthRoute = splitEnabled ? .split : .legacy
        let defaults = UserDefaults.standard
        let defaultsSnapshot = DefaultsSnapshot(keys: [
            LaunchpadPanelMode.defaultsKey,
            HalfScreenPreferences.canvasKey,
            HalfScreenPreferences.gridColumnsKey,
            HalfScreenPreferences.gridRowsKey,
            HalfScreenPreferences.gridIconPointSizeKey,
            IconRenderQuality.defaultsKey,
            LaunchpadPersistence.layoutModeKey,
            HalfScreenPagination.pagesKey,
            LaunchpadPersistence.itemOrderKey,
            LaunchpadPersistence.foldersKey,
            LaunchpadPersistence.hiddenAppsKey,
            LaunchpadPersistence.paginationTypeKey,
            LaunchpadPersistence.pagesKey,
        ])
        defer { defaultsSnapshot.restore() }

        let token = UUID().uuidString
        let entries = (0..<6).map { index in
            CachedAppEntry(
                id: "split-depth-test.\(token).app.\(index)",
                name: "Synthetic App \(index)",
                path: calculatorPath,
                bundleIdentifier: "test.qlaunch.split-depth.\(token).\(index)"
            )
        }
        let domain = LaunchpadPreferenceStore.releaseDomain
        let originalLayout = LaunchpadPreferenceStore.readLayout(domain: domain)
        defer {
            LaunchpadPreferenceStore.writeLayout(domain: domain, originalLayout)
        }
        XCTAssertTrue(
            LaunchpadPreferenceStore.writeLayout(
                domain: domain,
                LaunchpadPersistedLayout(
                    itemOrder: entries.map(\.id),
                    foldersData: Data(),
                    hiddenIDs: [],
                    paginationType: .continuous
                )
            )
        )

        defaults.set(
            LaunchpadPanelMode.halfScreen.rawValue,
            forKey: LaunchpadPanelMode.defaultsKey
        )
        defaults.set(false, forKey: HalfScreenPreferences.canvasKey)
        defaults.set(
            HalfScreenGridConfiguration.defaultColumns,
            forKey: HalfScreenPreferences.gridColumnsKey
        )
        defaults.set(
            HalfScreenGridConfiguration.defaultRows,
            forKey: HalfScreenPreferences.gridRowsKey
        )
        defaults.set(
            Double(HalfScreenGridConfiguration.defaultIconPointSize),
            forKey: HalfScreenPreferences.gridIconPointSizeKey
        )
        defaults.set(
            IconRenderQuality.quality.rawValue,
            forKey: IconRenderQuality.defaultsKey
        )
        defaults.set(
            LaunchpadLayoutMode.user.storageValue,
            forKey: LaunchpadPersistence.layoutModeKey
        )

        let store = AppStore(cachedEntries: entries)
        XCTAssertTrue(store.isHalfScreenMode)
        XCTAssertEqual(IconRenderQuality.current, .quality)
        XCTAssertEqual(store.layoutMode, .user)
        let folder = try XCTUnwrap(
            store.createFolder(with: entries.prefix(4).map(\.id))
        )
        store.markVisible()

        let visibleFrame = screen.visibleFrame
        let panelFrame = HalfScreenPanelMetrics.automaticFrame(
            in: visibleFrame,
            minimumHeight: HalfScreenPanelMetrics.minimumHeight
        )
        let panelSize = panelFrame.size
        let windowFrame = HalfScreenPanelMetrics.windowFrame(for: panelFrame)
        let container = LaunchpadContainerView(store: store)
        let host = LaunchpadHostView(containerView: container)
        host.panelSize = panelSize
        let window = NSWindow(
            contentRect: windowFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        window.contentView = host
        window.setFrame(windowFrame, display: false)
        host.panelCenterInHost = CGPoint(
            x: panelFrame.midX - window.frame.minX,
            y: panelFrame.midY - window.frame.minY
        )
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        defer {
            container.hideImmediately()
            host.cancelHalfScreenResize()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        container.prepareForHalfScreenShow(on: screen)
        container.revealHalfScreenContent()
        container.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual(container.bounds.size.width, panelSize.width, accuracy: 0.001)
        XCTAssertEqual(container.bounds.size.height, panelSize.height, accuracy: 0.001)

        _ = XCTContext.runActivity(named: "Prime the root folder tile") { _ in
            drive(
                container: container,
                window: window,
                timeout: 4,
                until: {
                    container.metal.displayedFolderID == nil
                        && container.metal.displayedItems.map(\.id) == store.displayItems.map(\.id)
                }
            )
        }
        XCTAssertEqual(container.currentDepthRoute, .legacy)
        XCTAssertTrue(
            container.metal.displayedItems.contains { $0.id == folder.id },
            "The root grid must be displayed before opening the synthetic folder"
        )

        store.enterFolder(folder.id)
        XCTAssertEqual(container.currentDepthRoute, .legacy)

        if splitEnabled {
            let enteredSplit = drive(
                container: container,
                window: window,
                timeout: 8,
                until: {
                    container.currentDepthRoute == .split
                }
            )
            XCTAssertTrue(
                enteredSplit,
                "QL_SPLIT_DEPTH=1 did not activate split while opening; route=\(container.currentDepthRoute)"
            )
        }

        let opened = drive(
            container: container,
            window: window,
            timeout: 10,
            until: {
                store.openedFolderID == folder.id
                    && container.metal.displayedFolderID == folder.id
                    && !store.isFolderTransitionActive
                    && !container.metal.isFolderTransitionActive
                    && !container.metal.isPreparingFolderOpen
            }
        )
        XCTAssertTrue(opened, "The folder did not finish opening")
        XCTAssertEqual(container.currentDepthRoute, expectedOpenRoute)

        let routeWhileClosing = container.currentDepthRoute
        store.exitFolder()
        XCTAssertNil(store.openedFolderID)
        XCTAssertEqual(container.currentDepthRoute, routeWhileClosing)
        XCTAssertEqual(container.currentDepthRoute, expectedOpenRoute)

        let closed = drive(
            container: container,
            window: window,
            timeout: 10,
            until: {
                store.openedFolderID == nil
                    && container.metal.displayedFolderID == nil
                    && !store.isFolderTransitionActive
                    && !container.metal.isFolderTransitionActive
                    && !container.metal.isPreparingFolderOpen
                    && container.currentDepthRoute == .legacy
            }
        )
        XCTAssertTrue(closed, "The folder did not finish closing and reset to legacy")
        XCTAssertEqual(container.currentDepthRoute, .legacy)
    }

    @discardableResult
    private func drive(
        container: LaunchpadContainerView,
        window: NSWindow,
        timeout: TimeInterval,
        until condition: () -> Bool
    ) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            container.metal.needsDisplay = true
            window.displayIfNeeded()
            container.metal.draw()
            if condition() {
                return true
            }
            _ = RunLoop.main.run(
                mode: .default,
                before: Date(timeIntervalSinceNow: 0.01)
            )
        }
        container.metal.needsDisplay = true
        window.displayIfNeeded()
        container.metal.draw()
        return condition()
    }
}
