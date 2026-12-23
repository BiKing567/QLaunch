import Foundation

/// Pure, testable helpers for safely uninstalling apps through Mole CLI or
/// macOS Trash. No AppKit or process execution lives here.
public enum AppUninstallerCore {

    // MARK: - Eligibility

    public static func isUninstallable(appURL: URL, ownBundleURL: URL?) -> Bool {
        guard appURL.pathExtension.lowercased() == "app" else { return false }

        let standardized = appURL.standardizedFileURL.path
        let resolved = appURL.resolvingSymlinksInPath().standardizedFileURL.path
        let candidatePaths = [standardized, resolved]

        for path in candidatePaths {
            if path == "/System" || path.hasPrefix("/System/") {
                return false
            }
        }

        if let ownBundleURL {
            let ownStandardized = ownBundleURL.standardizedFileURL.path
            let ownResolved = ownBundleURL.resolvingSymlinksInPath().standardizedFileURL.path
            let ownPaths = Set([ownStandardized, ownResolved])
            if candidatePaths.contains(where: { ownPaths.contains($0) }) {
                return false
            }
        }

        return true
    }

    // MARK: - Mole executable discovery

    public static func findMoleExecutable(
        searchPaths: [String]? = nil,
        pathEnvironment: String? = nil,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let home = NSHomeDirectory()
        let defaults: [String] = [
            "/opt/homebrew/bin/mo",
            "/opt/homebrew/bin/mole",
            "/usr/local/bin/mo",
            "/usr/local/bin/mole",
            home + "/.local/bin/mo",
            home + "/.local/bin/mole"
        ]
        let basePaths = searchPaths ?? defaults

        var candidates: [String] = []
        var seen = Set<String>()
        func append(_ path: String) {
            guard !path.isEmpty, !seen.contains(path) else { return }
            seen.insert(path)
            candidates.append(path)
        }

        for path in basePaths {
            append(path)
        }

        let effectivePathEnvironment = pathEnvironment
            ?? ProcessInfo.processInfo.environment["PATH"]
            ?? ""
        for directory in effectivePathEnvironment.split(separator: ":", omittingEmptySubsequences: true) {
            let dir = String(directory)
            append(dir + "/mo")
            append(dir + "/mole")
        }

        for candidate in candidates where fileExists(candidate) {
            return candidate
        }
        return nil
    }

    // MARK: - Mole CLI version & updates

    public struct MoleInstalledInfo: Equatable, Sendable {
        public let version: String
        public let installChannel: String?

        public init(version: String, installChannel: String? = nil) {
            self.version = version
            self.installChannel = installChannel
        }
    }

    public static func parseInstalledVersion(_ rawOutput: String) -> MoleInstalledInfo? {
        let text = stripANSI(rawOutput)
        guard let versionGroups = firstRegexMatch(
            in: text,
            pattern: "(?i)Mole version v?(\\d+(?:\\.\\d+)+)"
        ), versionGroups.count > 1 else {
            return nil
        }

        let version = versionGroups[1]
        guard !version.isEmpty else { return nil }

        var channel: String?
        if let installGroups = firstRegexMatch(
            in: text,
            pattern: "(?i)Install:\\s*(.+)"
        ), installGroups.count > 1 {
            let trimmed = installGroups[1]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { channel = trimmed }
        }

        return MoleInstalledInfo(version: version, installChannel: channel)
    }

    public static func normalizeVersionTag(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var value = trimmed
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        guard !value.isEmpty else { return nil }

        guard let regex = try? NSRegularExpression(
            pattern: "^\\d+(?:\\.\\d+)*",
            options: []
        ) else {
            return nil
        }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard regex.firstMatch(in: value, options: [], range: range) != nil else {
            return nil
        }
        return value
    }

    public static func parseGitHubLatestVersion(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let tagName = dictionary["tag_name"] as? String else {
            return nil
        }
        return normalizeVersionTag(tagName)
    }

    public static func parseHomebrewFormulaVersion(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let versions = dictionary["versions"] as? [String: Any],
              let stable = versions["stable"] as? String else {
            return nil
        }
        return normalizeVersionTag(stable)
    }

    public enum MoleVersionCheckComparison: Equatable, Sendable {
        case upToDate
        case updateAvailable(latest: String)
    }

