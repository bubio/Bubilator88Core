import Foundation
import Testing
@testable import FMSynthesis

/// Rhythm sounds are 44.1kHz recordings played at the chip's 55,467Hz.
/// Repeating the nearest sample there buries a hi-hat's highs in aliases
/// (11dB below the sound itself), so playback interpolates.
@Suite("YM2608 rhythm interpolation")
struct YM2608RhythmInterpolationTests {
  /// Plays `data` as the bass drum at full volume, one value per chip sample.
  private func play(_ data: [Int16], sampleRate: Int) -> (output: [Int], step: Int) {
    let synth = FMSynthesizer()
    synth.loadRhythmSample(index: 0, data: data, sampleRate: sampleRate)
    synth.rhythm[0].pan = 2
    synth.rhythm[0].level = 0
    synth.rhythmTL = 0
    synth.rhythm[0].pos = 0
    synth.rhythmKey = 1
    var output: [Int] = []
    while synth.rhythmKey != 0 { output.append(synth.generateRhythm().0) }
    return (output, synth.rhythm[0].step)
  }

  /// Output for a held level of `value`, for scaling expectations.
  private func gain() -> Double {
    Double(play([Int16](repeating: 16_000, count: 200), sampleRate: 44_100).output[100]) / 16_000
  }

  @Test("A tone in a 44.1kHz sample keeps its waveform", arguments: [1_000.0, 8_000, 15_000])
  func toneKeepsWaveform(frequency: Double) {
    func tone(_ position: Double) -> Double {
      20_000 * sin(2 * .pi * frequency * position / 44_100)
    }
    let count = 4_000
    let (output, step) = play((0..<count).map { Int16(tone(Double($0)).rounded()) },
                              sampleRate: 44_100)
    let gain = gain()
    var signal = 0.0
    var error = 0.0
    // Away from the ends, where the sound starts and stops abruptly.
    for n in 100..<(output.count - 100) {
      let expected = gain * tone(Double(n * step) / Double(FM.rhythmFixedPointScale))
      signal += expected * expected
      error += (Double(output[n]) - expected) * (Double(output[n]) - expected)
    }
    #expect(10 * log10(error / signal) < -55)
  }

  @Test func sampleAtTheChipRateIsUnchanged() {
    let data = (0..<500).map { Int16(truncatingIfNeeded: $0 * 7_919) }
    let gain = gain()
    let (output, _) = play(data, sampleRate: YM2608.synthesisRate)
    #expect(output.count == data.count)
    for (value, sample) in zip(output, data) {
      #expect(abs(Double(value) - gain * Double(sample)) <= 2)
    }
  }

  /// The sound ends with its data; the interpolator must not read past it.
  @Test(arguments: [1, 2, 31, 33])
  func shortSampleEnds(count: Int) {
    let (output, step) = play([Int16](repeating: 20_000, count: count), sampleRate: 44_100)
    let size = count * FM.rhythmFixedPointScale
    #expect(output.count == (size + step - 1) / step)
  }

  @Test(arguments: [-1, -5_000_000, 5_000_000])
  func positionOutsideTheSampleIsSilent(position: Int) {
    let synth = FMSynthesizer()
    synth.loadRhythmSample(index: 0, data: [Int16](repeating: 20_000, count: 64), sampleRate: 44_100)
    synth.rhythm[0].pan = 3
    synth.rhythm[0].size = .max
    synth.rhythm[0].pos = position
    synth.rhythmKey = 1
    #expect(synth.generateRhythm() == (0, 0))
  }
}
