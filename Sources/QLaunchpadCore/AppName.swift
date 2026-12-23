import Foundation

/// Display name for an application, optionally overridden by a user-defined name.
public struct AppName: Hashable, Sendable {
    public let original: String
    public let custom: String?
    public let originalPinyin: PinyinSearchMetadata
    public let pinyin: PinyinSearchMetadata

    public var display: String { custom ?? original }

    public init(
        original: String,
        custom: String? = nil,
        originalPinyin: PinyinSearchMetadata? = nil
    ) {
        self.original = original

        let trimmedCustom = custom?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCustom: String?
        if let trimmedCustom, !trimmedCustom.isEmpty, trimmedCustom != original {
            resolvedCustom = trimmedCustom
        } else {
            resolvedCustom = nil
        }
        self.custom = resolvedCustom

        let basePinyin = originalPinyin ?? .make(for: original)
        self.originalPinyin = basePinyin
        if let resolvedCustom {
            self.pinyin = .make(for: resolvedCustom)
        } else {
            self.pinyin = basePinyin
        }
    }
}
