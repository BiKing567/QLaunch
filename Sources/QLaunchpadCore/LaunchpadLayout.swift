import Foundation

public enum LaunchpadLayoutKind {
    public static let current = "qlaunchpad.layout"
    public static let schemaVersion = 2
}

public enum LaunchpadLayoutPaginationType: String, Codable, Sendable, CaseIterable {
    case continuous
    case customPages
}

public struct LaunchpadCustomPage: Equatable, Codable, Sendable, Identifiable {
    public var id: String
    public var itemIDs: [String]

    public init(id: String = UUID().uuidString, itemIDs: [String] = []) {
        self.id = id
        self.itemIDs = itemIDs
    }
}

public struct LaunchpadLayoutDocument: Equatable, Sendable {
    public var kind: String
    public var schemaVersion: Int
    public var exportedAt: Date?
    public var appVersion: String?
    public var grid: LaunchpadLayoutGrid?
    public var paginationType: LaunchpadLayoutPaginationType?
    public var pages: [LaunchpadCustomPage]?
    public var items: [LaunchpadLayoutItem]
    public var hidden: [String]?
    public var catalog: [LaunchpadLayoutCatalogEntry]?

    public init(
        kind: String = LaunchpadLayoutKind.current,
        schemaVersion: Int = LaunchpadLayoutKind.schemaVersion,
        exportedAt: Date? = nil,
        appVersion: String? = nil,
        grid: LaunchpadLayoutGrid? = nil,
        paginationType: LaunchpadLayoutPaginationType? = nil,
        pages: [LaunchpadCustomPage]? = nil,
        items: [LaunchpadLayoutItem],
        hidden: [String]? = nil,
        catalog: [LaunchpadLayoutCatalogEntry]? = nil
    ) {
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.grid = grid
        self.paginationType = paginationType
        self.pages = pages
        self.items = items
        self.hidden = hidden
        self.catalog = catalog
    }

    /// Pretty + sortedKeys + ISO-8601. Not the on-disk folders encoder.
    public static func makeEncoder(pretty: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys]
        if pretty {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }
            let raw = try container.decode(String.self)
            if let date = parseISO8601Date(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string or timestamp"
            )
        }
        return decoder
    }

    public static func decode(from data: Data) throws -> LaunchpadLayoutDocument {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let cleanData = data.starts(with: bom) ? data.dropFirst(bom.count) : data
        return try makeDecoder().decode(LaunchpadLayoutDocument.self, from: Data(cleanData))
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }
}

public enum LaunchpadLayoutItem: Equatable, Sendable {
    case app(id: String)
    case folder(id: String?, name: String, apps: [String])
}

public struct LaunchpadLayoutGrid: Codable, Equatable, Sendable {
    public var preset: String
    public var columns: Int
    public var rows: Int
    public var pageCapacity: Int

    public init(preset: String, columns: Int, rows: Int, pageCapacity: Int) {
        self.preset = preset
        self.columns = columns
        self.rows = rows
        self.pageCapacity = pageCapacity
    }
}

public struct LaunchpadLayoutCatalogEntry: Codable, Equatable, Sendable {
    public var id: String
    public var bundleIdentifier: String
    public var name: String
    public var path: String?

    public init(id: String, bundleIdentifier: String, name: String, path: String? = nil) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.path = path
    }
}

public struct LaunchpadKnownApp: Equatable, Sendable {
    public var id: String
    public var bundleIdentifier: String
    public var name: String
    public var path: String

    public init(id: String, bundleIdentifier: String, name: String, path: String) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.path = path
    }
}

public enum LaunchpadLayoutImportMode: String, Sendable {
    case merge
    case replace
}

public struct LaunchpadLayoutReport: Equatable, Sendable {
    public var importedRootItems: Int
    public var importedFolders: Int
    public var resolvedApps: Int
    public var skippedUnknown: [String]
    public var appendedLeftover: [String]
    public var hiddenReplaced: Bool
    public var unhiddenByClaim: [String]
    public var newlyHiddenByReplace: [String]

    public init(
        importedRootItems: Int,
        importedFolders: Int,
        resolvedApps: Int,
        skippedUnknown: [String],
        appendedLeftover: [String],
        hiddenReplaced: Bool,
        unhiddenByClaim: [String],
        newlyHiddenByReplace: [String]
    ) {
        self.importedRootItems = importedRootItems
        self.importedFolders = importedFolders
        self.resolvedApps = resolvedApps
        self.skippedUnknown = skippedUnknown
        self.appendedLeftover = appendedLeftover
        self.hiddenReplaced = hiddenReplaced
        self.unhiddenByClaim = unhiddenByClaim
        self.newlyHiddenByReplace = newlyHiddenByReplace
    }
}

