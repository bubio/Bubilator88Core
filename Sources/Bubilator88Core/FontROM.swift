import Peripherals

/// FontROM — provides character glyph patterns for text display.
///
/// PC-8801 font: 256 characters, each 8×8 pixels (1 byte per row).
/// Characters 0x20-0x7F: Latin letters, digits and punctuation
/// Characters 0xA0-0xDF: Katakana (half-width)
/// Other ranges: symbols, graphics characters
///
/// Without an external font ROM, text uses the built-in substitute font.
package final class FontROM {

  /// Font data: 256 characters × 8 bytes per character = 2048 bytes.
  package var data: [UInt8] {
    didSet {
      displayData = data
      composedGeneration = nil
    }
  }

  /// Semi-graphic pattern table (256 chars × 8 rows).
  /// Each 8×8 cell is divided into a 2-column × 4-row grid.
  /// Character code bits control which blocks are filled.
  package let sgPattern: [UInt8]  // 2048 bytes

  /// Whether an external font ROM was loaded
  package var isLoaded: Bool = false

  /// What the text display draws: `data`, or `data` with codes a PCG-8800
  /// replaces. `glyphRow(code:row:)` reads this.
  package private(set) var displayData: [UInt8]

  /// The PCG generation `displayData` was composed from; nil when it is
  /// plain `data`.
  private var composedGeneration: Int?

  package init() {
    self.data = BuiltInANKFont.bytes
    self.displayData = BuiltInANKFont.bytes
    self.sgPattern = FontROM.generateSGPattern()
  }

  /// Load font ROM from raw data (2048 bytes expected).
  package func load(_ romData: [UInt8]) {
    if romData.count >= 2048 {
      data = Array(romData.prefix(2048))
      isLoaded = true
    }
  }

  /// Bring `displayData` up to date with the PCG's RAM and code selection.
  /// Cheap when nothing changed since the last call. Nil, for no card, puts
  /// the CG ROM back.
  package func applyPCG(_ pcg: PCG8800?) {
    guard let pcg else {
      if composedGeneration != nil {
        displayData = data
        composedGeneration = nil
      }
      return
    }
    guard composedGeneration != pcg.generation else { return }
    composedGeneration = pcg.generation
    displayData = pcg.composeGlyphs(rom: data) ?? data
  }

  /// Get the glyph pattern for a character code.
  /// Returns 8 bytes (one per row, MSB = leftmost pixel).
  package func glyph(for code: UInt8) -> [UInt8] {
    let offset = Int(code) * 8
    guard offset + 8 <= data.count else {
      return Array(repeating: 0, count: 8)
    }
    return Array(data[offset..<offset + 8])
  }

  /// Get a single row of a glyph (0-7) as the text display draws it, PCG
  /// included. No allocation.
  @inline(__always)
  package func glyphRow(code: UInt8, row: Int) -> UInt8 {
    let offset = Int(code) * 8 + row
    guard offset < displayData.count else { return 0 }
    return displayData[offset]
  }

  /// Get a single row of a semi-graphic glyph (0-7). No allocation.
  @inline(__always)
  package func sgGlyphRow(code: UInt8, row: Int) -> UInt8 {
    return sgPattern[Int(code) * 8 + row]
  }

  // MARK: - Semi-graphic Pattern

  /// Generate semi-graphic pattern table (BubiC pc88.cpp:525-531 compatible).
  /// 2×4 block grid: bits 0-3 = left column (top to bottom), bits 4-7 = right column.
  private static func generateSGPattern() -> [UInt8] {
    var sg = [UInt8](repeating: 0, count: 256 * 8)
    for i in 0..<256 {
      let base = i * 8
      let r01: UInt8 = ((i & 0x01) != 0 ? 0xF0 : 0) | ((i & 0x10) != 0 ? 0x0F : 0)
      let r23: UInt8 = ((i & 0x02) != 0 ? 0xF0 : 0) | ((i & 0x20) != 0 ? 0x0F : 0)
      let r45: UInt8 = ((i & 0x04) != 0 ? 0xF0 : 0) | ((i & 0x40) != 0 ? 0x0F : 0)
      let r67: UInt8 = ((i & 0x08) != 0 ? 0xF0 : 0) | ((i & 0x80) != 0 ? 0x0F : 0)
      sg[base]     = r01; sg[base + 1] = r01
      sg[base + 2] = r23; sg[base + 3] = r23
      sg[base + 4] = r45; sg[base + 5] = r45
      sg[base + 6] = r67; sg[base + 7] = r67
    }
    return sg
  }
}
