import Testing
@testable import FMSynthesis

/// Sources are generated at the chip's own FM sample rate and converted to
/// 44.1kHz, rather than generated at 44.1kHz directly.
@Suite("YM2608 synthesis rate")
struct YM2608SynthesisRateTests {
  /// T-states of one second at 8MHz.
  private static let second = YM2608.baseCpuClockHz8MHz

  private func write(_ ym: YM2608, _ writes: [(UInt8, UInt8)]) {
    for (addr, value) in writes { ym.writeAddr(addr); ym.writeData(value) }
  }

  /// Channel 1 as one audible sine: algorithm 7, operator 4 only.
  private func keyOnSine(_ ym: YM2608, mul: UInt8, block: UInt8 = 4, fnum: Int = 1038,
                         decay: UInt8 = 0, tl: UInt8 = 0) {
    write(ym, [(0xB0, 0x07), (0xB4, 0xC0)])
    for slot: UInt8 in [0, 4, 8, 12] {
      write(ym, [(0x30 + slot, mul), (0x40 + slot, slot == 12 ? tl : 0x7F), (0x50 + slot, 0x1F),
                 (0x60 + slot, decay), (0x70 + slot, 0), (0x80 + slot, 0xFF)])
    }
    write(ym, [(0xA4, block << 3 | UInt8(fnum >> 8)), (0xA0, UInt8(fnum & 0xFF)), (0x28, 0xF0)])
  }

  private func left(_ ym: YM2608) -> [Float] {
    stride(from: 0, to: ym.audioBuffer.count, by: 2).map { ym.audioBuffer[$0] }
  }

  private func rms<S: Sequence>(_ samples: S) -> Float where S.Element == Float {
    var sum: Float = 0
    var count: Float = 0
    for s in samples { sum += s * s; count += 1 }
    return (sum / count).squareRoot()
  }

  /// The chip steps its envelopes every third FM sample. Generating at
  /// 44.1kHz rounded that up to three output samples, 26% too long.
  @Test("Fast envelope rates step every third chip sample", arguments: 44...63)
  func envelopeStepsEveryThirdSample(rate: Int) {
    let ratio = FMSynthesizer().ratio
    var op = FMOp()
    op.egPhase = .sustain
    op.egLevel = 0
    op.egLevelOnNextPhase = FM.normalEGLimit
    op.setEGRate(rate, ratio: ratio)
    op.egCalc(ratio: ratio)
    let start = op.egCurveCount
    for _ in 0..<30 { op.egStep(ratio: ratio) }
    #expect(op.egCurveCount - start == 10)
  }

  /// A 25.4kHz tone is inside the chip's bandwidth and above the output's.
  /// Generated at 44.1kHz it was heard folded, at 18.7kHz and full level.
  @Test func toneAboveTheOutputBandwidthDoesNotFold() {
    let audible = YM2608()
    audible.reset()
    keyOnSine(audible, mul: 1)
    audible.tick(tStates: Self.second / 10)

    let ultrasonic = YM2608()
    ultrasonic.reset()
    // fnum × 2^block × MUL × 55467 / 2^21.
    keyOnSine(ultrasonic, mul: 15, block: 5, fnum: 2001)
    ultrasonic.tick(tStates: Self.second / 10)

    let skip = SampleRateConverter.taps
    let reference = rms(left(audible).dropFirst(skip))
    #expect(reference > 0.05)
    #expect(rms(left(ultrasonic).dropFirst(skip)) < reference / 1000)
  }

  @Test func stemsAddUpToTheMix() {
    let ym = YM2608()
    ym.reset()
    ym.immersiveOutputEnabled = true
    keyOnSine(ym, mul: 1, tl: 0x18)
    write(ym, [(0x00, 200), (0x07, 0x3E), (0x08, 0x08)])
    ym.beepOn = true
    ym.tick(tStates: Self.second / 20)

    #expect(ym.audioBuffer.count == ym.fmSpatialBuffer.count)
    #expect(rms(ym.fmSpatialBuffer) > 0.01 && rms(ym.ssgSpatialBuffer) > 0.01)
    for i in ym.audioBuffer.indices {
      let sum = ym.fmSpatialBuffer[i] + ym.ssgSpatialBuffer[i]
        + ym.adpcmSpatialBuffer[i] + ym.rhythmSpatialBuffer[i]
      #expect(abs(sum - ym.audioBuffer[i]) < 1e-4)
    }
  }

  /// Stems left over from the last time the output was on must not sound.
  @Test func stemsRestartFromSilence() {
    let ym = YM2608()
    ym.reset()
    ym.immersiveOutputEnabled = true
    ym.singSignal = true
    ym.tick(tStates: 20_000)
    ym.immersiveOutputEnabled = false
    ym.singSignal = false
    ym.tick(tStates: 20_000)
    ym.fmSpatialBuffer = []
    ym.immersiveOutputEnabled = true
    ym.tick(tStates: 20_000)
    #expect(!ym.fmSpatialBuffer.isEmpty)
    #expect(ym.fmSpatialBuffer.allSatisfy { $0 == 0 })
  }

