import Foundation
import Testing
@testable import FMSynthesis

@Suite("Sample rate converter")
struct SampleRateConverterTests {
  private static let inputRate = Double(YM2608.synthesisRate)
  private static let outputRate = Double(YM2608.sampleRate)

  /// Output of a stereo pair fed by `signal(n)`, after the filter has filled.
  private func convert(samples: Int, _ signal: (Int) -> Float) -> [Float] {
    var converter = SampleRateConverter(pairs: 1)
    var out: [Float] = []
    for n in 0..<samples {
      converter.write(signal(n), 0, pair: 0)
      if converter.advance() { out.append(converter.output(pair: 0).left) }
    }
    return Array(out.dropFirst(SampleRateConverter.taps))
  }

  /// RMS gain in dB for a sine at `hz`.
  private func gain(_ hz: Double) -> Double {
    let out = convert(samples: 20_000) { Float(sin(2 * .pi * hz * Double($0) / Self.inputRate)) }
    let power = out.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(out.count)
    return 10 * log10(max(power * 2, 1e-30))
  }

  @Test func ratesAreTheChipsAndTheHosts() {
    // φM / 144, and what `PC88.audioSampleRate` promises.
    #expect(YM2608.synthesisRate == 7_987_248 / 144)
    #expect(YM2608.sampleRate == 44_100)
  }

  /// A second of input is a second of output, and output k is due by input
  /// floor(k × ratio): `YM2608Renderer` relies on both.
  @Test func framesFollowTheExactRatio() {
    var converter = SampleRateConverter(pairs: 1)
    var frames = 0
    for n in 1...(2 * YM2608.synthesisRate) {
      converter.write(0, 0, pair: 0)
      if converter.advance() { frames += 1 }
      let due = ((n + 1) * YM2608.sampleRate - 1) / YM2608.synthesisRate
      #expect(frames == due)
    }
  }

  @Test("Passband is flat to 20kHz", arguments: [100.0, 1_000, 5_000, 10_000, 15_000, 20_000])
  func passband(hz: Double) {
    #expect(abs(gain(hz)) < 0.05, "\(hz) Hz: \(gain(hz)) dB")
  }

  /// What lies above 24.1kHz would fold to below 20kHz.
  @Test("Stopband is down 75dB", arguments: [24_200.0, 25_000, 26_000, 27_500])
  func stopband(hz: Double) {
    #expect(gain(hz) < -75, "\(hz) Hz: \(gain(hz)) dB")
  }

  @Test func heldLevelHasUnityGainAndNoRipple() {
    let out = convert(samples: 20_000) { _ in 0.5 }
    #expect(out.allSatisfy { abs($0 - 0.5) < 1e-5 })
  }

  @Test func silenceIsExactlyZero() {
    #expect(convert(samples: 1_000) { _ in 0 }.allSatisfy { $0 == 0 })
  }

  /// A tone comes out at its own pitch, `latency` input samples late.
  @Test func toneIsDelayedByTheLatencyOnly() {
    let hz = 1_000.0
    var converter = SampleRateConverter(pairs: 1)
    var frame = 0
    for n in 1...5_000 {
      converter.write(Float(sin(2 * .pi * hz * Double(n) / Self.inputRate)), 0, pair: 0)
      guard converter.advance() else { continue }
      frame += 1
      guard frame > SampleRateConverter.taps else { continue }
      let t = Double(frame) / Self.outputRate
        - Double(SampleRateConverter.latency) / Self.inputRate
      #expect(abs(Double(converter.output(pair: 0).left) - sin(2 * .pi * hz * t)) < 1e-3)
    }
  }

  @Test func pairsAndSidesAreIndependent() {
    var converter = SampleRateConverter(pairs: 2)
    for _ in 0..<500 {
      converter.write(0.25, -0.5, pair: 0)
      converter.write(0, 1, pair: 1)
      guard converter.advance() else { continue }
    }
    while !converter.advance() {}
    let a = converter.output(pair: 0)
    #expect(abs(a.left - 0.25) < 1e-5 && abs(a.right + 0.5) < 1e-5)
    let b = converter.output(pair: 1)
    #expect(b.left == 0 && abs(b.right - 1) < 1e-5)
    converter.clear(pair: 1)
    #expect(converter.output(pair: 1) == (0, 0))
    #expect(converter.output(pair: 0) == a)
  }

  @Test func resetMatchesAFreshConverter() {
    var used = SampleRateConverter(pairs: 1)
    for n in 0..<777 { used.write(Float(n % 7), 1, pair: 0); _ = used.advance() }
    used.reset()
    var fresh = SampleRateConverter(pairs: 1)
    for n in 0..<777 {
      let v = Float(n % 5) - 2
      used.write(v, -v, pair: 0)
      fresh.write(v, -v, pair: 0)
      let due = used.advance()
      #expect(due == fresh.advance())
      if due { #expect(used.output(pair: 0) == fresh.output(pair: 0)) }
    }
  }
}