public enum LaunchpadLayoutError: Error, Equatable {
    case invalidKind(String)
    case unsupportedSchemaVersion(Int)
    case malformed(String)
    case limitExceeded(String)
    case duplicateID(String)
    case nestedFolder(String)
    case itemHiddenOverlap(String)
    case strictUnresolved([String])
}

extension LaunchpadLayoutDocument: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case schemaVersion
        case exportedAt
        case appVersion
        case grid
        case paginationType
        case pages
        case items
        case hidden
        case catalog
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        if let rawDate = try? container.decodeIfPresent(String.self, forKey: .exportedAt) {
            if rawDate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                exportedAt = nil
            } else {
                exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt)
            }
        } else {
            exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt)
        }
        appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion)
        grid = try container.decodeIfPresent(LaunchpadLayoutGrid.self, forKey: .grid)
        if let rawPagination = try container.decodeIfPresent(String.self, forKey: .paginationType) {
            paginationType = LaunchpadLayoutPaginationType(rawValue: rawPagination)
        } else {
            paginationType = nil
        }
        pages = try container.decodeIfPresent([LaunchpadCustomPage].self, forKey: .pages)
        items = try container.decode([LaunchpadLayoutItem].self, forKey: .items)
        hidden = try container.decodeIfPresent([String].self, forKey: .hidden)
        catalog = try container.decodeIfPresent([LaunchpadLayoutCatalogEntry].self, forKey: .catalog)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encodeIfPresent(exportedAt, forKey: .exportedAt)
        try container.encodeIfPresent(appVersion, forKey: .appVersion)
        try container.encodeIfPresent(grid, forKey: .grid)
        try container.encodeIfPresent(paginationType, forKey: .paginationType)
        try container.encodeIfPresent(pages, forKey: .pages)
        try container.encode(items, forKey: .items)
        try container.encodeIfPresent(hidden, forKey: .hidden)
        try container.encodeIfPresent(catalog, forKey: .catalog)
    }
}

extension LaunchpadLayoutItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case id
        case name
        case apps
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "app":
            self = .app(id: try container.decode(String.self, forKey: .id))
        case "folder":
            self = .folder(
                id: try container.decodeIfPresent(String.self, forKey: .id),
                name: try container.decodeIfPresent(String.self, forKey: .name) ?? "",
                apps: try container.decodeIfPresent([String].self, forKey: .apps) ?? []
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unsupported layout item type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .app(let id):
            try container.encode("app", forKey: .type)
            try container.encode(id, forKey: .id)
        case .folder(let id, let name, let apps):
            try container.encode("folder", forKey: .type)
            try container.encodeIfPresent(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(apps, forKey: .apps)
        }
    }
}

