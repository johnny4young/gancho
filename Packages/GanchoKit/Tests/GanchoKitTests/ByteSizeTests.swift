import Foundation
import Testing

@testable import GanchoKit

@Suite("Byte sizes — human readable")
struct ByteSizeTests {
    @Test("kilobyte- and megabyte-scale values use KB / MB, not raw bytes")
    func scalesUnits() {
        let kb = ByteSize.formatted(734_053)
        #expect(kb.contains("KB"))
        #expect(!kb.contains("734053"))

        #expect(ByteSize.formatted(12_957_256).contains("MB"))
    }

    @Test("A stored image preview shows a readable size, with or without its type")
    func humanizesLegacyImagePreviews() {
        let readable = "Image (\(ByteSize.formatted(734_053)))"

        #expect(ByteSize.humanizedPreview("Image (734053 bytes)") == readable)
        #expect(ByteSize.humanizedPreview("Image (public.png, 734053 bytes)") == readable)
    }

    @Test(
        "Anything that is not exactly a stored image preview passes through",
        arguments: [
            "Image (717 KB)", "note (12 bytes)", "Image (see 20 bytes) and more text",
            "Image ( bytes)", ""
        ])
    func leavesOtherPreviewsAlone(preview: String) {
        #expect(ByteSize.humanizedPreview(preview) == preview)
    }
}
