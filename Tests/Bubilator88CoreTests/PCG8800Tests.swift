import Testing
@_spi(Debug) @testable import Bubilator88Core
import Peripherals

@Suite("I8253 PIT")
struct I8253Tests {

  /// Programs counter `channel` to `mode` with a 16-bit binary count.
  private func program(_ pit: I8253, channel: Int, mode: UInt8, count: Int) {
    pit.writeControl(UInt8(channel << 6) | 0x30 | (mode << 1))
    pit.writeCounter(channel, UInt8(count & 0xFF))
    pit.writeCounter(channel, UInt8(count >> 8))
  }

  @Test func mode3EvenCountIsHalfHigh() {
    let pit = I8253()
    program(pit, channel: 0, mode: 3, count: 100)
    // 50 high, 50 low, repeating.
    #expect(pit.advance(channel: 0, ticks: 50) == 50)
    #expect(pit.advance(channel: 0, ticks: 50) == 0)
    #expect(pit.advance(channel: 0, ticks: 1000) == 500)
  }

  @Test func mode3OddCountIsHighOneLonger() {
    let pit = I8253()
    program(pit, channel: 1, mode: 3, count: 5)
    // (N+1)/2 = 3 high, (N-1)/2 = 2 low.
    #expect(pit.advance(channel: 1, ticks: 5) == 3)
    #expect(pit.advance(channel: 1, ticks: 50) == 30)
  }

  @Test func mode3NewCountWaitsForHalfCycleEnd() {
    let pit = I8253()
    program(pit, channel: 0, mode: 3, count: 100)
    _ = pit.advance(channel: 0, ticks: 10)
    pit.writeCounter(0, 20)
    pit.writeCounter(0, 0)
    // The high half of the old count runs out first (40 more ticks), then
    // the low half uses the new count (10 ticks).
    #expect(pit.advance(channel: 0, ticks: 40) == 40)
    #expect(pit.advance(channel: 0, ticks: 10) == 0)
    #expect(pit.advance(channel: 0, ticks: 10) == 10)
  }

  @Test func countZeroMeans65536() {
    let pit = I8253()
    program(pit, channel: 2, mode: 3, count: 0)
    #expect(pit.advance(channel: 2, ticks: 32768) == 32768)
    #expect(pit.advance(channel: 2, ticks: 32768) == 0)
  }

  @Test func mode0GoesHighAfterCountPlusOne() {
    let pit = I8253()
    pit.writeControl(0x30)  // ch0, LSB then MSB, mode 0
    #expect(pit.advance(channel: 0, ticks: 10) == 0)  // low after the control word
    pit.writeCounter(0, 10)
    pit.writeCounter(0, 0)
    // Low for N+1 clocks after the count is written, then high for good.
    #expect(pit.advance(channel: 0, ticks: 11) == 0)
    #expect(pit.advance(channel: 0, ticks: 100) == 100)
  }

  @Test func mode0WritingLSBStopsCounting() {
    let pit = I8253()
    program(pit, channel: 0, mode: 0, count: 4)
    _ = pit.advance(channel: 0, ticks: 2)
    pit.writeCounter(0, 4)  // LSB only: the count halts, output stays low
    #expect(pit.advance(channel: 0, ticks: 100) == 0)
    pit.writeCounter(0, 0)
    #expect(pit.advance(channel: 0, ticks: 5) == 0)
    #expect(pit.advance(channel: 0, ticks: 5) == 5)
  }

  @Test func mode2IsLowForOneClockPerPeriod() {
    let pit = I8253()
    program(pit, channel: 0, mode: 2, count: 10)
    #expect(pit.advance(channel: 0, ticks: 100) == 90)
  }

  @Test func lsbOnlyAccess() {
    let pit = I8253()
    pit.writeControl(0x16)  // ch0, LSB only, mode 3
    pit.writeCounter(0, 8)
    #expect(pit.advance(channel: 0, ticks: 80) == 40)
  }

