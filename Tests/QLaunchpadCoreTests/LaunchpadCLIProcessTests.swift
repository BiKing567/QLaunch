import CoreFoundation
import XCTest
@testable import QLaunchpadCore

final class LaunchpadCLIProcessTests: XCTestCase {
    private let dryRunDomain = "com.biking567.qlaunch.tests.cli.\(UUID().uuidString)"
    private let cliHomeDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("qlaunch-cli-tests-\(UUID().uuidString)", isDirectory: true)

    private var backupURL: URL {
        cliHomeDirectory.appendingPathComponent("Library/Application Support/QLaunch/layout.backup.json")
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let home = cliHomeDirectory
        try FileManager.default.createDirectory(
            at: backupURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try FileManager.default.removeItem(at: home)
        }
    }

    override func tearDown() {
        clearLayoutDomain(dryRunDomain)
        super.tearDown()
    }

    func testNakedExportExitsUsage() throws {
        let result = try runCLI(["export"])
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.stderr.contains("preference domain is required"))
    }

    func testMergeReplaceXORExitsUsage() throws {
        let result = try runCLI(["import", "--merge", "--replace", "--dev"])
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.stderr.contains("--merge"))
    }

    func testPrettyCompactXORExitsUsage() throws {
        let result = try runCLI(["export", "--pretty", "--compact", "--dev"])
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.stderr.contains("--pretty"))
    }

    func testValidateFixtureSucceeds() throws {
        let fixture = try XCTUnwrap(canonicalFixtureURL())
        let result = try runCLI(["validate", "--in", fixture.path])
        XCTAssertEqual(result.exitCode, 0, result.stderr)
    }

    func testValidateBadJSONExitsTwo() throws {
        let result = try runCLI(["validate", "--in", "-"], stdin: #"{"kind":"nope"}"#)
        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(result.stderr.contains("invalid layout JSON") || result.stderr.contains("schemaVersion"))
    }

    func testMissingInputFileExitsThree() throws {
        let result = try runCLI(["validate", "--in", "/tmp/does-not-exist-qlayout.json"])
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertTrue(result.stderr.contains("failed to read"))
    }

    func testAppWithoutIdentifierExitsFour() throws {
        let result = try runCLI(["export", "--app", "/Applications"])
        XCTAssertEqual(result.exitCode, 4)
        XCTAssertTrue(result.stderr.contains("CFBundleIdentifier"))
    }

    func testDevPrintsUsingDomainBeforeSchemaFailure() throws {
        let result = try runCLI(
            ["import", "--dev", "--dry-run", "--in", "-"],
            stdin: #"{"kind":"nope"}"#
        )
        XCTAssertEqual(result.exitCode, 2)
        XCTAssertTrue(
            result.stderr.contains("usingDomain: \(LaunchpadPreferenceStore.developmentDomain)"),
            result.stderr
        )
    }

    func testDryRunDoesNotChangeTargetDomain() throws {
        let foldersData = try LaunchpadPreferenceStore.encodeFolders([])
        let original = LaunchpadPersistedLayout(
            itemOrder: ["com.example.keep-me"],
            foldersData: foldersData,
            hiddenIDs: ["com.example.hidden"]
        )
        XCTAssertTrue(LaunchpadPreferenceStore.writeLayout(domain: dryRunDomain, original))

        let document = """
        {
          "kind": "qlaunchpad.layout",
          "schemaVersion": 1,
          "items": []
        }
        """
        let result = try runCLI(
            ["import", "--domain", dryRunDomain, "--dry-run", "--in", "-"],
            stdin: document
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(result.stdout.contains("wouldWriteDomain: \(dryRunDomain)"), result.stdout)

        let read = LaunchpadPreferenceStore.readLayout(domain: dryRunDomain)
        XCTAssertEqual(read.itemOrder, original.itemOrder)
        XCTAssertEqual(read.foldersData, original.foldersData)
        XCTAssertEqual(read.hiddenIDs, original.hiddenIDs)
    }

    func testInfiniteCanvasExportUsesDynamicRowCount() throws {
        let applicationID = dryRunDomain as CFString
        CFPreferencesSetAppValue(
            LaunchpadPersistence.gridLayoutPresetKey as CFString,
            "infinite-canvas-128" as CFString,
            applicationID
        )
        XCTAssertTrue(CFPreferencesAppSynchronize(applicationID))

        let result = try runCLI([
            "export",
            "--domain", dryRunDomain,
            "--compact",
            "--no-catalog",
        ])
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let data = try XCTUnwrap(result.stdout.data(using: .utf8))
        let document = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self,
            from: data
        )
        let grid = try XCTUnwrap(document.grid)
        let expectedRows = max(1, Int(ceil(Double(max(document.items.count, 1)) / 16.0)))
        XCTAssertEqual(grid.preset, "infinite-canvas-128")
        XCTAssertEqual(grid.columns, 16)
        XCTAssertEqual(grid.rows, expectedRows)
        XCTAssertEqual(grid.pageCapacity, expectedRows * 16)
    }

    func testValidateRejectsMissingOrNullItemsAndAcceptsEmptyArray() throws {
        let missingResult = try runCLI(
            ["validate", "--in", "-"],
            stdin: #"{"kind":"qlaunchpad.layout","schemaVersion":2}"#
        )
        XCTAssertEqual(missingResult.exitCode, 2, missingResult.stderr)

        let nullResult = try runCLI(
            ["validate", "--in", "-"],
            stdin: #"{"kind":"qlaunchpad.layout","schemaVersion":2,"items":null}"#
        )
        XCTAssertEqual(nullResult.exitCode, 2, nullResult.stderr)

        let emptyResult = try runCLI(
            ["validate", "--in", "-"],
            stdin: #"{"kind":"qlaunchpad.layout","schemaVersion":2,"items":[]}"#
        )
        XCTAssertEqual(emptyResult.exitCode, 0, emptyResult.stderr)
    }

    func testCustomPagingExportBackupAndImportPreservesPages() throws {
        let initialExport = try runCLI([
            "export",
            "--domain", dryRunDomain,
            "--compact",
            "--no-catalog",
        ])
        XCTAssertEqual(initialExport.exitCode, 0, initialExport.stderr)
        let baselineDoc = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self,
            from: XCTUnwrap(initialExport.stdout.data(using: .utf8))
        )
        let appIDs = baselineDoc.items.compactMap { item -> String? in
            if case .app(let id) = item { return id }
            return nil
        }
        guard appIDs.count >= 2 else {
            throw XCTSkip("Requires at least 2 scanned apps for custom paging CLI test")
        }

        let firstPageApps = [appIDs[0]]
        let secondPageApps = [appIDs[1]]
        let pageCapacity = max(baselineDoc.grid?.pageCapacity ?? 24, 1)
        let trailingPages = LaunchpadCustomPageReconciler.chunkItems(
            Array(appIDs.dropFirst(2)),
            capacity: pageCapacity
        )
        let expectedPages = [
            LaunchpadCustomPage(id: "cli-page-1", itemIDs: firstPageApps),
            LaunchpadCustomPage(id: "cli-page-2", itemIDs: secondPageApps),
        ] + trailingPages
        let pagesData = try LaunchpadPreferenceStore.encodePages(expectedPages)
        let foldersData = try LaunchpadPreferenceStore.encodeFolders([])
        XCTAssertTrue(
            LaunchpadPreferenceStore.writeLayout(
                domain: dryRunDomain,
                LaunchpadPersistedLayout(
                    itemOrder: appIDs,
                    foldersData: foldersData,
                    hiddenIDs: [],
                    paginationType: .customPages,
                    pagesData: pagesData
                )
            )
        )

        let exportedResult = try runCLI([
            "export",
            "--domain", dryRunDomain,
            "--compact",
            "--no-catalog",
        ])
        XCTAssertEqual(exportedResult.exitCode, 0, exportedResult.stderr)
        let exportedData = try XCTUnwrap(exportedResult.stdout.data(using: .utf8))
        let exportedDoc = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self,
            from: exportedData
        )
        XCTAssertEqual(exportedDoc.paginationType, .customPages)
        let exportedPages = try XCTUnwrap(exportedDoc.pages)
        XCTAssertGreaterThanOrEqual(exportedPages.count, 2)
        XCTAssertEqual(exportedPages[0].id, "cli-page-1")
        XCTAssertEqual(exportedPages[0].itemIDs, firstPageApps)
        XCTAssertEqual(exportedPages[1].id, "cli-page-2")
        XCTAssertEqual(exportedPages[1].itemIDs, secondPageApps)

        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))

        // Keep pre-import custom pages active in the domain so `import` also proves
        // its pre-import backup preserves paginationType and custom page boundaries.
        let importDoc = LaunchpadLayoutDocument(
            schemaVersion: 2,
            paginationType: .customPages,
            pages: [
                LaunchpadCustomPage(id: "imported-page-a", itemIDs: firstPageApps),
                LaunchpadCustomPage(id: "imported-page-b", itemIDs: secondPageApps),
            ] + trailingPages,
            items: (secondPageApps + firstPageApps + appIDs.dropFirst(2)).map { .app(id: $0) }
        )
        let importData = try LaunchpadLayoutDocument.makeEncoder(pretty: false).encode(importDoc)
        let importJSON = try XCTUnwrap(String(data: importData, encoding: .utf8))

        let importResult = try runCLI(
            ["import", "--replace", "--domain", dryRunDomain, "--in", "-"],
            stdin: importJSON
        )
        XCTAssertEqual(importResult.exitCode, 0, importResult.stderr)

        let persistedAfterImport = LaunchpadPreferenceStore.readLayout(domain: dryRunDomain)
        XCTAssertEqual(persistedAfterImport.paginationType, .customPages)
        let storedPagesData = try XCTUnwrap(persistedAfterImport.pagesData)
        let storedPages = try LaunchpadPreferenceStore.decodePages(storedPagesData)
        XCTAssertGreaterThanOrEqual(storedPages.count, 2)
        XCTAssertEqual(storedPages[0].id, "imported-page-a")
        XCTAssertEqual(storedPages[0].itemIDs, secondPageApps)
        XCTAssertEqual(storedPages[1].id, "imported-page-b")
        XCTAssertEqual(storedPages[1].itemIDs, firstPageApps)

        let backupData = try Data(contentsOf: backupURL)
        let backupDoc = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self,
            from: backupData
        )
        XCTAssertEqual(backupDoc.paginationType, .customPages)
        XCTAssertEqual(backupDoc.pages?.first?.id, "cli-page-1")
    }

    func testCustomPagingMergeAppendsAppsReferencedOnlyByStalePages() throws {
        let export = try runCLI(["export", "--domain", dryRunDomain, "--compact", "--no-catalog"])
        XCTAssertEqual(export.exitCode, 0, export.stderr)
        let baseline = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self, from: Data(export.stdout.utf8)
        )
        let appIDs = baseline.items.compactMap { item -> String? in
            if case .app(let id) = item { return id }
            return nil
        }
        guard appIDs.count >= 2 else {
            throw XCTSkip("Requires at least 2 scanned apps for custom paging CLI test")
        }
        let first = appIDs[0]
        let leftover = appIDs[1]
        let document = LaunchpadLayoutDocument(
            paginationType: .customPages,
            pages: [LaunchpadCustomPage(id: "merge-page", itemIDs: [leftover, first])],
            items: [.app(id: first)],
            hidden: Array(appIDs.dropFirst(2))
        )
        let json = try LaunchpadLayoutDocument.makeEncoder(pretty: false).encode(document)
        let stdin = String(decoding: json, as: UTF8.self)
        let args = ["import", "--merge", "--domain", dryRunDomain, "--in", "-"]
        let dryRun = try runCLI(args + ["--dry-run"], stdin: stdin)
        XCTAssertEqual(dryRun.exitCode, 0, dryRun.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))

        let applied = try runCLI(args, stdin: stdin)
        XCTAssertEqual(applied.exitCode, 0, applied.stderr)
        XCTAssertTrue(applied.stdout.contains("appendedLeftover: \(leftover)\n"), applied.stdout)
        XCTAssertEqual(dryRun.stdout, applied.stdout + "wouldWriteDomain: \(dryRunDomain)\n")
        let stored = LaunchpadPreferenceStore.readLayout(domain: dryRunDomain)
        let storedPages = try LaunchpadPreferenceStore.decodePages(XCTUnwrap(stored.pagesData))
        XCTAssertEqual(stored.itemOrder, [first, leftover])
        XCTAssertEqual(storedPages.first?.id, "merge-page")
        XCTAssertEqual(storedPages.flatMap(\.itemIDs), [first, leftover])
    }

    func testNoPathsFolderIDAndReplaceRecoversCorruptPages() throws {
        let baseline = try runCLI(["export", "--domain", dryRunDomain, "--compact", "--no-catalog"])
        XCTAssertEqual(baseline.exitCode, 0, baseline.stderr)
        let baselineDoc = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self, from: XCTUnwrap(baseline.stdout.data(using: .utf8))
        )
        let appIDs = baselineDoc.items.compactMap { item -> String? in
            if case .app(let id) = item { return id }
            return nil
        }
        let appID = try XCTUnwrap(appIDs.first)
        let folderID = "folder#dir/name"
        let pages = [LaunchpadCustomPage(id: "folder-page", itemIDs: [folderID])]
            + LaunchpadCustomPageReconciler.chunkItems(
                Array(appIDs.dropFirst()), capacity: baselineDoc.grid?.pageCapacity ?? 24
            )
        let original = LaunchpadPersistedLayout(
            itemOrder: [folderID],
            foldersData: try LaunchpadPreferenceStore.encodeFolders([
                AppFolder(id: folderID, name: "Folder", appIDs: [appID])
            ]),
            hiddenIDs: [], paginationType: .customPages,
            pagesData: try LaunchpadPreferenceStore.encodePages(pages)
        )
        XCTAssertTrue(LaunchpadPreferenceStore.writeLayout(domain: dryRunDomain, original))
        let export = try runCLI(["export", "--domain", dryRunDomain, "--compact", "--no-paths", "--no-catalog"])
        XCTAssertEqual(export.exitCode, 0, export.stderr)
        let document = try LaunchpadLayoutDocument.makeDecoder().decode(
            LaunchpadLayoutDocument.self, from: XCTUnwrap(export.stdout.data(using: .utf8))
        )
        XCTAssertTrue(document.items.contains { item in
            if case .folder(let id, _, _) = item { return id == folderID }
            return false
        })
        XCTAssertEqual(document.pages?.first?.itemIDs.first, folderID)
        XCTAssertNoThrow(try LaunchpadLayoutImporter.validate(document))

        var corrupt = original
        corrupt.pagesData = Data("invalid pages".utf8)
        XCTAssertTrue(LaunchpadPreferenceStore.writeLayout(domain: dryRunDomain, corrupt))
        let merge = try runCLI(["import", "--merge", "--domain", dryRunDomain, "--in", "-"], stdin: export.stdout)
        XCTAssertEqual(merge.exitCode, 2, merge.stderr)
        XCTAssertEqual(LaunchpadPreferenceStore.readLayout(domain: dryRunDomain).pagesData, corrupt.pagesData)
        let invalid = try runCLI(["import", "--replace", "--domain", dryRunDomain, "--in", "-"], stdin: "{}")
        XCTAssertEqual(invalid.exitCode, 2, invalid.stderr)
        XCTAssertEqual(LaunchpadPreferenceStore.readLayout(domain: dryRunDomain).pagesData, corrupt.pagesData)
        let dryRun = try runCLI(["import", "--replace", "--dry-run", "--domain", dryRunDomain, "--in", "-"], stdin: export.stdout)
        XCTAssertEqual(dryRun.exitCode, 0, dryRun.stderr)
        XCTAssertEqual(LaunchpadPreferenceStore.readLayout(domain: dryRunDomain).pagesData, corrupt.pagesData)

        let backup = try Data(contentsOf: XCTUnwrap(canonicalFixtureURL()))
        try backup.write(to: backupURL, options: .atomic)
        let replace = try runCLI(["import", "--replace", "--domain", dryRunDomain, "--in", "-"], stdin: export.stdout)
        XCTAssertEqual(replace.exitCode, 0, replace.stderr)
        XCTAssertTrue(replace.stderr.contains("skipping layout backup"), replace.stderr)
        XCTAssertEqual(try Data(contentsOf: backupURL), backup)
        let recovered = LaunchpadPreferenceStore.readLayout(domain: dryRunDomain)
        let recoveredPages = try LaunchpadPreferenceStore.decodePages(XCTUnwrap(recovered.pagesData))
        XCTAssertEqual(recoveredPages, pages)
    }

    private struct CLIResult {
        var exitCode: Int32
        var stdout: String
        var stderr: String
    }

    private func runCLI(_ arguments: [String], stdin: String? = nil) throws -> CLIResult {
        let binary = try qlaunchpadBinary()
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["CFFIXED_USER_HOME"] = cliHomeDirectory.path
        process.environment = environment
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        if let stdin {
            let input = Pipe()
            process.standardInput = input
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try input.fileHandleForWriting.close()
        }
        try process.run()
        process.waitUntilExit()
        let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return CLIResult(exitCode: process.terminationStatus, stdout: out, stderr: err)
    }

    private func qlaunchpadBinary() throws -> URL {
        let fileManager = FileManager.default
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("QLaunchpad")
            if fileManager.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fallbacks = [
            root.appendingPathComponent(".build/debug/QLaunchpad"),
            root.appendingPathComponent(".build/arm64-apple-macosx/debug/QLaunchpad")
        ]
        if let found = fallbacks.first(where: { fileManager.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        throw XCTSkip("QLaunchpad binary not found next to tests")
    }

    private func canonicalFixtureURL() -> URL? {
        Bundle.module.url(forResource: "canonical-layout", withExtension: "json")
    }

    private func clearLayoutDomain(_ domain: String) {
        let applicationID = domain as CFString
        CFPreferencesSetAppValue(LaunchpadPersistence.itemOrderKey as CFString, nil, applicationID)
        CFPreferencesSetAppValue(LaunchpadPersistence.foldersKey as CFString, nil, applicationID)
        CFPreferencesSetAppValue(LaunchpadPersistence.hiddenAppsKey as CFString, nil, applicationID)
        CFPreferencesSetAppValue(LaunchpadPersistence.gridLayoutPresetKey as CFString, nil, applicationID)
        CFPreferencesSetAppValue(LaunchpadPersistence.paginationTypeKey as CFString, nil, applicationID)
        CFPreferencesSetAppValue(LaunchpadPersistence.pagesKey as CFString, nil, applicationID)
        CFPreferencesAppSynchronize(applicationID)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(domain).plist")
        try? FileManager.default.removeItem(at: plist)
    }
}
