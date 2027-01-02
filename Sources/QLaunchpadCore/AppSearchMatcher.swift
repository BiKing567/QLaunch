import Foundation

/// Match rank used to keep stronger search results ahead of fuzzy matches.
public enum AppSearchMatchRank: Int, Comparable, Sendable {
    case exactName
    case namePrefix
    case nameSubstring
    case existingMetadata
    case orderedCharacters

    public static func < (lhs: AppSearchMatchRank, rhs: AppSearchMatchRank) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Searchable application fields whose normalization does not depend on the
/// current query. Catalog entries build this once instead of folding every
/// fixed field again for each keystroke.
public struct AppSearchTarget: Hashable, Sendable {
    fileprivate let normalizedName: String
    fileprivate let normalizedBundleIdentifier: String
    fileprivate let pinyin: PinyinSearchMetadata
    fileprivate let normalizedAlternateName: String
    fileprivate let alternatePinyin: PinyinSearchMetadata

    public init(
        name: String,
        bundleIdentifier: String,
        pinyin: PinyinSearchMetadata,
        alternateName: String? = nil,
        alternatePinyin: PinyinSearchMetadata = .empty
    ) {
        normalizedName = AppSearchMatcher.normalize(name)
        normalizedBundleIdentifier = AppSearchMatcher.normalize(bundleIdentifier)
        self.pinyin = pinyin
        normalizedAlternateName = AppSearchMatcher.normalize(alternateName ?? "")
        self.alternatePinyin = alternatePinyin
    }
}

/// Case- and diacritic-insensitive application search with an ordered-letter fallback.
public struct AppSearchMatcher: Sendable {
    private let query: String
    private let compactQuery: String
    private let compactQueryIsASCII: Bool

    public var isEmpty: Bool { query.isEmpty }

    public init(query: String) {
        let normalizedQuery = Self.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let compact = Self.compact(normalizedQuery)
        self.query = normalizedQuery
        self.compactQuery = compact
        self.compactQueryIsASCII = compact.utf8.allSatisfy { $0 < 0x80 }
    }

    /// Ranks an app's existing name, alternate name, bundle identifier, note,
    /// and pinyin search matches.
    ///
    /// Ordered-character matching removes spaces and punctuation from the app name,
    /// then checks that every query character appears in order. For example, `ps`
    /// matches `Adobe Photoshop`.
    public func rank(
        name: String,
        bundleIdentifier: String,
        pinyin: PinyinSearchMetadata,
        note: String = "",
        alternateName: String? = nil,
        alternatePinyin: PinyinSearchMetadata = .empty
    ) -> AppSearchMatchRank? {
        guard !query.isEmpty else { return nil }

        let normalizedName = Self.normalize(name)
        let normalizedAlternate = Self.normalize(alternateName ?? "")

        if normalizedName == query
            || (!normalizedAlternate.isEmpty && normalizedAlternate == query) {
            return .exactName
        }
        if normalizedName.hasPrefix(query)
            || (!normalizedAlternate.isEmpty && normalizedAlternate.hasPrefix(query)) {
            return .namePrefix
        }
        if normalizedName.contains(query)
            || (!normalizedAlternate.isEmpty && normalizedAlternate.contains(query)) {
            return .nameSubstring
        }

        let normalizedBundleID = Self.normalize(bundleIdentifier)
        let normalizedNote = Self.normalize(note.trimmingCharacters(in: .whitespacesAndNewlines))
        if normalizedBundleID.contains(query)
            || (!normalizedNote.isEmpty && normalizedNote.contains(query))
            || pinyin.matches(compactQuery)
            || alternatePinyin.matches(compactQuery) {
            return .existingMetadata
        }

        guard !compactQuery.isEmpty,
              Self.containsInOrder(compactQuery, in: normalizedName, queryIsASCII: compactQueryIsASCII)
                || (!normalizedAlternate.isEmpty
                    && Self.containsInOrder(
                        compactQuery,
                        in: normalizedAlternate,
                        queryIsASCII: compactQueryIsASCII
                    )) else {
            return nil
        }
        return .orderedCharacters
    }

