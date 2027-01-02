import Darwin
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

    func testPreparedTargetMatchesRawRankingAcrossAllMatchKinds() {
        let originalPinyin = PinyinSearchMetadata.make(for: "音乐")
        let customPinyin = PinyinSearchMetadata.make(for: "快樂")
        let target = AppSearchTarget(
            name: "快樂",
            bundleIdentifier: "com.example.music",
            pinyin: customPinyin,
            alternateName: "网易云音乐",
            alternatePinyin: originalPinyin
        )

        for query in ["快樂", "music", "yy", "wyy", "kl"] {
            let matcher = AppSearchMatcher(query: query)
            XCTAssertEqual(
                matcher.rank(target, note: "我的最爱"),
                matcher.rank(
                    name: "快樂",
                    bundleIdentifier: "com.example.music",
                    pinyin: customPinyin,
                    note: "我的最爱",
                    alternateName: "网易云音乐",
                    alternatePinyin: originalPinyin
                ),
                query
            )
        }
    }

    func testPreparedRankingMatchesRawRankingAcrossCatalogCorpus() {
        let fixtures: [(name: String, bundle: String, pinyin: PinyinSearchMetadata,
                        note: String, alternate: String?, alternatePinyin: PinyinSearchMetadata)] = [
            ("Adobe Photoshop", "com.adobe.Photoshop", .empty, "photo editor", nil, .empty),
            ("Instagram", "com.burbn.instagram", .empty, "", nil, .empty),
            ("Café España", "com.example.cafe", .empty, "coffee 摄影", nil, .empty),
            ("Φωτογραφία", "com.example.photo", .empty, "gallery", nil, .empty),
            ("音乐", "com.example.music", .make(for: "音乐"), "my favorite", nil, .empty),
            (
                "Code",
                "com.microsoft.VSCode",
                .empty,
                "editor",
                "Visual Studio Code",
                .empty
            ),
            (
                "快樂",
                "com.example.music",
                .make(for: "快樂"),
                "我的最爱",
                "网易云音乐",
                .make(for: "网易云音乐")
            ),
            ("Safari", "com.apple.Safari", .empty, "Favorite browser", nil, .empty)
        ]
        let queries = ["", "ps", "P-S", "adobe", "music", "yy", "vco", "cafe", "φγ", "favorite"]

        for query in queries {
            let matcher = AppSearchMatcher(query: query)
            for fixture in fixtures {
                let target = AppSearchTarget(
                    name: fixture.name,
                    bundleIdentifier: fixture.bundle,
                    pinyin: fixture.pinyin,
                    alternateName: fixture.alternate,
                    alternatePinyin: fixture.alternatePinyin
                )
                XCTAssertEqual(
                    matcher.rank(target, note: fixture.note),
                    matcher.rank(
                        name: fixture.name,
                        bundleIdentifier: fixture.bundle,
                        pinyin: fixture.pinyin,
                        note: fixture.note,
                        alternateName: fixture.alternate,
                        alternatePinyin: fixture.alternatePinyin
                    ),
                    "\(query): \(fixture.name)"
                )
            }
        }
    }

    func testPreparedTargetBenchmarkMatchesLegacyRanking() throws {
        guard ProcessInfo.processInfo.environment["QL_SEARCH_BENCH"] == "1" else {
            throw XCTSkip("Set QL_SEARCH_BENCH=1 to run the search ranking benchmark")
        }

        struct Fixture {
            let name: String
            let bundleIdentifier: String
            let pinyin: PinyinSearchMetadata
            let note: String
            let alternateName: String?
            let alternatePinyin: PinyinSearchMetadata
            let target: AppSearchTarget
        }

        let names = [
            "Adobe Photoshop",
            "Visual Studio Code",
            "Microsoft Word",
            "Safari",
            "Café España",
            "网易云音乐",
            "快樂"
        ]
        var fixtures: [Fixture] = []
        fixtures.reserveCapacity(800)
        for index in 0..<800 {
            let name = "\(names[index % names.count]) \(index)"
            let bundleIdentifier = "com.benchmark.ql.search.\(index % 37)"
            let pinyin = (index % 7 >= 5)
                ? PinyinSearchMetadata.make(for: name)
                : .empty
            let alternateName = index % 6 == 0 ? "Legacy \(names[(index + 2) % names.count])" : nil
            let alternatePinyin = alternateName.map(PinyinSearchMetadata.make) ?? .empty
            let note = index % 5 == 0 ? "favorite productivity tool" : ""
            fixtures.append(Fixture(
                name: name,
                bundleIdentifier: bundleIdentifier,
                pinyin: pinyin,
                note: note,
                alternateName: alternateName,
                alternatePinyin: alternatePinyin,
                target: AppSearchTarget(
                    name: name,
                    bundleIdentifier: bundleIdentifier,
                    pinyin: pinyin,
                    alternateName: alternateName,
                    alternatePinyin: alternatePinyin
                )
            ))
        }
        let queries = ["ps", "code", "microsoft", "cafe", "yy", "legacy"]
        let matchers = queries.map(AppSearchMatcher.init)
        let iterations = max(1, Int(ProcessInfo.processInfo.environment["QL_SEARCH_BENCH_ITERS"] ?? "") ?? 20)
        let rounds = max(3, Int(ProcessInfo.processInfo.environment["QL_SEARCH_BENCH_ROUNDS"] ?? "") ?? 15)

        func legacyRanking() -> Int {
            var checksum = 0
            for _ in 0..<iterations {
                for matcher in matchers {
                    for fixture in fixtures {
                        if let rank = matcher.rank(
                            name: fixture.name,
                            bundleIdentifier: fixture.bundleIdentifier,
                            pinyin: fixture.pinyin,
                            note: fixture.note,
                            alternateName: fixture.alternateName,
                            alternatePinyin: fixture.alternatePinyin
                        ) {
                            checksum &+= rank.rawValue + 1
                        }
                    }
                }
            }
            return checksum
        }

        func preparedRanking() -> Int {
            var checksum = 0
            for _ in 0..<iterations {
                for matcher in matchers {
                    for fixture in fixtures {
                        if let rank = matcher.rank(fixture.target, note: fixture.note) {
                            checksum &+= rank.rawValue + 1
                        }
                    }
                }
            }
            return checksum
        }

        let expected = legacyRanking()
        XCTAssertEqual(preparedRanking(), expected, "benchmark variants must rank identically")
        _ = legacyRanking()
        _ = preparedRanking()
        var legacySamples: [UInt64] = []
        var preparedSamples: [UInt64] = []
        legacySamples.reserveCapacity(rounds)
        preparedSamples.reserveCapacity(rounds)
        for round in 0..<rounds {
            if round.isMultiple(of: 2) {
                var start = cpuTimeNanos()
                _ = legacyRanking()
                legacySamples.append(cpuTimeNanos() - start)
                start = cpuTimeNanos()
                _ = preparedRanking()
                preparedSamples.append(cpuTimeNanos() - start)
            } else {
                var start = cpuTimeNanos()
                _ = preparedRanking()
                preparedSamples.append(cpuTimeNanos() - start)
                start = cpuTimeNanos()
                _ = legacyRanking()
                legacySamples.append(cpuTimeNanos() - start)
            }
        }

        let legacyMedian = median(legacySamples)
        let preparedMedian = median(preparedSamples)
        let speedup = Double(legacyMedian) / Double(max(preparedMedian, 1))
        print(String(
            format: "QL_SEARCH_BENCH legacy_ms=%.3f prepared_ms=%.3f speedup=%.2fx",
            Double(legacyMedian) / 1_000_000,
            Double(preparedMedian) / 1_000_000,
            speedup
        ))
        XCTAssertLessThanOrEqual(
            preparedMedian,
            UInt64(Double(legacyMedian) * 1.05),
            "prepared ranking regressed beyond 5%"
        )
    }

    private func cpuTimeNanos() -> UInt64 {
        var timestamp = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &timestamp)
        return UInt64(timestamp.tv_sec) * 1_000_000_000 + UInt64(timestamp.tv_nsec)
    }

    private func median(_ samples: [UInt64]) -> UInt64 {
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }
}