  /// The converter rings past a clipped mix; hosts are promised -1...1.
  @Test func clippedMixStaysInRange() {
    let ym = YM2608()
    ym.reset()
    ym.singSignal = true
    write(ym, [(0x29, 0x80)])
    keyOnSine(ym, mul: 1)
    for slot: UInt8 in [0, 4, 8] { write(ym, [(0x40 + slot, 0)]) }
    write(ym, [(0x00, 100), (0x07, 0x38), (0x08, 0x0F), (0x09, 0x0F), (0x0A, 0x0F)])
    ym.tick(tStates: Self.second / 10)
    #expect(ym.audioBuffer.contains { $0 > 0.99 })
    #expect(ym.audioBuffer.allSatisfy { $0 >= -1 && $0 < 1 })
  }

  /// States saved while the chip was generated at 44.1kHz store their steps
  /// for that rate; restored as they are, FM would sound four semitones up.
  @Test func stateSavedAt44100IsConverted() {
    let current = YM2608()
    let old = YM2608()
    for ym in [current, old] {
      ym.reset()
      if ym === old {
        ym.fmSynth.outputRate = 44_100
        ym.fmSynth.setRatio(clock: ym.fmSynth.chipClock, rate: 44_100)
      }
      ym.loadRhythmSample(index: 0, data: Array(repeating: 9_000, count: 20_000), sampleRate: 44_100)
      keyOnSine(ym, mul: 1, decay: 10)
      write(ym, [(0x22, 0x0B), (0x00, 200), (0x06, 7), (0x07, 0x36), (0x08, 0x08), (0x0B, 90),
                 (0x18, 0xDF), (0x11, 0x3F), (0x10, 0x01)])
      ym.writeExtAddr(0x0A); ym.writeExtData(0x49)
      ym.tick(tStates: 10_000)
    }
    let expected = (ssgTone: current.ssgToneStep, noise: current.ssgNoiseStep,
                    envelope: current.ssgEnvelopeStep, adpcm: current.adpcmPlaybackDelta)
    old.ssgToneStep = old.ssgToneStep.map { $0 * 5 / 4 }
    old.ssgNoiseStep = old.ssgNoiseStep * 5 / 4
    old.ssgEnvelopeStep = old.ssgEnvelopeStep * 5 / 4
    old.adpcmPlaybackDelta = old.adpcmPlaybackDelta * 5 / 4
    #expect(old.fmSynth.ratio == 161)
    #expect(old.fmSynth.ch[0].op[3].pgDiff > current.fmSynth.ch[0].op[3].pgDiff)

    let loaded = YM2608()
    #expect(loaded.deserializeState(old.serializeState()))
    loaded.tick(tStates: 1_000)

    #expect(loaded.fmSynth.outputRate == YM2608.synthesisRate)
    #expect(loaded.fmSynth.ratio == current.fmSynth.ratio)
    #expect(loaded.fmSynth.multable == current.fmSynth.multable)
    #expect(loaded.fmSynth.lfoDCount == current.fmSynth.lfoDCount)
    #expect(loaded.fmSynth.rhythm[0].step == current.fmSynth.rhythm[0].step)
    for i in 0..<4 {
      #expect(loaded.fmSynth.ch[0].op[i].pgDiff == current.fmSynth.ch[0].op[i].pgDiff)
      #expect(loaded.fmSynth.ch[0].op[i].egCountDiff == current.fmSynth.ch[0].op[i].egCountDiff)
      #expect(loaded.fmSynth.ch[0].op[i].egPhase == current.fmSynth.ch[0].op[i].egPhase)
    }
    #expect(loaded.ssgToneStep == expected.ssgTone)
    #expect(loaded.ssgNoiseStep == expected.noise)
    #expect(loaded.ssgEnvelopeStep == expected.envelope)
    #expect(loaded.adpcmPlaybackDelta == expected.adpcm)
  }

  /// A current state comes back untouched: the synthesis carries on where it
  /// was, whatever the converter's own history does to the first frames.
  @Test func currentStateContinuesExactly() {
    let ym = YM2608()
    ym.reset()
    keyOnSine(ym, mul: 1, decay: 10)
    write(ym, [(0x00, 200), (0x07, 0x3E), (0x08, 0x08)])
    ym.tick(tStates: 100_003)
    let loaded = YM2608()
    #expect(loaded.deserializeState(ym.serializeState()))
    for _ in 0..<2_000 {
      ym.tick(tStates: 144)
      loaded.tick(tStates: 144)
      #expect(ym.fmOutputL == loaded.fmOutputL)
    }
    #expect(ym.ssgTonePhase == loaded.ssgTonePhase)
  }
}
