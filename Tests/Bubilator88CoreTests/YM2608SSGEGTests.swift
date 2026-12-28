import Testing
@testable import FMSynthesis

/// SSG-EG envelope shapes, from the YM2608 application manual §2-5-2 (the
/// shapes are those of the SSG's own envelope, §3) and the die-level behaviour
/// recorded in fmgen-changes.md §4.1.
///
/// The bits are ATT (4), ALT (2) and HLD (1). The envelope runs from 0 to
/// 0x200; ATT turns it upside down.
@Suite("FM SSG-EG")
struct YM2608SSGEGTests {
  private static let ratio = FMSynthesizer().ratio

  /// An operator set up as the manual asks, with AR = 1F, and keyed on.
  private func keyedOn(type: UInt8, tl: UInt32 = 0, dr: UInt32 = 40, sr: UInt32 = 40,
                       sl: UInt32 = 0, rr: UInt32 = 30) -> FMOp {
    var op = FMOp()
    op.multiple = 1
    op.setFNum((4 << 11) | 0x26A)
    op.ar = 62
    op.dr = dr
    op.sr = sr
    op.sl = sl
    op.rr = rr
    op.setTL(tl)
    op.setSSGEC(type)
    op.doKeyOn(ratio: Self.ratio)
    prepare(&op)
    return op
  }

  private func prepare(_ op: inout FMOp) {
    op.prepare(ratio: Self.ratio, multable: FMSynthesizer().multable)
    op.paramChanged = false
  }

  /// Attenuation per sample, TL included, as the operator applies it.
  private func run(_ op: inout FMOp, samples: Int) -> [Int] {
    (0..<samples).map { _ in
      op.calc(0, ratio: Self.ratio)
      return op.egOut >> 3
    }
  }

  /// Splits the attenuation into monotonic runs: (first, last) of each.
  private func ramps(_ levels: [Int]) -> [(from: Int, to: Int)] {
    var out: [(Int, Int)] = []
    var start = levels[0]
    var direction = 0
    for (previous, level) in zip(levels, levels.dropFirst()) where level != previous {
      let step = level > previous ? 1 : -1
      let jump = abs(level - previous) > 0x100
      if jump || (direction != 0 && step != direction) {
        out.append((start, previous))
        start = level
        direction = 0
      }
      if !jump { direction = step }
    }
    out.append((start, levels[levels.count - 1]))
    return out
  }

  @Test("Types 8 and C repeat the same ramp", arguments: [UInt8(0x08), 0x0C])
  func repeating(type: UInt8) {
    var op = keyedOn(type: type)
    let shape = ramps(run(&op, samples: 12_000)).dropLast()
    #expect(shape.count >= 3)
    for ramp in shape {
      if type == 0x08 {
        #expect(ramp.from < 0x10 && ramp.to > 0x1F0)
      } else {
        #expect(ramp.from > 0x1F0 && ramp.to < 0x10)
      }
    }
  }

  @Test("Types A and E alternate the direction", arguments: [UInt8(0x0A), 0x0E])
  func alternating(type: UInt8) {
    var op = keyedOn(type: type)
    let shape = Array(ramps(run(&op, samples: 12_000)).dropLast())
    #expect(shape.count >= 3)
    for (index, ramp) in shape.enumerated() {
      let falls = (index % 2 == 0) == (type == 0x0A)
      #expect(falls ? ramp.from < 0x10 && ramp.to > 0x1F0 : ramp.from > 0x1F0 && ramp.to < 0x10)
    }
  }

  @Test("Hold types run once and stay", arguments: [
    (UInt8(0x09), 0x3FF), (0x0B, 0), (0x0D, 0), (0x0F, 0x3FF),
  ])
  func holding(type: UInt8, final: Int) {
    var op = keyedOn(type: type)
    let levels = run(&op, samples: 12_000)
    #expect(abs(levels[0] - (type & 4 == 0 ? 0 : 0x200)) <= 8)
    #expect(levels.suffix(4_000).allSatisfy { $0 == final })
  }

