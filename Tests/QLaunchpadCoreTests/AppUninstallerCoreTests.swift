import XCTest
@testable import QLaunchpadCore

final class AppUninstallerCoreTests: XCTestCase {

    // MARK: - isUninstallable

    func testIsUninstallableAcceptsRegularApplications() {
        let app = URL(fileURLWithPath: "/Applications/Foo.app")
        let own = URL(fileURLWithPath: "/Applications/QLaunch.app")
        XCTAssertTrue(AppUninstallerCore.isUninstallable(appURL: app, ownBundleURL: own))
        XCTAssertTrue(AppUninstallerCore.isUninstallable(appURL: app, ownBundleURL: nil))
    }

    func testIsUninstallableAcceptsCaseInsensitiveExtension() {
        let app = URL(fileURLWithPath: "/Applications/Foo.APP")
        XCTAssertTrue(AppUninstallerCore.isUninstallable(appURL: app, ownBundleURL: nil))
    }

    func testIsUninstallableRejectsNonAppExtension() {
        let file = URL(fileURLWithPath: "/Applications/Foo.txt")
        XCTAssertFalse(AppUninstallerCore.isUninstallable(appURL: file, ownBundleURL: nil))
        let bare = URL(fileURLWithPath: "/Applications/Foo")
        XCTAssertFalse(AppUninstallerCore.isUninstallable(appURL: bare, ownBundleURL: nil))
    }

    func testIsUninstallableRejectsSystemPaths() {
        let paths = [
            "/System/Applications/Safari.app",
            "/System/Library/CoreServices/Finder.app",
            "/System/Cryptexes/App/System/Applications/Safari.app",
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"
        ]
        for path in paths {
            XCTAssertFalse(
                AppUninstallerCore.isUninstallable(
                    appURL: URL(fileURLWithPath: path),
                    ownBundleURL: nil
                ),
                path
            )
        }
    }

    func testIsUninstallableRejectsSymlinkIntoSystem() {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("AppUninstallerCoreTests-\(UUID().uuidString)", isDirectory: true)
        try? fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let systemApp = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        let link = tempDir.appendingPathComponent("Sneaky.app")
        do {
            try fileManager.createSymbolicLink(at: link, withDestinationURL: systemApp)
        } catch {
            // If symlink creation fails in the sandbox, still verify the guard
            // against explicit system paths above.
            return
        }

        XCTAssertFalse(AppUninstallerCore.isUninstallable(appURL: link, ownBundleURL: nil))
    }

    func testIsUninstallableRejectsOwnBundle() {
        let own = URL(fileURLWithPath: "/Applications/QLaunch.app")
        XCTAssertFalse(AppUninstallerCore.isUninstallable(appURL: own, ownBundleURL: own))
    }

    // MARK: - findMoleExecutable

    func testFindMoleExecutableDefaultOrder() {
        var checked: [String] = []
        let result = AppUninstallerCore.findMoleExecutable(
            pathEnvironment: "",
            fileExists: { path in
                checked.append(path)
                return path == "/usr/local/bin/mole" || path == "/opt/homebrew/bin/mo"
            }
        )
        XCTAssertEqual(result, "/opt/homebrew/bin/mo")
        XCTAssertEqual(checked.first, "/opt/homebrew/bin/mo")
    }

    func testFindMoleExecutableFallsBackToUSRLocal() {
        let result = AppUninstallerCore.findMoleExecutable(
            pathEnvironment: "",
            fileExists: { $0 == "/usr/local/bin/mole" }
        )
        XCTAssertEqual(result, "/usr/local/bin/mole")
    }

    func testFindMoleExecutableSearchesCustomPathsAndPathEnvironment() {
        let result = AppUninstallerCore.findMoleExecutable(
            searchPaths: ["/custom/bin/mo"],
            pathEnvironment: "/a:/b",
            fileExists: { $0 == "/b/mole" }
        )
        XCTAssertEqual(result, "/b/mole")
    }

    func testFindMoleExecutableSearchOrderInPathEnvironment() {
        let result = AppUninstallerCore.findMoleExecutable(
            searchPaths: [],
            pathEnvironment: "/first:/second",
            fileExists: { $0 == "/second/mo" || $0 == "/second/mole" }
        )
        XCTAssertEqual(result, "/second/mo")
    }

