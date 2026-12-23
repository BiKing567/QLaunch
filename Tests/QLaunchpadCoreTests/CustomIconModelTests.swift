import XCTest
@testable import QLaunchpadCore

final class CustomIconModelTests: XCTestCase {
    private var testDomain: String!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        testDomain = "com.biking567.qlaunch.test-\(UUID().uuidString)"
        tempDir = CustomIconManifestStore.customIconsDirectoryURL(domain: testDomain)
        try? FileManager.default.removeItem(at: tempDir)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testManifestSaveAndLoadRoundTrip() {
        var manifest = CustomIconManifest()
        manifest.icons["com.apple.Safari"] = CustomIconRecord(fileName: "safari.png", updatedAt: 123456)
        manifest.icons["com.google.Chrome"] = CustomIconRecord(fileName: "chrome.png", updatedAt: 654321)

        let saved = CustomIconManifestStore.saveManifest(manifest, domain: testDomain)
        XCTAssertTrue(saved)

        let loaded = CustomIconManifestStore.loadManifest(domain: testDomain)
        XCTAssertEqual(loaded.schemaVersion, 1)
        XCTAssertEqual(loaded.icons.count, 2)
        XCTAssertEqual(loaded.icons["com.apple.Safari"]?.fileName, "safari.png")
        XCTAssertEqual(loaded.icons["com.google.Chrome"]?.fileName, "chrome.png")
    }

    func testResolveMatchedKeyPriority() {
        var manifest = CustomIconManifest()
        let bundleID = "com.example.app"
        let specificAppID = "com.example.app#/Users/test/Applications/App.app"

        // 1. None matched
        XCTAssertNil(CustomIconManifestStore.resolveMatchedKey(appID: specificAppID, bundleIdentifier: bundleID, in: manifest))

        // 2. Only bundleID matched
        manifest.icons[bundleID] = CustomIconRecord(fileName: "bundle.png")
        XCTAssertEqual(
            CustomIconManifestStore.resolveMatchedKey(appID: specificAppID, bundleIdentifier: bundleID, in: manifest),
            bundleID
        )

        // 3. Specific appID override takes precedence over bundleID
        manifest.icons[specificAppID] = CustomIconRecord(fileName: "specific.png")
        XCTAssertEqual(
            CustomIconManifestStore.resolveMatchedKey(appID: specificAppID, bundleIdentifier: bundleID, in: manifest),
            specificAppID
        )
    }

    func testTargetKeyFallsBackToAppIDWhenBundleIdentifierIsEmpty() {
        XCTAssertEqual(
            CustomIconManifestStore.targetKey(
                appID: "com.example.app#/Applications/App.app",
                bundleIdentifier: "",
                preferAppID: false
            ),
            "com.example.app#/Applications/App.app"
        )
        XCTAssertEqual(
            CustomIconManifestStore.targetKey(
                appID: "com.example.app#/Applications/App.app",
                bundleIdentifier: "com.example.app",
                preferAppID: false
            ),
            "com.example.app"
        )
        XCTAssertEqual(
            CustomIconManifestStore.targetKey(
                appID: "com.example.app#/Applications/App.app",
                bundleIdentifier: "com.example.app",
                preferAppID: true
            ),
            "com.example.app#/Applications/App.app"
        )
    }

    func testRemovingShadowedAppIDOverrideResolvesNewlyCommittedBundleIcon() {
        let appID = "com.example.app#/Applications/App.app"
        let bundleID = "com.example.app"
        var manifest = CustomIconManifest()
        manifest.icons[appID] = CustomIconRecord(fileName: "old-specific.png")
        manifest.icons[bundleID] = CustomIconRecord(fileName: "new-bundle.png")

        let removed = CustomIconManifestStore.removeShadowedAppIDOverride(
            appID: appID,
            bundleIdentifier: bundleID,
            committedKey: bundleID,
            in: &manifest
        )

        XCTAssertEqual(removed, appID)
        XCTAssertNil(manifest.icons[appID])
        XCTAssertEqual(
            CustomIconManifestStore.resolveMatchedKey(
                appID: appID,
                bundleIdentifier: bundleID,
                in: manifest
            ),
            bundleID
        )
    }

    func testRemovalKeysIncludeBothAppIDAndBundleIdentifier() {
        let appID = "com.example.app#/Applications/App.app"
        let bundleID = "com.example.app"
        var manifest = CustomIconManifest()
        manifest.icons[appID] = CustomIconRecord(fileName: "specific.png")
        manifest.icons[bundleID] = CustomIconRecord(fileName: "bundle.png")

        let keys = CustomIconManifestStore.removalKeys(
            appID: appID,
            bundleIdentifier: bundleID,
            matching: manifest
        )

        XCTAssertEqual(Set(keys), Set([appID, bundleID]))
    }

    func testAffectedKeysAndRevisionsNeverUseEmptyKeysAndStrictlyIncrease() {
        let appID = "com.example.app#/Applications/App.app"
        let keys = CustomIconManifestStore.affectedKeys(
            appID: appID,
            bundleIdentifier: "",
            targetKey: appID
        )
        XCTAssertEqual(keys, [appID])
        XCTAssertFalse(keys.contains(""))

        var latest: UInt64 = 3
        var revisions: [String: UInt64] = [:]
        let first = CustomIconManifestStore.bumpRevisions(
            latestRevision: &latest,
            revisions: &revisions,
            keys: keys
        )
        let second = CustomIconManifestStore.bumpRevisions(
            latestRevision: &latest,
            revisions: &revisions,
            keys: keys
        )

        XCTAssertEqual(first, 4)
        XCTAssertEqual(second, 5)
        XCTAssertGreaterThan(second, first)
        XCTAssertEqual(revisions[appID], second)
        XCTAssertTrue(CustomIconManifestStore.isStaleCustomIconRevision(first, keepingRevision: second))
        XCTAssertFalse(CustomIconManifestStore.isStaleCustomIconRevision(second, keepingRevision: second))
        XCTAssertTrue(CustomIconManifestStore.isStaleCustomIconRevision(second, keepingRevision: nil))
    }
}
