import Foundation

public struct CustomIconRecord: Codable, Equatable, Sendable {
    public var fileName: String
    public var updatedAt: Double

    public init(fileName: String, updatedAt: Double = Date().timeIntervalSince1970) {
        self.fileName = fileName
        self.updatedAt = updatedAt
    }
}

public struct CustomIconManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var updatedAt: Double
    /// Key can be either a bundleIdentifier or an appID (for specific path overrides)
    public var icons: [String: CustomIconRecord]

    public init(
        schemaVersion: Int = 1,
        updatedAt: Double = Date().timeIntervalSince1970,
        icons: [String: CustomIconRecord] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.icons = icons
    }
}

public enum CustomIconManifestStore {
    public static func customIconsDirectoryURL(domain: String) -> URL {
        LaunchpadPreferenceStore.layoutSupportDirectory(domain: domain)
            .appendingPathComponent("CustomIcons", isDirectory: true)
    }

    public static func imagesDirectoryURL(domain: String) -> URL {
        customIconsDirectoryURL(domain: domain)
            .appendingPathComponent("images", isDirectory: true)
    }

    public static func manifestFileURL(domain: String) -> URL {
        customIconsDirectoryURL(domain: domain)
            .appendingPathComponent("manifest.json")
    }

    public static func loadManifest(domain: String) -> CustomIconManifest {
        let url = manifestFileURL(domain: domain)
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(CustomIconManifest.self, from: data) else {
            return CustomIconManifest()
        }
        return manifest
    }

    @discardableResult
    public static func saveManifest(_ manifest: CustomIconManifest, domain: String) -> Bool {
        let url = manifestFileURL(domain: domain)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(manifest)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Resolves the matching custom icon key with priority:
    /// 1. Specific appID override
    /// 2. General bundleIdentifier
    public static func resolveMatchedKey(
        appID: String,
        bundleIdentifier: String,
        in manifest: CustomIconManifest
    ) -> String? {
        if manifest.icons[appID] != nil {
            return appID
        }
        if manifest.icons[bundleIdentifier] != nil {
            return bundleIdentifier
        }
        return nil
    }

    /// Chooses the manifest key for a staged icon. An empty bundle identifier
    /// falls back to the app ID so an empty-string key is never written.
    public static func targetKey(
        appID: String,
        bundleIdentifier: String,
        preferAppID: Bool
    ) -> String {
        if preferAppID { return appID }
        if !bundleIdentifier.isEmpty { return bundleIdentifier }
        return appID
    }

    /// Existing manifest keys that must be removed when resetting an app.
    public static func removalKeys(
        appID: String,
        bundleIdentifier: String,
        matching manifest: CustomIconManifest
    ) -> [String] {
        var keys: [String] = []
        if !appID.isEmpty, manifest.icons[appID] != nil {
            keys.append(appID)
        }
        if !bundleIdentifier.isEmpty,
           bundleIdentifier != appID,
           manifest.icons[bundleIdentifier] != nil {
            keys.append(bundleIdentifier)
        }
        return keys
    }

    /// Removes a shadowed app-ID override when committing to the bundle key so
    /// resolution immediately returns the newly committed icon.
    @discardableResult
    public static func removeShadowedAppIDOverride(
        appID: String,
        bundleIdentifier: String,
        committedKey: String,
        in manifest: inout CustomIconManifest
    ) -> String? {
        guard !bundleIdentifier.isEmpty,
              committedKey == bundleIdentifier,
              appID != committedKey,
              manifest.icons.removeValue(forKey: appID) != nil else {
            return nil
        }
        return appID
    }

    /// Non-empty keys whose caches/revisions can be affected by an app change.
    public static func affectedKeys(
        appID: String,
        bundleIdentifier: String,
        targetKey: String? = nil
    ) -> [String] {
        var keys: [String] = []
        var seen = Set<String>()
        for key in [targetKey ?? "", appID, bundleIdentifier] where !key.isEmpty {
            if seen.insert(key).inserted {
                keys.append(key)
            }
        }
        return keys
    }

    /// Bumps the global revision and stamps every affected key.
    @discardableResult
    public static func bumpRevisions(
        latestRevision: inout UInt64,
        revisions: inout [String: UInt64],
        keys: [String]
    ) -> UInt64 {
        latestRevision &+= 1
        for key in keys where !key.isEmpty {
            revisions[key] = latestRevision
        }
        return latestRevision
    }

    /// A cached texture/fallback is stale unless its revision matches the
    /// revision being retained. A nil keep revision keeps nothing.
    public static func isStaleCustomIconRevision(
        _ revision: UInt64,
        keepingRevision: UInt64?
    ) -> Bool {
        guard let keepingRevision else { return true }
        return revision != keepingRevision
    }
}