    /// Ranks an application using metadata normalized when its catalog entry
    /// was created. Only the query-dependent note is normalized per call.
    public func rank(
        _ target: AppSearchTarget,
        note: String = ""
    ) -> AppSearchMatchRank? {
        guard !query.isEmpty else { return nil }

        let normalizedName = target.normalizedName
        let normalizedAlternate = target.normalizedAlternateName

        if normalizedName == query
            || (!normalizedAlternate.isEmpty && normalizedAlternate == query) {
            return .exactName
        }
        if normalizedName.hasPrefix(query)
            || (!normalizedAlternate.isEmpty && normalizedAlternate.hasPrefix(query)) {
            return .namePrefix
        }
        if normalizedName.contains(query)
            || (!normalizedAlternate.isEmpty && normalizedAlternate.contains(query)) {
            return .nameSubstring
        }

        let normalizedNote = Self.normalize(note.trimmingCharacters(in: .whitespacesAndNewlines))
        if target.normalizedBundleIdentifier.contains(query)
            || (!normalizedNote.isEmpty && normalizedNote.contains(query))
            || target.pinyin.matches(compactQuery)
            || target.alternatePinyin.matches(compactQuery) {
            return .existingMetadata
        }

        guard !compactQuery.isEmpty,
              Self.containsInOrder(compactQuery, in: normalizedName, queryIsASCII: compactQueryIsASCII)
                || (!normalizedAlternate.isEmpty
                    && Self.containsInOrder(compactQuery, in: normalizedAlternate, queryIsASCII: compactQueryIsASCII)) else {
            return nil
        }
        return .orderedCharacters
    }
}

extension AppSearchMatcher {
    fileprivate static func normalize(_ value: String) -> String {
        if value.utf8.allSatisfy({ $0 < 0x80 && $0 != UInt8(ascii: "I") }) {
            var bytes = [UInt8]()
            bytes.reserveCapacity(value.utf8.count)
            for byte in value.utf8 {
                if byte >= 65 && byte <= 90 {
                    bytes.append(byte + 32)
                } else {
                    bytes.append(byte)
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        return value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
    }
}

private extension AppSearchMatcher {
    static func isASCII(_ value: String) -> Bool {
        value.utf8.allSatisfy { $0 < 0x80 }
    }

    static func compact(_ value: String) -> String {
        String(value.filter { $0.isLetter || $0.isNumber })
    }

    static func containsInOrder(_ query: String, in value: String, queryIsASCII: Bool) -> Bool {
        guard !query.isEmpty else { return false }

        if queryIsASCII && Self.isASCII(value) {
            return containsASCIIInOrder(query, in: value)
        }

        let queryCharacters = Array(query)
        var queryIndex = 0
        for character in value where character.isLetter || character.isNumber {
            if character == queryCharacters[queryIndex] {
                queryIndex += 1
                if queryIndex == queryCharacters.count {
                    return true
                }
            }
        }
        return false
    }

    /// Zero-allocation subsequence check over UTF-8 bytes. Both inputs are
    /// normalized ASCII; non-alphanumeric bytes are skipped as separators.
    static func containsASCIIInOrder(_ query: String, in value: String) -> Bool {
        let queryUTF8 = query.utf8
        var queryIndex = queryUTF8.startIndex
        let queryEnd = queryUTF8.endIndex
        guard queryIndex != queryEnd else { return false }

        for byte in value.utf8 {
            guard (byte >= 48 && byte <= 57)
                || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122) else {
                continue
            }
            if byte == queryUTF8[queryIndex] {
                queryIndex = queryUTF8.index(after: queryIndex)
                if queryIndex == queryEnd {
                    return true
                }
            }
        }
        return false
    }
}
