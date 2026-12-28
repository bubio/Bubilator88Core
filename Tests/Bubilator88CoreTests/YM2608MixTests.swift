import Testing
@testable import FMSynthesis

/// The chip sums FM, ADPCM and rhythm in 18 bits and clips the total to 16;
/// SSG joins outside the chip. FM and ADPCM are carried here at twice the
/// chip's scale, so its limit is 65,535.
@Suite("YM2608 mix")
struct YM2608MixTests {
  private func mix(_ ym: YM2608, fm: Int = 0, ssg: Float = 0, adpcm: Int = 0,
                   rhythm: Int = 0, beep: Int = 0) -> Int {
    ym.mixOutputFrame(fmLeft: fm, fmRight: fm, ssgSample: ssg, adpcmSample: adpcm,
                      rhythmLeft: rhythm, rhythmRight: rhythm, beepSample: beep).0
  }

  private func chip(unclamped: Bool) -> YM2608 {
    let ym = YM2608()
    ym.reset()
    ym.adpcmControl2 = 0xC0
    ym.unclampedAudioEnabled = unclamped
    return ym
  }

  /// Four carriers of channel 1 in phase, with all three SSG channels on top.
  private func playLoud(_ ym: YM2608) {
    let writes: [(UInt8, UInt8)] = [
      (0x29, 0x80), (0xB0, 0x07), (0xB4, 0xC0),
      (0x07, 0x38), (0x00, 100), (0x08, 0x0F), (0x09, 0x0F), (0x0A, 0x0F),
    ] + [UInt8(0), 4, 8, 12].flatMap { slot -> [(UInt8, UInt8)] in
      [(0x30 + slot, 1), (0x40 + slot, 0), (0x50 + slot, 0x1F), (0x60 + slot, 0),
       (0x70 + slot, 0), (0x80 + slot, 0xFF)]
    } + [(0xA4, 0x24), (0xA0, 0x0E), (0x28, 0xF0)]
    for (addr, value) in writes { ym.writeAddr(addr); ym.writeData(value) }
  }

  @Test func sourcesAddUpWithoutClipping() {
    let ym = chip(unclamped: true)
    #expect(mix(ym, fm: 30_000, ssg: 0.5, adpcm: 20_000, rhythm: 5_000, beep: 1_000) == 64_192)
    #expect(mix(ym, fm: -30_000, ssg: -0.5, adpcm: -20_000) == -58_192)
  }

  @Test func chipClipsItsOwnSourcesOnly() {
    let ym = chip(unclamped: true)
    #expect(mix(ym, fm: 80_000) == 65_535)
    #expect(mix(ym, fm: -80_000) == -65_536)
    #expect(mix(ym, fm: 60_000, adpcm: 20_000) == 65_535)
    #expect(mix(ym, fm: 80_000, ssg: 1) == 65_535 + 16_384)
  }

  /// One source passing the limit must not cost a source that pulls it back.
  @Test func clampedMixLimitsTheTotalOnce() {
    let ym = chip(unclamped: false)
    #expect(mix(ym, fm: 40_000) == 32_767)
    #expect(mix(ym, fm: -40_000) == -32_768)
    #expect(mix(ym, fm: 40_000, ssg: -1) == 40_000 - 16_384)
  }

  /// The mix is exactly the sum of the stems, past full scale too.
  @Test func unclampedOutputPassesFullScale() {
    let loud = chip(unclamped: true)
    playLoud(loud)
    loud.immersiveOutputEnabled = true
    loud.tick(tStates: YM2608.baseCpuClockHz8MHz / 10)

    #expect(loud.audioBuffer.contains { $0 > 1.2 })
    var worst: Float = 0
    for i in loud.audioBuffer.indices {
      let stems = loud.fmSpatialBuffer[i] + loud.ssgSpatialBuffer[i]
      worst = max(worst, abs(loud.audioBuffer[i] - stems))
    }
    #expect(worst < 1e-4)
  }

  @Test func outputIsClampedByDefault() {
    let ym = YM2608()
    ym.reset()
    #expect(!ym.unclampedAudioEnabled)
    playLoud(ym)
    ym.tick(tStates: YM2608.baseCpuClockHz8MHz / 10)
    #expect(ym.audioBuffer.contains { $0 > 0.99 })
    #expect(ym.audioBuffer.allSatisfy { $0 >= -1 && $0 < 1 })
  }
}