  @Test("Only types 8 and C restart the waveform with the envelope")
  func phaseReset() {
    for type in stride(from: UInt8(0x08), through: 0x0E, by: 2) {
      var op = keyedOn(type: type)
      var resets = 0
      for _ in 0..<12_000 {
        let expected = op.pgCount &+ op.pgDiff
        op.calc(0, ratio: Self.ratio)
        if op.pgCount != expected { resets += 1 }
      }
      #expect((resets > 0) == (type & 2 == 0), "type \(type)")
    }
  }

  @Test("The envelope moves four times as fast as without SSG-EG")
  func quadrupleSpeed() {
    var plain = keyedOn(type: 0)
    var ssg = keyedOn(type: 0x08)
    let slow = run(&plain, samples: 600)
    let fast = run(&ssg, samples: 600)
    #expect(slow[599] > 10)
    #expect(fast[599] == slow[599] * 4)
  }

  // SL = 15 is stored as 0x3E0, beyond the end of the ramp. Refreshing the
  // operator during the decay must not move the end there.
  @Test("A register write during the decay keeps the ramp's end")
  func refreshKeepsLimit() {
    var op = keyedOn(type: 0x08, sl: 124)
    var levels: [Int] = []
    for _ in 0..<120 {
      levels += run(&op, samples: 100)
      prepare(&op)
    }
    #expect(levels.allSatisfy { $0 < 0x210 })
    #expect(ramps(levels).count >= 3)
  }

  @Test("Key off starts from the level being heard")
  func releaseFromInverted() {
    var op = keyedOn(type: 0x0C)
    let heard = run(&op, samples: 400).last!
    #expect(heard > 0x40 && heard < 0x1C0)
    op.doKeyOff(ratio: Self.ratio)
    prepare(&op)
    let levels = run(&op, samples: 20_000)
    #expect(abs(levels[0] - heard) <= 8)
    #expect(zip(levels, levels.dropFirst()).allSatisfy { $0 <= $1 })
    #expect(op.egPhase == .off)
  }

  @Test("TL adds to the shape")
  func totalLevel() {
    var loud = keyedOn(type: 0x0E)
    var quiet = keyedOn(type: 0x0E, tl: 16)
    let a = run(&loud, samples: 8_000)
    let b = run(&quiet, samples: 8_000)
    #expect(zip(a, b).allSatisfy { $1 == $0 + 128 })
  }

  /// Slow attacks are outside the manual's conditions, but must settle.
  @Test("A slow attack stays within the attenuation range", arguments: UInt8(0x08)...0x0F)
  func slowAttack(type: UInt8) {
    var op = keyedOn(type: type)
    op.doKeyOff(ratio: Self.ratio)
    _ = run(&op, samples: 20_000)
    op.ar = 40
    op.doKeyOn(ratio: Self.ratio)
    prepare(&op)
    let levels = run(&op, samples: 60_000)
    #expect(levels.allSatisfy { (0...0x3FF).contains($0) })
    #expect(levels.contains { $0 < 0x100 })
  }
}

/// CSM speech mode. Timer A keys channel 3 on for a single sample, and TL is
/// loaded into the envelope there instead of being added at the output.
@Suite("FM CSM")
struct YM2608CSMTests {
  private static let sampleTicks = 144

  private func write(_ ym: YM2608, _ writes: [(UInt8, UInt8)]) {
    for (addr, value) in writes {
      ym.writeAddr(addr)
      ym.writeData(value)
    }
  }

