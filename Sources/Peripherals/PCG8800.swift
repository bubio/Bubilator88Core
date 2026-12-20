/// PCG-8800: HAL Laboratory's programmable character generator for the
/// PC-8801, with an 8253 timer driving three square-wave voices.
///
/// I/O map (all write-only; the PC-8801 reads the keyboard at 0x00-0x0E):
///
/// | Port | Bits |
/// |------|------|
/// | 0x00 | Pattern data to define |
/// | 0x01 | PCG RAM address A7-A0 |
/// | 0x02 | b7/b6/b3: counter 2/1/0 output on; b5: ROM copy (PCG-8100 only); b4: RAM write on 1→0; b2-b0: A10-A8 |
/// | 0x03 | b4: RAM bank to define; b3: high codes from RAM; b2: their bank; b1: low codes from RAM; b0: their bank |
/// | 0x0C-0x0E | 8253 counters 0-2 |
/// | 0x0F | 8253 control word |
///
/// Each of the two RAM banks holds 2KB: 256 characters of 8 rows. Address
/// A10 = 0 holds the high codes (0x80-0xFF) and A10 = 1 the low codes, so a
/// PCG-8100 program, which writes only 0x000-0x3FF for codes 0x80-0xFF, runs
/// after `OUT 3,8`. The documentation says PCG-8100 software runs in that
/// mode but does not state the mapping; inufuto's Uchotos, which defines its
/// characters at 0x000-0x257 after `OUT 3,8`, draws correctly with it.
///
/// Sources: HAL's port table as reproduced at
/// cmpslv/Pc80/Pc80pcg.htm, and mydocuments.g2.xrea.com/html/p8/soundinfo.html
/// for the 8253 clock (see `docs/develop/SPECS/PCG8800.md`).
package final class PCG8800 {

  /// RAM-0 at 0x000-0x7FF, RAM-1 at 0x800-0xFFF.
  private var ram: [UInt8]
  private var data: UInt8 = 0
  private var addressLow: UInt8 = 0
  private var control: UInt8 = 0
  private var select: UInt8 = 0

  package let pit = I8253()

  /// Bumped whenever what `composeGlyphs(rom:)` returns may have changed.
  package private(set) var generation = 0

  /// The 8253's input clock. The documentation calls it 4MHz; its sample
  /// program computes notes as 3,993,600 / frequency.
  package static let pitClockHz = 3_993_600

  private let sampleRate: Int
  /// Bresenham remainder of PIT clocks per output sample.
  private var clockAccum = 0

  package init(sampleRate: Int = 44_100) {
    self.sampleRate = sampleRate
    ram = Self.powerOnPattern()
  }

  /// Power on, or the RESET key when `preserveRAM` is true.
  package func reset(preserveRAM: Bool = false) {
    if !preserveRAM { ram = Self.powerOnPattern() }
    data = 0
    addressLow = 0
    control = 0
    select = 0
    pit.reset()
    clockAccum = 0
    generation &+= 1
  }

  /// PCG RAM is not cleared at power-on: software that relies on the
  /// PCG-8100's ROM copy shows random patterns on a PCG-8800. A fixed
  /// pseudo-random fill stands in, so runs stay reproducible.
  private static func powerOnPattern() -> [UInt8] {
    var seed: UInt32 = 0x8800_8800
    return (0..<4096).map { _ in
      seed = seed &* 1_103_515_245 &+ 12_345
      return UInt8(truncatingIfNeeded: seed >> 16)
    }
  }

  // MARK: - I/O

  /// Whether `port` (0x00-0xFF) belongs to the card.
  package static func handles(port: UInt8) -> Bool {
    port <= 0x03 || (0x0C...0x0F).contains(port)
  }

  package func write(port: UInt8, value: UInt8) {
    switch port {
    case 0x00:
      data = value
    case 0x01:
      addressLow = value
    case 0x02:
      let falling = control & ~value
      // RAM write strobes on bit 4 falling. With bit 5 also set it is the
      // PCG-8100's ROM copy, which the PCG-8800 lacks: the documentation's
      // fix for such a program defines the characters itself, because the
      // RAM keeps its power-on pattern.
      if falling & 0x10 != 0, control & 0x20 == 0 {
        let address = Int(control & 0x07) << 8 | Int(addressLow)
        let index = Int(select >> 4 & 1) << 11 | address
        if ram[index] != data {
          ram[index] = data
          generation &+= 1
        }
      }
      control = value
    case 0x03:
      if value != select { generation &+= 1 }
      select = value
    case 0x0C, 0x0D, 0x0E:
      pit.writeCounter(Int(port - 0x0C), value)
    case 0x0F:
      pit.writeControl(value)
    default:
      break
    }
  }

  // MARK: - Display

  /// The 2KB glyph table the text display uses: `rom` with the codes that
  /// port 0x03 sends to PCG RAM replaced. Nil while every code comes from
  /// the ROM.
  package func composeGlyphs(rom: [UInt8]) -> [UInt8]? {
    let highFromRAM = select & 0x08 != 0
    let lowFromRAM = select & 0x02 != 0
    guard highFromRAM || lowFromRAM else { return nil }
    var glyphs = rom.count >= 2048 ? Array(rom.prefix(2048)) : rom + [UInt8](repeating: 0, count: 2048 - rom.count)
    if highFromRAM {
      let bank = Int(select >> 2 & 1) << 11
      glyphs.replaceSubrange(0x400..<0x800, with: ram[bank..<(bank + 0x400)])
    }
    if lowFromRAM {
      let bank = Int(select & 1) << 11
      glyphs.replaceSubrange(0x000..<0x400, with: ram[(bank + 0x400)..<(bank + 0x800)])
    }
    return glyphs
  }

  // MARK: - Sound

  /// The speaker level over the next output sample, 0...1: the three
  /// voices' mean, each counted only while port 0x02 switches it on.
  /// Advances the 8253 by one sample's worth of clocks.
  ///
  /// TODO: the relative loudness against the YM2608 has not been measured.
  package func nextSampleLevel() -> Double {
    clockAccum += Self.pitClockHz
    let ticks = clockAccum / sampleRate
    clockAccum -= ticks * sampleRate
    guard ticks > 0 else { return 0 }
    var high = 0
    for (channel, bit) in [(0, UInt8(0x08)), (1, 0x40), (2, 0x80)] {
      let h = pit.advance(channel: channel, ticks: ticks)
      if control & bit != 0 { high += h }
    }
    return Double(high) / Double(ticks * 3)
  }

  // MARK: - Save State

  package func serializeState() -> [UInt8] {
    var buf: [UInt8] = [1]  // layout version
    buf += [data, addressLow, control, select]
    buf += ram
    buf += pit.serializeState()
    return buf
  }

  /// Restore a `serializeState()` blob. Returns false, changing nothing, if
  /// it is not one.
  package func deserializeState(_ blob: [UInt8]) -> Bool {
    let head = 1 + 4 + 4096
    guard blob.count > head, blob[0] == 1 else { return false }
    let restoredPIT = I8253()
    guard restoredPIT.deserializeState(Array(blob[head...])) else { return false }
    data = blob[1]
    addressLow = blob[2]
    control = blob[3]
    select = blob[4]
    ram = Array(blob[5..<head])
    _ = pit.deserializeState(Array(blob[head...]))
    clockAccum = 0
    generation &+= 1
    return true
  }
}
