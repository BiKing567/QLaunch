import AppKit
import Combine
import Darwin
import QLaunchpadCore
import SwiftUI

private final class ProcessOutputBox: @unchecked Sendable {
    var stdout = Data()
    var stderr = Data()
}

enum AppUninstallFallbackReason: Equatable {
    case moleMissing
    case notFound
    case ambiguous(matchedCount: Int, matchedPath: String?)
}

enum AppUninstallViewState: Equatable {
    case scanning
    case exactMatch(AppUninstallerCore.MoleDryRunReport)
    case fallback(AppUninstallFallbackReason)
    case executing(isMole: Bool)

    var isExecuting: Bool {
        if case .executing = self { return true }
        return false
    }
}

@MainActor
final class AppUninstallViewModel: ObservableObject {
    @Published var state: AppUninstallViewState
    @Published var errorMessage: String?
    @Published var isExecuting: Bool

    let app: AppInfo
    let icon: NSImage
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?

    init(
        app: AppInfo,
        icon: NSImage,
        state: AppUninstallViewState = .scanning,
        errorMessage: String? = nil
    ) {
        self.app = app
        self.icon = icon
        self.state = state
        self.errorMessage = errorMessage
        self.isExecuting = state.isExecuting
    }
}

struct AppUninstallFileRow: Identifiable {
    enum Kind {
        case primary
        case related
        case system
        case reviewOnly
    }

    let id: Int
    let kind: Kind
    let fullPath: String

    var fileName: String {
        let name = (fullPath as NSString).lastPathComponent
        return name.isEmpty ? fullPath : name
    }

    var parentDirectory: String {
        let abbreviated = (fullPath as NSString).abbreviatingWithTildeInPath
        let parent = (abbreviated as NSString).deletingLastPathComponent
        return parent.isEmpty || parent == "~" ? abbreviated : parent
    }

    var displayParentDirectory: String {
        let parent = parentDirectory
        return parent.isEmpty ? (fullPath as NSString).abbreviatingWithTildeInPath : parent
    }
}

struct AppUninstallSheetView: View {
    @ObservedObject var model: AppUninstallViewModel