  /// Silpheed's opening speech: four sines, SSG-EG type 9, RR = 10.
  private func speech(period: Int, tl: UInt8 = 0x10) -> YM2608 {
    let ym = YM2608()
    ym.reset()
    let count = 1024 - period
    var writes: [(UInt8, UInt8)] = [(0x27, 0x80), (0xB2, 0x07), (0xB6, 0xC0)]
    for slot in stride(from: UInt8(0), through: 12, by: 4) {
      writes += [(0x32 + slot, 0x01), (0x42 + slot, tl), (0x52 + slot, 0x1F), (0x62 + slot, 0x04),
                 (0x72 + slot, 0x04), (0x82 + slot, 0x7A), (0x92 + slot, 0x09)]
    }
    writes += [(0xA6, 0x22), (0xA2, 0x69), (0x24, UInt8(count >> 2)), (0x25, UInt8(count & 3))]
    write(ym, writes)
    return ym
  }

  /// Attenuation of operator 1 after each sample.
  private func attenuation(_ ym: YM2608, samples: Int) -> [Int] {
    (0..<samples).map { _ in
      ym.tick(tStates: Self.sampleTicks)
      return ym.fmSynth.ch[2].op[0].egOut >> 3
    }
  }

  @Test("Each Timer A period is one decaying pulse")
  func pulsesDecay() {
    let ym = speech(period: 200)
    write(ym, [(0x27, 0x81)])
    let levels = attenuation(ym, samples: 1_000)
    let starts = levels.indices.dropFirst().filter { levels[$0] < levels[$0 - 1] }
    #expect(starts.count >= 4)
    for (a, b) in zip(starts, starts.dropFirst()) {
      #expect(abs(b - a - 200) <= 1)
      #expect(levels[a] == 0x80)        // TL = 0x10
      #expect(levels[b - 1] > 0x80 + 40) // RR, not DR, sets the decay
    }
  }

  @Test("Keys go off right after the pulse")
  func keyOffAfterOneSample() {
    let ym = speech(period: 200)
    write(ym, [(0x27, 0x81)])
    _ = attenuation(ym, samples: 3)
    #expect(ym.fmSynth.ch[2].op.allSatisfy { !$0.keyOn && $0.egPhase == .release })
  }

  @Test("A TL write waits for the next pulse")
  func totalLevelIsLoadedByThePulse() {
    let ym = speech(period: 200)
    write(ym, [(0x27, 0x81)])
    _ = attenuation(ym, samples: 50)
    let before = attenuation(ym, samples: 1)[0]
    write(ym, [(0x42, 0x20)])
    #expect(abs(attenuation(ym, samples: 1)[0] - before) <= 8)
    let rest = attenuation(ym, samples: 200)
    #expect(rest.contains(0x100))
    #expect(rest.suffix(20).allSatisfy { $0 >= 0x100 })
  }

  @Test("Other channels keep adding TL at the output")
  func otherChannelsUnaffected() {
    let ym = speech(period: 200)
    write(ym, [(0x40, 0x20), (0x50, 0x1F), (0x28, 0x10), (0x27, 0x81)])
    ym.tick(tStates: Self.sampleTicks)
    #expect(ym.fmSynth.ch[0].op[0].egOut >> 3 == 0x100)
  }

  @Test("Leaving CSM stops the pulses and restores TL")
  func leavingCSM() {
    let ym = speech(period: 200)
    write(ym, [(0x27, 0x81)])
    _ = attenuation(ym, samples: 50)
    write(ym, [(0x27, 0x01)])
    let levels = attenuation(ym, samples: 2_000)
    #expect(zip(levels, levels.dropFirst()).allSatisfy { $0 <= $1 })
    write(ym, [(0x92, 0x00), (0x28, 0x12)])
    ym.tick(tStates: Self.sampleTicks)
    #expect(ym.fmSynth.ch[2].op[0].egOut >> 3 == 0x80)
  }

  @Test("A save state taken in CSM carries on")
  func saveState() {
    let ym = speech(period: 200)
    write(ym, [(0x27, 0x81)])
    _ = attenuation(ym, samples: 150)
    let copy = YM2608()
    #expect(copy.deserializeState(ym.serializeState()))
    #expect(attenuation(copy, samples: 600) == attenuation(ym, samples: 600))
  }
}
