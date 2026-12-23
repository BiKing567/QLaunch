import AppKit

/// Sheet panel for editing an app's display name.
@MainActor
final class AppRenameEditor: NSObject, NSTextFieldDelegate {
    private let store: AppStore
    weak var parentWindow: NSWindow?

    private var panel: NSPanel?
    private var appID: String?
    private var textField: NSTextField?
    private var confirmButton: NSButton?

    init(store: AppStore) {
        self.store = store
    }

    @objc func renameFromMenu(_ sender: NSMenuItem) {
        guard let appID = sender.representedObject as? String,
              let app = store.app(withID: appID) else { return }
        present(for: app, in: parentWindow ?? NSApp.keyWindow)
    }

    func present(for app: AppInfo, in parentWindow: NSWindow?) {
        dismissCurrentPanel()
        self.parentWindow = parentWindow
        self.appID = app.id

        let width: CGFloat = 400
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 170),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.tr("common.rename")
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 170))
        panel.contentView = content

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        let descriptionLabel = NSTextField(wrappingLabelWithString: L10n.tr("appRename.description"))
        descriptionLabel.font = .systemFont(ofSize: 13)
        descriptionLabel.textColor = .secondaryLabelColor
        descriptionLabel.preferredMaxLayoutWidth = width - 40
        stack.addArrangedSubview(descriptionLabel)

        let nameLabel = NSTextField(labelWithString: L10n.tr("appRename.name"))
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(nameLabel)

        let field = NSTextField(string: app.name)
        field.placeholderString = app.appName.original
        field.usesSingleLineMode = true
        field.isEditable = true
        field.isSelectable = true
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: width - 40).isActive = true
        stack.addArrangedSubview(field)
        self.textField = field

        let restoreButton = NSButton(
            title: L10n.tr("appRename.defaultName"),
            target: self,
            action: #selector(restoreDefaultName)
        )
        restoreButton.bezelStyle = .rounded

        let cancelButton = NSButton(
            title: L10n.tr("common.cancel"),
            target: self,
            action: #selector(cancelEditing)
        )
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.keyEquivalentModifierMask = []

        let confirmButton = NSButton(
            title: L10n.tr("appRename.confirm"),
            target: self,
            action: #selector(confirmEditing)
        )
        confirmButton.bezelStyle = .rounded
        confirmButton.keyEquivalent = "\r"
        confirmButton.keyEquivalentModifierMask = []
        self.confirmButton = confirmButton

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [restoreButton, spacer, cancelButton, confirmButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalToConstant: width - 40).isActive = true
        stack.addArrangedSubview(buttonRow)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20)
        ])

        updateConfirmState()
        self.panel = panel

        if let parentWindow {
            parentWindow.beginSheet(panel) { [weak self, weak panel] _ in
                guard let self, let panel, self.panel === panel else { return }
                self.clearState()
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
            panel.makeFirstResponder(self.textField)
            self.textField?.selectText(nil)
        }
    }

    private func updateConfirmState() {
        let trimmed = textField?.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        confirmButton?.isEnabled = !trimmed.isEmpty
    }

    func controlTextDidChange(_ obj: Notification) {
        updateConfirmState()
    }

    @objc private func restoreDefaultName() {
        guard let appID, let app = store.app(withID: appID) else { return }
        textField?.stringValue = app.appName.original
        updateConfirmState()
        textField?.selectText(nil)
    }

    @objc private func confirmEditing() {
        guard let appID, let textField else { return }
        let trimmed = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.setCustomName(trimmed, for: appID)
        dismissCurrentPanel()
    }

    @objc private func cancelEditing() {
        dismissCurrentPanel()
    }

    private func dismissCurrentPanel() {
        guard let panel else { return }
        if let sheetParent = panel.sheetParent {
            sheetParent.endSheet(panel)
        } else {
            panel.close()
        }
        clearState()
        if let parentWindow, parentWindow.isVisible {
            parentWindow.makeKey()
        }
    }

    private func clearState() {
        panel = nil
        appID = nil
        textField = nil
        confirmButton = nil
    }
}