    private let sheetWidth: CGFloat = 480

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .padding(.horizontal, 20)
                .padding(.top, 14)
            footer
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 16)
        }
        .frame(width: sheetWidth, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea()
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: model.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 48, height: 48)
                .shadow(color: .black.opacity(0.12), radius: 3, x: 0, y: 1.5)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.app.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(model.app.url.path)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.app.url.path)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if case .exactMatch(let report) = model.state {
                statBadge(report: report)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
    }

    private func statBadge(report: AppUninstallerCore.MoleDryRunReport) -> some View {
        let size = report.totalSize?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return VStack(alignment: .trailing, spacing: 1) {
            if !size.isEmpty {
                Text(size)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            Text(L10n.tr("appUninstall.count", report.totalRemovalItemCount))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.red.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.18), lineWidth: 0.5)
        )
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.state {
            case .scanning:
                statusCard(
                    message: L10n.tr("appUninstall.scanning"),
                    centered: true
                )

            case .exactMatch(let report):
                exactMatchContent(report: report)

            case .fallback(let reason):
                fallbackCard(reason: reason)

            case .executing(let isMole):
                statusCard(
                    message: L10n.tr(
                        isMole ? "appUninstall.executing" : "appUninstall.executingTrash"
                    ),
                    centered: true
                )
            }

            if let error = model.errorMessage, !error.isEmpty {
                errorBanner(error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusCard(message: String, centered: Bool) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(centered ? .center : .leading)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    @ViewBuilder
    private func exactMatchContent(report: AppUninstallerCore.MoleDryRunReport) -> some View {
        if report.isRunning || report.isHomebrewCask {
            VStack(alignment: .leading, spacing: 6) {
                if report.isRunning {
                    noteRow(
                        icon: "exclamationmark.triangle.fill",
                        text: L10n.tr("appUninstall.note.running"),
                        tint: .orange
                    )
                }
                if report.isHomebrewCask {
                    noteRow(
                        icon: "shippingbox.fill",
                        text: L10n.tr("appUninstall.note.brew"),
                        tint: .secondary
                    )
                }
            }
        }

        let rows = makeRows(report: report)
        if !rows.isEmpty {
            fileListCard(rows: rows)
        }
    }

    private func noteRow(icon: String, text: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 14)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func makeRows(report: AppUninstallerCore.MoleDryRunReport) -> [AppUninstallFileRow] {
        var rows: [AppUninstallFileRow] = []
        var nextID = 0
        if let primary = report.primaryAppPath, !primary.isEmpty {
            rows.append(AppUninstallFileRow(id: nextID, kind: .primary, fullPath: primary))
            nextID += 1
        }
        for path in report.relatedFiles where !path.isEmpty {
            rows.append(AppUninstallFileRow(id: nextID, kind: .related, fullPath: path))
            nextID += 1
        }
        for path in report.systemFiles where !path.isEmpty {
            rows.append(AppUninstallFileRow(id: nextID, kind: .system, fullPath: path))
            nextID += 1
        }
        for path in report.reviewOnlyFiles where !path.isEmpty {
            rows.append(AppUninstallFileRow(id: nextID, kind: .reviewOnly, fullPath: path))
            nextID += 1
        }
        return rows
    }

    private func fileListCard(rows: [AppUninstallFileRow]) -> some View {
        let estimatedRowHeight: CGFloat = 48
        let maxListHeight: CGFloat = 240
        let listHeight = min(CGFloat(rows.count) * estimatedRowHeight, maxListHeight)
        let needsScroller = CGFloat(rows.count) * estimatedRowHeight > maxListHeight
        return ScrollView(.vertical, showsIndicators: needsScroller) {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        Divider()
                            .padding(.leading, 12)
                    }
                    fileRow(row)
                }
            }
        }
        .frame(height: max(listHeight, estimatedRowHeight))
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
        )
    }

    private func fileRow(_ row: AppUninstallFileRow) -> some View {
        HStack(alignment: .center, spacing: 10) {
            tagBadge(row.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.fileName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(row.displayParentDirectory)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .help(row.fullPath)
    }

    private func tagBadge(_ kind: AppUninstallFileRow.Kind) -> some View {
        let title: String
        let tint: Color
        switch kind {
        case .primary:
            title = L10n.tr("appUninstall.tag.primary")
            tint = .red
        case .related:
            title = L10n.tr("appUninstall.tag.related")
            tint = .secondary
        case .system:
            title = L10n.tr("appUninstall.tag.system")
            tint = .orange
        case .reviewOnly:
            title = L10n.tr("appUninstall.tag.reviewOnly")
            tint = .blue
        }
        return Text(title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.12))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(tint.opacity(0.20), lineWidth: 0.5)
            )
    }

    private func fallbackCard(reason: AppUninstallFallbackReason) -> some View {
        let icon: String
        let tint: Color
        switch reason {
        case .moleMissing:
            icon = "sparkles"
            tint = .accentColor
        case .notFound, .ambiguous:
            icon = "exclamationmark.triangle.fill"
            tint = .orange
        }
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)
            Text(fallbackText(reason: reason))
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func fallbackText(reason: AppUninstallFallbackReason) -> String {
        switch reason {
        case .moleMissing:
            return L10n.tr("appUninstall.fallback.moleMissing")
        case .notFound:
            return L10n.tr("appUninstall.fallback.notFound")
        case .ambiguous(let matchedCount, let matchedPath):
            let shownPath: String
            if let matchedPath, !matchedPath.isEmpty {
                shownPath = matchedPath
            } else {
                shownPath = L10n.tr("appUninstall.unknownPath")
            }
            return L10n.tr("appUninstall.fallback.ambiguous", matchedCount, shownPath)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
                .frame(width: 14)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.red)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.red.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.red.opacity(0.2), lineWidth: 0.5)
        )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if case .exactMatch = model.state {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .frame(width: 12)
                    Text(L10n.tr("appUninstall.note.trash"))
                        .font(.system(size: 11))
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.secondary)
                .layoutPriority(0)
                Spacer(minLength: 8)
            } else {
                Spacer(minLength: 0)
            }

            Button(L10n.tr("common.cancel")) {
                model.onCancel?()
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .disabled(model.isExecuting)
            .layoutPriority(1)

            Button(primaryButtonTitle) {
                model.onConfirm?()
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(primaryButtonDisabled)
            .layoutPriority(1)
        }
    }

    private var primaryButtonTitle: String {
        switch model.state {
        case .scanning, .exactMatch, .executing(isMole: true):
            return L10n.tr("appUninstall.action.uninstall")
        case .fallback, .executing(isMole: false):
            return L10n.tr("appUninstall.action.trash")
        }
    }

    private var primaryButtonDisabled: Bool {
        switch model.state {
        case .scanning, .executing:
            return true
        case .exactMatch, .fallback:
            return false
        }
    }
}

