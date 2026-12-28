import Testing
@testable import FMSynthesis

/// When the ADPCM-B address counter takes the start address, and what
/// clearing START does (manual §5-2, control 1 and the §5-3 sequences).
@Suite("YM2608 ADPCM start address")
struct YM2608ADPCMStartAddressTests {

  private func writeExt(_ ym: YM2608, _ addr: UInt8, _ value: UInt8) {
    ym.writeExtAddr(addr)
    ym.writeExtData(value)
  }

  private func setAddresses(_ ym: YM2608, start: UInt16, stop: UInt16) {
    writeExt(ym, 0x02, UInt8(start & 0xFF))
    writeExt(ym, 0x03, UInt8(start >> 8))
    writeExt(ym, 0x04, UInt8(stop & 0xFF))
    writeExt(ym, 0x05, UInt8(stop >> 8))
    writeExt(ym, 0x0C, 0xFF)
    writeExt(ym, 0x0D, 0xFF)
  }

  /// A chip playing external memory from block 0x0100 (x1 bit layout).
  private func playingChip(control1: UInt8 = 0xA0) -> YM2608 {
    let ym = YM2608()
    ym.reset()
    writeExt(ym, 0x01, 0xC0)
    setAddresses(ym, start: 0x0100, stop: 0x01FF)
    writeExt(ym, 0x09, 0x00)
    writeExt(ym, 0x0A, 0x80)
    writeExt(ym, 0x0B, 0xFF)
    writeExt(ym, 0x00, control1)
    ym.tick(tStates: 144 * 100)
    return ym
  }

  @Test("A start address written during playback does not move it")
  func startAddressDuringPlayback() {
    let ym = playingChip()
    #expect(ym.adpcmPlaying)
    let position = ym.adpcmMemAddr
    #expect(position > 0x0100 << 6)

    writeExt(ym, 0x02, 0x00)
    writeExt(ym, 0x03, 0x08)
    #expect(ym.adpcmStartAddr == 0x0800)
    #expect(ym.adpcmMemAddr == position)

    ym.tick(tStates: 144 * 20)
    #expect(ym.adpcmPlaying)
    #expect(ym.adpcmMemAddr > position)
    #expect(ym.adpcmMemAddr < 0x0200 << 6)
  }

  @Test("Repeat takes the new start address at its next pass")
  func repeatTakesNewStartAddress() {
    let ym = playingChip(control1: 0xB0)
    writeExt(ym, 0x02, 0x80)
    writeExt(ym, 0x03, 0x01)
    // 256 blocks of 4 bytes, two nibbles each, at half a nibble per sample.
    ym.tick(tStates: 144 * (256 * 4 * 2 * 2 - 50))
    #expect(ym.adpcmPlaying)
    #expect(ym.adpcmMemAddr >= 0x0180 << 6)
    #expect(ym.adpcmMemAddr < 0x0184 << 6)
  }

  @Test("Clearing START stops playback without raising EOS")
  func clearingStartStops() {
    let ym = playingChip()
    #expect(ym.readExtStatus() & 0x20 != 0)
    writeExt(ym, 0x00, 0x20)
    #expect(!ym.adpcmPlaying)
    #expect(ym.readExtStatus() & 0x24 == 0)
  }

  /// The manual's own order for the next sound: memory mode, addresses, START.
  @Test("The next sound starts from its own address with a fresh decoder")
  func nextSoundAfterClearingStart() {
    let ym = playingChip()
    writeExt(ym, 0x00, 0x20)
    setAddresses(ym, start: 0x0400, stop: 0x04FF)
    writeExt(ym, 0x00, 0xA0)
    #expect(ym.adpcmPlaying)
    #expect(ym.adpcmMemAddr == 0x0400 << 6)
    #expect(ym.adpcmAccum == 0)
    #expect(ym.adpcmStepSize == 127)
  }

  /// The manual sets the mode before the addresses, so a transfer takes them
  /// from the address writes.
  @Test("A memory write takes the start address written after its mode")
  func memoryWriteAfterMode() {
    let ym = YM2608()
    ym.reset()
    writeExt(ym, 0x00, 0x60)
    writeExt(ym, 0x01, 0x00)
    setAddresses(ym, start: 0x0010, stop: 0x001F)
    writeExt(ym, 0x08, 0xA5)
    #expect(ym.adpcmRAM[0x0010 * 4] == 0xA5)
  }
}
