import AppKit
import SwiftUI

struct ApplicationSourceItem: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let iconPath: String
    let isRemovable: Bool

    static func systemDefaults() -> [ApplicationSourceItem] {
        AppScanner.defaultRoots
            .map(\.standardizedFileURL)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { item(at: $0, isRemovable: false) }
    }

    static func custom(paths: [String]) -> [ApplicationSourceItem] {
        let defaultIDs = Set(systemDefaults().map(\.id))
        return paths
            .filter { !defaultIDs.contains($0) }
            .map { item(at: URL(fileURLWithPath: $0).standardizedFileURL, isRemovable: true) }
    }

    private static func item(at url: URL, isRemovable: Bool) -> ApplicationSourceItem {
        let path = url.path
        return ApplicationSourceItem(
            id: path,
            title: FileManager.default.displayName(atPath: path),
            subtitle: (path as NSString).abbreviatingWithTildeInPath,
            iconPath: path,
            isRemovable: isRemovable
        )
    }
}

struct ApplicationSourceList: View {
    private static let rowHeight: CGFloat = 40
    private static let buttonBarHeight: CGFloat = 34
    private static let minVisibleRows = 3
    private static let maxVisibleRows = 5

    var items: [ApplicationSourceItem]
    @Binding var selection: String?
    var isLoading: Bool
    var onAdd: () -> Void
    var onRemove: () -> Void
    var onRescan: () -> Void
    var onReveal: (ApplicationSourceItem) -> Void

    private var selectedItem: ApplicationSourceItem? {
        items.first { $0.id == selection }
    }

    private var canRemoveSelection: Bool {
        selectedItem?.isRemovable == true
    }

    private var listHeight: CGFloat {
        let rows = min(max(items.count, Self.minVisibleRows), Self.maxVisibleRows)
        return CGFloat(rows) * Self.rowHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            List(items, selection: $selection) { item in
                row(for: item)
                    .tag(item.id)
                    .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                    .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, Self.rowHeight)
            .frame(height: listHeight)
            .onDeleteCommand {
                if canRemoveSelection {
                    onRemove()
                }
            }

            Divider()

            buttonBar
        }
    }

    private func row(for item: ApplicationSourceItem) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: sourceIcon(for: item.iconPath))
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: NSFont.systemFontSize, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(item.subtitle)
                    .font(.system(size: NSFont.smallSystemFontSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)
        }
        .frame(height: Self.rowHeight - 4)
        .contentShape(Rectangle())
        .help(item.subtitle)
        .onTapGesture(count: 2) {
            onReveal(item)
        }
        .contextMenu {
            Button(L10n.tr("common.revealInFinder")) {
                onReveal(item)
            }
            if item.isRemovable {
                Divider()
                Button(L10n.tr("common.remove")) {
                    selection = item.id
                    onRemove()
                }
            }
        }
    }

    private var buttonBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .frame(width: 22, height: 18)
                }
                .accessibilityLabel(L10n.tr("sources.add"))

                Button(action: onRemove) {
                    Image(systemName: "minus")
                        .frame(width: 22, height: 18)
                }
                .disabled(!canRemoveSelection)
                .accessibilityLabel(L10n.tr("sources.removeSelected"))
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.tr("sources.addOrRemove"))
            .help(L10n.tr("sources.addOrRemove.help"))

            Spacer()

            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }

            Button(L10n.tr("sources.rescan"), action: onRescan)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(isLoading)
                .accessibilityLabel(L10n.tr("sources.rescan.accessibility"))
        }
        .padding(.horizontal, 8)
        .frame(height: Self.buttonBarHeight)
    }

    private func sourceIcon(for path: String) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 28, height: 28)
        return icon
    }
}