    func testFindMoleExecutableReturnsNilWhenAbsent() {
        let result = AppUninstallerCore.findMoleExecutable(
            pathEnvironment: "/nowhere",
            fileExists: { _ in false }
        )
        XCTAssertNil(result)
    }

    // MARK: - Mole CLI version parsing & comparison

    func testParseInstalledVersionStripsANSIAndReadsHomebrewChannel() {
        let raw = "\u{1B}[1;32mMole version v1.77.0\u{1B}[0m\r\nInstall: Homebrew\r\n"
        let info = AppUninstallerCore.parseInstalledVersion(raw)
        XCTAssertEqual(
            info,
            AppUninstallerCore.MoleInstalledInfo(version: "1.77.0", installChannel: "Homebrew")
        )
    }

    func testParseInstalledVersionWithoutChannelAndWithUppercaseV() {
        let raw = "Mole version V1.78.2\n"
        let info = AppUninstallerCore.parseInstalledVersion(raw)
        XCTAssertEqual(
            info,
            AppUninstallerCore.MoleInstalledInfo(version: "1.78.2", installChannel: nil)
        )
    }

    func testParseInstalledVersionTrimsChannel() {
        let raw = "Mole version 1.9.0\nInstall:   curl script  \n"
        let info = AppUninstallerCore.parseInstalledVersion(raw)
        XCTAssertEqual(
            info,
            AppUninstallerCore.MoleInstalledInfo(version: "1.9.0", installChannel: "curl script")
        )
    }

    func testParseInstalledVersionRejectsInvalidText() {
        XCTAssertNil(AppUninstallerCore.parseInstalledVersion(""))
        XCTAssertNil(AppUninstallerCore.parseInstalledVersion("Mole version unknown"))
        XCTAssertNil(AppUninstallerCore.parseInstalledVersion("Some random output\nInstall: Homebrew"))
    }

    func testNormalizeVersionTag() {
        XCTAssertEqual(AppUninstallerCore.normalizeVersionTag("  v1.78.0  "), "1.78.0")
        XCTAssertEqual(AppUninstallerCore.normalizeVersionTag("V2.0"), "2.0")
        XCTAssertEqual(AppUninstallerCore.normalizeVersionTag("1.77.0"), "1.77.0")
        XCTAssertNil(AppUninstallerCore.normalizeVersionTag(""))
        XCTAssertNil(AppUninstallerCore.normalizeVersionTag("   "))
        XCTAssertNil(AppUninstallerCore.normalizeVersionTag("v"))
        XCTAssertNil(AppUninstallerCore.normalizeVersionTag("latest"))
        XCTAssertNil(AppUninstallerCore.normalizeVersionTag("release-1.2.3"))
    }

    func testParseGitHubLatestVersion() {
        let json = #"{"tag_name":"v1.78.0","name":"Mole 1.78.0"}"#
        XCTAssertEqual(
            AppUninstallerCore.parseGitHubLatestVersion(from: Data(json.utf8)),
            "1.78.0"
        )
        XCTAssertNil(AppUninstallerCore.parseGitHubLatestVersion(from: Data("{}".utf8)))
        XCTAssertNil(AppUninstallerCore.parseGitHubLatestVersion(from: Data("not json".utf8)))
        let invalidTag = #"{"tag_name":"nightly"}"#
        XCTAssertNil(AppUninstallerCore.parseGitHubLatestVersion(from: Data(invalidTag.utf8)))
    }

    func testParseHomebrewFormulaVersion() {
        let json = #"{"name":"mole","versions":{"stable":"1.78.0","head":"HEAD"}}"#
        XCTAssertEqual(
            AppUninstallerCore.parseHomebrewFormulaVersion(from: Data(json.utf8)),
            "1.78.0"
        )
        let missing = #"{"name":"mole","versions":{"head":"HEAD"}}"#
        XCTAssertNil(AppUninstallerCore.parseHomebrewFormulaVersion(from: Data(missing.utf8)))
        XCTAssertNil(AppUninstallerCore.parseHomebrewFormulaVersion(from: Data("{}".utf8)))
    }

    func testCompareMoleVersionsEqual() {
        XCTAssertEqual(
            AppUninstallerCore.compareMoleVersions(installed: "1.77.0", latest: "1.77.0"),
            .upToDate
        )
    }

    func testCompareMoleVersionsNewerRemote() {
        XCTAssertEqual(
            AppUninstallerCore.compareMoleVersions(installed: "1.77.0", latest: "v1.78.0"),
            .updateAvailable(latest: "1.78.0")
        )
    }

