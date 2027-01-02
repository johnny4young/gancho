import Foundation
import GanchoKit

/// A rule's match. Ranges are UTF-16, as in `NSRegularExpression`.
struct MatchedSpan {
    var range: NSRange
    var fragment: String
    /// The secret alone, where the span also holds its key, header or URL.
    let value: String

    init(range: NSRange, fragment: String, value: String? = nil) {
        self.range = range
        self.fragment = fragment
        self.value = value ?? fragment
    }
}

extension MatchedSpan {
    init(_ range: NSRange, in source: NSString, value: String? = nil) {
        self.init(range: range, fragment: source.substring(with: range), value: value)
    }
}

/// A match placed in the raw text, whichever reading found it.
struct LocatedFinding {
    let ruleIndex: Int
    let category: SensitiveDataDetector.Category
    let match: MatchedSpan

    var finding: SensitiveDataDetector.Finding {
        .init(category: category, matchedFragment: match.fragment)
    }
    var fragment: String { match.fragment.trimmingCharacters(in: .whitespacesAndNewlines) }
    var start: Int { match.range.location }
    var end: Int { NSMaxRange(match.range) }
}

extension SensitiveDataDetector {
    /// One selectable secret value inside a clip, with every match that holds it.
    public struct FindingGroup: Sendable, Equatable {
        public let primaryCategory: Category
        public let categories: [Category]
        public let lines: [Int]
        public let spanOffsets: [Range<Int>]
        public let fragments: [String]
        public let allowsFragmentException: Bool
    }

    /// Groups un-allowed findings by secret value, so allowing one group never
    /// allows a different secret, even where one match encloses another.
    public func findingGroups(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> [FindingGroup] {
        let located = scan(text, policy: policy, stopAfterFirst: false)
        guard !located.isEmpty else { return [] }

        var unionFind = UnionFind(count: located.count)
        var firstByValue: [String: Int] = [:]
        for i in located.indices where located[i].category.allowsFragmentException {
            let value = located[i].match.value
            if let owner = firstByValue[value] {
                unionFind.union(owner, i)
            } else {
                firstByValue[value] = i
            }
        }

        // `password=(token)` reads the same secret as the token rule, with the text
        // that touches it. From the end, so the nearest token inside is at hand.
        let fromEnd = located.indices.sorted { lhs, rhs in
            located[lhs].start != located[rhs].start
                ? located[lhs].start > located[rhs].start
                : !located[lhs].category.readsValueByContext
                    && located[rhs].category.readsValueByContext
        }
        var nearestToken: [String: Int] = [:]
        for i in fromEnd {
            let letters = Self.lettersAndDigits(of: located[i].match.value)
            if !located[i].category.readsValueByContext {
                nearestToken[letters] = i
            } else if let token = nearestToken[letters], located[token].start < located[i].end {
                unionFind.union(token, i)
            }
        }

        var buckets: [Int: [LocatedFinding]] = [:]
        for i in located.indices {
            buckets[unionFind.find(i), default: []].append(located[i])
        }

        let lineStarts = Self.lineStartUTF16Offsets(in: text)
        let built: [(sortKey: (Int, Int, Int), group: FindingGroup)] = buckets.values.map {
            members in
            Self.makeGroup(from: members, in: text, lineStarts: lineStarts)
        }
        return built.sorted { $0.sortKey < $1.sortKey }.map(\.group)
    }

    private static func lettersAndDigits(of value: String) -> String {
        JoiningScalars.stripped(value).filter { $0.isLetter || $0.isNumber }
    }

    private static func makeGroup(
        from members: [LocatedFinding],
        in text: String,
        lineStarts: [Int]
    ) -> ((Int, Int, Int), FindingGroup) {
        let ordered = members.sorted { lhs, rhs in
            if lhs.ruleIndex != rhs.ruleIndex { return lhs.ruleIndex < rhs.ruleIndex }
            return lhs.start < rhs.start
        }
        let primary = ordered[0]
        var seenCategories: Set<Category> = []
        let categories = ordered.map(\.category).filter { seenCategories.insert($0).inserted }

        var spanSet: Set<Range<Int>> = []
        var lineSet: Set<Int> = []
        for member in members {
            let (lower, upper) = (member.start, member.end)
            spanSet.insert(lower..<upper)
            let lastOffset = upper > lower ? upper - 1 : lower
            let firstLine = lineNumber(forUTF16Offset: lower, lineStarts: lineStarts)
            let lastLine = lineNumber(forUTF16Offset: lastOffset, lineStarts: lineStarts)
            for line in firstLine...lastLine {
                lineSet.insert(line)
            }
        }

        let spanOffsets = spanSet.sorted { lhs, rhs in
            lhs.lowerBound != rhs.lowerBound
                ? lhs.lowerBound < rhs.lowerBound : lhs.upperBound < rhs.upperBound
        }
        let lines = lineSet.sorted()
        let allowsFragment = members.allSatisfy(\.category.allowsFragmentException)
        let fragments: [String] =
            allowsFragment
            ? Array(
                Set(
                    members.map(\.fragment).filter { !$0.isEmpty })
            ).sorted()
            : []

        let group = FindingGroup(
            primaryCategory: primary.category,
            categories: categories,
            lines: lines,
            spanOffsets: spanOffsets,
            fragments: fragments,
            allowsFragmentException: allowsFragment)
        let sortKey = (lines.first ?? 1, spanOffsets.first?.lowerBound ?? 0, primary.ruleIndex)
        return (sortKey, group)
    }

    private static func lineStartUTF16Offsets(in text: String) -> [Int] {
        var starts: [Int] = [0]
        var offset = 0
        for unit in text.utf16 {
            offset += 1
            if unit == 0x0A {
                starts.append(offset)
            }
        }
        return starts
    }

    private static func lineNumber(forUTF16Offset offset: Int, lineStarts: [Int]) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low + 1
    }
}

extension SensitiveDataDetector.Category {
    /// True when the text around a value marks it as secret, not its own shape.
    fileprivate var readsValueByContext: Bool {
        self == .probablePassword || self == .authorizationHeader
    }
}

private struct UnionFind {
    private var parent: [Int]

    init(count: Int) {
        parent = Array(0..<count)
    }

    mutating func find(_ index: Int) -> Int {
        var node = index
        while parent[node] != node {
            parent[node] = parent[parent[node]]
            node = parent[node]
        }
        return node
    }

    mutating func union(_ lhs: Int, _ rhs: Int) {
        parent[find(rhs)] = find(lhs)
    }
}
