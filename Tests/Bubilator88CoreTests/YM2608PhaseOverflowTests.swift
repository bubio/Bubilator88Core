import Testing
@testable import FMSynthesis

/// The chip's phase is 20 bits wide: the detuned step wraps at 17 bits, and its
/// product with the multiplier wraps at 20. These tests compare the phase
/// generator with that integer arithmetic, written out independently.
@Suite("YM2608 phase overflow")
struct YM2608PhaseOverflowTests {
  /// One turn of the phase in `pgCount` units, and one chip unit in the same.
  private static let turn: UInt32 = 1 << 29
  private static let unit: UInt32 = turn >> 20

  private func prepared(
    _ synth: FMSynthesizer, fnum: Int, block: Int, dt: Int = 0, mul: Int
  ) -> FMOp {
    var op = FMOp()
    op.setFNum(UInt32(block << 11 | fnum))
    op.detune = UInt32(dt * 32)
    op.multiple = UInt32(mul)
    op.paramChanged = true
    op.prepare(ratio: synth.ratio, multable: synth.multable)
    return op
  }

  /// Block 0 is left out: the chip drops the lowest bit of the F-Number there.
  @Test("The multiplied step wraps at 20 bits like the chip's")
  func multipliedStepWraps() {
    let synth = FMSynthesizer()
    var mismatches = 0
    var wrapped = 0
    for block in 1...7 {
      for fnum in 0...2047 {
        for mul in 1...15 {
          let product = ((fnum << block) >> 1) * mul
          if product > 0xFFFFF { wrapped += 1 }
          let op = prepared(synth, fnum: fnum, block: block, mul: mul)
          if op.pgDiff % Self.turn != UInt32(product & 0xFFFFF) * Self.unit { mismatches += 1 }
        }
      }
    }
    #expect(mismatches == 0)
    #expect(wrapped > 0)
  }

  /// F-Number 0 at block 5 with DT1 = 7 is 11 units below zero (manual
  /// Table 2-6: 0.582 Hz), which wraps to the top of the 17-bit range first.
  @Test("An underflowed step wraps again after the multiplier", arguments: 1...15)
  func underflowedStepWrapsTwice(mul: Int) {
    var op = prepared(FMSynthesizer(), fnum: 0, block: 5, dt: 7, mul: mul)
    let step = (((0x20000 - 11) * mul) & 0xFFFFF)
    var phase = 0
    for _ in 0..<1000 {
      #expect(op.pgCalc() % Self.turn == UInt32(phase) * Self.unit)
      phase = (phase + step) & 0xFFFFF
    }
  }

  /// The LFO modulates the F-Number (manual §2-6), ahead of the detune and of
  /// both wraps, so a step that is only an underflowed detune has no vibrato.
  @Test("An underflowed step has no vibrato")
  func underflowedStepHasNoVibrato() {
    let op = prepared(FMSynthesizer(), fnum: 0, block: 5, dt: 7, mul: 1)
    #expect(op.pgDiff > 0)
    #expect(op.pgDiffLfo == 0)
  }

  /// The vibrato must follow the unwrapped product. Reducing `pgDiff` to
  /// 20 bits to imitate the chip would shrink it for high notes.
  @Test("Vibrato depth is proportional to the multiplier past the wrap")
  func vibratoFollowsUnwrappedStep() {
    let synth = FMSynthesizer()
    let single = prepared(synth, fnum: 2047, block: 7, mul: 1)
    let high = prepared(synth, fnum: 2047, block: 7, mul: 15)
    #expect(high.pgDiff > Self.turn)
    #expect(abs(Int(high.pgDiffLfo) - Int(single.pgDiffLfo) * 15) <= 15)
  }
}