    func testCompareMoleVersionsOlderRemote() {
        XCTAssertEqual(
            AppUninstallerCore.compareMoleVersions(installed: "1.77.0", latest: "1.76.0"),
            .upToDate
        )
    }

    func testCompareMoleVersionsMultiDigitMinor() {
        XCTAssertEqual(
            AppUninstallerCore.compareMoleVersions(installed: "1.9.0", latest: "1.10.0"),
            .updateAvailable(latest: "1.10.0")
        )
        XCTAssertEqual(
            AppUninstallerCore.compareMoleVersions(installed: "1.10.0", latest: "1.9.0"),
            .upToDate
        )
    }

    // MARK: - moleQueryName

    func testMoleQueryNameUsesAppBasename() {
        let url = URL(fileURLWithPath: "/Applications/TestFlight.app")
        XCTAssertEqual(
            AppUninstallerCore.moleQueryName(for: url, fallbackDisplayName: "Fallback"),
            "TestFlight"
        )
    }

    func testMoleQueryNameTrimsWhitespace() {
        let url = URL(fileURLWithPath: "/Applications/ My App .app")
        XCTAssertEqual(
            AppUninstallerCore.moleQueryName(for: url, fallbackDisplayName: "Fallback"),
            "My App"
        )
    }

    func testMoleQueryNameFallsBackWhenBasenameEmpty() {
        let url = URL(fileURLWithPath: "/Applications/.app")
        XCTAssertEqual(
            AppUninstallerCore.moleQueryName(for: url, fallbackDisplayName: "Display Name"),
            "Display Name"
        )
    }

    // MARK: - stripANSI

    func testStripANSIAndCarriageReturns() {
        let raw = "\u{1B}[1;32mHello\u{1B}[0m\r\n\u{1B}[?25lWorld\u{1B}[?25h"
        XCTAssertEqual(AppUninstallerCore.stripANSI(raw), "Hello\nWorld")
    }

    func testStripANSIStripsOSCAndCSI() {
        let raw = "\u{1B}]0;Mole Title\u{07}\u{1B}[32mDone\u{1B}[0m\r\n"
        XCTAssertEqual(AppUninstallerCore.stripANSI(raw), "Done\n")
        let withST = "\u{1B}]0;Title\u{1B}\\Text"
        XCTAssertEqual(AppUninstallerCore.stripANSI(withST), "Text")
    }

    // MARK: - detectPTYPrompt

    func testDetectPTYPromptInitialYNConfirmMole153() {
        let prompt = "Proceed with uninstallation? [y/N] "
        XCTAssertEqual(
            AppUninstallerCore.detectPTYPrompt(
                in: prompt,
                alreadySentYN: false,
                alreadySentEnter: false
            ),
            .initialYNConfirm
        )
        XCTAssertNil(
            AppUninstallerCore.detectPTYPrompt(
                in: prompt,
                alreadySentYN: true,
                alreadySentEnter: false
            )
        )
    }

    func testDetectPTYPromptFinalEnterConfirmMole177() {
        let prompt = "\u{1B}[32m\u{2794}\u{1B}[0m Remove 1 app, 178.3MB [Running] \u{1B}[32mEnter\u{1B}[0m confirm, ESC cancel: "
        XCTAssertEqual(
            AppUninstallerCore.detectPTYPrompt(
                in: prompt,
                alreadySentYN: false,
                alreadySentEnter: false
            ),
            .finalEnterConfirm
        )
        XCTAssertNil(
            AppUninstallerCore.detectPTYPrompt(
                in: prompt,
                alreadySentYN: false,
                alreadySentEnter: true
            )
        )
    }

    func testDetectPTYPromptSudoPassword() {
        let variants = [
            "Password:",
            "Password:   ",
            "[sudo] password: ",
            "SUDO PASSWORD:",
            "Some output\nPassword: \r\n"
        ]
        for variant in variants {
            XCTAssertEqual(
                AppUninstallerCore.detectPTYPrompt(
                    in: variant,
                    alreadySentYN: false,
                    alreadySentEnter: false
                ),
                .sudoPassword,
                variant
            )
        }
    }