    public static func compareMoleVersions(
        installed: String,
        latest: String
    ) -> MoleVersionCheckComparison {
        let normalizedInstalled = normalizeVersionTag(installed) ?? installed
        let normalizedLatest = normalizeVersionTag(latest) ?? latest
        if VersionComparator.isVersion(normalizedLatest, greaterThan: normalizedInstalled) {
            return .updateAvailable(latest: normalizedLatest)
        }
        return .upToDate
    }

    // MARK: - Query name

    public static func moleQueryName(for appURL: URL, fallbackDisplayName: String) -> String {
        let fromURL = appURL.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromURL.isEmpty, fromURL.lowercased() != ".app" { return fromURL }
        let fallback = fallbackDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback
    }

    // MARK: - Dry-run report

    public struct MoleDryRunReport: Equatable, Sendable {
        public let matchedCount: Int
        public let matchedAppName: String?
        public let totalSize: String?
        public let isRunning: Bool
        public let isHomebrewCask: Bool
        public let primaryAppPath: String?
        public let relatedFiles: [String]
        public let systemFiles: [String]
        public let reviewOnlyFiles: [String]

        public var totalRemovalItemCount: Int {
            (primaryAppPath != nil ? 1 : 0)
                + relatedFiles.count
                + systemFiles.count
        }

        public init(
            matchedCount: Int,
            matchedAppName: String?,
            totalSize: String?,
            isRunning: Bool,
            isHomebrewCask: Bool,
            primaryAppPath: String?,
            relatedFiles: [String],
            systemFiles: [String],
            reviewOnlyFiles: [String]
        ) {
            self.matchedCount = matchedCount
            self.matchedAppName = matchedAppName
            self.totalSize = totalSize
            self.isRunning = isRunning
            self.isHomebrewCask = isHomebrewCask
            self.primaryAppPath = primaryAppPath
            self.relatedFiles = relatedFiles
            self.systemFiles = systemFiles
            self.reviewOnlyFiles = reviewOnlyFiles
        }
    }

