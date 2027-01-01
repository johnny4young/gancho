import Foundation
import GanchoKit

struct MatchedSpan: Sendable, Equatable {
    let range: Range<String.Index>
    let fragment: String
    /// The value alone, for password matches, whose span also holds the text around it.
    var password: String?
}

struct LocatedFinding: Sendable, Equatable {
    let ruleIndex: Int
    let category: SensitiveDataDetector.Category
    let matchedFragment: String
    let range: Range<String.Index>
    let password: String?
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
    }

    /// Groups un-allowed findings into transitive connected components:
    /// two findings merge when their spans overlap or when both permit
    /// fragment exceptions and share the same trimmed fragment. A password match
    /// that merely encloses another secret (`password=a&key=b`) stays separate.
    public func findingGroups(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> [FindingGroup] {
        let located = scan(text, policy: policy, stopAfterFirst: false)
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

        // Ties put the longest first, so an enclosing span precedes what it holds.
        let orderedByStart = located.indices.sorted { lhs, rhs in
            let (left, right) = (located[lhs].range, located[rhs].range)
            return left.lowerBound != right.lowerBound
                ? left.lowerBound < right.lowerBound : left.upperBound > right.upperBound
        }
        let enclosing = Self.passwordsEnclosingOtherSecrets(
            in: text, located: located, orderedByStart: orderedByStart)
        for members in [
            orderedByStart.filter { !enclosing.contains($0) },
            orderedByStart.filter(enclosing.contains)
        ] {
            var active: Int?
            for next in members {
                guard let current = active,
                    located[next].range.lowerBound < located[current].range.upperBound
                else {
                    active = next
                    continue
                }
                unionFind.union(current, next)
                if located[next].range.upperBound > located[current].range.upperBound {
                    active = next
                }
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

    private static func passwordsEnclosingOtherSecrets(
        in text: String, located: [LocatedFinding], orderedByStart: [Int]
    ) -> Set<Int> {
        var enclosing: Set<Int> = []
        for (position, index) in orderedByStart.enumerated() {
            guard let password = located[index].password else { continue }
            let holdsAnother = orderedByStart[(position + 1)...]
                .prefix { located[$0].range.lowerBound < located[index].range.upperBound }
                .contains {
                    located[$0].password == nil
                        && !isSameValue(password, as: String(text[located[$0].range]))
                }
            if holdsAnother { enclosing.insert(index) }
        }
        return enclosing
    }

    /// `password="ghp_…",` is one value under two rules, whatever punctuation is around it.
    private static func isSameValue(_ password: String, as secret: String) -> Bool {
        secret.contains(password)
            || !password.replacing(secret, with: "").contains { $0.isLetter || $0.isNumber }
    }

    static func trimmingSubrange(_ substring: Substring, in set: CharacterSet) -> Substring {
        func isKept(_ character: Character) -> Bool {
            !character.unicodeScalars.allSatisfy(set.contains)
        }
        guard let first = substring.firstIndex(where: isKept),
            let last = substring.lastIndex(where: isKept)
        else { return substring.prefix(0) }
        return substring[first...last]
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
