import CoreGraphics
import Foundation
import QLaunchpadCore

extension FolderCardMetrics {
    init(
        boundsSize: CGSize,
        safeInsets: LaunchpadSafeInsets = .zero,
        itemCount: Int
    ) {
        let preset = GridLayoutPreset.current
        let rootMetrics = GridMetrics(size: boundsSize, safeInsets: safeInsets)
        let columns = CGFloat(min(7, rootMetrics.layoutColumns))
        let available = boundsSize.width - safeInsets.left - safeInsets.right - 48
        let fittedSize = max(8, floor(available / columns) - 32)
        self.init(
            boundsSize: boundsSize,
            safeInsets: safeInsets,
            itemCount: itemCount,
            targetColumns: rootMetrics.layoutColumns,
            maxVisibleRows: rootMetrics.layoutRows,
            iconSize: preset == .halfScreen ? min(rootMetrics.iconSize, fittedSize) : rootMetrics.iconSize
        )
    }
}