  @Test func bcdCount() {
    let pit = I8253()
    pit.writeControl(0x37)  // ch0, LSB then MSB, mode 3, BCD
    pit.writeCounter(0, 0x10)
    pit.writeCounter(0, 0x00)  // BCD 0010 = 10
    #expect(pit.advance(channel: 0, ticks: 10) == 5)
  }

  @Test func untouchedCounterIsSilent() {
    let pit = I8253()
    #expect(pit.advance(channel: 0, ticks: 100) == 0)
  }

  @Test func serializeRoundTrip() {
    let pit = I8253()
    program(pit, channel: 1, mode: 3, count: 7)
    _ = pit.advance(channel: 1, ticks: 2)
    let copy = I8253()
    #expect(copy.deserializeState(pit.serializeState()))
    #expect(copy.advance(channel: 1, ticks: 70) == pit.advance(channel: 1, ticks: 70))
  }
}

@Suite("PCG-8800")
struct PCG8800Tests {

  /// Defines one byte the way the documented sequence does: data, address
  /// low, address high, then bit 4 of port 0x02 high and low again.
  private func define(_ pcg: PCG8800, address: Int, data: UInt8) {
    pcg.write(port: 0x00, value: data)
    pcg.write(port: 0x01, value: UInt8(address & 0xFF))
    pcg.write(port: 0x02, value: UInt8(address >> 8))
    pcg.write(port: 0x02, value: UInt8(address >> 8) | 0x10)
    pcg.write(port: 0x02, value: UInt8(address >> 8))
  }

  private let rom: [UInt8] = (0..<2048).map { UInt8(truncatingIfNeeded: $0 ^ 0x5A) }

  @Test func romOnlyUntilPort03Selects() {
    let pcg = PCG8800()
    define(pcg, address: 0, data: 0xAA)
    #expect(pcg.composeGlyphs(rom: rom) == nil)
  }

  @Test func pcg8100ModeShowsRAM0AtHighCodes() {
    let pcg = PCG8800()
    define(pcg, address: 0x000, data: 0xAA)   // code 0x80, row 0
    define(pcg, address: 0x3FF, data: 0x55)   // code 0xFF, row 7
    pcg.write(port: 0x03, value: 0x08)        // OUT 3,8
    let glyphs = pcg.composeGlyphs(rom: rom)!
    #expect(glyphs[0x80 * 8] == 0xAA)
    #expect(glyphs[0xFF * 8 + 7] == 0x55)
    // Low codes still come from the CG ROM.
    #expect(glyphs[0x41 * 8 + 3] == rom[0x41 * 8 + 3])
  }

  @Test func address10SelectsLowCodes() {
    let pcg = PCG8800()
    define(pcg, address: 0x400 + 0x41 * 8 + 2, data: 0x3C)  // code 0x41, row 2
    pcg.write(port: 0x03, value: 0x02)  // low codes from RAM-0
    let glyphs = pcg.composeGlyphs(rom: rom)!
    #expect(glyphs[0x41 * 8 + 2] == 0x3C)
    #expect(glyphs[0x80 * 8] == rom[0x80 * 8])
  }

  @Test func banksAreSeparate() {
    let pcg = PCG8800()
    define(pcg, address: 0, data: 0x11)       // RAM-0
    pcg.write(port: 0x03, value: 0x10)        // define into RAM-1
    define(pcg, address: 0, data: 0x22)
    pcg.write(port: 0x03, value: 0x08)        // show RAM-0
    #expect(pcg.composeGlyphs(rom: rom)![0x80 * 8] == 0x11)
    pcg.write(port: 0x03, value: 0x0C)        // show RAM-1
    #expect(pcg.composeGlyphs(rom: rom)![0x80 * 8] == 0x22)
  }

  @Test func writeHappensOnFallingEdgeOnly() {
    let pcg = PCG8800()
    define(pcg, address: 0, data: 0x00)
    pcg.write(port: 0x00, value: 0xFF)
    pcg.write(port: 0x01, value: 0x00)
    pcg.write(port: 0x02, value: 0x10)        // rising edge: nothing yet
    pcg.write(port: 0x03, value: 0x08)
    #expect(pcg.composeGlyphs(rom: rom)![0x80 * 8] == 0x00)
    pcg.write(port: 0x02, value: 0x00)        // falling edge writes
    #expect(pcg.composeGlyphs(rom: rom)![0x80 * 8] == 0xFF)
  }