public enum LaunchpadLayoutExporter {
    public static func makeDocument(
        apps: [LaunchpadKnownApp],
        folders: [AppFolder],
        order: [String],
        hidden: [String],
        paginationType: LaunchpadLayoutPaginationType,
        pages: [LaunchpadCustomPage],
        grid: (Int) -> LaunchpadLayoutGrid,
        includeCatalog: Bool,
        includePaths: Bool,
        appVersion: String?,
        filterUnknownOrderApps: Bool = false,
        exportedAt: Date = Date()
    ) -> LaunchpadLayoutDocument {
        let idMap = buildSanitizedIDMap(for: apps, includePaths: includePaths)
        let sanitize: (String) -> String = { id in
            sanitizeID(id, idMap: idMap, includePaths: includePaths)
        }

        let isValidID: (String) -> Bool = { value in
            !value.unicodeScalars.contains("\0")
                && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let validFolders = folders.filter { isValidID($0.id) }
        var folderByID: [String: AppFolder] = [:]
        for folder in validFolders {
            let trimmed = folder.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if folderByID[trimmed] == nil {
                folderByID[trimmed] = folder
            }
        }
        let allFolderIDs = Set(folderByID.keys)
        let folderMemberRawIDs = Set(validFolders.flatMap(\.appIDs))
        let knownAppIDs = filterUnknownOrderApps ? Set(apps.map(\.id)) : []

        var seenRaw = Set<String>()
        var seenEmittedIDs = Set<String>()
        var items: [LaunchpadLayoutItem] = []

        let appendFolder: (AppFolder) -> Void = { folder in
            let trimmedFolderID = folder.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard seenEmittedIDs.insert(trimmedFolderID).inserted else { return }
            var memberIDs: [String] = []
            for rawAppID in folder.appIDs {
                guard isValidID(rawAppID) else { continue }
                let trimmedRaw = rawAppID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !allFolderIDs.contains(trimmedRaw) else { continue }
                if filterUnknownOrderApps && !knownAppIDs.contains(rawAppID) { continue }
                let sanitized = sanitize(rawAppID)
                guard isValidID(sanitized), !allFolderIDs.contains(sanitized) else { continue }
                guard seenEmittedIDs.insert(sanitized).inserted else { continue }
                memberIDs.append(sanitized)
            }
            let safeName = folder.name.replacingOccurrences(of: "\0", with: "")
            items.append(.folder(id: trimmedFolderID, name: safeName, apps: memberIDs))
        }

        for id in order {
            guard isValidID(id), seenRaw.insert(id).inserted else { continue }
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if let folder = folderByID[trimmed] {
                appendFolder(folder)
            } else if !folderMemberRawIDs.contains(id),
                      !filterUnknownOrderApps || knownAppIDs.contains(id) {
                let sanitized = sanitize(id)
                guard isValidID(sanitized),
                      !allFolderIDs.contains(sanitized),
                      seenEmittedIDs.insert(sanitized).inserted else { continue }
                items.append(.app(id: sanitized))
            }
        }
        for folder in validFolders {
            let trimmed = folder.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard seenRaw.insert(trimmed).inserted else { continue }
            appendFolder(folder)
        }
        let catalog: [LaunchpadLayoutCatalogEntry]? = includeCatalog
            ? apps.map { app in
                LaunchpadLayoutCatalogEntry(
                    id: sanitize(app.id),
                    bundleIdentifier: app.bundleIdentifier,
                    name: app.name,
                    path: includePaths ? app.path : nil
                )
            }
            : nil
        let isCustomPaging = paginationType == .customPages
        let exportedPages: [LaunchpadCustomPage]?
        if isCustomPaging {
            var seenPageIDs = Set<String>()
            let mappedPages: [LaunchpadCustomPage] = pages.map { page in
                let trimmedPageID = page.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedPageID: String
                if isValidID(trimmedPageID), seenPageIDs.insert(trimmedPageID).inserted {
                    resolvedPageID = trimmedPageID
                } else {
                    var generated = UUID().uuidString
                    while !seenPageIDs.insert(generated).inserted {
                        generated = UUID().uuidString
                    }
                    resolvedPageID = generated
                }
                let mappedIDs = page.itemIDs.compactMap { rawID -> String? in
                    guard isValidID(rawID) else { return nil }
                    let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                    if folderByID[trimmed] != nil {
                        return trimmed
                    }
                    let sanitized = sanitize(rawID)
                    return isValidID(sanitized) ? sanitized : nil
                }
                return LaunchpadCustomPage(id: resolvedPageID, itemIDs: mappedIDs)
            }
            exportedPages = (mappedPages.isEmpty && !items.isEmpty) ? nil : mappedPages
        } else {
            exportedPages = nil
        }
        var seenHidden = Set<String>()
        let sanitizedHidden = hidden.compactMap { rawID -> String? in
            guard isValidID(rawID) else { return nil }
            let sanitized = sanitize(rawID)
            guard isValidID(sanitized),
                  !seenEmittedIDs.contains(sanitized),
                  seenHidden.insert(sanitized).inserted else { return nil }
            return sanitized
        }.sorted()
        return LaunchpadLayoutDocument(
            exportedAt: exportedAt,
            appVersion: appVersion,
            grid: grid(items.count),
            paginationType: isCustomPaging ? .customPages : .continuous,
            pages: exportedPages,
            items: items,
            hidden: sanitizedHidden,
            catalog: catalog
        )
    }

    public static func buildSanitizedIDMap(for apps: [LaunchpadKnownApp], includePaths: Bool) -> [String: String] {
        guard !includePaths else { return [:] }
        var map: [String: String] = [:]
        var usedIDs = Set<String>()
        for app in apps where !app.id.contains("#") {
            usedIDs.insert(app.id)
        }
        for app in apps {
            guard let hash = app.id.firstIndex(of: "#") else {
                map[app.id] = app.id
                continue
            }
            let bundle = String(app.id[..<hash])
            let path = String(app.id[app.id.index(after: hash)...])
            let fileName = URL(fileURLWithPath: path).lastPathComponent
            var candidate = "\(bundle)#\(fileName)"
            if usedIDs.contains(candidate) {
                var index = 2
                while usedIDs.contains("\(bundle)#\(fileName)#\(index)") {
                    index += 1
                }
                candidate = "\(bundle)#\(fileName)#\(index)"
            }
            usedIDs.insert(candidate)
            map[app.id] = candidate
        }
        return map
    }

    public static func sanitizeID(_ id: String, idMap: [String: String], includePaths: Bool) -> String {
        guard !includePaths else { return id }
        if let mapped = idMap[id] { return mapped }
        guard let hash = id.firstIndex(of: "#") else { return id }
        let bundle = String(id[..<hash])
        let path = String(id[id.index(after: hash)...])
        let fileName = URL(fileURLWithPath: path).lastPathComponent
        return "\(bundle)#\(fileName)"
    }
}
