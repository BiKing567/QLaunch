import Foundation

public enum LaunchpadVisualSlotMap {
    /// Builds an `itemID -> global slot` map in a single linear pass.
    /// In custom-paging mode, slots come from `customPages` (`page * rootPageCapacity + slot`)
    /// with sequential index fallback for any item missing from `customPages`.
    /// In all other modes (normal paging, infinite canvas, folder, search), each item's slot is its index.
    public static func build(
        itemIDs: [String],
        useCustomPaging: Bool,
        rootPageCapacity: Int,
        customPages: [LaunchpadCustomPage]
    ) -> [String: Double] {
        var slots: [String: Double] = [:]
        slots.reserveCapacity(itemIDs.count)

        if useCustomPaging {
            let cap = max(rootPageCapacity, 1)
            var customSlotByID: [String: Int] = [:]
            customSlotByID.reserveCapacity(itemIDs.count)
            for (pageIndex, page) in customPages.enumerated() {
                let pageBase = pageIndex * cap
                for (slot, itemID) in page.itemIDs.enumerated() where customSlotByID[itemID] == nil {
                    customSlotByID[itemID] = pageBase + slot
                }
            }
            for (index, itemID) in itemIDs.enumerated() {
                slots[itemID] = Double(customSlotByID[itemID] ?? index)
            }
            return slots
        }

        for (index, itemID) in itemIDs.enumerated() {
            slots[itemID] = Double(index)
        }
        return slots
    }
}