    func testDetectPTYPromptDoesNotFalseTriggerOnPasswordInText() {
        let nonPrompts = [
            "Saving password to /tmp/password-store\nDone",
            "Enter your password to continue",
            "Password protected archive: /tmp/foo.zip",
            "config/password: value",
            "Proceed with uninstallation? [y/N] y\nFiles to be removed:"
        ]
        for text in nonPrompts {
            XCTAssertNil(
                AppUninstallerCore.detectPTYPrompt(
                    in: text,
                    alreadySentYN: true,
                    alreadySentEnter: true
                ),
                text
            )
        }
    }

    // MARK: - parseDryRunOutput

    func testParseStandardDryRunOutput() {
        let raw = """
        \u{1B}[34m◎\u{1B}[0m Matched 1 app(s):
        1. TestFlight  10.6MB  |  Last: Today

        Proceed with uninstallation? [y/N] y

        \u{1B}[35mFiles to be removed:\u{1B}[0m

        \u{1B}[34m◎\u{1B}[0m TestFlight \u{1B}[90m, 10.6MB\u{1B}[0m
          \u{1B}[32m✓\u{1B}[0m /Applications/TestFlight.app \u{1B}[90m, 10.6MB\u{1B}[0m
          \u{1B}[32m✓\u{1B}[0m ~/Library/Caches/com.apple.TestFlight \u{1B}[90m, 2.1MB\u{1B}[0m
        \u{1B}[35m➤\u{1B}[0m Remove 1 app, 10.6MB  \u{1B}[32mEnter\u{1B}[0m confirm, ESC cancel: y
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.matchedCount, 1)
        XCTAssertEqual(report.matchedAppName, "TestFlight")
        XCTAssertEqual(report.totalSize, "10.6MB")
        XCTAssertFalse(report.isRunning)
        XCTAssertFalse(report.isHomebrewCask)
        XCTAssertEqual(report.primaryAppPath, "/Applications/TestFlight.app")
        XCTAssertEqual(report.relatedFiles, ["~/Library/Caches/com.apple.TestFlight"])
        XCTAssertTrue(report.systemFiles.isEmpty)
        XCTAssertTrue(report.reviewOnlyFiles.isEmpty)
        XCTAssertEqual(report.totalRemovalItemCount, 2)
    }

    func testParseBrewRunningSystemAndReviewOnly() {
        let raw = """
        Matched 1 app(s):
        Files to be removed:
        ◎ Foo [Brew] , 120MB
          ✓ /Applications/Foo.app , 120MB
          ✓ ~/Library/Application Support/Foo , 5MB
          ◎ System: /Library/LaunchDaemons/com.foo.plist , 1KB
          ◎ Review only: ~/Library/Group Containers/foo , 3MB
        ➤ Remove 1 app, 120MB [Running] Enter confirm, ESC cancel:
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.matchedCount, 1)
        XCTAssertEqual(report.matchedAppName, "Foo")
        XCTAssertEqual(report.totalSize, "120MB")
        XCTAssertTrue(report.isHomebrewCask)
        XCTAssertTrue(report.isRunning)
        XCTAssertEqual(report.primaryAppPath, "/Applications/Foo.app")
        XCTAssertEqual(report.relatedFiles, ["~/Library/Application Support/Foo"])
        XCTAssertEqual(report.systemFiles, ["/Library/LaunchDaemons/com.foo.plist"])
        XCTAssertEqual(report.reviewOnlyFiles, ["~/Library/Group Containers/foo"])
        XCTAssertEqual(report.totalRemovalItemCount, 3)
    }

    func testParseEmptyOutput() {
        let report = AppUninstallerCore.parseDryRunOutput("")
        XCTAssertEqual(report.matchedCount, 0)
        XCTAssertNil(report.matchedAppName)
        XCTAssertNil(report.totalSize)
        XCTAssertFalse(report.isRunning)
        XCTAssertFalse(report.isHomebrewCask)
        XCTAssertNil(report.primaryAppPath)
        XCTAssertTrue(report.relatedFiles.isEmpty)
        XCTAssertTrue(report.systemFiles.isEmpty)
        XCTAssertTrue(report.reviewOnlyFiles.isEmpty)
        XCTAssertEqual(report.totalRemovalItemCount, 0)
    }

    func testParseMultiMatchOutput() {
        let raw = """
        Matched 2 app(s):
        Files to be removed:
        ◎ Foo , 10MB
          ✓ /Applications/Foo.app , 10MB
        ◎ Bar , 20MB
          ✓ /Applications/Bar.app , 20MB
        ➤ Remove 2 apps, 30MB Enter confirm, ESC cancel:
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.matchedCount, 2)
        XCTAssertEqual(report.matchedAppName, "Foo")
        XCTAssertEqual(report.primaryAppPath, "/Applications/Foo.app")
        XCTAssertEqual(report.relatedFiles, ["/Applications/Bar.app"])
        XCTAssertEqual(report.totalSize, "10MB")
    }

    func testParseWithoutExplicitAppSuffixUsesFirstVerifiedAsPrimary() {
        let raw = """
        Matched 1 app(s):
        Files to be removed:
        ◎ Foo , 10MB
          ✓ ~/Library/Foo
          ✓ ~/Library/Bar
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.primaryAppPath, "~/Library/Foo")
        XCTAssertEqual(report.relatedFiles, ["~/Library/Bar"])
    }

    func testParseFallbackTotalSizeFromWouldFree() {
        let raw = """
        Matched 1 app(s):
        Files to be removed:
        ◎ Foo
          ✓ /Applications/Foo.app
        Would remove 1 app, would free 55MB: Foo
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.matchedAppName, "Foo")
        XCTAssertEqual(report.totalSize, "55MB")
    }

    func testParseFallbackTotalSizeFromRemoveLine() {
        let raw = """
        Matched 1 app(s):
        Files to be removed:
        ◎ Foo
          ✓ /Applications/Foo.app
        Remove 1 app, 42MB [Running] Enter confirm, ESC cancel:
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.totalSize, "42MB")
        XCTAssertTrue(report.isRunning)
    }

    func testParseMiddleDotFormatAndReviewedItems() {
        let raw = """
        ◎ Matched 1 app(s):
        Files to be removed:
        ◎ AyuGram · 546.2MB
          ✓ /Applications/AyuGram.app · 544.2MB
        Personal data to remove:
          ✓ ~/Library/Preferences/one.ayugram.plist · 4KB
        Personal data kept:
          ⊙ ~/Library/Application Support/AyuGram Desktop
        """
        let report = AppUninstallerCore.parseDryRunOutput(raw)
        XCTAssertEqual(report.matchedCount, 1)
        XCTAssertEqual(report.matchedAppName, "AyuGram")
        XCTAssertEqual(report.totalSize, "546.2MB")
        XCTAssertEqual(report.primaryAppPath, "/Applications/AyuGram.app")
        XCTAssertEqual(report.relatedFiles, ["~/Library/Preferences/one.ayugram.plist"])
        XCTAssertEqual(report.reviewOnlyFiles, ["~/Library/Application Support/AyuGram Desktop"])
    }

    // MARK: - validateExactMatch

    private func makeReport(
        matchedCount: Int,
        primaryAppPath: String?,
        relatedFiles: [String] = []
    ) -> AppUninstallerCore.MoleDryRunReport {
        AppUninstallerCore.MoleDryRunReport(
            matchedCount: matchedCount,
            matchedAppName: "Foo",
            totalSize: "10MB",
            isRunning: false,
            isHomebrewCask: false,
            primaryAppPath: primaryAppPath,
            relatedFiles: relatedFiles,
            systemFiles: [],
            reviewOnlyFiles: []
        )
    }

    func testValidateExactMatchExactPath() {
        let report = makeReport(matchedCount: 1, primaryAppPath: "/Applications/Foo.app")
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: URL(fileURLWithPath: "/Applications/Foo.app")
        )
        XCTAssertEqual(verdict, .exactMatch(report))
    }

    func testValidateExactMatchTildeExpansion() {
        let report = makeReport(matchedCount: 1, primaryAppPath: "~/Applications/Foo.app")
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: URL(fileURLWithPath: "/Users/tester/Applications/Foo.app"),
            homeDirectory: "/Users/tester",
            resolveSymlinks: { $0 }
        )
        XCTAssertEqual(verdict, .exactMatch(report))
    }

    func testValidateExactMatchSymlinkResolvedPath() {
        let report = makeReport(matchedCount: 1, primaryAppPath: "/Applications/FooLink.app")
        let target = URL(fileURLWithPath: "/Applications/Foo.app")
        let resolve: (URL) -> URL = { url in
            if url.path == "/Applications/FooLink.app" || url.path == "/Applications/Foo.app" {
                return URL(fileURLWithPath: "/Applications/RealFoo.app")
            }
            return url
        }
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: target,
            homeDirectory: "/Users/tester",
            resolveSymlinks: resolve
        )
        XCTAssertEqual(verdict, .exactMatch(report))
    }

    func testValidateExactMatchNotFound() {
        let report = makeReport(matchedCount: 0, primaryAppPath: nil)
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: URL(fileURLWithPath: "/Applications/Foo.app")
        )
        XCTAssertEqual(verdict, .notFound)
    }

    func testValidateExactMatchRejectsMultiMatch() {
        let report = makeReport(
            matchedCount: 2,
            primaryAppPath: "/Applications/Foo.app",
            relatedFiles: ["/Applications/Foo Copy.app"]
        )
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: URL(fileURLWithPath: "/Applications/Foo.app"),
            resolveSymlinks: { $0 }
        )
        XCTAssertEqual(
            verdict,
            .ambiguousOrMismatch(matchedCount: 2, matchedPath: "/Applications/Foo.app")
        )
    }

    func testValidateExactMatchRejectsMissingPrimaryPath() {
        let report = makeReport(matchedCount: 1, primaryAppPath: nil)
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: URL(fileURLWithPath: "/Applications/Foo.app")
        )
        XCTAssertEqual(
            verdict,
            .ambiguousOrMismatch(matchedCount: 1, matchedPath: nil)
        )
    }

    func testValidateExactMatchRejectsWrongPath() {
        let report = makeReport(matchedCount: 1, primaryAppPath: "/Applications/Bar.app")
        let verdict = AppUninstallerCore.validateExactMatch(
            report: report,
            targetAppURL: URL(fileURLWithPath: "/Applications/Foo.app"),
            resolveSymlinks: { $0 }
        )
        XCTAssertEqual(
            verdict,
            .ambiguousOrMismatch(matchedCount: 1, matchedPath: "/Applications/Bar.app")
        )
    }

    // MARK: - evaluateExecutionResult

    func testEvaluateSuccessWithFreedSize() {
        let output = "\u{1B}[32mRemoved 1 app, freed 12.5MB\u{1B}[0m: Foo"
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 0,
            rawOutput: output,
            appStillExists: false
        )
        XCTAssertEqual(outcome, .succeeded(freedSize: "12.5MB"))
    }

    func testEvaluateSuccessWithSpaceFreedSize() {
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 0,
            rawOutput: "Done.\nspace freed: 3.2GB\n",
            appStillExists: false
        )
        XCTAssertEqual(outcome, .succeeded(freedSize: "3.2GB"))
    }

    func testEvaluateSuccessWithoutFreedSize() {
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 0,
            rawOutput: "Removed 1 app: Foo",
            appStillExists: false
        )
        XCTAssertEqual(outcome, .succeeded(freedSize: nil))
    }

    func testEvaluateAdminDenied() {
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 1,
            rawOutput: "Prompting...\n\u{1B}[31mERROR\u{1B}[0m Admin access denied\n",
            appStillExists: true
        )
        XCTAssertEqual(outcome, .adminDenied)
    }

    func testEvaluateAdminDeniedForIncorrectPasswordAttempts() {
        let outputs = [
            "Password: \r\nSorry, try again.\r\n",
            "sudo: 3 incorrect password attempts\n",
            "Admin access denied\n"
        ]
        for output in outputs {
            XCTAssertEqual(
                AppUninstallerCore.evaluateExecutionResult(
                    exitCode: 1,
                    rawOutput: output,
                    appStillExists: true
                ),
                .adminDenied,
                output
            )
        }
    }

    func testEvaluateFailureUsesLastMeaningfulLine() {
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 1,
            rawOutput: "Starting\nSomething went wrong\nPermission denied\n\n",
            appStillExists: true
        )
        XCTAssertEqual(outcome, .failed(reason: "Permission denied"))
    }

    func testEvaluateFailureWhenAppStillExistsDespiteZeroExit() {
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 0,
            rawOutput: "",
            appStillExists: true
        )
        XCTAssertEqual(outcome, .failed(reason: "App is still present after uninstall"))
    }

    func testEvaluateFailureFallbackMessage() {
        let outcome = AppUninstallerCore.evaluateExecutionResult(
            exitCode: 7,
            rawOutput: "\n\n",
            appStillExists: false
        )
        XCTAssertEqual(outcome, .failed(reason: "Uninstall failed (exit code 7)"))
    }
}
