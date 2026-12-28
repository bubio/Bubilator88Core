import Testing
@_spi(Debug) @testable import Bubilator88Core
@testable import FMSynthesis

@Suite("YM2608 Tests")
struct YM2608Tests {

  @Test func resetState() {
    let ym = YM2608()
    ym.reset()

    #expect(ym.readStatus() == 0x00)
    #expect(ym.timerAEnabled == false)
    #expect(ym.timerBEnabled == false)
  }

  @Test func registerReadWrite() {
    let ym = YM2608()
    ym.reset()

    // Write to register 0x30 via port 0x44/0x45
    ym.writeAddr(0x30)
    ym.writeData(0xAB)

    ym.writeAddr(0x30)
    #expect(ym.readData() == 0xAB)
  }

  @Test func extRegisterReadWrite() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0x10)
    ym.writeExtData(0xCD)

    ym.writeExtAddr(0x10)
    #expect(ym.readExtData() == 0xCD)
  }

  /// How long BUSY stays up, in φM cycles. At the 8 MHz CPU clock one φM
  /// cycle is one T-state.
  private func busyCycles(_ ym: YM2608) -> Int {
    var cycles = 0
    while ym.readStatus() & 0x80 != 0 && cycles < 10_000 {
      ym.tick(tStates: 1)
      cycles += 1
    }
    return cycles
  }

  /// YM2608 application manual §1-5, waiting time after a data write.
  @Test("BUSY after a data write follows the manual's wait table", arguments: [
    (false, UInt8(0x00), 0),    // SSG
    (false, UInt8(0x0D), 0),
    (false, UInt8(0x10), 576),  // rhythm key on
    (false, UInt8(0x11), 83),   // rhythm level
    (false, UInt8(0x1D), 83),
    (false, UInt8(0x22), 83),   // FM common
    (false, UInt8(0x30), 83),   // FM operator
    (false, UInt8(0x9E), 83),
    (false, UInt8(0xA0), 47),   // FM channel
    (false, UInt8(0xB6), 47),
    (true, UInt8(0x00), 0),     // ADPCM
    (true, UInt8(0x08), 0),
    (true, UInt8(0x10), 0),
    (true, UInt8(0x30), 83),    // FM ch4-6 operator
    (true, UInt8(0xA4), 47),    // FM ch4-6 channel
  ])
  func busyAfterDataWrite(secondary: Bool, register: UInt8, cycles: Int) {
    let ym = YM2608()
    ym.reset()
    if secondary {
      ym.writeExtAddr(register)
      ym.tick(tStates: 100)
      ym.writeExtData(0x00)
    } else {
      ym.writeAddr(register)
      ym.tick(tStates: 100)
      ym.writeData(0x00)
    }
    #expect(busyCycles(ym) == cycles)
  }

  /// YM2608 application manual §1-5, waiting time after an address write:
  /// 17 cycles for FM and rhythm, none for SSG and ADPCM.
  @Test("BUSY after an address write follows the manual's wait table", arguments: [
    (false, UInt8(0x07), 0),
    (false, UInt8(0x10), 17),
    (false, UInt8(0x28), 17),
    (false, UInt8(0xB4), 17),
    (true, UInt8(0x08), 0),
    (true, UInt8(0xB4), 17),
  ])
  func busyAfterAddressWrite(secondary: Bool, register: UInt8, cycles: Int) {
    let ym = YM2608()
    ym.reset()
    if secondary { ym.writeExtAddr(register) } else { ym.writeAddr(register) }
    #expect(busyCycles(ym) == cycles)
    #expect(ym.readExtStatus() & 0x80 == 0)
  }

  @Test("BUSY counts φM cycles, so it halves in T-states at 4 MHz")
  func busyAt4MHz() {
    let ym = YM2608()
    ym.reset()
    ym.clock8MHz = false
    ym.writeAddr(0x30)
    ym.tick(tStates: 100)
    ym.writeData(0x00)
    #expect(busyCycles(ym) == 42)  // ⌈83 / 2⌉
  }

  @Test("A shorter wait does not cut a longer one short")
  func busyKeepsLongerWait() {
    let ym = YM2608()
    ym.reset()
    ym.writeAddr(0x10)
    ym.tick(tStates: 100)
    ym.writeData(0x01)  // 576
    ym.writeAddr(0x07)  // SSG: no wait of its own
    ym.writeData(0x3F)
    #expect(busyCycles(ym) == 576)
  }

  @Test func timerASetup() {
    let ym = YM2608()
    ym.reset()

    // Set Timer A value: 0x3FF (1023)
    ym.writeAddr(0x24)
    ym.writeData(0xFF)  // high 8 bits → bits 9-2 = 0xFF → value bits 9-2 = 0x3FC
    ym.writeAddr(0x25)
    ym.writeData(0x03)  // low 2 bits

    #expect(ym.timerAValue == 0x3FF)
  }

  // ADPCM-B samples authored at a playback rate above the 44.1kHz audio
  // output rate need more than one nibble decoded per output sample to
  // keep the resampler caught up. A regression here silently drops
  // nibbles, letting the adaptive step size run away and producing loud,
  // distorted output — audible in disk images with ADPCM voice samples
  // above ~44.1kHz.
  @Test func highRateADPCMDecodesMoreThanOneNibblePerSample() {
    let ym = YM2608()
    ym.reset()

    // Fill ADPCM RAM (default 1-bit layout) with varied nibble data so the
    // decoder doesn't idle at a constant step size.
    for i in 0..<ym.adpcmRAM.count {
      ym.adpcmRAM[i] = UInt8((i * 0x37) & 0xFF)
    }

    ym.adpcmStartAddr = 0
    ym.adpcmStopAddr = 0xFFFF  // far beyond anything this test will reach

    // delta-N chosen so playback rate ≈ 55kHz, above the 44.1kHz output
    // rate this decoder mixes at.
    ym.writeExtAddr(0x09)
    ym.writeExtData(UInt8(64984 & 0xFF))
    ym.writeExtAddr(0x0A)
    ym.writeExtData(UInt8((64984 >> 8) & 0xFF))

    ym.writeExtAddr(0x0B)  // total level, so decoded output isn't silent
    ym.writeExtData(0xFF)

    ym.writeExtAddr(0x00)  // control1: start playback
    ym.writeExtData(0xA0)

    let startMemAddr = ym.adpcmMemAddr

    // Advance ~200 output samples' worth of T-states.
    let tStatesPerSample = ym.cpuClockHz / YM2608.sampleRate
    ym.tick(tStates: tStatesPerSample * 200)

    let samplesProduced = ym.audioBuffer.count / 2
    let nibblesDecoded = Int(ym.adpcmMemAddr - startMemAddr) / 8

    #expect(samplesProduced > 0)
    #expect(nibblesDecoded > samplesProduced)
  }

  @Test func timerBSetup() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x26)
    ym.writeData(0x80)
    #expect(ym.timerBValue == 0x80)
  }

  @Test func timerAOverflow() {
    let ym = YM2608()
    ym.reset()

    // Set Timer A = 1023 → period = (1024 - 1023) * 144 = 144 T-states (8MHz mode)
    // (72 OPNA clocks × clockRatio=2)
    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)

    // Enable Timer A + IRQ
    ym.writeAddr(0x27)
    ym.writeData(0x05)  // bit 0: Timer A start, bit 2: Timer A IRQ

    #expect(ym.timerAEnabled == true)
    #expect(ym.timerAIRQEnable == true)

    var irqFired = false
    ym.onTimerIRQ = { irqFired = true }

    // Tick for 143 T-states — should NOT overflow
    ym.tick(tStates: 143)
    #expect(ym.timerAOverflow == false)
    #expect(irqFired == false)

    // Tick 1 more — should overflow
    ym.tick(tStates: 1)
    #expect(ym.timerAOverflow == true)
    #expect(irqFired == true)

    // Status register should reflect overflow
    #expect(ym.readStatus() & 0x01 != 0)
  }

  @Test func timerAStatusDoesNotAssertIRQWhenReg29MaskCleared() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)

    var irqCount = 0
    ym.onTimerIRQ = { irqCount += 1 }

    ym.writeAddr(0x29)
    ym.writeData(0x00)

    ym.writeAddr(0x27)
    ym.writeData(0x05)
    ym.tick(tStates: 144)

    #expect(ym.timerAOverflow == true)
    #expect(ym.readStatus() & 0x01 != 0)
    #expect(irqCount == 0)
  }

  @Test func timerBOverflow() {
    let ym = YM2608()
    ym.reset()

    // Set Timer B = 255 → period = (256 - 255) * 2304 = 2304 T-states (8MHz mode)
    // (1152 OPNA clocks × clockRatio=2)
    ym.writeAddr(0x26)
    ym.writeData(0xFF)

    // Enable Timer B + IRQ
    ym.writeAddr(0x27)
    ym.writeData(0x0A)  // bit 1: Timer B start, bit 3: Timer B IRQ

    var irqCount = 0
    ym.onTimerIRQ = { irqCount += 1 }

    ym.tick(tStates: 2303)
    #expect(ym.timerBOverflow == false)

    ym.tick(tStates: 1)
    #expect(ym.timerBOverflow == true)
    #expect(irqCount == 1)
  }

  @Test func resetTimerFlags() {
    let ym = YM2608()
    ym.reset()

    ym.timerAOverflow = true
    ym.timerBOverflow = true

    // Reset flags via register 0x27 bit 4-5
    ym.writeAddr(0x27)
    ym.writeData(0x30)  // bit 4: reset A, bit 5: reset B

    #expect(ym.timerAOverflow == false)
    #expect(ym.timerBOverflow == false)
    #expect(ym.readStatus() & 0x03 == 0x00)
  }

  @Test func timerNotFiringWhenDisabled() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)

    // Don't enable timer
    var irqFired = false
    ym.onTimerIRQ = { irqFired = true }

    ym.tick(tStates: 1000)
    #expect(irqFired == false)
  }

  // MARK: - SSG Tests

  @Test("SSG tone period set via registers")
  func ssgTonePeriodSet() {
    let ym = YM2608()
    ym.reset()

    // Set channel A tone period: low=0x80, high=0x01 → 0x180 = 384
    ym.writeAddr(0x00)
    ym.writeData(0x80)
    ym.writeAddr(0x01)
    ym.writeData(0x01)

    #expect(ym.ssgTonePeriod[0] == 0x180)
  }

  @Test("SSG mixer register")
  func ssgMixerRegister() {
    let ym = YM2608()
    ym.reset()

    // Enable tone on ch A, noise on ch B
    // R7: bit 0=0 (tone A on), bit 1=1 (tone B off), bit 4=0 (noise B on)
    ym.writeAddr(0x07)
    ym.writeData(0b00101110)  // toneA=on, noiseB=on, rest off

    #expect(ym.ssgMixer == 0b00101110)
  }

  @Test("SSG generates audio samples")
  func ssgGeneratesSamples() {
    let ym = YM2608()
    ym.reset()

    // Set ch A: tone period = 100, volume = 15 (max)
    ym.writeAddr(0x00)
    ym.writeData(100)
    ym.writeAddr(0x01)
    ym.writeData(0)
    ym.writeAddr(0x08)
    ym.writeData(15)

    // Enable tone on ch A (bit 0 = 0 means enabled)
    ym.writeAddr(0x07)
    ym.writeData(0b00111110)  // only tone A enabled

    // Run enough T-states to generate samples
    ym.tick(tStates: 182 * 10)

    #expect(ym.audioBuffer.count >= 10)
    // Should have non-zero samples
    #expect(ym.audioBuffer.contains(where: { $0 != 0 }))
  }

  @Test("SSG sample-domain generator advances tone, noise, and envelope")
  func ssgSampleDomainGeneratorAdvancesState() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x00)
    ym.writeData(0x01)
    ym.writeAddr(0x01)
    ym.writeData(0x00)
    ym.writeAddr(0x06)
    ym.writeData(0x01)
    ym.writeAddr(0x08)
    ym.writeData(0x10)
    ym.writeAddr(0x0B)
    ym.writeData(0x01)
    ym.writeAddr(0x0C)
    ym.writeData(0x00)
    ym.writeAddr(0x0D)
    ym.writeData(0x08)
    ym.writeAddr(0x07)
    ym.writeData(0b00110110)  // tone A + noise A enabled

    ym.tick(tStates: 182 * 64)

    #expect(ym.audioBuffer.contains(where: { $0 != 0 }))
    #expect(ym.ssgToneCounter[0] != 0)
    #expect(ym.ssgNoiseCounter != 0)
    #expect(ym.ssgEnvPosition != 0)
  }

  @Test("SSG volume table correctness")
  func ssgVolumeTable() {
    #expect(YM2608.ssgVolumeTable[0] == 0.0)
    #expect(YM2608.ssgVolumeTable[15] > 0.9)
    // Monotonically increasing
    for i in 1..<16 {
      #expect(YM2608.ssgVolumeTable[i] > YM2608.ssgVolumeTable[i - 1])
    }
  }

  @Test("SSG Port A/B read returns 0xFF (no joystick)")
  func ssgPortABReadReturnsFF() {
    let ym = YM2608()
    ym.reset()

    // Port A (register 0x0E)
    ym.writeAddr(0x0E)
    #expect(ym.readData() == 0xFF)

    // Port B (register 0x0F)
    ym.writeAddr(0x0F)
    #expect(ym.readData() == 0xFF)

    // Verify register initial values too
    #expect(ym.registers[0x0E] == 0xFF)
    #expect(ym.registers[0x0F] == 0xFF)
  }

  @Test("SSG envelope shape register resets position")
  func ssgEnvelopeReset() {
    let ym = YM2608()
    ym.reset()

    ym.ssgEnvPosition = 10

    // Write envelope shape register (R13)
    ym.writeAddr(0x0D)
    ym.writeData(0x08)

    #expect(ym.ssgEnvPosition == 0)
    #expect(ym.ssgEnvShape == 0x08)
  }

  @Test("SSG silent when all channels disabled")
  func ssgSilentWhenDisabled() {
    let ym = YM2608()
    ym.reset()

    // Default mixer = 0xFF (all disabled)
    ym.tick(tStates: 182 * 5)

    // All samples should be 0
    #expect(ym.audioBuffer.allSatisfy { $0 == 0 })
  }

  @Test("SSG volume DAC outputs when tone and noise are disabled")
  func ssgVolumeDACOutputsWithMixerDisabled() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x07)
    ym.writeData(0x3F)  // Disable tone and noise on all SSG channels.
    ym.writeAddr(0x08)
    ym.writeData(0x0F)  // Channel A direct volume.

    ym.tick(tStates: 182 * 5)

    #expect(ym.audioBuffer.contains(where: { $0 != 0 }))
  }

  // MARK: - FM Tests

  @Test("FM register write sets operator parameters")
  func fmRegisterWrite() {
    let ym = YM2608()
    ym.reset()

    // Set ch1 op1 TL = 10 (register 0x40)
    ym.writeAddr(0x40)
    ym.writeData(10)
    #expect(ym.fmSynth.ch[0].op[0].tlLatch == 10)

    // Set ch1 op1 MUL = 5, DT = 3 (register 0x30)
    ym.writeAddr(0x30)
    ym.writeData(0x35)  // DT=3, MUL=5
    #expect(ym.fmSynth.ch[0].op[0].multiple == 5)
    #expect(ym.fmSynth.ch[0].op[0].detune == 3 * 32)  // stored as DT*32
  }

  @Test("FM F-Number and Block set")
  func fmFnumBlock() {
    let ym = YM2608()
    ym.reset()

    // Set ch1 F-Number=0x200, Block=4
    // High byte first (0xA4): block=4, fnum high=2
    ym.writeAddr(0xA4)
    ym.writeData((4 << 3) | 0x02)  // block=4, fnum_hi=2
    // Low byte (0xA0): fnum low = 0x00
    ym.writeAddr(0xA0)
    ym.writeData(0x00)

    // FMSynthesizer stores fnum/block as dp = (fnum & 2047) << block
    // fnum=0x200, block=4 → dp = 0x200 << 4 = 0x2000
    #expect(ym.fmSynth.ch[0].op[0].dp == UInt32(0x200 << 4))
  }

  @Test("FM Key On/Off")
  func fmKeyOnOff() {
    let ym = YM2608()
    ym.reset()

    // Key on ch1 all operators: register 0x28, value = 0xF0 | ch
    ym.writeAddr(0x28)
    ym.writeData(0xF0)  // All 4 ops on, ch1

    #expect(ym.fmSynth.ch[0].op[0].keyOn == true)
    #expect(ym.fmSynth.ch[0].op[1].keyOn == true)
    #expect(ym.fmSynth.ch[0].op[2].keyOn == true)
    #expect(ym.fmSynth.ch[0].op[3].keyOn == true)
    #expect(ym.fmSynth.ch[0].op[0].egPhase == .attack)

    // Key off
    ym.writeAddr(0x28)
    ym.writeData(0x00)  // All ops off, ch1

    #expect(ym.fmSynth.ch[0].op[0].keyOn == false)
    #expect(ym.fmSynth.ch[0].op[1].keyOn == false)
    #expect(ym.fmSynth.ch[0].op[2].keyOn == false)
    #expect(ym.fmSynth.ch[0].op[3].keyOn == false)
    #expect(ym.fmSynth.ch[0].op[0].egPhase == .release)
  }

  @Test("FM algorithm and feedback set")
  func fmAlgorithmFeedback() {
    let ym = YM2608()
    ym.reset()

    // Register 0xB0 for ch1: feedback=5, algorithm=3
    ym.writeAddr(0xB0)
    ym.writeData((5 << 3) | 3)

    #expect(ym.fmSynth.ch[0].algo == 3)
    #expect(ym.fmSynth.ch[0].fb == feedbackShiftTable[5])
  }

  @Test("FM extended registers set ch4-6")
  func fmExtRegisters() {
    let ym = YM2608()
    ym.reset()

    // Set ch4 op1 TL via ext register (0x40 in ext bank = ch4)
    ym.writeExtAddr(0x40)
    ym.writeExtData(20)
    #expect(ym.fmSynth.ch[3].op[0].tlLatch == 20)
  }

  @Test("FM reg29 gates channels 4-6 output")
  func fmReg29GatesExtendedChannels() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0xA4)
    ym.writeExtData((4 << 3) | 0x01)
    ym.writeExtAddr(0xA0)
    ym.writeExtData(0x80)

    ym.writeExtAddr(0x30)
    ym.writeExtData(0x01)
    ym.writeExtAddr(0x40)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x50)
    ym.writeExtData(0x1F)
    ym.writeExtAddr(0x60)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x70)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x80)
    ym.writeExtData(0x0F)
    ym.writeExtAddr(0xB0)
    ym.writeExtData(0x07)

    ym.writeAddr(0x28)
    ym.writeData(0xF4)  // ch4 all operators on

    let muted = (0..<32).contains { _ in
      let (l, r) = ym.fmSynth.generateSample()
      return l != 0 || r != 0
    }
    #expect(muted == false)

    ym.writeAddr(0x29)
    ym.writeData(0x80)

    let enabled = (0..<32).contains { _ in
      let (l, r) = ym.fmSynth.generateSample()
      return l != 0 || r != 0
    }
    #expect(enabled == true)
  }

  @Test("FM channel 3 special mode routes operator F-Numbers")
  func fmChannel3SpecialMode() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0xA6)
    ym.writeData((4 << 3) | 0x01)
    ym.writeAddr(0xA2)
    ym.writeData(0x80)

    ym.writeAddr(0xAC)
    ym.writeData((2 << 3) | 0x01)
    ym.writeAddr(0xA8)
    ym.writeData(0x20)

    ym.writeAddr(0xAD)
    ym.writeData((3 << 3) | 0x02)
    ym.writeAddr(0xA9)
    ym.writeData(0x40)

    ym.writeAddr(0xAE)
    ym.writeData((5 << 3) | 0x03)
    ym.writeAddr(0xAA)
    ym.writeData(0x60)

    ym.writeAddr(0x27)
    ym.writeData(0x40)

    func dp(_ high: UInt8, _ low: UInt8) -> UInt32 {
      let f = UInt32(low) | (UInt32(high) << 8)
      return (f & 2047) << ((f >> 11) & 7)
    }

    #expect(ym.fmSynth.ch[2].op[0].dp == dp((3 << 3) | 0x02, 0x40))
    #expect(ym.fmSynth.ch[2].op[1].dp == dp((5 << 3) | 0x03, 0x60))
    #expect(ym.fmSynth.ch[2].op[2].dp == dp((2 << 3) | 0x01, 0x20))
    #expect(ym.fmSynth.ch[2].op[3].dp == dp((4 << 3) | 0x01, 0x80))
  }

  @Test("FM CSM mode enables channel 3 per-operator frequency routing")
  func fmCSMEnablesChannel3SpecialRouting() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0xA6)
    ym.writeData((4 << 3) | 0x01)
    ym.writeAddr(0xA2)
    ym.writeData(0x80)

    ym.writeAddr(0xAC)
    ym.writeData((2 << 3) | 0x01)
    ym.writeAddr(0xA8)
    ym.writeData(0x20)

    ym.writeAddr(0xAD)
    ym.writeData((3 << 3) | 0x02)
    ym.writeAddr(0xA9)
    ym.writeData(0x40)

    ym.writeAddr(0xAE)
    ym.writeData((5 << 3) | 0x03)
    ym.writeAddr(0xAA)
    ym.writeData(0x60)

    ym.writeAddr(0x27)
    ym.writeData(0x80)

    func dp(_ high: UInt8, _ low: UInt8) -> UInt32 {
      let f = UInt32(low) | (UInt32(high) << 8)
      return (f & 2047) << ((f >> 11) & 7)
    }

    #expect(ym.fmSynth.ch[2].op[0].dp == dp((3 << 3) | 0x02, 0x40))
    #expect(ym.fmSynth.ch[2].op[1].dp == dp((5 << 3) | 0x03, 0x60))
    #expect(ym.fmSynth.ch[2].op[2].dp == dp((2 << 3) | 0x01, 0x20))
    #expect(ym.fmSynth.ch[2].op[3].dp == dp((4 << 3) | 0x01, 0x80))
  }

  @Test("FM CSM latches TL until Timer A retrigger")
  func fmCSMTLLatch() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x42)
    ym.writeData(0x10)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x10)
    #expect(ym.fmSynth.ch[2].op[0].tlLatch == 0x10)

    ym.writeAddr(0x28)
    ym.writeData(0xF2)
    #expect(ym.fmSynth.ch[2].op[0].keyOn == true)

    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)
    ym.writeAddr(0x27)
    ym.writeData(0x80)

    ym.writeAddr(0x42)
    ym.writeData(0x20)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x10)
    #expect(ym.fmSynth.ch[2].op[0].tlLatch == 0x20)

    ym.writeAddr(0x27)
    ym.writeData(0x81)
    ym.tick(tStates: 144)

    #expect(ym.timerAOverflow == false)
    #expect(ym.fmSynth.ch[2].op[0].keyOn == true)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x20)
  }

  @Test("FM CSM timer restart reloads Timer A phase")
  func fmCSMTimerRestartReloadsPhase() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x42)
    ym.writeData(0x10)
    ym.writeAddr(0x28)
    ym.writeData(0xF2)

    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)
    ym.writeAddr(0x27)
    ym.writeData(0x81)

    ym.tick(tStates: 100)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x10)

    ym.writeAddr(0x27)
    ym.writeData(0x80)

    ym.writeAddr(0x42)
    ym.writeData(0x20)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x10)
    #expect(ym.fmSynth.ch[2].op[0].tlLatch == 0x20)

    ym.writeAddr(0x27)
    ym.writeData(0x81)
    ym.tick(tStates: 100)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x10)

    ym.tick(tStates: 44)
    #expect(ym.timerAOverflow == false)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x20)
  }

  @Test("FM CSM stops retriggering after mode clear")
  func fmCSMStopsRetriggeringAfterModeClear() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x42)
    ym.writeData(0x10)
    ym.writeAddr(0x28)
    ym.writeData(0xF2)

    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)
    ym.writeAddr(0x27)
    ym.writeData(0x80)

    ym.writeAddr(0x42)
    ym.writeData(0x20)
    ym.writeAddr(0x27)
    ym.writeData(0x81)
    ym.tick(tStates: 144)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x20)

    ym.writeAddr(0x42)
    ym.writeData(0x30)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x20)
    #expect(ym.fmSynth.ch[2].op[0].tlLatch == 0x30)

    ym.writeAddr(0x27)
    ym.writeData(0x01)
    ym.tick(tStates: 144)

    #expect(ym.fmSynth.ch[2].op[0].tl == 0x20)
    #expect(ym.fmSynth.ch[2].op[0].tlLatch == 0x30)
  }

  // Mode bits 7-6 of reg 0x27: 10 is CSM, 01 and 11 are channel 3 special
  // mode without CSM (fmgen `(regtc & 0xc0) == 0x80`, ymfm `csm() == 2`).
  @Test("FM mode 0xC0 is channel 3 special mode without CSM")
  func fmMode11IsSpecialModeWithoutCSM() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x42)
    ym.writeData(0x10)
    ym.writeAddr(0x28)
    ym.writeData(0xF2)

    ym.writeAddr(0x24)
    ym.writeData(0xFF)
    ym.writeAddr(0x25)
    ym.writeData(0x03)
    ym.writeAddr(0x27)
    ym.writeData(0xC0)

    // Not CSM: TL writes take effect immediately instead of latching.
    ym.writeAddr(0x42)
    ym.writeData(0x20)
    #expect(ym.fmSynth.ch[2].op[0].tl == 0x20)
    #expect(ym.fmSynth.ch[2].op[0].tlLatch == 0x20)

    // Timer A overflow must not retrigger channel 3: an operator keyed off
    // by software stays in release.
    ym.writeAddr(0x28)
    ym.writeData(0x02)
    #expect(ym.fmSynth.ch[2].op[0].egPhase == .release)

    ym.writeAddr(0x27)
    ym.writeData(0xC1)
    ym.tick(tStates: 144)

    #expect(ym.fmSynth.ch[2].op[0].keyOn == false)
    #expect(ym.fmSynth.ch[2].op[0].egPhase == .release)
  }

  @Test("FM mode 0xC0 keeps channel 3 per-operator frequency routing")
  func fmMode11KeepsChannel3SpecialRouting() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0xA6)
    ym.writeData((4 << 3) | 0x01)
    ym.writeAddr(0xA2)
    ym.writeData(0x80)
    ym.writeAddr(0xAC)
    ym.writeData((2 << 3) | 0x01)
    ym.writeAddr(0xA8)
    ym.writeData(0x20)

    ym.writeAddr(0x27)
    ym.writeData(0xC0)

    func dp(_ high: UInt8, _ low: UInt8) -> UInt32 {
      let f = UInt32(low) | (UInt32(high) << 8)
      return (f & 2047) << ((f >> 11) & 7)
    }

    #expect(ym.fmSynth.ch[2].op[2].dp == dp((2 << 3) | 0x01, 0x20))
    #expect(ym.fmSynth.ch[2].op[3].dp == dp((4 << 3) | 0x01, 0x80))
  }

  @Test("FM SSG-EG register write follows fmgen phase mapping")
  func fmSSGEGRegisterWrite() {
    let ym = YM2608()
    ym.reset()

    ym.fmSynth.ch[0].op[0].egPhase = .decay

    ym.writeAddr(0x90)
    ym.writeData(0x0D)

    #expect(ym.fmSynth.ch[0].op[0].ssgType == 0x0D)
    #expect(ym.fmSynth.ch[0].op[0].ssgPhase == 1)

    ym.writeAddr(0x90)
    ym.writeData(0x00)

    #expect(ym.fmSynth.ch[0].op[0].ssgType == 0)
  }

  @Test("FM LFO uses fmgen OPNA phase tables")
  func fmLfoUsesWaveTables() {
    let synth = FMSynthesizer()
    synth.lfoCount = UInt32(0x20 << 15)

    let (pml, aml) = synth.lfo()

    #expect(pml == pmWaveformTable[0x20])
    #expect(aml == amWaveformTable[0x20])
  }

  /// YM2608 application manual §2-6: LFO FREQ.CONT 0-7 at φM = 8 MHz.
  @Test("FM LFO frequencies follow the YM2608 manual table", arguments: [
    (0, 3.98), (1, 5.56), (2, 6.02), (3, 6.37), (4, 6.88), (5, 9.63), (6, 48.1), (7, 72.2),
  ])
  func fmLfoFrequencyMatchesManual(freqControl: Int, manualHz: Double) {
    let synth = FMSynthesizer()
    synth.setLFOFreq(0x08 | UInt8(freqControl))
    // One LFO cycle is 256 phase steps of 1 << (lfoCounterBits + 1).
    let countsPerCycle = Double(1 << (FM.lfoCounterBits + 1 + 8))
    let hz = Double(synth.outputRate) * Double(synth.lfoDCount) / countsPerCycle
    #expect(abs(hz - manualHz) / manualHz < 0.003, "LFO \(freqControl): \(hz) Hz")
  }

  @Test("FM LFO rate is rebuilt from register 0x22 on state load")
  func fmLfoRateRebuiltOnLoad() throws {
    let ym = YM2608()
    ym.reset()
    ym.writeAddr(0x22)
    ym.writeData(0x0F)
    let expected = ym.fmSynth.lfoDCount
    // A state saved before the divisor fix carries a stale rate.
    ym.fmSynth.lfoDCount = expected + 1234
    let state = ym.serializeState()
    let restored = YM2608()
    try restored.deserializeState(state)
    #expect(restored.fmSynth.lfoDCount == expected)
  }

  @Test("Final mix uses fmgen-style 16-bit saturating accumulation")
  func finalMixUsesSaturatingStoreSample() {
    #expect(YM2608.storeSample16(32000, 10000) == 32767)
    #expect(YM2608.storeSample16(-32000, -10000) == -32768)
    #expect(YM2608.storeSample16(12000, -4000) == 8000)
  }

  @Test("Debug output mask mutes selected sources in final mix")
  func debugOutputMaskMutesSelectedSources() {
    let ym = YM2608()
    ym.reset()

    let allOn = ym.mixOutputFrame(
      fmLeft: 1000,
      fmRight: 2000,
      ssgSample: 0.5,
      adpcmSample: 300,
      rhythmLeft: 400,
      rhythmRight: 500,
      beepSample: 0
    )
    #expect(allOn.0 == 9892)
    #expect(allOn.1 == 10992)

    ym.debugOutputMask = [.ssg, .rhythm]
    let fmAndAdpcmMuted = ym.mixOutputFrame(
      fmLeft: 1000,
      fmRight: 2000,
      ssgSample: 0.5,
      adpcmSample: 300,
      rhythmLeft: 400,
      rhythmRight: 500,
      beepSample: 0
    )
    #expect(fmAndAdpcmMuted.0 == 8592)
    #expect(fmAndAdpcmMuted.1 == 8692)

    ym.debugOutputMask = []
    let fullyMuted = ym.mixOutputFrame(
      fmLeft: 1000,
      fmRight: 2000,
      ssgSample: 0.5,
      adpcmSample: 300,
      rhythmLeft: 400,
      rhythmRight: 500,
      beepSample: 0
    )
    #expect(fullyMuted.0 == 0)
    #expect(fullyMuted.1 == 0)
  }

  // MARK: - ADPCM Tests

  @Test("ADPCM start address set via ext registers")
  func adpcmStartAddr() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0x02)
    ym.writeExtData(0x10)  // start low
    ym.writeExtAddr(0x03)
    ym.writeExtData(0x00)  // start high

    #expect(ym.adpcmStartAddr == 0x0010)
  }

  @Test("ADPCM playback starts and stops")
  func adpcmPlayback() {
    let ym = YM2608()
    ym.reset()

    // Set up addresses
    ym.writeExtAddr(0x02)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x03)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x04)
    ym.writeExtData(0x01)  // stop at 1 (32 bytes)
    ym.writeExtAddr(0x05)
    ym.writeExtData(0x00)

    // Set delta-N (playback rate)
    ym.writeExtAddr(0x09)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x0A)
    ym.writeExtData(0x80)  // High rate

    // Start playback
    ym.writeExtAddr(0x00)
    ym.writeExtData(0xA0)
    #expect(ym.adpcmPlaying == true)

    // Stop playback
    ym.writeExtAddr(0x00)
    ym.writeExtData(0x01)
    #expect(ym.adpcmPlaying == false)
  }

  // MARK: ADPCM synthesis fed by the CPU (control 1 MEM = 0)

  /// Set up synthesis from CPU-supplied data as the manual's "voice synthesis
  /// (CPU→OPNA)" sequence does: flags reset, $00=$80, L+R, DELTA-N, level.
  private func startCPUFedADPCM(_ ym: YM2608, flagControl: UInt8 = 0x17) {
    ym.writeExtAddr(0x10); ym.writeExtData(flagControl)
    ym.writeExtAddr(0x10); ym.writeExtData(0x80)
    ym.writeExtAddr(0x00); ym.writeExtData(0x80)
    ym.writeExtAddr(0x01); ym.writeExtData(0xC0)
    ym.writeExtAddr(0x09); ym.writeExtData(0xDE)
    ym.writeExtAddr(0x0A); ym.writeExtData(0x24)  // 8 kHz
    ym.writeExtAddr(0x0B); ym.writeExtData(0xFF)
  }

  /// Run until `nibbles` more ADPCM nibbles have been decoded. In CPU-fed
  /// synthesis bit 0 of `adpcmMemAddr` flips with every nibble.
  private func tickNibbles(_ ym: YM2608, _ nibbles: Int) {
    for _ in 0..<nibbles {
      let start = ym.adpcmMemAddr
      var budget = 4000  // > one 8 kHz nibble period in 8 MHz T-states
      while ym.adpcmMemAddr == start && budget > 0 {
        ym.tick(tStates: 20)
        budget -= 20
      }
    }
  }

  @Test("CPU-fed ADPCM: START with MEM = 0 does not play the external RAM")
  func cpuFedADPCMDoesNotPlayRAM() {
    let ym = YM2608()
    ym.reset()
    for i in 0..<64 { ym.adpcmRAM[i] = 0x77 }
    startCPUFedADPCM(ym)
    #expect(!ym.adpcmPlaying)
    #expect(ym.readExtStatus() & 0x20 == 0)  // PCM BUSY
    tickNibbles(ym, 4)
    #expect(ym.adpcmAccum == 0)
  }

  @Test("CPU-fed ADPCM: a $08 write starts synthesis of its two nibbles, high first")
  func cpuFedADPCMDecodesWrittenByte() {
    let ym = YM2608()
    ym.reset()
    startCPUFedADPCM(ym)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x70)
    #expect(ym.adpcmPlaying)
    #expect(ym.readExtStatus() & 0x20 != 0)

    tickNibbles(ym, 1)
    // Nibble 7: x += 15 × 127 / 8, Δ = 127 × 153 / 64.
    #expect(ym.adpcmAccum == 238)
    #expect(ym.adpcmStepSize == 303)
    tickNibbles(ym, 1)
    // Nibble 0: x += 1 × 303 / 8, Δ = max(127, 303 × 57 / 64).
    #expect(ym.adpcmAccum == 275)
    #expect(ym.adpcmStepSize == 269)
  }

  @Test("CPU-fed ADPCM: BRDY rises once both nibbles are synthesized and $10=$80 clears it")
  func cpuFedADPCMBRDY() {
    let ym = YM2608()
    ym.reset()
    startCPUFedADPCM(ym)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x11)
    #expect(ym.readExtStatus() & 0x08 == 0)
    tickNibbles(ym, 1)
    #expect(ym.readExtStatus() & 0x08 == 0)
    tickNibbles(ym, 1)
    #expect(ym.readExtStatus() & 0x08 != 0)
    #expect(ym.irqAsserted)  // flag control 0x17 leaves BRDY unmasked

    ym.writeExtAddr(0x10)
    ym.writeExtData(0x80)
    #expect(ym.readExtStatus() & 0x08 == 0)
    #expect(!ym.irqAsserted)
  }

  @Test("CPU-fed ADPCM: BRDY stays masked by the reset flag control")
  func cpuFedADPCMBRDYMasked() {
    let ym = YM2608()
    ym.reset()
    startCPUFedADPCM(ym, flagControl: 0x1C)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x11)
    tickNibbles(ym, 2)
    #expect(ym.readExtStatus() & 0x08 == 0)
    #expect(!ym.irqAsserted)
  }

  @Test("CPU-fed ADPCM: clearing START ends synthesis")
  func cpuFedADPCMStopsOnStartClear() {
    let ym = YM2608()
    ym.reset()
    startCPUFedADPCM(ym)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x11)
    #expect(ym.adpcmPlaying)
    ym.writeExtAddr(0x00)
    ym.writeExtData(0x00)
    #expect(!ym.adpcmPlaying)
    // Outside CPU-fed synthesis BRDY reads as always ready again.
    ym.writeExtAddr(0x10); ym.writeExtData(0x17)
    #expect(ym.readExtStatus() & 0x08 != 0)
  }

  @Test("RAM playback still needs MEM = 1 and starts at once")
  func ramPlaybackNeedsMem() {
    let ym = YM2608()
    ym.reset()
    ym.writeExtAddr(0x00)
    ym.writeExtData(0xA0)
    #expect(ym.adpcmPlaying)
  }

  @Test("ADPCM total level")
  func adpcmTotalLevel() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0x0B)
    ym.writeExtData(0x80)
    #expect(ym.adpcmTotalLevel == 0x80)
  }

  @Test("ADPCM 8-bit RAM writes use fmgen bit-sliced layout")
  func adpcmEightBitRAMWriteLayout() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0x01)
    ym.writeExtData(0xC2)  // L+R + 8-bit RAM layout
    ym.writeExtAddr(0x02)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x03)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x04)
    ym.writeExtData(0x01)
    ym.writeExtAddr(0x05)
    ym.writeExtData(0x00)

    ym.writeExtAddr(0x00)
    ym.writeExtData(0x60)  // RAM write mode
    ym.writeExtAddr(0x08)
    ym.writeExtData(0xA5)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x3C)

    #expect(ym.adpcmRAM[0x00000] & 0x01 == 0x01)
    #expect(ym.adpcmRAM[0x08000] & 0x01 == 0x00)
    #expect(ym.adpcmRAM[0x10000] & 0x01 == 0x01)
    #expect(ym.adpcmRAM[0x28000] & 0x01 == 0x01)
    #expect(ym.adpcmRAM[0x38000] & 0x01 == 0x01)

    #expect(ym.adpcmRAM[0x08000] & 0x02 == 0x00)
    #expect(ym.adpcmRAM[0x10000] & 0x02 == 0x02)
    #expect(ym.adpcmRAM[0x18000] & 0x02 == 0x02)
    #expect(ym.adpcmRAM[0x20000] & 0x02 == 0x02)
    #expect(ym.adpcmRAM[0x28000] & 0x02 == 0x02)
  }

  @Test("ADPCM RAM write wraps at limit only on exact address match")
  func adpcmRAMWriteLimitUsesExactMatch() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0x01)
    ym.writeExtData(0x00)  // 1-bit RAM layout
    ym.writeExtAddr(0x02)
    ym.writeExtData(0xC0)
    ym.writeExtAddr(0x03)
    ym.writeExtData(0x43)  // start = 0x43C0 -> internal byte 0x10F00
    ym.writeExtAddr(0x04)
    ym.writeExtData(0xFF)
    ym.writeExtAddr(0x05)
    ym.writeExtData(0x3F)
    ym.writeExtAddr(0x0C)
    ym.writeExtData(0xFF)
    ym.writeExtAddr(0x0D)
    ym.writeExtData(0x3F)  // limit = 0x100000, below the start address

    ym.writeExtAddr(0x00)
    ym.writeExtData(0x60)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x11)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x22)
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x33)

    #expect(ym.adpcmRAM[0x10F00] == 0x11)
    #expect(ym.adpcmRAM[0x10F01] == 0x22)
    #expect(ym.adpcmRAM[0x10F02] == 0x33)
    #expect(ym.adpcmRAM[0x00000] == 0x00)
  }

  @Test("ADPCM output is fmgen-style interpolated")
  func adpcmInterpolatedOutput() {
    let ym = YM2608()
    ym.reset()

    ym.adpcmRAM[0] = 0x70

    ym.writeExtAddr(0x09)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x0A)
    ym.writeExtData(0x40)  // delta-N = 0x4000 -> first decode on second FM step
    ym.writeExtAddr(0x0B)
    ym.writeExtData(0xFF)

    ym.writeExtAddr(0x00)
    ym.writeExtData(0xA0)

    // Drive a handful of FM samples; ADPCM decodes at that rate, so output
    // stays 0 until the playback counter wraps and triggers the first decode.
    var samples: [Float] = []
    for _ in 0..<8 {
      ym.tick(tStates: 200)
      samples.append(ym.adpcmOutputSample)
    }
    #expect(samples[0] == 0)
    #expect(samples.contains(where: { $0 != 0 }))
  }

  @Test("ADPCM 8-bit RAM layout reconstructs playback nibbles")
  func adpcmEightBitPlayback() {
    let ym = YM2608()
    ym.reset()

    ym.writeExtAddr(0x01)
    ym.writeExtData(0xC2)  // L+R + 8-bit RAM layout
    ym.writeExtAddr(0x02)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x03)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x04)
    ym.writeExtData(0x01)
    ym.writeExtAddr(0x05)
    ym.writeExtData(0x00)

    ym.writeExtAddr(0x00)
    ym.writeExtData(0x60)  // RAM write mode
    ym.writeExtAddr(0x08)
    ym.writeExtData(0x70)

    ym.writeExtAddr(0x09)
    ym.writeExtData(0x00)
    ym.writeExtAddr(0x0A)
    ym.writeExtData(0x40)  // delta-N = 0x4000 -> first decode on second FM step
    ym.writeExtAddr(0x0B)
    ym.writeExtData(0xFF)

    ym.writeExtAddr(0x00)
    ym.writeExtData(0xA0)

    var samples: [Float] = []
    for _ in 0..<8 {
      ym.tick(tStates: 200)
      samples.append(ym.adpcmOutputSample)
    }
    #expect(samples[0] == 0)
    #expect(samples.contains(where: { $0 != 0 }))
  }

  // MARK: - Rhythm Tests

  @Test("Rhythm key on/off via bank 0 register 0x10")
  func rhythmKeyOnOff() {
    let ym = YM2608()
    ym.reset()

    // Key on BD (bit 0) and SD (bit 1): bit 7=0 means key on
    ym.writeAddr(0x10)
    ym.writeData(0x03)  // bit 7 = 0 (key on), bit 0+1

    #expect(ym.fmSynth.rhythmKey & 0x01 != 0)  // BD
    #expect(ym.fmSynth.rhythmKey & 0x02 != 0)  // SD
    #expect(ym.fmSynth.rhythmKey & 0x04 == 0)
  }

  @Test("Rhythm total level and individual levels")
  func rhythmLevels() {
    let ym = YM2608()
    ym.reset()

    ym.writeAddr(0x11)
    ym.writeData(0x20)
    // rhythmTL = ~value & 0x3F (fmgen: unsigned bitwise NOT masked to 6 bits)
    #expect(ym.fmSynth.rhythmTL == Int8(~UInt8(0x20) & 0x3F))  // = 31

    ym.writeAddr(0x18)
    ym.writeData(0x10)
    // level = ~value & 0x1F (fmgen: inverted, positive attenuation 0-31)
    #expect(ym.fmSynth.rhythm[0].level == Int8(~UInt8(0x10) & 0x1F))  // = 15
  }

  @Test("Rhythm generates output when key on")
  func rhythmGeneratesOutput() {
    let ym = YM2608()
    ym.reset()

    // Set levels (bank 0 registers)
    ym.writeAddr(0x11)
    ym.writeData(0x00)  // max total level
    ym.writeAddr(0x18)
    ym.writeData(0x00)  // max BD level

    // Key on BD: bit 7=0 means key on (fmgen convention)
    ym.writeAddr(0x10)
    ym.writeData(0x01)

    // Run to generate samples
    ym.tick(tStates: 182 * 10)

    #expect(ym.audioBuffer.count >= 5)
  }

  @Test("FM generates non-silent output when key on")
  func fmGeneratesOutput() {
    let ym = YM2608()
    ym.reset()

    // Setup ch1: simple tone
    // Set F-Number and Block
    ym.writeAddr(0xA4)
    ym.writeData((4 << 3) | 0x01)  // block=4, fnum_hi=1
    ym.writeAddr(0xA0)
    ym.writeData(0x80)  // fnum_lo

    // Set op1 (carrier in algo 0): TL=0 (max volume), AR=31, MUL=1
    ym.writeAddr(0x30)
    ym.writeData(0x01)  // DT=0, MUL=1
    ym.writeAddr(0x40)
    ym.writeData(0x00)  // TL=0
    ym.writeAddr(0x50)
    ym.writeData(0x1F)  // AR=31
    ym.writeAddr(0x60)
    ym.writeData(0x00)  // DR=0
    ym.writeAddr(0x70)
    ym.writeData(0x00)  // SR=0
    ym.writeAddr(0x80)
    ym.writeData(0x0F)  // SL=0, RR=15

    // Algorithm 7 (all carriers)
    ym.writeAddr(0xB0)
    ym.writeData(0x07)  // fb=0, algo=7

    // Key on all ops
    ym.writeAddr(0x28)
    ym.writeData(0xF0)

    // Run enough to generate audio
    ym.tick(tStates: 182 * 50)

    #expect(ym.audioBuffer.count >= 40)
    // Should have non-zero FM contribution
    #expect(ym.audioBuffer.contains(where: { $0 != 0 }))
  }

  // MARK: - BEEP Tests

  @Test func beepOnProducesNonZeroOutput() {
    let ym = YM2608()
    ym.reset()
    ym.beepOn = true

    // Tick enough to generate audio samples
    ym.tick(tStates: 8000)
    #expect(ym.audioBuffer.count > 0)
    #expect(ym.audioBuffer.contains(where: { $0 != 0 }))
  }

  @Test func beepOffProducesZeroBeepContribution() {
    let ym = YM2608()
    ym.reset()
    ym.beepOn = false
    ym.singSignal = false

    ym.tick(tStates: 8000)
    // All samples should be zero (no FM/SSG/ADPCM/Rhythm/BEEP active)
    #expect(ym.audioBuffer.allSatisfy { $0 == 0 })
  }

  @Test func singSignalProducesDCOutput() {
    let ym = YM2608()
    ym.reset()
    ym.singSignal = true

    ym.tick(tStates: 80_000)
    // SING produces a constant DC level, once the rate converter has filled.
    let settled = ym.audioBuffer.dropFirst(SampleRateConverter.taps * 2)
    #expect(!settled.isEmpty)
    #expect(settled.allSatisfy { abs($0 - 0.15) < 0.001 })
  }

  @Test func beepPortChangeTakesEffectAtItsTState() {
    let ym = YM2608()
    ym.reset()
    ym.syncBeepClock(to: 1000)
    // SING on for the second half of the batch only. 8MHz: one FM sample is
    // 144 T-states.
    let samplesBefore = 200
    let tStatesBefore = samplesBefore * 144
    ym.writeBeepPort(beep: false, sing: true, at: 1000 + UInt64(tStatesBefore))
    ym.tick(tStates: tStatesBefore * 2)

    let left = stride(from: 0, to: ym.audioBuffer.count, by: 2).map { ym.audioBuffer[$0] }
    // The step passes half level `latency` samples late, to within one frame.
    let ratio = Double(YM2608.sampleRate) / Double(YM2608.synthesisRate)
    let expected = Double(samplesBefore + SampleRateConverter.latency) * ratio
    let half = left.firstIndex { $0 > 0.075 }
    #expect(half.map { abs(Double($0) - expected) <= 1 } == true)
    #expect(left.prefix(Int(Double(samplesBefore) * ratio) - 1).allSatisfy { $0 == 0 })
    #expect(left.suffix(20).allSatisfy { abs($0 - 0.15) < 0.001 })
    #expect(ym.singSignal)
  }

  @Test func beepPortWriteAtSameStateIsNotQueued() {
    let ym = YM2608()
    ym.reset()
    ym.syncBeepClock(to: 0)
    // Calendar and mouse strobes rewrite port 0x40 without touching BEEP/SING.
    for t in 0..<10_000 {
      ym.writeBeepPort(beep: false, sing: false, at: UInt64(t))
    }
    ym.tick(tStates: 8000)
    #expect(ym.audioBuffer.allSatisfy { $0 == 0 })
  }

  @Test func beepResetClearsState() {
    let ym = YM2608()
    ym.reset()
    ym.beepOn = true
    ym.singSignal = true
    ym.reset()

    #expect(ym.beepOn == false)
    #expect(ym.singSignal == false)
  }

  // MARK: - Mathematical Correctness Tests

  @Test("Sine table: entry 0 is near-zero attenuation (loud), entry 255 is maximum attenuation")
  func sineTableBoundaryValues() {
    // Entry 0 = sin(π/1024) ≈ nearly full amplitude → small log value
    // The table stores log-domain values: lower = louder
    let entry0 = sineTable[0]
    let entryQuarter = sineTable[FM.sineEntries / 4]  // sin(π/2) = 1.0 → minimum log

    // sin(π/2) = 1.0 → log value should be minimal (2, the smallest nonzero)
    #expect(entryQuarter == 2)  // Even index = positive

    // First entry should be larger (higher attenuation for near-zero sine)
    #expect(entry0 > entryQuarter)

    // Negative half mirrors positive but odd index
    let entryNegQuarter = sineTable[FM.sineEntries / 4 + FM.sineEntries / 2]
    #expect(entryNegQuarter == entryQuarter + 1)  // +1 for negative flag
  }

  @Test("Combined log table: entry 0 is maximum amplitude, decays monotonically")
  func combinedLogTableMonotonicity() {
    // combinedLogTable[0] = positive max, [1] = negative max
    let posMax = combinedLogTable[0]
    let negMax = combinedLogTable[1]
    #expect(posMax > 0)
    #expect(negMax < 0)
    #expect(posMax == -negMax)  // Symmetric

    // Even entries (positive) should decrease monotonically
    for i in stride(from: 0, to: FM.combinedLogEntries - 2, by: 2) {
      #expect(combinedLogTable[i] >= combinedLogTable[i + 2],
              "combinedLogTable[\(i)] should be >= combinedLogTable[\(i + 2)]")
    }

    // Last entries should be zero (fully attenuated)
    #expect(combinedLogTable[FM.combinedLogEntries - 2] == 0)
  }

  @Test("logToLin converts sine table entry to valid amplitude")
  func logToLinRoundTrip() {
    // sin(π/2) = 1.0 → sineTable[256] = 2 → combinedLogTable[2] should be close to max
    let sineIdx = FM.sineEntries / 4  // quarter period = peak
    let logVal = Int(sineTable[sineIdx])
    let linear = FMOp.logToLin(logVal)

    // At peak sine with zero EG attenuation, output should be near max
    #expect(linear > 4000, "Peak sine should produce large amplitude, got \(linear)")

    // Out of range returns zero
    #expect(FMOp.logToLin(FM.combinedLogEntries) == 0)
    #expect(FMOp.logToLin(FM.combinedLogEntries + 100) == 0)
  }

  @Test("logToLin clamps negative SSG-EG indexes preserving sign")
  func logToLinNegativeIndexClamps() {
    #expect(FMOp.logToLin(-2) == FMOp.logToLin(0))
    #expect(FMOp.logToLin(-1) == FMOp.logToLin(1))
  }

  @Test("SSG-EG inverted envelope cannot underflow log table")
  func ssgEGInvertedEnvelopeCalcDoesNotCrash() {
    var op = FMOp()
    op.ar = 63
    op.dr = 0
    op.sr = 0
    op.sl = 0
    op.rr = 0
    op.tl = 0
    op.tlLatch = 0
    op.ks = 0
    op.ssgType = 0x0C
    op.ssgOffset = 0
    op.ssgVector = -1
    op.egLevel = FM.ssgEGLimit
    op.egPhase = .sustain
    op.egUpdate()

    #expect(op.egOut < 0)
    _ = op.calc(0, ratio: 161)
  }

  // fmgen's EGCalc calls EGUpdate after every step in SSG-EG mode as well, so
  // the attenuation follows the envelope continuously rather than only when
  // the phase changes.
  @Test("SSG-EG envelope output tracks every EG step")
  func ssgEGOutputTracksEveryStep() {
    for ssgType: UInt32 in [0x08, 0x0A, 0x0C, 0x0E] {
      var op = FMOp()
      op.ar = 62  // instant attack, as SSG-EG patches normally use
      op.dr = 40
      op.sr = 40
      op.sl = 16
      op.rr = 30
      op.tl = 0
      op.tlLatch = 0
      op.ssgType = ssgType
      op.ssgPhase = -1
      op.shiftPhase(.attack, ratio: 161)
      op.egUpdate()

      var distinctOutputs = Set<Int>()
      for _ in 0..<200 {
        op.egCalc(ratio: 161)
        let expected = min(op.tlOut + op.egLevel * op.ssgVector + op.ssgOffset,
                           FM.egMaxLevel) << 3
        #expect(op.egOut == expected, "type \(ssgType)")
        distinctOutputs.insert(op.egOut)
      }
      // The envelope moves through many levels, not just phase endpoints.
      #expect(distinctOutputs.count > 20, "type \(ssgType)")
    }
  }

  @Test("Phase accumulator wraps correctly at 32-bit boundary")
  func phaseAccumulatorWraparound() {
    var op = FMOp()
    op.pgCount = UInt32.max - 10
    op.pgDiff = 20

    let before = op.pgCount
    let ret = op.pgCalc()
    #expect(ret == before)
    #expect(op.pgCount == 9)  // UInt32.max - 10 + 20 wraps to 9
  }

  @Test("SSG noise LFSR produces identical sequence at Int vs UInt32 width")
  func ssgNoiseLFSR32BitConsistency() {
    // Verify that the LFSR used in ssgNoiseTable produces identical
    // results whether computed with Int (64-bit) or UInt32 (32-bit)
    var noise64: Int = 14_321
    var noise32: UInt32 = 14_321

    for _ in 0..<10_000 {
      let bit64 = noise64 & 1
      let bit32 = noise32 & 1
      #expect(UInt32(bit64) == bit32)

      noise64 = (noise64 >> 1) | (((noise64 << 14) ^ (noise64 << 16)) & 0x10000)
      noise32 = (noise32 >> 1) | (((noise32 << 14) ^ (noise32 << 16)) & 0x10000)
    }
  }

  @Test("EG attack curve decreases level toward zero")
  func egAttackCurveDecreases() {
    var op = FMOp()
    op.ar = 30  // Fast attack
    op.dr = 0
    op.sr = 0
    op.sl = 0
    op.rr = 0
    op.tl = 0
    op.tlLatch = 0
    op.ks = 0
    op.paramChanged = true

    let ratio: UInt32 = 161  // Typical ratio at 44100Hz
    op.doKeyOn(ratio: ratio)

    #expect(op.egPhase == .attack)
    let initialLevel = op.egLevel

    // Run several EG steps — level should decrease (attack moves toward 0)
    for _ in 0..<1000 {
      op.egStep(ratio: ratio)
    }

    #expect(op.egLevel < initialLevel, "EG level should decrease during attack")
  }

  @Test("EG release increases level toward egBottom")
  func egReleaseCurveIncreases() {
    var op = FMOp()
    op.ar = 31  // Instant attack
    op.dr = 0
    op.sr = 0
    op.sl = 0
    op.rr = 8  // Moderate release
    op.tl = 0
    op.tlLatch = 0
    op.ks = 0
    op.paramChanged = true

    let ratio: UInt32 = 161
    op.doKeyOn(ratio: ratio)

    // Run attack to completion
    for _ in 0..<500 {
      op.egStep(ratio: ratio)
    }

    op.doKeyOff(ratio: ratio)
    #expect(op.egPhase == .release)
    let levelAtRelease = op.egLevel

    // Run release — level should increase toward FM.egBottom
    for _ in 0..<5000 {
      op.egStep(ratio: ratio)
    }

    #expect(op.egLevel > levelAtRelease, "EG level should increase during release")
  }

  @Test("pgDiff intermediate calculation stays safe for extreme parameters")
  func pgDiffExtremParameterSafety() {
    var op = FMOp()
    // Maximum possible values
    op.dp = (2047) << 7   // fnum=2047, block=7
    op.bn = 31            // max block/note
    op.detune = 3 * 32    // DT1=3 (max positive)
    op.detune2 = 3        // DT2=3 (max)
    op.multiple = 15      // MUL=15 (max)
    op.ks = 3
    op.tl = 0
    op.tlLatch = 0
    op.paramChanged = true

    let synth = FMSynthesizer()
    op.prepare(ratio: synth.ratio, multable: synth.multable)

    // Should not crash and pgDiff should be a valid UInt32
    #expect(op.pgDiff > 0)
  }

  @Test("FM operator output is bounded within safe range")
  func fmOperatorOutputBounded() {
    var ch = FMCh()

    // Set up a maximum-volume sine tone
    ch.op[0].ar = 31
    ch.op[0].tl = 0
    ch.op[0].tlLatch = 0
    ch.op[0].paramChanged = true
    ch.algo = 7  // All carriers
    ch.fb = FM.noFeedback

    let synth = FMSynthesizer()
    let ratio = synth.ratio

    // Set a frequency
    ch.setFNum((440 << 11) | 1200)

    ch.op[0].doKeyOn(ratio: ratio)
    ch.op[1].doKeyOn(ratio: ratio)
    ch.op[2].doKeyOn(ratio: ratio)
    ch.op[3].doKeyOn(ratio: ratio)

    // Generate samples and verify they're bounded
    var maxSample = 0
    for _ in 0..<1000 {
      for i in 0..<4 { ch.op[i].prepare(ratio: ratio, multable: synth.multable) }
      let sample = ch.calc(ratio: ratio)
      maxSample = max(maxSample, abs(sample))
    }

    // FM output should be nonzero and bounded
    #expect(maxSample > 0, "FM should produce non-zero output")
    // Each operator's max output is combinedLogTable[0] ≈ 8192
    // With 4 carriers in algo 7, max theoretical is ~32768
    #expect(maxSample < 50000, "FM output should be bounded, got \(maxSample)")
  }

  @Test("ADPCM clamp operates correctly at 16-bit boundaries")
  func adpcmClampBoundaries() {
    #expect(YM2608.storeSample16(0, 0) == 0)
    #expect(YM2608.storeSample16(32767, 0) == 32767)
    #expect(YM2608.storeSample16(32767, 1) == 32767)  // Saturates
    #expect(YM2608.storeSample16(-32768, 0) == -32768)
    #expect(YM2608.storeSample16(-32768, -1) == -32768)  // Saturates
    #expect(YM2608.storeSample16(16384, 16383) == 32767)  // Saturates at max
    #expect(YM2608.storeSample16(-16384, -16385) == -32768)  // Saturates at min
  }

  @Test("PM waveform table is triangular and bounded")
  func pmWaveformTableShape() {
    // Phase 0 (index 0): should be 0x80 (DC offset start)
    #expect(pmWaveformTable[0] == 0x80)

    // Phase π/2 (index 64): should be peak
    let peak = pmWaveformTable[0x3F]  // Just before 0x40
    #expect(peak > pmWaveformTable[0])

    // Phase π (index 128): near minimum
    let trough = pmWaveformTable[0x80]
    #expect(trough < pmWaveformTable[0])

    // All entries should be in valid range [0, 255]
    for (i, v) in pmWaveformTable.enumerated() {
      #expect(v >= 0 && v <= 255, "pmWaveformTable[\(i)] = \(v) out of range")
    }
  }

  @Test("AM waveform table is sawtooth-like and bounded")
  func amWaveformTableShape() {
    // First entry should be near maximum
    #expect(amWaveformTable[0] > 200)

    // Entry at 128 should be near zero (trough of sawtooth)
    #expect(amWaveformTable[0x80] == 0)

    // All entries should be non-negative and bounded
    for (i, v) in amWaveformTable.enumerated() {
      #expect(v >= 0 && v <= 255, "amWaveformTable[\(i)] = \(v) out of range")
    }

    // Values should be multiples of 4 (the & ~3 mask)
    for (i, v) in amWaveformTable.enumerated() {
      #expect(v & 3 == 0, "amWaveformTable[\(i)] = \(v) should be multiple of 4")
    }
  }

  @Test("Feedback shift table maps correctly")
  func feedbackShiftTableValues() {
    #expect(feedbackShiftTable[0] == FM.noFeedback)  // fb=0 → no feedback (shift 31)
    #expect(feedbackShiftTable[1] == 7)   // fb=1 → shift 7 (least feedback)
    #expect(feedbackShiftTable[7] == 1)   // fb=7 → shift 1 (most feedback)

    // All entries should be valid shift amounts
    for v in feedbackShiftTable {
      #expect(v >= 1 && v <= 31)
    }
  }

  @Test("Total level table is monotonically decreasing for positive entries")
  func totalLevelTableMonotonicity() {
    // Entries at FM.tlOffset+0 through FM.tlOffset+FM.tlEntries-1
    for i in 0..<(FM.tlEntries - 1) {
      let cur = totalLevelTable[FM.tlOffset + i]
      let next = totalLevelTable[FM.tlOffset + i + 1]
      #expect(cur >= next,
              "totalLevelTable[\(i)] = \(cur) should be >= totalLevelTable[\(i+1)] = \(next)")
    }
  }

  // MARK: - Prescaler / Ratio / Timing Tests

  @Test("FM ratio is exactly 1.0: one step per chip sample")
  func fmRatioValue() {
    // OPNA clock = 3,993,624 Hz. FM rate = clock / 72 = 55,467 Hz, which is
    // also the rate samples are generated at.
    let synth = FMSynthesizer()
    #expect(synth.ratio == 1 << FM.ratioBits)
  }

  @Test("FM multable entry MUL=1,DT2=0 equals 2 × ratio")
  func multableBasicEntry() {
    // MUL=1: multiplier = 1*2 = 2
    // DT2=0: dt2Multiplier[0] = 1.0
    // multable[0][1] = UInt32(Float(2) * Float(ratio) * 1.0)
    let synth = FMSynthesizer()
    let expected = UInt32(2 * synth.ratio)
    #expect(synth.multable[0][1] == expected)
  }

  @Test("FM multable MUL=0 uses multiplier 1 (half-frequency)")
  func multableMulZero() {
    let synth = FMSynthesizer()
    let mulZero = synth.multable[0][0]   // MUL=0 → multiplier=1
    let mulOne = synth.multable[0][1]    // MUL=1 → multiplier=2
    #expect(mulZero * 2 == mulOne, "MUL=0 should be half of MUL=1")
  }

  @Test("FM multable DT2 increases with index")
  func multableDT2Ordering() {
    let synth = FMSynthesizer()
    // Same MUL, increasing DT2 should increase multable value
    // dt2Multiplier = [1.0, 1.414, 1.581, 1.732]
    for mul in 1..<16 {
      for dt2 in 0..<3 {
        #expect(synth.multable[dt2][mul] < synth.multable[dt2 + 1][mul],
                "DT2=\(dt2) should be < DT2=\(dt2+1) at MUL=\(mul)")
      }
    }
  }

  @Test("pgDiff is deterministic and nonzero for extreme parameters")
  func pgDiffExtremeParameters() {
    // Verify that extreme fnum/block/DT/MUL produces a consistent, nonzero pgDiff
    // and that calling prepare() twice with same params gives same result
    let synth = FMSynthesizer()

    func makeExtremeOp() -> FMOp {
      var op = FMOp()
      op.dp = (2047) << 7   // Max fnum, max block
      op.bn = 28            // High block/note
      op.detune = 2 * 32    // DT1=2
      op.detune2 = 3        // DT2=3 (max)
      op.multiple = 15      // MUL=15 (max)
      op.ks = 0
      op.tl = 0; op.tlLatch = 0
      op.paramChanged = true
      op.prepare(ratio: synth.ratio, multable: synth.multable)
      return op
    }

    let op1 = makeExtremeOp()
    let op2 = makeExtremeOp()

    #expect(op1.pgDiff > 0, "pgDiff should be nonzero")
    #expect(op1.pgDiff == op2.pgDiff, "pgDiff should be deterministic")
  }

  @Test("pgDiff increases with F-Number (pitch proportional to frequency)")
  func pgDiffProportionalToFnum() {
    let synth = FMSynthesizer()

    var opLow = FMOp()
    opLow.multiple = 1; opLow.detune2 = 0
    opLow.paramChanged = true
    opLow.setFNum((4 << 11) | 500)  // block=4, fnum=500
    opLow.prepare(ratio: synth.ratio, multable: synth.multable)

    var opHigh = FMOp()
    opHigh.multiple = 1; opHigh.detune2 = 0
    opHigh.paramChanged = true
    opHigh.setFNum((4 << 11) | 1000)  // block=4, fnum=1000
    opHigh.prepare(ratio: synth.ratio, multable: synth.multable)

    // Higher fnum → higher pgDiff (faster phase accumulation = higher pitch)
    #expect(opHigh.pgDiff > opLow.pgDiff,
            "Higher F-Number should produce higher pgDiff: \(opHigh.pgDiff) vs \(opLow.pgDiff)")

    // Ratio should be approximately 2:1 (linear with fnum)
    let ratio = Double(opHigh.pgDiff) / Double(opLow.pgDiff)
    #expect(ratio > 1.8 && ratio < 2.2,
            "pgDiff ratio should be ~2.0 for 2x fnum, got \(ratio)")
  }

  @Test("Timer A period scales correctly with clock mode")
  func timerAPeriodScaling() {
    let ym = YM2608()
    ym.reset()

    // At 8MHz: timerATStatesPerTick = 72 * 2 = 144
    #expect(ym.timerATStatesPerTick == 144)
    #expect(ym.fmTStatesPerSample == 144)

    // At 4MHz: timerATStatesPerTick = 72 * 1 = 72
    ym.clock8MHz = false
    #expect(ym.timerATStatesPerTick == 72)
    #expect(ym.fmTStatesPerSample == 72)
  }

  @Test("FM sample rate is approximately 55467 Hz from OPNA clock")
  func fmSampleRate() {
    // OPNA clock = 3,993,624 Hz
    // FM rate = OPNA / 72 = 55,467 Hz (integer division)
    let opnaClock = 3_993_624
    let fmRate = opnaClock / 72
    #expect(fmRate == 55_467)

    // This is the rate at which generateSample() is called internally.
    // SampleRateConverter takes the mix to 44100 Hz.
    #expect(YM2608.synthesisRate == fmRate)
  }

  @Test("Bresenham audio accumulator produces correct sample count")
  func bresenhamSampleRate() {
    let ym = YM2608()
    ym.reset()
    ym.clock8MHz = true

    // Run for exactly 1 second worth of T-states (8MHz CPU)
    let cpuHz = YM2608.baseCpuClockHz8MHz  // 7,987,248
    ym.tick(tStates: cpuHz)

    // Should produce approximately 44100 samples (L+R interleaved = 88200 floats)
    let samplePairs = ym.audioBuffer.count / 2
    // Allow ±2 sample tolerance for Bresenham rounding
    #expect(abs(samplePairs - 44100) <= 2,
            "Expected ~44100 sample pairs in 1 second, got \(samplePairs)")
  }

  @Test("SSG clock divider is correct for both clock modes")
  func ssgClockDivider() {
    let ym = YM2608()
    // 8MHz: 16 OPNA clocks × 2 = 32 T-states per SSG tick
    ym.clock8MHz = true
    #expect(ym.ssgDivider == 32)

    // 4MHz: 16 OPNA clocks × 1 = 16 T-states per SSG tick
    ym.clock8MHz = false
    #expect(ym.ssgDivider == 16)
  }

  @Test("FM output amplitude is consistent between single and multi-frame generation")
  func fmOutputConsistencyAcrossFrames() {
    // This tests that ratio/prescaler is applied consistently
    // by comparing output from a single long tick vs many short ticks
    let ym1 = YM2608()
    ym1.reset()
    let ym2 = YM2608()
    ym2.reset()

    // Set up identical FM tone on both
    for ym in [ym1, ym2] {
      ym.writeAddr(0xA4); ym.writeData((4 << 3) | 0x01)  // block=4
      ym.writeAddr(0xA0); ym.writeData(0x80)              // fnum
      ym.writeAddr(0x30); ym.writeData(0x01)              // MUL=1
      ym.writeAddr(0x40); ym.writeData(0x00)              // TL=0
      ym.writeAddr(0x50); ym.writeData(0x1F)              // AR=31
      ym.writeAddr(0x60); ym.writeData(0x00)              // DR=0
      ym.writeAddr(0x70); ym.writeData(0x00)              // SR=0
      ym.writeAddr(0x80); ym.writeData(0x0F)              // RR=15
      ym.writeAddr(0xB0); ym.writeData(0x07)              // algo=7
      ym.writeAddr(0x28); ym.writeData(0xF0)              // key on all
    }

    // ym1: one big tick
    ym1.tick(tStates: 144 * 100)
    // ym2: many small ticks (same total)
    for _ in 0..<100 { ym2.tick(tStates: 144) }

    // Both should have the same number of samples
    #expect(ym1.audioBuffer.count == ym2.audioBuffer.count,
            "Sample counts should match: \(ym1.audioBuffer.count) vs \(ym2.audioBuffer.count)")

    // And the same sample values (deterministic)
    if ym1.audioBuffer.count == ym2.audioBuffer.count {
      for i in 0..<ym1.audioBuffer.count {
        #expect(ym1.audioBuffer[i] == ym2.audioBuffer[i],
                "Sample \(i) differs: \(ym1.audioBuffer[i]) vs \(ym2.audioBuffer[i])")
      }
    }
  }
}