  @Test func romCopyDoesNothing() {
    let pcg = PCG8800()
    define(pcg, address: 0, data: 0x00)
    pcg.write(port: 0x00, value: 0xFF)
    pcg.write(port: 0x02, value: 0x30)
    pcg.write(port: 0x02, value: 0x00)
    pcg.write(port: 0x03, value: 0x08)
    #expect(pcg.composeGlyphs(rom: rom)![0x80 * 8] == 0x00)
  }

  @Test func generationMovesOnVisibleChange() {
    let pcg = PCG8800()
    let g0 = pcg.generation
    define(pcg, address: 0, data: 0x12)
    #expect(pcg.generation != g0)
    let g1 = pcg.generation
    pcg.write(port: 0x03, value: 0x08)
    #expect(pcg.generation != g1)
  }

  @Test func soundIsSilentUntilGated() {
    let pcg = PCG8800()
    pcg.write(port: 0x0F, value: 0x36)        // ch0 mode 3
    pcg.write(port: 0x0C, value: 0x00)
    pcg.write(port: 0x0C, value: 0x10)
    #expect((0..<100).allSatisfy { _ in pcg.nextSampleLevel() == 0 })
    pcg.write(port: 0x02, value: 0x08)        // ch0 output on
    let levels = (0..<1000).map { _ in pcg.nextSampleLevel() }
    #expect(levels.contains { $0 > 0 })
    #expect(levels.allSatisfy { $0 >= 0 && $0 <= 1 })
  }

  @Test func squareWaveAveragesToHalf() {
    let pcg = PCG8800()
    pcg.write(port: 0x02, value: 0xC8)        // all three outputs on
    for ch in 0..<3 {
      pcg.write(port: 0x0F, value: UInt8(ch << 6) | 0x36)
      pcg.write(port: 0x0C + UInt8(ch), value: 0x00)
      pcg.write(port: 0x0C + UInt8(ch), value: 0x02)  // 512: ~7.8kHz
    }
    let n = 44100
    let mean = (0..<n).reduce(0.0) { sum, _ in sum + pcg.nextSampleLevel() } / Double(n)
    #expect(abs(mean - 0.5) < 0.01)
  }

  @Test func serializeRoundTrip() {
    let pcg = PCG8800()
    define(pcg, address: 0x123, data: 0x9C)
    pcg.write(port: 0x03, value: 0x1E)
    pcg.write(port: 0x02, value: 0x48)
    pcg.write(port: 0x0F, value: 0x76)
    pcg.write(port: 0x0D, value: 0x34)
    pcg.write(port: 0x0D, value: 0x12)
    let copy = PCG8800()
    #expect(copy.deserializeState(pcg.serializeState()))
    #expect(copy.composeGlyphs(rom: rom) == pcg.composeGlyphs(rom: rom))
    let a = (0..<200).map { _ in pcg.nextSampleLevel() }
    let b = (0..<200).map { _ in copy.nextSampleLevel() }
    #expect(a == b)
  }

  @Test func resetKeepsRAMOnlyWhenAsked() {
    let pcg = PCG8800()
    define(pcg, address: 0, data: 0x77)
    pcg.reset(preserveRAM: true)
    pcg.write(port: 0x03, value: 0x08)
    #expect(pcg.composeGlyphs(rom: rom)![0x80 * 8] == 0x77)
    pcg.reset(preserveRAM: false)
    #expect(pcg.composeGlyphs(rom: rom) == nil)
  }
}

@Suite("PCG-8800 in the machine")
struct PCG8800MachineTests {

  private func defineThroughBus(_ m: Machine, address: Int, data: UInt8) {
    m.bus.ioWrite(0x00, value: data)
    m.bus.ioWrite(0x01, value: UInt8(address & 0xFF))
    m.bus.ioWrite(0x02, value: UInt8(address >> 8) | 0x10)
    m.bus.ioWrite(0x02, value: UInt8(address >> 8))
  }

