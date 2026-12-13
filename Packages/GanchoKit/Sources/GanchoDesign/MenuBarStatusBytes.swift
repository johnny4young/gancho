/// sRGB bytes of the status hues and neutral inks, shared by the palette and the menu-bar
/// glyph. The macOS UI tests compile this file without the rest of the
/// module, to render the same glyph they assert against.
enum StatusBytes {
    static let ink = (0x12, 0x14, 0x13)
    static let ink3 = (0x62, 0x66, 0x64)
    static let dangerLight = (0xC5, 0x30, 0x1C)
    static let dangerDark = (0xFF, 0x70, 0x62)
    static let warning = (0xFF, 0x9F, 0x0A)
}