    public static func stripANSI(_ text: String) -> String {
        var result = text
        let patterns = [
            "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)",
            "\u{1B}\\[[0-9;?]*[a-zA-Z]"
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: .regularExpression
            )
        }
        return result.replacingOccurrences(of: "\r", with: "")
    }

    // MARK: - PTY prompt detection

    public enum MolePTYPrompt: Equatable, Sendable {
        /// Mole 1.53-compatible initial yes/no prompt.
        case initialYNConfirm
        /// Mole 1.53 & 1.77+ final "Enter confirm, ESC cancel:" prompt.
        case finalEnterConfirm
        /// `sudo` password prompt echoed on the PTY.
        case sudoPassword
    }

    public static func detectPTYPrompt(
        in cleanTail: String,
        alreadySentYN: Bool,
        alreadySentEnter: Bool
    ) -> MolePTYPrompt? {
        let text = stripANSI(cleanTail)

        if !alreadySentYN,
           text.range(
               of: "Proceed with uninstallation? [y/N]",
               options: .caseInsensitive
           ) != nil {
            return .initialYNConfirm
        }

        if !alreadySentEnter {
            let lower = text.lowercased()
            if lower.contains("enter"),
               lower.contains("confirm"),
               lower.contains("cancel:") {
                return .finalEnterConfirm
            }
        }

        let lines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let last = lines.last {
            let trimmedTrailing = last.replacingOccurrences(
                of: "[ \\t]+$",
                with: "",
                options: .regularExpression
            )
            if trimmedTrailing.lowercased().hasSuffix("password:") {
                return .sudoPassword
            }
        }

        return nil
    }

    public static func parseDryRunOutput(_ rawOutput: String) -> MoleDryRunReport {
        let text = stripANSI(rawOutput)

        var matchedCount = 0
        if let groups = firstRegexMatch(
            in: text,
            pattern: "Matched (\\d+) app\\(s\\):"
        ), groups.count > 1, let count = Int(groups[1]) {
            matchedCount = count
        }

        var matchedAppName: String?
        var totalSize: String?
        var isHomebrewCask = false
        var inFilesSection = false
        var verifiedPaths: [String] = []
        var systemFiles: [String] = []
        var reviewOnlyFiles: [String] = []

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.contains("Files to be removed:") {
                inFilesSection = true
                continue
            }

            if let range = line.range(of: "System: ") {
                let path = stripSizeSuffix(from: String(line[range.upperBound...]))
                if !path.isEmpty { systemFiles.append(path) }
                continue
            }

            if let range = line.range(of: "Review only: ") {
                let path = stripSizeSuffix(from: String(line[range.upperBound...]))
                if !path.isEmpty { reviewOnlyFiles.append(path) }
                continue
            }

            if inFilesSection, line.hasPrefix("◎ ") {
                let content = String(line.dropFirst(2))
                let nameAndSize = splitHeaderNameAndSize(content)
                var namePart = nameAndSize.name
                let sizePart = nameAndSize.size

                if let brewRange = namePart.range(of: "[Brew]", options: .caseInsensitive) {
                    isHomebrewCask = true
                    namePart.removeSubrange(brewRange)
                    namePart = namePart.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                if matchedAppName == nil, !namePart.isEmpty {
                    matchedAppName = namePart
                }
                if totalSize == nil, let sizePart, !sizePart.isEmpty {
                    totalSize = sizePart
                }
                continue
            }

            if line.hasPrefix("✓ ") {
                let rawPath = String(line.dropFirst(2))
                let path = stripSizeSuffix(from: rawPath)
                if !path.isEmpty { verifiedPaths.append(path) }
                continue
            }

            if line.hasPrefix("⊙ ") {
                let rawPath = String(line.dropFirst(2))
                let path = stripSizeSuffix(from: rawPath)
                if !path.isEmpty { reviewOnlyFiles.append(path) }
            }
        }

        let primaryAppPath: String?
        let relatedFiles: [String]
        if let appIndex = verifiedPaths.firstIndex(where: {
            $0.lowercased().hasSuffix(".app")
        }) {
            primaryAppPath = verifiedPaths[appIndex]
            relatedFiles = verifiedPaths.enumerated().compactMap { index, path in
                index == appIndex ? nil : path
            }
        } else if let first = verifiedPaths.first {
            primaryAppPath = first
            relatedFiles = Array(verifiedPaths.dropFirst())
        } else {
            primaryAppPath = nil
            relatedFiles = []
        }

        let isRunning = text.range(of: "[Running]", options: .caseInsensitive) != nil

        if totalSize == nil || totalSize?.isEmpty == true {
            if let groups = firstRegexMatch(
                in: text,
                pattern: "Would remove [^\\n]*?would free ([^:\\n]+)"
            ), groups.count > 1 {
                let value = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { totalSize = value }
            } else if let groups = firstRegexMatch(
                in: text,
                pattern: "Remove \\d+ apps?, ([^\\n\\[]+)"
            ), groups.count > 1 {
                let value = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { totalSize = value }
            }
        }

        return MoleDryRunReport(
            matchedCount: matchedCount,
            matchedAppName: matchedAppName,
            totalSize: totalSize,
            isRunning: isRunning,
            isHomebrewCask: isHomebrewCask,
            primaryAppPath: primaryAppPath,
            relatedFiles: relatedFiles,
            systemFiles: systemFiles,
            reviewOnlyFiles: reviewOnlyFiles
        )
    }

    // MARK: - Exact match guard

    public enum ExactMatchVerdict: Equatable, Sendable {
        case exactMatch(MoleDryRunReport)
        case notFound
        case ambiguousOrMismatch(matchedCount: Int, matchedPath: String?)
    }

    public static func validateExactMatch(
        report: MoleDryRunReport,
        targetAppURL: URL,
        homeDirectory: String = NSHomeDirectory(),
        resolveSymlinks: (URL) -> URL = { $0.resolvingSymlinksInPath() }
    ) -> ExactMatchVerdict {
        if report.matchedCount == 0 {
            return .notFound
        }
        if report.matchedCount != 1 {
            return .ambiguousOrMismatch(
                matchedCount: report.matchedCount,
                matchedPath: report.primaryAppPath
            )
        }
        guard let primaryPath = report.primaryAppPath else {
            return .ambiguousOrMismatch(matchedCount: report.matchedCount, matchedPath: nil)
        }

        let expandedPath = expandHomePrefix(primaryPath, homeDirectory: homeDirectory)
        let candidateURL = URL(fileURLWithPath: expandedPath)

        let targetStandardized = targetAppURL.standardizedFileURL.path
        let targetResolved = resolveSymlinks(targetAppURL).standardizedFileURL.path
        let candidateStandardized = candidateURL.standardizedFileURL.path
        let candidateResolved = resolveSymlinks(candidateURL).standardizedFileURL.path

        let matches = candidateStandardized == targetStandardized
            || candidateStandardized == targetResolved
            || candidateResolved == targetStandardized
            || candidateResolved == targetResolved

        if matches {
            return .exactMatch(report)
        }
        return .ambiguousOrMismatch(matchedCount: 1, matchedPath: primaryPath)
    }

    // MARK: - Execution result

    public enum MoleExecutionOutcome: Equatable, Sendable {
        case succeeded(freedSize: String?)
        case adminDenied
        case failed(reason: String)
    }

    public static func evaluateExecutionResult(
        exitCode: Int32,
        rawOutput: String,
        appStillExists: Bool
    ) -> MoleExecutionOutcome {
        let text = stripANSI(rawOutput)
        let lowerText = text.lowercased()
        let adminDeniedMarkers = [
            "admin access denied",
            "sorry, try again",
            "incorrect password",
            "no password was provided",
            "a password is required"
        ]
        if adminDeniedMarkers.contains(where: { lowerText.contains($0) }) {
            return .adminDenied
        }

        if exitCode == 0 && !appStillExists {
            var freedSize: String?
            if let groups = firstRegexMatch(
                in: text,
                pattern: "freed ([^:\\n]+)"
            ), groups.count > 1 {
                let value = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { freedSize = value }
            } else if let groups = firstRegexMatch(
                in: text,
                pattern: "space freed: ([^\\n]+)"
            ), groups.count > 1 {
                let value = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { freedSize = value }
            }
            return .succeeded(freedSize: freedSize)
        }

        let meaningfulLines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty else { return false }
                if line.allSatisfy({ "─━=-_*·•".contains($0) }) { return false }
                if line.hasPrefix("Proceed with uninstallation?") { return false }
                if line.contains("Enter confirm") { return false }
                return true
            }

        let reason: String
        if let last = meaningfulLines.last {
            reason = last.count > 240 ? String(last.prefix(240)) + "…" : last
        } else if exitCode == 0 && appStillExists {
            reason = "App is still present after uninstall"
        } else {
            reason = "Uninstall failed (exit code \(exitCode))"
        }
        return .failed(reason: reason)
    }

    // MARK: - Private helpers

    private static func splitHeaderNameAndSize(
        _ content: String
    ) -> (name: String, size: String?) {
        for separator in [" , ", " · "] {
            if let range = content.range(of: separator) {
                let name = String(content[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let size = String(content[range.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (name, size.isEmpty ? nil : size)
            }
        }
        // Tolerate a comma without a leading space.
        if let range = content.range(of: ",") {
            let name = String(content[..<range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let size = String(content[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (name, size.isEmpty ? nil : size)
        }
        return (content.trimmingCharacters(in: .whitespacesAndNewlines), nil)
    }

    private static func stripSizeSuffix(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: " , ") {
            return String(trimmed[..<range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let range = trimmed.range(of: " · ") {
            return String(trimmed[..<range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Also tolerate a comma-size suffix without the space before it.
        if let regex = try? NSRegularExpression(
            pattern: "\\s*,\\s*[0-9][0-9.]*\\s*[KMGTPE]?B\\s*$",
            options: [.caseInsensitive]
        ) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, options: [], range: range),
               let swiftRange = Range(match.range, in: trimmed) {
                return String(trimmed[..<swiftRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    private static func expandHomePrefix(_ path: String, homeDirectory: String) -> String {
        let home = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home + String(path.dropFirst())
        }
        return path
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: fullRange) else {
            return nil
        }
        var groups: [String] = []
        groups.reserveCapacity(match.numberOfRanges)
        for index in 0..<match.numberOfRanges {
            let range = match.range(at: index)
            if range.location != NSNotFound, let swiftRange = Range(range, in: text) {
                groups.append(String(text[swiftRange]))
            } else {
                groups.append("")
            }
        }
        return groups
    }
}
