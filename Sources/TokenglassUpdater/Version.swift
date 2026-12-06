import Foundation

/// Where releases come from and who must have signed them.
public enum ReleaseSource {
    public static let repo = "https://github.com/ebrindley/Tokenglass"
    public static let bundleID = "com.ebrindley.Tokenglass"
    public static let teamID = "8W35935J3G"
    public static let appName = "Tokenglass.app"
    /// Release assets are "<assetPrefix><version>.zip" and ".zip.sha256".
    public static let assetPrefix = "Tokenglass-"
}

/// Release versions are numeric and dot separated (0.2.0, 1.4), optionally written
/// with a leading "v". A missing component is 0, and a version with a non-numeric
/// component compares as neither older nor newer.
public enum TGVersion {
    public static func components(_ text: String) -> [Int]? {
        var s = Substring(text)
        if s.hasPrefix("v") { s = s.dropFirst() }
        guard !s.isEmpty else { return nil }
        var parts: [Int] = []
        for piece in s.split(separator: ".", omittingEmptySubsequences: false) {
            guard !piece.isEmpty, piece.count <= 9, piece.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(piece) else { return nil }
            parts.append(n)
        }
        return parts
    }

    public static func isValid(_ text: String) -> Bool { components(text) != nil }

    /// "1.2.3" or "v1.2.3" -> "1.2.3", or nil when it is not a release version.
    public static func bare(_ text: String) -> String? {
        guard isValid(text) else { return nil }
        return text.hasPrefix("v") ? String(text.dropFirst()) : text
    }

    /// True when `a` is strictly older than `b`.
    public static func isOlder(_ a: String, than b: String) -> Bool {
        guard let x = components(a), let y = components(b) else { return false }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    /// The tag in the Location of GitHub's releases/latest redirect, which must be
    /// an HTTPS address in this repository.
    public static func tag(fromRedirect location: String, repo: String = ReleaseSource.repo) -> String? {
        let prefix = "\(repo)/releases/tag/"
        guard prefix.hasPrefix("https://"), location.hasPrefix(prefix) else { return nil }
        let tag = String(location.dropFirst(prefix.count))
        guard tag.hasPrefix("v"), isValid(tag) else { return nil }
        return tag
    }
}
