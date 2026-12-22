import Foundation

/// Single-pass, non-recursive JSON whitespace formatter.
/// Copies string literals, numbers, booleans, null, and duplicate object keys
/// byte-for-byte; callers validate input with `JSONSerialization` first.
enum JSONWhitespaceFormatter: Sendable {
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]
    private static let quote: UInt8 = 0x22
    private static let backslash: UInt8 = 0x5C
    private static let openBrace: UInt8 = 0x7B
    private static let closeBrace: UInt8 = 0x7D
    private static let openBracket: UInt8 = 0x5B
    private static let closeBracket: UInt8 = 0x5D
    private static let colon: UInt8 = 0x3A
    private static let comma: UInt8 = 0x2C
    private static let space: UInt8 = 0x20
    private static let newline: UInt8 = 0x0A

    static func minify(_ text: String) -> String {
        let bytes = utf8BytesStrippingBOM(text)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == quote {
                copyStringLiteral(from: bytes, index: &index, into: &output)
            } else if isASCIIWhitespace(byte) {
                index += 1
            } else {
                output.append(byte)
                index += 1
            }
        }
        return String(bytes: output, encoding: .utf8) ?? text
    }

    static func prettyPrint(_ text: String) -> String {
        var state = PrettyState(bytes: utf8BytesStrippingBOM(text))
        return state.run(fallback: text)
    }

    /// Strips a single leading UTF-8 BOM, matching `JSONSerialization.jsonObject`.
    private static func utf8BytesStrippingBOM(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        if bytes.starts(with: utf8BOM) {
            return Array(bytes.dropFirst(utf8BOM.count))
        }
        return bytes
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func copyStringLiteral(
        from bytes: [UInt8], index: inout Int, into output: inout [UInt8]
    ) {
        output.append(bytes[index])
        index += 1
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            output.append(byte)
            index += 1
            if escaped {
                escaped = false
            } else if byte == backslash {
                escaped = true
            } else if byte == quote {
                break
            }
        }
    }

    private struct PrettyState {
        let bytes: [UInt8]
        var index = 0
        var depth = 0
        var indentBuffer: [UInt8] = []
        var output: [UInt8] = []

        mutating func run(fallback: String) -> String {
            output.reserveCapacity(bytes.count)
            while index < bytes.count {
                let byte = bytes[index]
                switch byte {
                case quote:
                    copyStringLiteral(from: bytes, index: &index, into: &output)
                case _ where isASCIIWhitespace(byte):
                    index += 1
                case openBrace, openBracket:
                    formatOpenContainer(byte)
                case closeBrace, closeBracket:
                    depth = max(0, depth - 1)
                    appendIndent()
                    output.append(byte)
                    index += 1
                case colon:
                    output.append(colon)
                    output.append(space)
                    index += 1
                case comma:
                    output.append(comma)
                    appendIndent()
                    index += 1
                default:
                    output.append(byte)
                    index += 1
                }
            }
            return String(bytes: output, encoding: .utf8) ?? fallback
        }

        private mutating func formatOpenContainer(_ openByte: UInt8) {
            let closeByte = openByte == openBrace ? closeBrace : closeBracket
            if let next = nextNonWhitespaceIndex(from: index + 1), bytes[next] == closeByte {
                output.append(openByte)
                output.append(closeByte)
                index = next + 1
                return
            }
            output.append(openByte)
            depth += 1
            appendIndent()
            index += 1
        }

        private func nextNonWhitespaceIndex(from start: Int) -> Int? {
            var cursor = start
            while cursor < bytes.count {
                if !isASCIIWhitespace(bytes[cursor]) { return cursor }
                cursor += 1
            }
            return nil
        }

        private mutating func appendIndent() {
            output.append(newline)
            let count = depth * 2
            if count > indentBuffer.count {
                indentBuffer.append(
                    contentsOf: repeatElement(space, count: count - indentBuffer.count))
            }
            if count > 0 {
                output.append(contentsOf: indentBuffer.prefix(count))
            }
        }
    }
}
