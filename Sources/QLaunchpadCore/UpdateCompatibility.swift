import Foundation

public enum UpdateCompatibility {
    public static func displayNotes(_ body: String) -> String {
        let markerLine = #"(?m)^[ \t]*<!--[ \t]*qlaunch-min-macos:[ \t]*[0-9]+(?:\.[0-9]+){0,2}[ \t]*-->[ \t]*(?:\r?\n|$)"#
        return body.replacingOccurrences(of: markerLine, with: "", options: .regularExpression)
    }

    private static func components(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var result: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(part) else { return nil }
            result.append(number)
        }
        return result
    }

    private static func compare(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        for index in 0..<max(lhs.count, rhs.count) {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    public static func supports(_ minimum: String, system: OperatingSystemVersion) -> Bool {
        guard let required = components(minimum), required[0] > 0 else { return false }
        return compare(required, [system.majorVersion, system.minorVersion, system.patchVersion]) != .orderedDescending
    }

    private static func releaseVersion(_ tag: String) -> [Int]? {
        var value = tag[...]
        if value.first == "v" || value.first == "V" { value.removeFirst() }
        let sections = value.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard !sections.isEmpty else { return nil }
        if sections.count == 2 && !validSuffix(sections[1]) { return nil }
        let base = sections[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard !base.isEmpty else { return nil }
        if base.count == 2 && !validSuffix(base[1]) { return nil }
        return components(String(base[0]))
    }

    private static func validSuffix(_ value: Substring) -> Bool {
        value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        }
    }

    private static func minimum(for release: [String: Any], tag: String, version: [Int]) -> String? {
        if let body = release["body"], !(body is String), !(body is NSNull) { return nil }
        let body = release["body"] as? String ?? ""
        let lines = body.components(separatedBy: .newlines).filter {
            $0.range(of: "qlaunch-min-macos", options: .caseInsensitive) != nil
        }
        if !lines.isEmpty {
            guard lines.count == 1 else { return nil }
            let line = lines[0].trimmingCharacters(in: .whitespaces)
            let pattern = #"^<!--\s*qlaunch-min-macos:\s*([0-9]+(?:\.[0-9]+){0,2})\s*-->$"#
            guard let range = line.range(of: pattern, options: .regularExpression) else { return nil }
            let matched = String(line[range])
            return matched.replacingOccurrences(of: #"^<!--\s*qlaunch-min-macos:\s*|\s*-->$"#,
                                                with: "", options: .regularExpression)
        }
        guard !tag.contains("-"), !tag.contains("+") else { return nil }
        if compare(version, [1, 5, 3]) != .orderedDescending { return "14.0" }
        if compare(version, [1, 6, 0]) == .orderedSame { return "26.0" }
        return nil
    }

    public static func selectRelease(
        _ releases: [[String: Any]], allowPrerelease: Bool, system: OperatingSystemVersion
    ) -> [String: Any]? {
        var best: (release: [String: Any], version: [Int])?
        for release in releases {
            guard (release["draft"] as? Bool) != true,
                  allowPrerelease || (release["prerelease"] as? Bool) != true,
                  let tag = release["tag_name"] as? String,
                  let version = releaseVersion(tag),
                  let minimum = minimum(for: release, tag: tag, version: version),
                  supports(minimum, system: system) else { continue }
            if let current = best, compare(version, current.version) != .orderedDescending { continue }
            best = (release, version)
        }
        return best?.release
    }
}