private struct ProcessExecutionResult {
    let exitCode: Int32
    let output: String
    let launchError: String?
    var adminCancelled: Bool = false
}

/// Native sheet for previewing and running app uninstalls through Mole CLI,
/// with a safe native Trash fallback when Mole cannot guarantee an exact match.
@MainActor
final class AppUninstallCoordinator: NSObject, NSWindowDelegate {
    private let store: AppStore
    weak var parentWindow: NSWindow?
    var onExecutionStateChanged: ((Bool) -> Void)?

    private(set) var activePanel: NSPanel?
    private var activeProcess: Process?
    private var activeTask: Task<Void, Never>?

    private let sheetWidth: CGFloat = 480

    private var currentApp: AppInfo?
    private var moleExecutable: String?
    private var displayState: AppUninstallViewState = .scanning
    private var preExecutionState: AppUninstallViewState?
    private var errorMessage: String?
    private var isExecuting = false
    private var scanGeneration: UInt = 0

    // Retained SwiftUI hosting objects for state updates.
    private var viewModel: AppUninstallViewModel?
    private var hostingView: NSHostingView<AppUninstallSheetView>?
    private var viewModelCancellable: AnyCancellable?

    init(store: AppStore) {
        self.store = store
        super.init()
    }

    // MARK: - Entry points

    @objc func uninstallFromMenu(_ sender: NSMenuItem) {
        guard let appID = sender.representedObject as? String,
              let app = store.app(withID: appID) else { return }
        present(for: app, in: parentWindow ?? NSApp.keyWindow)
    }

    func present(for app: AppInfo, in parentWindow: NSWindow?) {
        if isExecuting { return }
        if activePanel != nil {
            cancelActiveDryRun()
            dismissCurrentPanel()
        }

        self.parentWindow = parentWindow
        self.currentApp = app
        self.moleExecutable = AppUninstallerCore.findMoleExecutable()
        self.errorMessage = nil
        self.preExecutionState = nil
        self.isExecuting = false
        self.scanGeneration &+= 1

        let panel = buildPanel(for: app)
        self.activePanel = panel

        if self.moleExecutable != nil {
            displayState = .scanning
        } else {
            displayState = .fallback(.moleMissing)
        }
        render()

        if let parentWindow {
            parentWindow.beginSheet(panel) { [weak self, weak panel] _ in
                guard let self, let panel, self.activePanel === panel else { return }
                self.cancelActiveDryRun()
                self.activePanel = nil
                self.clearViewReferences()
                self.currentApp = nil
                if let window = self.parentWindow, window.isVisible {
                    window.makeKey()
                }
            }
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }

        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, panel.isVisible else { return }
            panel.makeKeyAndOrderFront(nil)
            _ = self
        }

