#if canImport(Darwin)
import Darwin.C
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(ucrt)
import ucrt
#endif

/// Kaiser-windowed sinc coefficients that interpolate a signal `fraction` of a
/// sample past the one at index `taps / 2 - 1`. `cutoff` is in units of the
/// signal's Nyquist frequency.
func interpolationRow(taps: Int, fraction: Double, cutoff: Double, beta: Double) -> [Float] {
  // Zeroth-order modified Bessel function, by its power series.
  func bessel(_ x: Double) -> Double {
    var sum = 1.0
    var term = 1.0
    var k = 1.0
    while term > sum * 1e-12 {
      term *= (x / (2 * k)) * (x / (2 * k))
      sum += term
      k += 1
    }
    return sum
  }

  let half = Double(taps / 2)
  var row = [Double](repeating: 0, count: taps)
  for i in 0..<taps {
    let distance = Double(i) - (half - 1) - fraction
    let x = Double.pi * cutoff * distance
    let sinc = x == 0 ? 1 : sin(x) / x
    let edge = distance / half
    row[i] = sinc * bessel(beta * max(0, 1 - edge * edge).squareRoot())
  }
  // Unity gain at DC from every position, or a held level would ripple.
  let sum = row.reduce(0, +)
  return row.map { Float($0 / sum) }
}

/// Converts stereo signals from the chip's own sample rate
/// (`YM2608.synthesisRate`) to the output rate (`YM2608.sampleRate`).
///
/// A linear-phase FIR interpolates the input at each output instant. The two
/// rates are in the exact ratio 6163 : 4900, so there are 4900 sub-sample
/// positions, each with its own row of precomputed coefficients.
///
/// The filter passes everything up to 20kHz and stops by 24.1kHz. Input
/// between 22.05kHz and 24.1kHz therefore folds, attenuated, into
/// 20–22.05kHz only; letting it do so halves the length, and so the delay,
/// against a filter that stops at 22.05kHz.
///
/// Every pair shares one clock, so the immersive stems stay sample-aligned
/// with the main mix.
package struct SampleRateConverter {
  /// Filter length in input samples. A multiple of the SIMD width.
  static let taps = 72

  /// Delay through the filter, in input samples (0.65ms).
  package static let latency = taps / 2

  private static let passbandHz = 20_000.0
  private static let stopbandHz = Double(YM2608.sampleRate) - passbandHz

  /// Kaiser window shape for 80dB of stopband attenuation.
  private static let kaiserBeta = 7.857

  /// Input samples per output frame, as `inputStep / positions`.
  private static let inputStep = YM2608.synthesisRate / rateDivisor
  private static let positions = YM2608.sampleRate / rateDivisor

  private static let rateDivisor: Int = {
    var (a, b) = (YM2608.synthesisRate, YM2608.sampleRate)
    while b != 0 { (a, b) = (b, a % b) }
    return a
  }()

  /// `positions` rows of `taps` coefficients, oldest input sample first.
  private static let coefficientTable: [Float] = {
    let cutoff = (passbandHz + stopbandHz) / Double(YM2608.synthesisRate)
    var table: [Float] = []
    table.reserveCapacity(positions * taps)
    for position in 0..<positions {
      table += interpolationRow(taps: taps, fraction: Double(position) / Double(positions),
                                cutoff: cutoff, beta: kaiserBeta)
    }
    return table
  }()

  private let coefficients = Self.coefficientTable

  /// The last `taps` samples of each channel. Each is stored twice, `taps`
  /// apart, so the window is contiguous wherever the ring starts.
  private var history: [Float]
  private var writeIndex = 0

  /// Time from the newest input sample to the next output frame, in
  /// 1/`positions` of an input sample. The frame is due once below one sample.
  private var phase = Self.inputStep

  package init(pairs: Int) {
    history = [Float](repeating: 0, count: pairs * 2 * 2 * Self.taps)
  }

  /// Set one pair's value for the input sample being built. A pair not
  /// written keeps the value from `taps` samples ago; `clear(pair:)` it
  /// before using it again.
  @inline(__always)
  package mutating func write(_ left: Float, _ right: Float, pair: Int) {
    let base = pair * 4 * Self.taps + writeIndex
    history[base] = left
    history[base + Self.taps] = left
    history[base + 2 * Self.taps] = right
    history[base + 3 * Self.taps] = right
  }

  /// Complete the input sample. Returns true when an output frame is due;
  /// read it with `output(pair:)` before advancing again.
  @inline(__always)
  package mutating func advance() -> Bool {
    writeIndex = writeIndex + 1 == Self.taps ? 0 : writeIndex + 1
    if phase < Self.positions { phase += Self.inputStep }
    phase -= Self.positions
    return phase < Self.positions
  }

  /// The output frame that `advance()` reported due.
  package func output(pair: Int) -> (left: Float, right: Float) {
    let row = phase * Self.taps
    let base = pair * 4 * Self.taps + writeIndex
    return coefficients.withUnsafeBytes { c in
      history.withUnsafeBytes { h in
        var left = SIMD8<Float>()
        var right = SIMD8<Float>()
        for i in stride(from: 0, to: Self.taps, by: 8) {
          let k = c.loadUnaligned(fromByteOffset: (row + i) * 4, as: SIMD8<Float>.self)
          left += k * h.loadUnaligned(fromByteOffset: (base + i) * 4, as: SIMD8<Float>.self)
          right += k * h.loadUnaligned(fromByteOffset: (base + 2 * Self.taps + i) * 4,
                                       as: SIMD8<Float>.self)
        }
        return (left.sum(), right.sum())
      }
    }
  }

  /// Silence one pair's past input.
  package mutating func clear(pair: Int) {
    for i in (pair * 4 * Self.taps)..<((pair + 1) * 4 * Self.taps) { history[i] = 0 }
  }

  /// Return to the initial state: no past input, first frame ahead.
  package mutating func reset() {
    for i in history.indices { history[i] = 0 }
    writeIndex = 0
    phase = Self.inputStep
  }
}
