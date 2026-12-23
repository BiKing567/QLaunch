import XCTest
@testable import QLaunchpadCore

final class AppSearchMatcherTests: XCTestCase {
    func testOrderedLettersMatchAdobePhotoshop() {
        let matcher = AppSearchMatcher(query: "ps")
        let rank = matcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        )

        XCTAssertEqual(rank, .orderedCharacters)
    }

    func testOrderedMatchIgnoresCaseAndSeparators() {
        let matcher = AppSearchMatcher(query: "P-S")
        let rank = matcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        )

        XCTAssertEqual(rank, .orderedCharacters)
    }

    func testCharactersMustAppearInQueryOrder() {
        let matcher = AppSearchMatcher(query: "pz")
        XCTAssertNil(matcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        ))
    }

    func testNameMatchesRankAheadOfExistingMetadata() {
        let nameMatcher = AppSearchMatcher(query: "photoshop")
        let metadataMatcher = AppSearchMatcher(query: "vendor")
        let nameRank = nameMatcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.vendor.editor",
            pinyin: .empty
        )
        let metadataRank = metadataMatcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.vendor.editor",
            pinyin: .empty
        )

        XCTAssertEqual(nameRank, .nameSubstring)
        XCTAssertEqual(metadataRank, .existingMetadata)
        XCTAssertLessThan(nameRank!, metadataRank!)
    }

    func testExactAndPrefixNameMatchesRankBeforeSubstring() {
        let exact = AppSearchMatcher(query: "Adobe Photoshop").rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        )
        let prefix = AppSearchMatcher(query: "adobe").rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        )
        let substring = AppSearchMatcher(query: "photoshop").rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        )

        XCTAssertEqual(exact, .exactName)
        XCTAssertEqual(prefix, .namePrefix)
        XCTAssertEqual(substring, .nameSubstring)
        XCTAssertLessThan(exact!, prefix!)
        XCTAssertLessThan(prefix!, substring!)
    }

    func testPinyinMatchRemainsAvailableBeforeOrderedNameFallback() {
        let music = PinyinSearchMetadata.make(for: "音乐")
        let matcher = AppSearchMatcher(query: "yy")

        XCTAssertEqual(matcher.rank(
            name: "网易云音乐",
            bundleIdentifier: "com.netease.music",
            pinyin: music
        ), .existingMetadata)
    }

    func testEmptyQueryHasNoRank() {
        let matcher = AppSearchMatcher(query: " \n ")
        XCTAssertTrue(matcher.isEmpty)
        XCTAssertNil(matcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        ))
    }

    func testNonEmptyQueryReportsNotEmpty() {
        XCTAssertFalse(AppSearchMatcher(query: "ps").isEmpty)
    }

    func testAlternateNameMatchesAllNameRanks() {
        let exact = AppSearchMatcher(query: "Visual Studio Code").rank(
            name: "Code",
            bundleIdentifier: "com.microsoft.VSCode",
            pinyin: .empty,
            alternateName: "Visual Studio Code"
        )
        let prefix = AppSearchMatcher(query: "visual").rank(
            name: "Code",
            bundleIdentifier: "com.microsoft.VSCode",
            pinyin: .empty,
            alternateName: "Visual Studio Code"
        )
        let substring = AppSearchMatcher(query: "studio").rank(
            name: "Code",
            bundleIdentifier: "com.microsoft.VSCode",
            pinyin: .empty,
            alternateName: "Visual Studio Code"
        )

        XCTAssertEqual(exact, .exactName)
        XCTAssertEqual(prefix, .namePrefix)
        XCTAssertEqual(substring, .nameSubstring)
    }

    func testAlternateNameSupportsOrderedCharacters() {
        let matcher = AppSearchMatcher(query: "vco")
        let rank = matcher.rank(
            name: "Code",
            bundleIdentifier: "com.microsoft.VSCode",
            pinyin: .empty,
            alternateName: "Visual Studio Code"
        )

        XCTAssertEqual(rank, .orderedCharacters)
    }

    func testAlternateNameDoesNotBlockMetadataRank() {
        let metadata = AppSearchMatcher(query: "microsoft").rank(
            name: "Code",
            bundleIdentifier: "com.microsoft.VSCode",
            pinyin: .empty,
            alternateName: "Visual Studio Code"
        )
        XCTAssertEqual(metadata, .existingMetadata)
    }

    func testAlternatePinyinMatchesExistingMetadata() {
        let alternateMusic = PinyinSearchMetadata.make(for: "音乐")
        let matcher = AppSearchMatcher(query: "yy")

        let rank = matcher.rank(
            name: "NetEase",
            bundleIdentifier: "com.netease.music",
            pinyin: .empty,
            alternateName: "音乐",
            alternatePinyin: alternateMusic
        )

        XCTAssertEqual(rank, .existingMetadata)
    }

    func testNoteMatchesExistingMetadata() {
        let matcher = AppSearchMatcher(query: "favorite")
        let rank = matcher.rank(
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            pinyin: .empty,
            note: "My favorite browser"
        )

        XCTAssertEqual(rank, .existingMetadata)
    }

    func testBlankNoteDoesNotMatch() {
        let matcher = AppSearchMatcher(query: "favorite")
        let rank = matcher.rank(
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            pinyin: .empty,
            note: "   \n ",
            alternateName: "   "
        )

        XCTAssertNil(rank)
    }

    func testASCIINameUsesFastPathWithCaseInsensitiveMatch() {
        let matcher = AppSearchMatcher(query: "PS")
        let rank = matcher.rank(
            name: "Adobe Photoshop",
            bundleIdentifier: "com.adobe.photoshop",
            pinyin: .empty
        )

        XCTAssertEqual(rank, .orderedCharacters)
    }

    func testDiacriticFallbackMatchesUnicodeName() {
        let exact = AppSearchMatcher(query: "cafe").rank(
            name: "Café",
            bundleIdentifier: "com.example.cafe",
            pinyin: .empty
        )
        let substring = AppSearchMatcher(query: "España").rank(
            name: "Café España",
            bundleIdentifier: "com.example.cafe",
            pinyin: .empty
        )

        XCTAssertEqual(exact, .exactName)
        XCTAssertEqual(substring, .nameSubstring)
    }

    func testUnicodeOrderedFallbackHandlesNonASCIIValue() {
        let matcher = AppSearchMatcher(query: "bt")
        let rank = matcher.rank(
            name: "α Beta",
            bundleIdentifier: "com.example.beta",
            pinyin: .empty,
            note: "unrelated",
            alternateName: nil
        )

        XCTAssertEqual(rank, .orderedCharacters)
    }

    func testUnicodeOrderedFallbackHandlesNonASCIIQuery() {
        let matcher = AppSearchMatcher(query: "φγ")
        let rank = matcher.rank(
            name: "Φωτογραφία",
            bundleIdentifier: "com.example.photo",
            pinyin: .empty
        )

        XCTAssertEqual(rank, .orderedCharacters)
    }

    func testCapitalINormalizationIsLocaleSafe() {
        let prefix = AppSearchMatcher(query: "I").rank(
            name: "Instagram",
            bundleIdentifier: "com.burbn.instagram",
            pinyin: .empty
        )
        let exact = AppSearchMatcher(query: "IDLE").rank(
            name: "Idle",
            bundleIdentifier: "com.example.idle",
            pinyin: .empty
        )

        XCTAssertEqual(prefix, .namePrefix)
        XCTAssertEqual(exact, .exactName)
    }

    func testExistingCallersRemainCompatibleWithDefaultedParameters() {
        let rank = AppSearchMatcher(query: "safari").rank(
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            pinyin: .empty
        )

        XCTAssertEqual(rank, .exactName)
    }
}