        if let executable = moleExecutable {
            startDryRun(app: app, executable: executable)
        }
    }

    // MARK: - Panel construction

    private func buildPanel(for app: AppInfo) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: sheetWidth, height: 220),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.tr("appUninstall.title")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.backgroundColor = .windowBackgroundColor
        panel.hasShadow = true
        panel.delegate = self

        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let icon = AppIconSource.shared.image(
            for: app,
            size: 96,
            appearance: panel.effectiveAppearance
        )
        let model = AppUninstallViewModel(app: app, icon: icon, state: displayState)
        model.onCancel = { [weak self] in
            self?.cancelUninstall()
        }
        model.onConfirm = { [weak self] in
            self?.confirmUninstall()
        }
        self.viewModel = model

        let hosting = NSHostingView(rootView: AppUninstallSheetView(model: model))
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        hosting.safeAreaRegions = []
        hosting.frame = NSRect(x: 0, y: 0, width: sheetWidth, height: 220)
        self.hostingView = hosting
        panel.contentView = hosting

        viewModelCancellable = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.syncPanelSize(animated: true)
            }
        }

        return panel
    }

    // MARK: - Rendering

    private func render() {
        guard let panel = activePanel else { return }

        viewModel?.state = displayState
        if let errorMessage, !errorMessage.isEmpty {
            viewModel?.errorMessage = errorMessage
        } else {
            viewModel?.errorMessage = nil
        }
        viewModel?.isExecuting = displayState.isExecuting

        panel.standardWindowButton(.closeButton)?.isEnabled = !displayState.isExecuting
        syncPanelSize(animated: panel.isVisible)
    }

    private func syncPanelSize(animated: Bool) {
        guard let panel = activePanel, let hosting = hostingView else { return }
        hosting.layoutSubtreeIfNeeded()
        let fittingSize = hosting.fittingSize
        let fittedWidth = sheetWidth
        let fittedHeight = max(120, ceil(fittingSize.height))
        let targetContentSize = NSSize(width: fittedWidth, height: fittedHeight)
        let newFrameSize = panel.frameRect(
            forContentRect: NSRect(origin: .zero, size: targetContentSize)
        ).size
        var frame = panel.frame
        guard abs(frame.size.width - newFrameSize.width) > 0.5
            || abs(frame.size.height - newFrameSize.height) > 0.5
        else { return }
        // Keep the top edge anchored while the sheet grows or shrinks.
        frame.origin.y += frame.size.height - newFrameSize.height
        frame.size = newFrameSize
        panel.setFrame(frame, display: true, animate: animated && panel.isVisible)
    }

    // MARK: - Dry run

    private func startDryRun(app: AppInfo, executable: String) {
        let generation = scanGeneration
        let query = AppUninstallerCore.moleQueryName(
            for: app.url,
            fallbackDisplayName: app.name
        )
        let process = makeProcess(
            executable: executable,
            arguments: ["uninstall", "--dry-run", query]
        )
        activeProcess = process
        activeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Self.executeProcess(process: process, input: "y\n\n")
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.scanGeneration == generation, !self.isExecuting else { return }
                guard self.currentApp?.id == app.id else { return }
                self.activeProcess = nil
                self.activeTask = nil
                self.handleDryRunCompleted(
                    result: result,
                    app: app,
                    executable: executable
                )
            }
        }
    }

    private func handleDryRunCompleted(
        result: ProcessExecutionResult,
        app: AppInfo,
        executable: String
    ) {
        if result.launchError != nil {
            displayState = .fallback(.moleMissing)
            errorMessage = nil
            render()
            return
        }
        let report = AppUninstallerCore.parseDryRunOutput(result.output)
        switch AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: app.url
        ) {
        case .exactMatch(let report):
            displayState = .exactMatch(report)
            errorMessage = nil
        case .notFound:
            displayState = .fallback(.notFound)
            errorMessage = nil
        case .ambiguousOrMismatch(let matchedCount, let matchedPath):
            displayState = .fallback(.ambiguous(
                matchedCount: matchedCount,
                matchedPath: matchedPath
            ))
            errorMessage = nil
        }
        render()
    }

    // MARK: - Actions

    @objc private func cancelUninstall() {
        guard !isExecuting else { return }
        cancelActiveDryRun()
        dismissCurrentPanel()
    }

    @objc private func confirmUninstall() {
        guard !isExecuting, let app = currentApp else { return }
        switch displayState {
        case .exactMatch:
            if let executable = moleExecutable {
                performMoleUninstall(app: app, executable: executable)
            } else {
                performNativeRecycle(app: app)
            }
        case .fallback:
            performNativeRecycle(app: app)
        case .scanning, .executing:
            return
        }
    }

    private func performMoleUninstall(app: AppInfo, executable: String) {
        guard !isExecuting else { return }
        errorMessage = nil
        preExecutionState = displayState
        isExecuting = true
        displayState = .executing(isMole: true)
        render()

        let query = AppUninstallerCore.moleQueryName(
            for: app.url,
            fallbackDisplayName: app.name
        )
        let process = makeProcess(
            executable: executable,
            arguments: ["uninstall", query]
        )
        activeProcess = process

        onExecutionStateChanged?(true)

        let targetAppURL = app.url
        let appName = app.name
        let promptParentWindow = activePanel ?? parentWindow
        let adminPrompt: @Sendable () -> String? = {
            var password: String?
            let semaphore = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L10n.tr("appUninstall.adminPrompt.title")
                alert.informativeText = L10n.tr("appUninstall.adminPrompt.message", appName)

                let passwordField = NSSecureTextField(string: "")
                passwordField.placeholderString = L10n.tr("appUninstall.adminPrompt.placeholder")
                passwordField.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
                passwordField.usesSingleLineMode = true
                passwordField.isEditable = true
                passwordField.isSelectable = true
                alert.accessoryView = passwordField

                let confirmButton = alert.addButton(
                    withTitle: L10n.tr("appUninstall.adminPrompt.confirm")
                )
                confirmButton.keyEquivalent = "\r"
                confirmButton.keyEquivalentModifierMask = []
                let cancelButton = alert.addButton(withTitle: L10n.tr("common.cancel"))
                cancelButton.keyEquivalent = "\u{1b}"
                cancelButton.keyEquivalentModifierMask = []

                let finish: (NSApplication.ModalResponse) -> Void = { response in
                    password = response == .alertFirstButtonReturn
                        ? passwordField.stringValue
                        : nil
                    semaphore.signal()
                }

                NSApp.activate(ignoringOtherApps: true)
                if let window = promptParentWindow,
                   window.isVisible,
                   window.attachedSheet == nil {
                    alert.beginSheetModal(for: window, completionHandler: finish)
                    DispatchQueue.main.async { [weak alert] in
                        guard let alert else { return }
                        alert.window.makeKey()
                        alert.window.makeFirstResponder(passwordField)
                    }
                } else {
                    DispatchQueue.main.async { [weak alert] in
                        guard let alert else { return }
                        alert.window.makeKeyAndOrderFront(nil)
                        alert.window.makeFirstResponder(passwordField)
                    }
                    finish(alert.runModal())
                }
            }
            semaphore.wait()
            return password
        }

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isExecuting = false
                self.activeProcess = nil
                self.activeTask = nil
                self.onExecutionStateChanged?(false)
            }
            let result = await Task.detached(priority: .userInitiated) {
                Self.executeProcessInPTY(
                    process: process,
                    targetAppURL: targetAppURL,
                    adminPrompt: adminPrompt
                )
            }.value
            let appStillExists = FileManager.default.fileExists(atPath: app.url.path)
            let outcome: AppUninstallerCore.MoleExecutionOutcome
            if result.adminCancelled {
                outcome = .adminDenied
            } else {
                outcome = AppUninstallerCore.evaluateExecutionResult(
                    exitCode: result.exitCode,
                    rawOutput: result.output,
                    appStillExists: appStillExists
                )
            }
            switch outcome {
            case .succeeded:
                self.dismissAfterSuccess()
            case .adminDenied:
                self.restoreAfterFailure(
                    message: L10n.tr("appUninstall.error.adminDenied")
                )
            case .failed(let reason):
                self.restoreAfterFailure(
                    message: L10n.tr("appUninstall.error.failed", reason)
                )
            }
        }
    }

    private func performNativeRecycle(app: AppInfo) {
        guard !isExecuting else { return }
        errorMessage = nil
        preExecutionState = displayState
        isExecuting = true
        displayState = .executing(isMole: false)
        render()

        onExecutionStateChanged?(true)

        NSWorkspace.shared.recycle([app.url]) { [weak self] _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.isExecuting = false
                    self.preExecutionState = nil
                    self.onExecutionStateChanged?(false)
                }
                if let error {
                    self.restoreAfterFailure(
                        message: L10n.tr(
                            "appUninstall.error.recycleFailed",
                            error.localizedDescription
                        )
                    )
                    return
                }
                if FileManager.default.fileExists(atPath: app.url.path) {
                    self.restoreAfterFailure(
                        message: L10n.tr("appUninstall.error.stillExists")
                    )
                    return
                }
                self.dismissAfterSuccess()
            }
        }
    }

    private func restoreAfterFailure(message: String) {
        isExecuting = false
        displayState = preExecutionState ?? .fallback(.notFound)
        preExecutionState = nil
        errorMessage = message
        render()
    }

    private func dismissAfterSuccess() {
        preExecutionState = nil
        if let panel = activePanel {
            activePanel = nil
            if let parent = panel.sheetParent {
                parent.endSheet(panel)
            } else {
                panel.close()
            }
        }
        clearViewReferences()
        currentApp = nil
        if let parentWindow, parentWindow.isVisible {
            parentWindow.makeKey()
        }
        store.load(force: true)
    }

    // MARK: - Process helpers

    private func makeProcess(executable: String, arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["HOME"] = NSHomeDirectory()
        environment["TERM"] = "xterm-256color"
        environment["MOLE_DELETE_MODE"] = "trash"
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        return process
    }

    private static func runDetached(
        process: Process,
        input: String
    ) async -> ProcessExecutionResult {
        await Task.detached(priority: .userInitiated) {
            executeProcess(process: process, input: input)
        }.value
    }

    private nonisolated static func executeProcess(
        process: Process,
        input: String
    ) -> ProcessExecutionResult {
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            return ProcessExecutionResult(
                exitCode: -1,
                output: error.localizedDescription,
                launchError: error.localizedDescription
            )
        }

        let writeHandle = stdinPipe.fileHandleForWriting
        _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        if let data = input.data(using: .utf8) {
            try? writeHandle.write(contentsOf: data)
        }
        try? writeHandle.close()

        let box = ProcessOutputBox()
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

        return ProcessExecutionResult(
            exitCode: process.terminationStatus,
            output: combined,
            launchError: nil
        )
    }

    private nonisolated static func executeProcessInPTY(
        process: Process,
        targetAppURL: URL,
        adminPrompt: @escaping @Sendable () -> String?
    ) -> ProcessExecutionResult {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var winSize = winsize(ws_row: 40, ws_col: 160, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &winSize) == 0 else {
            let message = String(cString: strerror(errno))
            return ProcessExecutionResult(
                exitCode: -1,
                output: message,
                launchError: message
            )
        }

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle

        do {
            try process.run()
        } catch {
            Darwin.close(masterFD)
            Darwin.close(slaveFD)
            return ProcessExecutionResult(
                exitCode: -1,
                output: error.localizedDescription,
                launchError: error.localizedDescription
            )
        }

        // The child owns the slave fd now; the parent must close its copy so
        // reads observe EOF/EIO when the child exits.
        Darwin.close(slaveFD)
        _ = fcntl(masterFD, F_SETNOSIGPIPE, 1)

        var accumulatedData = Data()
        var recentClean = ""
        var sentYN = false
        var sentEnter = false
        var userCancelledAdmin = false

        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(masterFD, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n <= 0 { break }

            let chunk = Data(buffer[0..<n])
            accumulatedData.append(chunk)

            let chunkString = String(decoding: chunk, as: UTF8.self)
            let cleanChunk = AppUninstallerCore.stripANSI(chunkString)
            recentClean.append(cleanChunk)
            if recentClean.count > 8192 {
                recentClean = String(recentClean.suffix(8192))
            }

            guard let prompt = AppUninstallerCore.detectPTYPrompt(
                in: recentClean,
                alreadySentYN: sentYN,
                alreadySentEnter: sentEnter
            ) else {
                continue
            }

            switch prompt {
            case .initialYNConfirm:
                sentYN = true
                writeAll("y\n", to: masterFD)
                recentClean = ""

            case .finalEnterConfirm:
                sentEnter = true
                let accumulatedClean = AppUninstallerCore.stripANSI(
                    String(decoding: accumulatedData, as: UTF8.self)
                )
                let report = AppUninstallerCore.parseDryRunOutput(accumulatedClean)
                let verdict = AppUninstallerCore.validateExactMatch(
                    report: report,
                    targetAppURL: targetAppURL
                )
                switch verdict {
                case .exactMatch(_):
                    // Mole drains pending input for ~10ms after showing the
                    // prompt; wait so the confirmation is not discarded.
                    Thread.sleep(forTimeInterval: 0.15)
                    writeAll("y", to: masterFD)
                case .notFound, .ambiguousOrMismatch(_, _):
                    writeAll("\u{1b}", to: masterFD)
                }
                recentClean = ""

            case .sudoPassword:
                recentClean = ""
                if let password = adminPrompt() {
                    let data = Data((password + "\n").utf8)
                    writeAll(data, to: masterFD)
                } else {
                    userCancelledAdmin = true
                    writeAll("\u{03}", to: masterFD)
                    if process.isRunning {
                        process.terminate()
                    }
                }
            }
        }

        process.waitUntilExit()
        Darwin.close(masterFD)

        let output = String(decoding: accumulatedData, as: UTF8.self)
        return ProcessExecutionResult(
            exitCode: process.terminationStatus,
            output: output,
            launchError: nil,
            adminCancelled: userCancelledAdmin
        )
    }

    private nonisolated static func writeAll(_ string: String, to fd: Int32) {
        writeAll(Data(string.utf8), to: fd)
    }

    private nonisolated static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            let total = data.count
            while offset < total {
                let written = Darwin.write(fd, base + offset, total - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if written == 0 { break }
                offset += written
            }
        }
    }

    // MARK: - Dismissal and cleanup

    private func cancelActiveDryRun() {
        scanGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        if let process = activeProcess {
            if process.isRunning {
                process.terminate()
            }
            activeProcess = nil
        }
    }

    private func dismissCurrentPanel() {
        guard !isExecuting else { return }
        guard let panel = activePanel else { return }
        activePanel = nil
        if let parent = panel.sheetParent {
            parent.endSheet(panel)
        } else {
            panel.close()
        }
        clearViewReferences()
        currentApp = nil
        if let parentWindow, parentWindow.isVisible {
            parentWindow.makeKey()
        }
    }

    private func clearViewReferences() {
        viewModelCancellable?.cancel()
        viewModelCancellable = nil
        viewModel = nil
        hostingView = nil
        errorMessage = nil
        preExecutionState = nil
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === activePanel else { return true }
        guard !isExecuting else { return false }
        cancelActiveDryRun()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === activePanel else { return }
        cancelActiveDryRun()
        activePanel = nil
        clearViewReferences()
        currentApp = nil
        if let parentWindow, parentWindow.isVisible {
            parentWindow.makeKey()
        }
    }
}
