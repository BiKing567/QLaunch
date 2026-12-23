import AppKit

/// Alert sheet for editing an app's search note.
@MainActor
final class AppNoteEditor: NSObject {
    private let store: AppStore
    weak var parentWindow: NSWindow?

    private var activeAlert: NSAlert?

    init(store: AppStore) {
        self.store = store
    }

    @objc func noteFromMenu(_ sender: NSMenuItem) {
        guard let appID = sender.representedObject as? String,
              let app = store.app(withID: appID) else { return }
        present(for: app, in: parentWindow ?? NSApp.keyWindow)
    }

    func present(for app: AppInfo, in parentWindow: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.tr("context.appNote")
        alert.informativeText = L10n.tr("appNote.description")

        let saveButton = alert.addButton(withTitle: L10n.tr("common.save"))
        saveButton.keyEquivalent = "\r"
        saveButton.keyEquivalentModifierMask = []
        let cancelButton = alert.addButton(withTitle: L10n.tr("common.cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.keyEquivalentModifierMask = []

        let field = NSTextField(string: store.note(for: app.id))
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        field.usesSingleLineMode = true
        field.isEditable = true
        field.isSelectable = true
        alert.accessoryView = field

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, weak alert] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.store.setNote(field.stringValue, for: app.id)
            }
            if let alert, self.activeAlert === alert {
                self.activeAlert = nil
            }
            if let parentWindow, parentWindow.isVisible {
                parentWindow.makeKey()
            }
        }

        if let parentWindow {
            activeAlert = alert
            alert.beginSheetModal(for: parentWindow, completionHandler: completion)
            DispatchQueue.main.async { [weak alert] in
                guard let alert else { return }
                let alertWindow = alert.window
                alertWindow.makeKeyAndOrderFront(nil)
                alertWindow.makeFirstResponder(field)
                field.selectText(nil)
            }
        } else {
            field.selectText(nil)
            completion(alert.runModal())
        }
    }
}
