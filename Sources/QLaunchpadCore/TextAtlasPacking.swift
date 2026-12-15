import Foundation

/// Pure bin-packing helpers for sizing power-of-two text atlas sheets to their glyphs.
public enum TextAtlasPacking {
    public static func nextPowerOfTwo(_ value: Int) -> Int {
        var size = 64
        while size < value { size *= 2 }
        return size
    }

    /// Pack into the smallest POT sheet that holds every glyph (one sheet if possible).
    public static func compactAtlasSize(
        glyphs: [(width: Int, height: Int)],
        maxWidth: Int,
        maxHeight: Int
    ) -> (width: Int, height: Int) {
        let clampedMaxWidth = max(64, maxWidth)
        let clampedMaxHeight = max(64, maxHeight)
        var packWidth = min(512, clampedMaxWidth)
        while true {
            let packed = simulatePack(glyphs, atlasWidth: packWidth, atlasHeight: clampedMaxHeight)
            if packed.sheetCount == 1 {
                let height = min(clampedMaxHeight, nextPowerOfTwo(max(packed.usedHeight, 64)))
                return (packWidth, height)
            }
            if packWidth >= clampedMaxWidth {
                return (clampedMaxWidth, clampedMaxHeight)
            }
            packWidth = min(clampedMaxWidth, packWidth * 2)
        }
    }

    public static func simulatePack(
        _ glyphs: [(width: Int, height: Int)],
        atlasWidth: Int,
        atlasHeight: Int
    ) -> (sheetCount: Int, usedHeight: Int) {
        var sheets = 1
        var cursorX = 0
        var cursorY = 0
        var rowHeight = 0
        var usedHeight = 0
        for glyph in glyphs {
            let width = min(max(0, glyph.width), atlasWidth)
            let height = min(max(0, glyph.height), atlasHeight)
            if cursorX + width > atlasWidth {
                cursorX = 0
                cursorY += rowHeight
                rowHeight = 0
            }
            if cursorY + height > atlasHeight {
                sheets += 1
                cursorX = 0
                cursorY = 0
                rowHeight = 0
            }
            cursorX += width
            rowHeight = max(rowHeight, height)
            usedHeight = max(usedHeight, cursorY + rowHeight)
        }
        return (sheets, max(usedHeight, 64))
    }
}
