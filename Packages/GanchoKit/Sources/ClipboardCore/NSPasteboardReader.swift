#if os(macOS)
    import AppKit
    import Foundation
    import UniformTypeIdentifiers

    /// `PasteboardReading` over `NSPasteboard.general`.
    ///
    /// Stateless by design: every call re-resolves the general pasteboard, so
    /// the struct is safely `Sendable` and `readPayload()` can run off the
    /// main thread — required because a full read may block for seconds under
    /// the pasteboard-privacy "Ask" permission. Metadata calls (`changeCount`,
    /// `types`) never enter that flow.
    public struct NSPasteboardReader: PasteboardReading {
        public init() {}

        public func currentChangeCount() -> Int {
            NSPasteboard.general.changeCount
        }

        public func currentTypes() -> Set<String> {
            Self.allTypes(on: .general)
        }

        /// All type identifiers declared on the pasteboard or any of its items.
        public static func allTypes(on pasteboard: NSPasteboard) -> Set<String> {
            var types = Set((pasteboard.types ?? []).map(\.rawValue))
            for item in pasteboard.pasteboardItems ?? [] {
                for type in item.types {
                    types.insert(type.rawValue)
                }
            }
            return types
        }

        /// Reads by descending fidelity: file references > image > RTF >
        /// HTML > plain text. A rich payload carries the pasteboard's plain
        /// string as its companion — passed through as-is, and `nil` when the
        /// pasteboard offered none — so downstream classification and search
        /// read that (falling back to empty text), never the RTF/HTML source.
        public func readPayload() -> PasteboardCapture.Payload? {
            Self.payload(from: .general)
        }

        /// The same read over any pasteboard, such as a drop's. Checks
        /// `pasteboard.types` first and materializes only the winning
        /// representation (plus plain text for RTF/HTML) to avoid allocating
        /// every offered format up front.
        public static func payload(from pasteboard: NSPasteboard) -> PasteboardCapture.Payload? {
            readPayload(from: NSPasteboardSource(pasteboard: pasteboard))
        }

        private static let jpegType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
        private static let heicType = NSPasteboard.PasteboardType(UTType.heic.identifier)

        /// Reads only the winning representation (plus plain text for rich
        /// payloads) from `source`, preserving the exact fidelity order pinned
        /// by `selectPayload`. If a higher-priority type returns nil or empty
        /// data, falls through to the next available representation.
        static func readPayload(
            from source: some PasteboardRepresentationSource
        ) -> PasteboardCapture.Payload? {
            let types = source.availableTypes
            if types.contains(.fileURL) {
                let fileURLs = source.fileURLs()
                if !fileURLs.isEmpty,
                    let payload = selectPayload(
                        fileURLs: fileURLs, png: nil, tiff: nil, rtf: nil, html: nil, plain: nil)
                {
                    return payload
                }
            }
            if let image = readImagePayload(from: source, types: types) {
                return image
            }
            if types.contains(.rtf), let rtf = source.data(forType: .rtf), !rtf.isEmpty {
                let plain = types.contains(.string) ? source.string(forType: .string) : nil
                if let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: rtf, html: nil, plain: plain)
                {
                    return payload
                }
            }
            if types.contains(.html), let html = source.string(forType: .html), !html.isEmpty {
                let plain = types.contains(.string) ? source.string(forType: .string) : nil
                if let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: html, plain: plain)
                {
                    return payload
                }
            }
            if types.contains(.string), let plain = source.string(forType: .string), !plain.isEmpty,
                let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: nil, plain: plain)
            {
                return payload
            }
            if types.contains(.URL), let url = source.string(forType: .URL), !url.isEmpty,
                let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: nil, plain: nil, url: url)
            {
                return payload
            }
            return nil
        }

        private static func readImagePayload(
            from source: some PasteboardRepresentationSource,
            types: Set<NSPasteboard.PasteboardType>
        ) -> PasteboardCapture.Payload? {
            if types.contains(.png), let png = source.data(forType: .png), !png.isEmpty,
                let payload = selectPayload(
                    fileURLs: [], png: png, tiff: nil, rtf: nil, html: nil, plain: nil)
            {
                return payload
            }
            if types.contains(.tiff), let tiff = source.data(forType: .tiff), !tiff.isEmpty,
                let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: tiff, rtf: nil, html: nil, plain: nil)
            {
                return payload
            }
            if types.contains(Self.jpegType), let jpeg = source.data(forType: Self.jpegType),
                !jpeg.isEmpty,
                let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: nil, jpeg: jpeg, rtf: nil, html: nil, plain: nil)
            {
                return payload
            }
            if types.contains(Self.heicType), let heic = source.data(forType: Self.heicType),
                !heic.isEmpty,
                let payload = selectPayload(
                    fileURLs: [], png: nil, tiff: nil, heic: heic, rtf: nil, html: nil, plain: nil)
            {
                return payload
            }
            return nil
        }

        /// The fidelity-negotiation decision, pure so the ordering is unit-tested
        /// without touching `NSPasteboard.general`. `readPayload()` gathers the
        /// raw representations and defers the choice here. The order is the
        /// pinned contract (a reorder must fail a test); the plain companion on a
        /// rich payload is the pasteboard's plain string passed through as-is —
        /// it may be `nil`/empty, and downstream tolerates that (`plainText ?? ""`)
        /// rather than ever parsing the RTF/HTML source.
        static func selectPayload(
            fileURLs: [URL], png: Data?, tiff: Data?, jpeg: Data? = nil, heic: Data? = nil,
            rtf: Data?, html: String?, plain: String?, url: String? = nil
        ) -> PasteboardCapture.Payload? {
            if !fileURLs.isEmpty {
                // A single image file under the ceiling is inlined as bytes so
                // it syncs and pastes as the real image cross-device; a path
                // reference is meaningless on another Mac/phone. Multiple files
                // or large/non-image files keep the reference.
                if fileURLs.count == 1, let inlined = Self.inlinedImage(from: fileURLs[0]) {
                    return inlined
                }
                return .fileReferences(fileURLs)
            }
            if let png {
                return .image(data: png, typeIdentifier: "public.png")
            }
            if let tiff {
                return .image(data: tiff, typeIdentifier: "public.tiff")
            }
            if let jpeg {
                return .image(data: jpeg, typeIdentifier: UTType.jpeg.identifier)
            }
            if let heic {
                return .image(data: heic, typeIdentifier: UTType.heic.identifier)
            }
            if let rtf {
                return .richText(rtf: rtf, plainText: plain)
            }
            if let html {
                return .html(source: html, plainText: plain)
            }
            if let plain, !plain.isEmpty {
                return .text(plain)
            }
            if let url, !url.isEmpty {
                return .text(url)
            }
            return nil
        }

        /// Bytes ceiling for inlining a copied image file: big enough for
        /// screenshots and photos, small enough to keep iCloud sync cheap.
        /// Larger files fall back to a path reference.
        static let maxInlineFileBytes = 20 * 1024 * 1024

        /// An image file under the ceiling, read as bytes so it travels and
        /// pastes as the real image. Returns `nil` for non-images, oversize
        /// files, or unreadable paths — the caller then keeps the reference.
        static func inlinedImage(
            from url: URL, maxBytes: Int = maxInlineFileBytes
        ) -> PasteboardCapture.Payload? {
            guard url.isFileURL,
                let type = UTType(filenameExtension: url.pathExtension),
                type.conforms(to: .image)
            else { return nil }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                size > maxBytes
            {
                return nil
            }
            guard let data = try? Data(contentsOf: url), data.count <= maxBytes else {
                return nil
            }
            return .image(data: data, typeIdentifier: type.identifier)
        }
    }

    protocol PasteboardRepresentationSource {
        var availableTypes: Set<NSPasteboard.PasteboardType> { get }
        func fileURLs() -> [URL]
        func data(forType type: NSPasteboard.PasteboardType) -> Data?
        func string(forType type: NSPasteboard.PasteboardType) -> String?
    }

    private struct NSPasteboardSource: PasteboardRepresentationSource {
        let pasteboard: NSPasteboard

        var availableTypes: Set<NSPasteboard.PasteboardType> {
            var types = Set(pasteboard.types ?? [])
            for item in pasteboard.pasteboardItems ?? [] {
                types.formUnion(item.types)
            }
            return types
        }

        func fileURLs() -> [URL] {
            (pasteboard.pasteboardItems ?? []).compactMap { item -> URL? in
                guard let raw = item.string(forType: .fileURL) else { return nil }
                return URL(string: raw)
            }
        }

        func data(forType type: NSPasteboard.PasteboardType) -> Data? {
            pasteboard.data(forType: type)
        }

        func string(forType type: NSPasteboard.PasteboardType) -> String? {
            pasteboard.string(forType: type)
        }
    }
#endif
