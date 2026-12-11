import Foundation

public enum JumpMethod: String, Equatable { case auto, ax, paste }

public struct RuntimeFlags: Equatable {
    public var debug = false
    public var jumpMethod = JumpMethod.auto
    public init() {}
}

public struct FlagError: Error, Equatable {
    public let message: String
}

public enum FinderFolder {
    public static func withTrailingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }

    /// One path per line; drops blanks, saved searches and duplicates, keeps order.
    public static func parseFinderPaths(_ output: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let p = String(line)
            if p.isEmpty || p.hasSuffix(".savedSearch") || p.hasSuffix(".savedSearch/") { continue }
            let s = withTrailingSlash(p)
            if seen.insert(s).inserted { result.append(s) }
        }
        return result
    }

    public static func fieldValueMatches(_ value: String, path: String) -> Bool {
        withTrailingSlash(value) == withTrailingSlash(path)
    }

    private static func normalizePrivate(_ slashed: String) -> String {
        for name in ["tmp", "var", "etc"] {
            let prefix = "/private/\(name)/"
            if slashed.hasPrefix(prefix) { return "/" + name + "/" + slashed.dropFirst(prefix.count) }
        }
        return slashed
    }

    public static func sameLocation(rowText: String, path: String, home: String) -> Bool {
        var row = rowText
        if row == "~" || row.hasPrefix("~/") { row = home + row.dropFirst() }
        return normalizePrivate(withTrailingSlash(row)) == normalizePrivate(withTrailingSlash(path))
    }

    public static func nextCycleIndex(previous: Int?, samePanel: Bool, step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard samePanel, let p = previous else { return 0 }
        return (((p + step) % count) + count) % count
    }

    public static func extractFlags(_ args: [String]) throws -> (flags: RuntimeFlags, rest: [String]) {
        var flags = RuntimeFlags()
        var rest: [String] = []
        for a in args {
            if a == "--debug" {
                flags.debug = true
            } else if a == "--jump-method" || a.hasPrefix("--jump-method=") {
                let v = a.hasPrefix("--jump-method=") ? String(a.dropFirst("--jump-method=".count)) : ""
                switch v {
                case "ax": flags.jumpMethod = .ax
                case "paste": flags.jumpMethod = .paste
                default: throw FlagError(message: "bad --jump-method value (ax|paste)")
                }
            } else {
                rest.append(a)
            }
        }
        return (flags, rest)
    }
}
