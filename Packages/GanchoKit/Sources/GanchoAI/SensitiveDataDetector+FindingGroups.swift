import Foundation
import GanchoKit

struct MatchedSpan: Sendable, Equatable {
    let range: Range<String.Index>
    let fragment: String
}

struct LocatedFinding: Sendable, Equatable {
    let ruleIndex: Int
    let category: SensitiveDataDetector.Category
    let matchedFragment: String
    let range: Range<String.Index>
}

extension SensitiveDataDetector {
    /// One selectable secret finding inside a clip, merging overlapping spans
    /// and transitively shared fragment-allowable values into a single group.
    public struct FindingGroup: Sendable, Equatable {
        public let primaryCategory: Category
        public let categories: [Category]
        public let lines: [Int]
        public let spanOffsets: [Range<Int>]
        public let fragments: [String]
        public let allowsFragmentException: Bool

        public init(
            primaryCategory: Category,
            categories: [Category],
            lines: [Int],
            spanOffsets: [Range<Int>],
            fragments: [String],
            allowsFragmentException: Bool
        ) {
            self.primaryCategory = primaryCategory
            self.categories = categories
            self.lines = lines
            self.spanOffsets = spanOffsets
            self.fragments = fragments
            self.allowsFragmentException = allowsFragmentException
        }
    }

    /// Returns all un-allowed findings with their exact source spans.
    func locatedFindings(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> [LocatedFinding] {
        scan(text, policy: policy, stopAfterFirst: false)
    }

    /// Groups un-allowed findings into transitive connected components:
    /// two findings merge when their spans overlap or when both permit
    /// fragment exceptions and share the same trimmed fragment.
    public func findingGroups(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> [FindingGroup] {
        let located = locatedFindings(text, policy: policy)
        guard !located.isEmpty else { return [] }

        var unionFind = UnionFind(count: located.count)
        var firstByFragment: [String: Int] = [:]

        for i in located.indices where located[i].category.allowsFragmentException {
            let key = located[i].matchedFragment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                if let owner = firstByFragment[key] {
                    unionFind.union(owner, i)
                } else {
                    firstByFragment[key] = i
                }
            }
        }

        // Sweep indices sorted by start bound so disjoint and heavily overlapping
        // inputs both group connected overlap components in O(n log n).
        let orderedByStart = located.indices.sorted { lhs, rhs in
            let lhsRange = located[lhs].range
            let rhsRange = located[rhs].range
            if lhsRange.lowerBound != rhsRange.lowerBound {
                return lhsRange.lowerBound < rhsRange.lowerBound
            }
            return lhsRange.upperBound < rhsRange.upperBound
        }
        var activeIndex: Int?
        var activeUpper: String.Index?
        for j in orderedByStart {
            let rangeJ = located[j].range
            guard !rangeJ.isEmpty else { continue }
            if let current = activeIndex, let upper = activeUpper, rangeJ.lowerBound < upper {
                unionFind.union(current, j)
                if rangeJ.upperBound > upper {
                    activeIndex = j
                    activeUpper = rangeJ.upperBound
                }
            } else {
                activeIndex = j
                activeUpper = rangeJ.upperBound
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

    static func trimmingSubrange(_ substring: Substring, in set: CharacterSet) -> Substring {
        var start = substring.startIndex
        let endLimit = substring.endIndex
        while start < endLimit, let scalar = substring[start].unicodeScalars.first,
            substring[start].unicodeScalars.allSatisfy({ set.contains($0) })
                && set.contains(scalar)
        {
            start = substring.index(after: start)
        }
        var end = endLimit
        while end > start {
            let prev = substring.index(before: end)
            if substring[prev].unicodeScalars.allSatisfy({ set.contains($0) }) {
                end = prev
            } else {
                break
            }
        }
        return substring[start..<end]
    }

    static func spansOverlap(
        _ lhs: Range<String.Index>, _ rhs: Range<String.Index>
    ) -> Bool {
        lhs.lowerBound < rhs.upperBound && rhs.lowerBound < lhs.upperBound
    }

    private static func makeGroup(
        from members: [LocatedFinding],
        in text: String,
        lineStarts: [Int]
    ) -> ((Int, Int, Int), FindingGroup) {
        let ordered = members.sorted { lhs, rhs in
            if lhs.ruleIndex != rhs.ruleIndex { return lhs.ruleIndex < rhs.ruleIndex }
            return lhs.range.lowerBound < rhs.range.lowerBound
        }
        let primary = ordered[0]
        var seenCategories: Set<Category> = []
        let categories = ordered.map(\.category).filter { seenCategories.insert($0).inserted }

        var spanSet: Set<Range<Int>> = []
        var lineSet: Set<Int> = []
        for member in members {
            let lower = member.range.lowerBound.utf16Offset(in: text)
            let upper = member.range.upperBound.utf16Offset(in: text)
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
                    members.compactMap { member -> String? in
                        let trimmed = member.matchedFragment.trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    })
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

private struct UnionFind {
    private var parent: [Int]
    private var rank: [Int]

    init(count: Int) {
        parent = Array(0..<count)
        rank = Array(repeating: 0, count: count)
    }

    mutating func find(_ index: Int) -> Int {
        var root = index
        while parent[root] != root {
            root = parent[root]
        }
        var node = index
        while parent[node] != root {
            let next = parent[node]
            parent[node] = root
            node = next
        }
        return root
    }

    mutating func union(_ a: Int, _ b: Int) {
        let rootA = find(a)
        let rootB = find(b)
        guard rootA != rootB else { return }
        if rank[rootA] < rank[rootB] {
            parent[rootA] = rootB
        } else if rank[rootA] > rank[rootB] {
            parent[rootB] = rootA
        } else {
            parent[rootB] = rootA
            rank[rootA] += 1
        }
    }
}