  @Test func textDisplayUsesPCGGlyphs() {
    let m = Machine()
    defineThroughBus(m, address: 0x000, data: 0xA5)
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.glyphRow(code: 0x80, row: 0) == m.fontROM.data[0x80 * 8])
    m.bus.ioWrite(0x03, value: 0x08)
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.glyphRow(code: 0x80, row: 0) == 0xA5)
  }

  @Test func saveStateCarriesPCG() throws {
    let m = Machine()
    defineThroughBus(m, address: 0x010, data: 0x3C)
    m.bus.ioWrite(0x03, value: 0x08)
    let state = m.createSaveState()

    let other = Machine()
    try other.loadSaveState(state)
    other.fontROM.applyPCG(other.fittedPCG)
    #expect(other.fontROM.glyphRow(code: 0x82, row: 0) == 0x3C)
  }

  @Test func coldResetReturnsToCGROM() {
    let m = Machine()
    m.bus.ioWrite(0x03, value: 0x0A)
    m.reset()
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.displayData == m.fontROM.data)
  }

  @Test func fittedByDefault() {
    #expect(Machine().pcgEnabled)
  }

  @Test func disabledCardIgnoresItsPorts() {
    let m = Machine()
    m.pcgEnabled = false
    defineThroughBus(m, address: 0x000, data: 0xA5)
    m.bus.ioWrite(0x03, value: 0x08)
    m.bus.ioWrite(0x0F, value: 0x36)
    m.bus.ioWrite(0x0C, value: 0x10)
    m.bus.ioWrite(0x0C, value: 0x00)
    m.bus.ioWrite(0x02, value: 0x08)
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.displayData == m.fontROM.data)
    #expect(m.pcg.composeGlyphs(rom: m.fontROM.data) == nil)
    #expect(m.pcg.serializeState() == PCG8800().serializeState())
  }

  @Test func disablingPutsTheCGROMBackAndSilences() {
    let m = Machine()
    defineThroughBus(m, address: 0x000, data: 0xA5)
    m.bus.ioWrite(0x03, value: 0x08)
    m.bus.ioWrite(0x0F, value: 0x36)
    m.bus.ioWrite(0x0C, value: 0x10)
    m.bus.ioWrite(0x0C, value: 0x00)
    m.bus.ioWrite(0x02, value: 0x08)
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.glyphRow(code: 0x80, row: 0) == 0xA5)
    #expect((0..<64).map { _ in m.sound.speakerLevelSource?() ?? 0 }.contains { $0 > 0 })

    m.pcgEnabled = false
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.displayData == m.fontROM.data)
    #expect((0..<64).allSatisfy { _ in (m.sound.speakerLevelSource?() ?? 1) == 0 })

    // Fitted again, the card starts from power-on: nothing selected.
    m.pcgEnabled = true
    m.fontROM.applyPCG(m.fittedPCG)
    #expect(m.fontROM.displayData == m.fontROM.data)
  }

  @Test func stateFromBeforeThePCGRunsWithoutOne() throws {
    let state = Machine().createSaveState()
    let pcgTag = SaveStateFile.fourCC("PCG ")
    let old = SaveStateFile.build(sections: try SaveStateFile.parseSectionTable(state)
      .filter { $0.tag != pcgTag }
      .map { ($0.tag, Array(state[$0.offset..<($0.offset + $0.size)])) })

    let m = Machine()
    try m.loadSaveState(old)
    #expect(!m.pcgEnabled)
  }

  @Test func saveStateCarriesWhetherFitted() throws {
    let m = Machine()
    m.pcgEnabled = false
    let state = m.createSaveState()

    let other = Machine()
    try other.loadSaveState(state)
    #expect(!other.pcgEnabled)
    other.bus.ioWrite(0x03, value: 0x08)
    other.fontROM.applyPCG(other.fittedPCG)
    #expect(other.fontROM.displayData == other.fontROM.data)
  }
}
