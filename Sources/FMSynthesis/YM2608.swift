/// YM2608 (OPNA) behavioral model.
///
/// Ports:
///   0x44: SSG + FM ch1-3 address write / status read
///   0x45: SSG + FM ch1-3 data read/write
///   0x46: ADPCM + FM ch4-6 address write / extended status read
///   0x47: ADPCM + FM ch4-6 data read/write
///
/// Timer A: 10-bit, Timer B: 8-bit.
/// Timer overflow generates interrupt on i8214 Level 4 (Sound).
///
/// FM synthesis delegated to FMSynthesizer (fmgen port).
/// SSG: 3 channels (PSG-compatible).
package final class YM2608 {

  package struct DebugOutputMask: OptionSet, Sendable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) {
      self.rawValue = rawValue
    }

    package static let fm = DebugOutputMask(rawValue: 1 << 0)
    package static let ssg = DebugOutputMask(rawValue: 1 << 1)
    package static let adpcm = DebugOutputMask(rawValue: 1 << 2)
    package static let rhythm = DebugOutputMask(rawValue: 1 << 3)
    package static let all: DebugOutputMask = [.fm, .ssg, .adpcm, .rhythm]
  }

  /// Per-channel mute mask for debug use.
  ///
  /// Applied once per channel before the audio contribution is added to the mix.
  /// The hot-path cost is one branch per channel — well within branch-predictor
  /// range. Intentionally NOT persisted to `UserDefaults`; resets on restart.
  package struct DebugChannelMask: Sendable, Hashable {
    /// 1 bit per FM channel (bits 0-5). 1 = unmuted, 0 = muted.
    package var fm: UInt8 = 0x3F
    /// 1 bit per SSG channel (bits 0-2). 1 = unmuted, 0 = muted.
    package var ssg: UInt8 = 0x07
    /// 1 bit per Rhythm instrument (bits 0-5). 1 = unmuted, 0 = muted.
    package var rhythm: UInt8 = 0x3F
    /// ADPCM mute flag.
    package var adpcm: Bool = true

    package static let all = DebugChannelMask()

    package init(fm: UInt8 = 0x3F, ssg: UInt8 = 0x07, rhythm: UInt8 = 0x3F, adpcm: Bool = true) {
      self.fm = fm; self.ssg = ssg; self.rhythm = rhythm; self.adpcm = adpcm
    }
  }

  // MARK: - Register Banks

  /// SSG + FM ch1-3 registers (256 entries)
  package var registers: [UInt8] = Array(repeating: 0x00, count: 256)

  /// ADPCM + FM ch4-6 registers (256 entries)
  package var extRegisters: [UInt8] = Array(repeating: 0x00, count: 256)

  /// Currently selected address for port 0x44/0x45
  package var selectedAddr: UInt8 = 0

  /// Currently selected address for port 0x46/0x47
  package var selectedExtAddr: UInt8 = 0

  // MARK: - Timer State

  /// Timer A period (10-bit, registers 0x24-0x25)
  package var timerAValue: UInt16 = 0

  /// Timer B period (8-bit, register 0x26)
  package var timerBValue: UInt8 = 0

  /// Timer A counter (counts up toward overflow)
  package var timerACounter: Int = 0

  /// Timer B counter
  package var timerBCounter: Int = 0

  /// Timer A running
  package var timerAEnabled: Bool = false

  /// CSM has keyed channel 3 on and the sample that ends the pulse is due.
  var csmPulseActive = false
  /// Channel 3 operators keyed on through reg 0x28 (bit 0 = operator 1).
  var ch3KeyMask: UInt8 = 0

  /// Timer B running
  package var timerBEnabled: Bool = false

  /// Timer A overflow flag
  package var timerAOverflow: Bool = false

  /// Timer B overflow flag
  package var timerBOverflow: Bool = false

  /// Timer A interrupt enable
  package var timerAIRQEnable: Bool = false

  /// Timer B interrupt enable
  package var timerBIRQEnable: Bool = false

  /// Status mask for extended status register (fmgen stmask).
  /// Controls which ADPCM status bits are visible in readExtStatus().
  /// Initial value ~0x1C = 0xE3: bits 2,3,4 (EOS, BRDY, ZERO) masked.
  package var statusMask: UInt8 = 0xE3

  /// IRQ control register (reg 0x29). Low bits gate timer/ADPCM IRQ output.
  package var irqControl: UInt8 = 0x1F

  /// Current state of the OPNA IRQ output line.
  package var irqAsserted: Bool = false

  /// Current IRQ output level after timer/ADPCM masking.
  package var irqLineActive: Bool { irqAsserted }

  /// OPNA status busy flag hold time after each data-port write.
  package var busyStatusCounter: Int = 0

  // MARK: - Clock Mode

  /// CPU clock mode: true = 8MHz, false = 4MHz.
  /// OPNA clock is always 3,993,624 Hz (master / 8).
  /// In 8MHz mode, CPU clock = 2× OPNA clock, so OPNA timers
  /// need 2× the T-states per tick.
  package var clock8MHz: Bool = true {
    didSet {
      cpuClockHz = clock8MHz ? Self.cpuClockHz8MHz : Self.cpuClockHz4MHz
    }
  }

  /// OPNA-to-CPU clock ratio (2 at 8MHz, 1 at 4MHz)
  private var clockRatio: Int { clock8MHz ? 2 : 1 }

  // MARK: - Timer Constants

  /// Timer A: 72 OPNA clocks × clockRatio CPU T-states per tick
  var timerATStatesPerTick: Int { fmTStatesPerSample }

  /// Timer B: 1152 OPNA clocks × clockRatio CPU T-states per tick
  var timerBTStatesPerTick: Int { 16 * fmTStatesPerSample }

  /// FM sample period in machine T-states or standalone master-clock ticks.
  package var fmTStatesPerSample: Int {
    if let prescale = standaloneOPNPrescale { return 12 * prescale }
    return 72 * clockRatio
  }

  /// SSG clock divider: OPNA/4 prescaler × /4 internal = 16 OPNA clocks × clockRatio
  var ssgDivider: Int { 16 * clockRatio }

  // MARK: - FM Synthesizer

  /// fmgen-based FM synthesis engine
  package let fmSynth: FMSynthesizer = FMSynthesizer()

  /// FM sample counter (FM runs at OPNA clock / 72)
  package var fmSampleCounter: Int = 0

  /// Cached F-Number values for channels 1-6, combined as fmgen expects.
  package var fmFNumMain: [UInt32] = Array(repeating: 0, count: 6)

  /// Channel 3 special mode F-Number values for operators 1-3.
  package var fmFNum3: [UInt32] = Array(repeating: 0, count: 3)

  // MARK: - SSG (PSG) State

  /// SSG channel tone periods (12-bit, channels A/B/C)
  package var ssgTonePeriod: [UInt16] = [0, 0, 0]

  /// SSG channel tone counters
  package var ssgToneCounter: [Int] = [0, 0, 0]

  /// SSG channel tone output state (true = high)
  package var ssgToneOutput: [Bool] = [true, true, true]

  /// SSG channel volumes (4-bit, 0-15). Bit 4 = envelope mode.
  package var ssgVolume: [UInt8] = [0, 0, 0]

  /// SSG noise period (5-bit)
  package var ssgNoisePeriod: UInt8 = 0

  /// SSG noise counter
  package var ssgNoiseCounter: Int = 0

  /// SSG noise LFSR (17-bit)
  package var ssgNoiseLFSR: UInt32 = 14321

  /// SSG noise output
  package var ssgNoiseOutput: Bool = true

  /// SSG mixer register (R7): tone/noise enable per channel
  package var ssgMixer: UInt8 = 0xFF  // All disabled by default

  /// SSG envelope period (16-bit)
  package var ssgEnvPeriod: UInt16 = 0

  /// SSG envelope counter
  package var ssgEnvCounter: Int = 0

  /// SSG envelope shape
  package var ssgEnvShape: UInt8 = 0

  /// SSG envelope position (0-63, 32 steps per half-cycle for 32-level volume)
  package var ssgEnvPosition: Int = 0  // written from tests

  /// SSG envelope holding
  package var ssgEnvHolding: Bool = false

  /// SSG clock divider (static, used as default only)
  package static let ssgClockDividerDefault = 32

  private static let ssgToneShift = 24
  private static let ssgEnvShift = 22
  private static let ssgNoiseShift = 14
  private static let ssgOversamplingShift = 2
  private static let ssgOversamplingCount = 1 << ssgOversamplingShift
  private static let ssgNoiseTableSize = 1 << 11
  private static let ssgClockHz = 3_993_624 / 4
  private static let ssgTonePeriodBase: UInt32 = {
    let scale = Int64(1 << ssgToneShift) / 4
    return UInt32(scale * Int64(ssgClockHz) / Int64(synthesisRate))
  }()
  private static let ssgEnvelopePeriodBase: UInt32 = {
    let scale = Int64(1 << ssgEnvShift) / 4
    return UInt32(scale * Int64(ssgClockHz) / Int64(synthesisRate))
  }()
  private static let ssgNoisePeriodBase: UInt32 = {
    let scale = Int64(1 << ssgNoiseShift) / 4
    return UInt32(scale * Int64(ssgClockHz) / Int64(synthesisRate))
  }()
  private static let ssgToneStepLimit = UInt32(1 << ssgToneShift)
  private static let ssgEnvelopeWrap = UInt32(1 << (ssgEnvShift + 6 + ssgOversamplingShift))
  private static let ssgEnvelopeHoldBit = UInt32(1 << (ssgEnvShift + 5 + ssgOversamplingShift))

  package var ssgTonePhase: [UInt32] = [0, 0, 0]
  package var ssgToneStep: [UInt32] = Array(repeating: YM2608.ssgTonePeriodBase, count: 3)
  package var ssgNoisePhase: UInt32 = 0
  package var ssgNoiseStep: UInt32 = YM2608.ssgNoisePeriodBase
  package var ssgEnvelopePhase: UInt32 = 0
  package var ssgEnvelopeStep: UInt32 = YM2608.ssgEnvelopePeriodBase * 2
  package var ssgOutputLevel: [Int] = [0, 0, 0]

  // MARK: - ADPCM State

  /// ADPCM start address (register 0x02-0x03, raw 16-bit register pair)
  package var adpcmStartAddr: UInt32 = 0

  /// ADPCM stop address (register 0x04-0x05, in 32-byte units)
  package var adpcmStopAddr: UInt32 = 0

  /// ADPCM playback active
  package var adpcmPlaying: Bool = false

  /// ADPCM decoded sample (fmgen adpcmx, range -32768 to 32767)
  package var adpcmAccum: Int = 0

  /// ADPCM step size (fmgen adpcmd, range 127-24576)
  package var adpcmStepSize: Int = 127

  /// ADPCM delta-N (playback rate register 0x09-0x0A)
  package var adpcmDeltaN: UInt16 = 0

  /// ADPCM total level (register 0x0B): 0=silence, 255=max volume (fmgen adpcmlevel)
  package var adpcmTotalLevel: UInt8 = 0

  /// ADPCM rate accumulator for variable-rate playback
  package var adpcmRateAccum: UInt32 = 0

  /// ADPCM output sample (in fmgen integer domain, ±32636 max)
  package var adpcmOutputSample: Float = 0

  /// ADPCM playback phase (fmgen adplc, 13-bit domain).
  package var adpcmPlaybackCounter: Int = 0

  /// ADPCM playback step per FM sample (fmgen adpld, 13-bit domain).
  package var adpcmPlaybackDelta: Int = 32

  /// Last scaled ADPCM sample (fmgen adpcmout).
  package var adpcmDecodedOutput: Int = 0

  /// Previous and current interpolated ADPCM outputs (fmgen apout0/apout1).
  package var adpcmOutputStage0: Int = 0
  package var adpcmOutputStage1: Int = 0

  /// ADPCM control register 1 (ext reg 0x00, fmgen control1)
  package var adpcmControl1: UInt8 = 0

  /// ADPCM control register 2 (ext reg 0x01, fmgen control2)
  /// bit 7 = Left enable, bit 6 = Right enable, bit 1 = 8-bit RAM layout
  package var adpcmControl2: UInt8 = 0xC0

  /// ADPCM status flags (bit 2 = EOS, managed separately from timer flags)
  package var adpcmStatusFlags: UInt8 = 0

  /// ADPCM memory address (fmgen memaddr, in shifted << 6 address space)
  package var adpcmMemAddr: UInt32 = 0

  /// ADPCM limit address (fmgen limitaddr, default 0x3FFFFF)
  package var adpcmLimitAddr: UInt32 = 0x3FFFFF

  /// ADPCM RAM (256KB, for ADPCM-B data storage)
  package var adpcmRAM: [UInt8] = Array(repeating: 0, count: 0x40000)

  /// ADPCM RAM read pipeline (fmgen adpcmreadbuf, low and high byte). Reg 0x08
  /// reads in memory-read mode return `adpcmReadBuffer`, shift the prefetched
  /// byte into it and fetch the next one, so the first two reads after
  /// entering the mode are dummies, as on the chip.
  package var adpcmReadBuffer: UInt8 = 0
  package var adpcmReadPrefetch: UInt8 = 0

  private var adpcmUsesEightBitRAMLayout: Bool {
    (adpcmControl2 & 0x02) != 0
  }

  /// Synthesis from data the CPU writes to reg 0x08: control 1 with START = 1,
  /// REC = 0 and MEM = 0 (manual §5-2, "voice synthesis (CPU→OPNA)").
  ///
  /// The mode is read from `adpcmControl1`, so a save state needs no new
  /// field. While it runs, bit 0 of `adpcmMemAddr`, which addresses nothing
  /// here, says which nibble of the reg 0x08 byte comes next (0 = high).
  private var adpcmCPUFed: Bool {
    (adpcmControl1 & 0xE0) == 0x80
  }

  /// Yamaha ADPCM-B delta table (fmgen table1)
  private static let adpcmDeltaTable: [Int] = [
    1, 3, 5, 7, 9, 11, 13, 15, -1, -3, -5, -7, -9, -11, -13, -15
  ]

  /// Yamaha ADPCM-B step adjustment table (fmgen table2)
  private static let adpcmStepAdjTable: [Int] = [
    57, 57, 57, 57, 77, 102, 128, 153, 57, 57, 57, 57, 77, 102, 128, 153
  ]

  // MARK: - Audio Output

  /// Audio sample buffer (interleaved stereo, Float32, -1.0 to 1.0).
  /// Format: [L, R, L, R, ...]. Accumulated during tick(), consumed by audio output.
  package var audioBuffer: [Float] = []

  /// When false, `tick` skips synthesis and mixing and appends nothing to
  /// the output buffers. Timers, busy status and ADPCM playback (whose EOS
  /// flag programs poll) keep running, so the CPU sees no difference. For
  /// headless runs, where the samples would only be thrown away.
  package var audioOutputEnabled: Bool = true {
    didSet {
      if audioOutputEnabled && !oldValue { resetRateConverter() }
    }
  }

  /// Another stereo source mixed into the output, one sample per output
  /// frame at 44.1kHz: the CD-ROM drive's audio. It is taken only while
  /// output is enabled. It is not part of the chip, so the immersive output
  /// gives it a buffer of its own, `cdSpatialBuffer`.
  package var externalSampleSource: (() -> (left: Int16, right: Int16))?

  /// A speaker-line source outside the chip, sampled once per synthesis
  /// sample (`synthesisRate`): the PCG-8800's 8253 voices, as a level from 0
  /// to 1. Mixed like BEEP.
  package var speakerLevelSource: (() -> Double)?

  /// Full-scale amplitude of `speakerLevelSource`, as a fraction of full
  /// scale — BEEP's level, so one voice is a third of a BEEP.
  /// TODO: the PCG-8800's loudness against the YM2608 has not been measured.
  static let speakerSourceLevel: Float = 0.15

  /// How loud the external source is against the chip: CD audio is mastered
  /// near full scale, the chip's output is not.
  /// TODO: the real line-level balance has not been measured.
  static let externalSampleShift = 1

  // MARK: - Immersive Audio Output

  /// When true, per-channel stereo buffers are populated alongside audioBuffer.
  package var immersiveOutputEnabled: Bool = false

  /// Per-channel stereo audio buffers (interleaved [L, R, L, R, ...], Float32).
  /// Only populated when immersiveOutputEnabled is true.
  /// Original L/R panning from hardware registers is preserved.
  /// BEEP is included in fmSpatialBuffer.
  package var fmSpatialBuffer: [Float] = []
  package var ssgSpatialBuffer: [Float] = []
  package var adpcmSpatialBuffer: [Float] = []
  package var rhythmSpatialBuffer: [Float] = []
  /// The external source (CD audio) alone, at the level it has in the mix.
  package var cdSpatialBuffer: [Float] = []

  /// Let samples pass -1...1 instead of clipping there. See
  /// `PC88.unclampedAudioEnabled`.
  package var unclampedAudioEnabled: Bool = false

  // MARK: - CD Mix Post Processing

  /// Output low-pass + stereo reverb, modelled on 1980s game-music CD mixes.
  /// Off by default: this is taste, not hardware accuracy — see
  /// `AudioPostProcessor` for how the parameters were derived and why.
  ///
  /// The delay lines are not part of the save state; toggling or loading a
  /// state clears them.
  package var cdMixEnabled: Bool = false {
    didSet {
      guard cdMixEnabled != oldValue else { return }
      // This setter runs on the main actor (the settings UI), but the delay
      // lines are owned by the sample loop on the Metal draw thread — zeroing
      // them here would race it. Request the clear and let the loop perform
      // it. A torn `Bool` is benign, the same way `pseudoStereoEnabled` is.
      postProcessorResetRequested = true
    }
  }

  /// Set from the UI thread, consumed by the sample loop. See `cdMixEnabled`.
  private var postProcessorResetRequested = false

  /// Post processor for the main stereo mix (low-pass + reverb).
  private var postProcessor = AudioPostProcessor()

  /// Per-source post processors for the immersive path. Reverb is suppressed
  /// there (each source drives its own spatial node, so a shared reverb bus
  /// has nowhere to sit) — these apply the low-pass only, so immersive output
  /// keeps the same tonal balance as the standard mix.
  private var spatialPostProcessors = [AudioPostProcessor](repeating: AudioPostProcessor(), count: 4)

  /// Clear the low-pass and reverb delay lines. Internal so the save-state
  /// deserializer can drop the tail from the pre-load scene.
  func resetPostProcessors() {
    postProcessor.reset()
    for i in spatialPostProcessors.indices { spatialPostProcessors[i].reset() }
  }

  /// Debug-only output mask. Mutes final mix sources without affecting chip state.
  package var debugOutputMask: DebugOutputMask = .all

  /// Per-channel mute mask (debug only). Applied to individual FM/SSG/Rhythm/ADPCM
  /// channels. Survives `reset()` so the user's mute selection is not lost when
  /// the machine is reset from the debug window.
  package var debugChannelMask: DebugChannelMask = .all {
    didSet {
      fmSynth.channelMask = debugChannelMask.fm
      fmSynth.rhythmMask  = debugChannelMask.rhythm
    }
  }

  // MARK: - Debug activity state (read from debug UI; never written on hot path)

  /// 6-bit FM channel key-on mask (bit i = channel i has at least one operator active).
  /// Updated on FM key-on/key-off register writes; never touched by the sample-gen loop.
  package private(set) var fmKeyOnMask: UInt8 = 0

  /// Current rhythm instrument key-on state (6 bits).
  /// Mirrors FMSynthesizer.rhythmKey, which auto-clears bits as samples complete.
  package var rhythmKeyOn: UInt8 { fmSynth.rhythmKey }

  /// Pseudo-stereo: applies Haas effect to mono FM/SSG output for stereo widening.
  /// Only effective when no FM channel has been panned (i.e. YM2203-compatible output).
  package var pseudoStereoEnabled: Bool = false

  /// Set to true when any FM channel's pan register (0xB4) is written with non-center value.
  /// Once set, pseudo-stereo is suppressed until reset — for SSG as well as FM: a program
  /// that places its FM channels itself authored a stereo image, and widening the SSG
  /// underneath it would fight that image rather than complement it.
  ///
  /// Tracked unconditionally, not only while `pseudoStereoEnabled` is set, so that
  /// enabling pseudo-stereo mid-tune still sees the pans the program wrote earlier.
  package private(set) var fmPanDetected: Bool = false
  package var chorusFM = ChorusEffect()                    // L=dry, R=delayed
  package var chorusSSG = ChorusEffect(delayLeft: true)    // L=delayed, R=dry

  /// Rebuild `fmPanDetected` from the current channel pans. Used after a save
  /// state load, where the latch itself is not stored but the pans are.
  package func refreshPanDetection() {
    fmPanDetected = (0..<6).contains { !(fmSynth.ch[$0].panLeft && fmSynth.ch[$0].panRight) }
  }

  /// Output sample rate in Hz: `audioBuffer` and the immersive buffers.
  package static let sampleRate = 44100

  /// Rate in Hz at which every sound source is generated: the chip's own FM
  /// sample rate, φM / 144. `SampleRateConverter` takes it to `sampleRate`.
  package static let synthesisRate = 3_993_624 / 72

  /// CPU clock rate (Hz) — used for drift-free audio sample timing.
  /// OPNA clock = 3,993,624 Hz; CPU = OPNA × clockRatio.
  private static let cpuClockHz8MHz = 3_993_624 * 2  // 7,987,248
  private static let cpuClockHz4MHz = 3_993_624

  /// Current CPU clock rate for audio sample timing.
  /// AudioOutput adjusts this adaptively to match hardware playback rate.
  package var cpuClockHz: Int = cpuClockHz8MHz

  /// Base CPU clock rate (before adaptive adjustment)
  package static let baseCpuClockHz8MHz = cpuClockHz8MHz
  package static let baseCpuClockHz4MHz = cpuClockHz4MHz

  /// OPNA master clock φM (7.987 MHz on the PC-8801), in which the manual
  /// gives the busy waits.
  private static let masterClockHz = 3_993_624 * 2

  /// Bresenham accumulator for drift-free audio sample generation.
  /// Accumulates tStates × synthesisRate; emits sample when >= cpuClockHz.
  package var audioSampleAccum: Int = 0

  /// Takes the mix, and the immersive stems when they are on, from
  /// `synthesisRate` to `sampleRate`. Like the other delay lines it is not
  /// part of the save state.
  private var rateConverter = SampleRateConverter(pairs: 5)

  /// Pairs in `rateConverter`.
  private enum ConverterPair {
    static let mix = 0
    static let fm = 1
    static let ssg = 2
    static let adpcm = 3
    static let rhythm = 4
    static let stems = 1...4
  }

  /// Whether the last sample wrote the stem pairs of `rateConverter`.
  private var convertingStems = false

  /// Drop the samples inside the rate converter. Internal so the save-state
  /// deserializer can drop those of the pre-load scene.
  func resetRateConverter() {
    rateConverter.reset()
  }

  /// The largest output value: a full-scale 16-bit sample. The rate
  /// converter's ringing can carry a clipped mix past it.
  private static let outputMax = Float(FM.sampleMax) / FM.sampleScale

  // MARK: - BEEP

  /// BEEP on flag (port 0x40 bit 5: 2400Hz square wave)
  package var beepOn: Bool = false

  /// CMD SING flag (port 0x40 bit 7: DC level for N-BASIC BEEP command)
  package var singSignal: Bool = false

  /// BEEP 2400Hz oscillator phase (0.0 ..< 1.0)
  package var beepPhase: Double = 0.0

  /// BEEP frequency in Hz
  private static let beepFrequency: Double = 2400.0

  /// BEEP mix level (amplitude as fraction of full scale)
  private static let beepLevel: Float = 0.15

  /// A port 0x40 write that changed BEEP or SING, waiting for synthesis to
  /// reach the moment it was made.
  private struct BeepPortChange {
    var tState: UInt64
    var beep: Bool
    var sing: Bool
  }

  /// Machine T-state that synthesis has reached. `syncBeepClock(to:)` anchors
  /// it to the machine's clock; only `tick(tStates:)` advances it.
  private var beepClock: UInt64 = 0

  /// BEEP/SING changes written ahead of synthesis, oldest first.
  private var pendingBeepChanges: [BeepPortChange] = []

  /// Upper bound on `pendingBeepChanges`: if nothing ticks the chip, the oldest
  /// change is applied rather than letting the queue grow without limit.
  private static let maxPendingBeepChanges = 4096

  /// BEEP/SING state as last written, including changes still queued.
  private var latestBeepWrite = (beep: false, sing: false)

  /// Time within the synthesis sample being built, in Bresenham units
  /// (T-states × synthesis rate, as `audioSampleAccum`), for which SING was on.
  private var singUnits = 0

  /// As `singUnits`, for time with BEEP on and SING off.
  private var beepOnlyUnits = 0

  // MARK: - Interrupt Callback

  /// Called when timer overflow generates interrupt.
  package var onTimerIRQ: (() -> Void)?

  // MARK: - Init

  private var ssgToneBase = YM2608.ssgTonePeriodBase
  private var ssgNoiseBase = YM2608.ssgNoisePeriodBase
  private var ssgEnvelopeBase = YM2608.ssgEnvelopePeriodBase
  private var adpcmBase = YM2608.adpcmPlaybackBase
  private var standaloneOPNPrescale: Int?

  package init() {}

  /// Set the external master clock for standalone synthesis after reset.
  package func configureStandaloneClock(_ masterClock: Int, usesYM2203: Bool) {
    cpuClockHz = masterClock
    if usesYM2203 {
      setStandaloneOPNPrescale(6)
      return
    }

    let clock = masterClock / 2
    fmSynth.setRatio(clock: clock, rate: Self.synthesisRate)
    setStandaloneSSGClock(clock / 4)
    adpcmBase = Self.adpcmFixedPointUnit * (clock / 72) / Self.synthesisRate
    updateADPCMPlaybackDelta()
  }

  private func setStandaloneOPNPrescale(_ prescale: Int) {
    standaloneOPNPrescale = prescale
    // The shared FM engine divides its input clock by 72. OPN divides
    // the master clock by 12 times the selected prescale.
    fmSynth.setRatio(clock: cpuClockHz * (6 / prescale), rate: Self.synthesisRate)
    for channel in 0..<3 {
      for slot in 0..<4 { fmSynth.ch[channel].op[slot].paramChanged = true }
    }

    // The OPN SSG runs at master clock / 16, / 8 or / 4 internally.
    // The shared SSG input is four times that internal sample clock.
    let ssgDivider = prescale == 6 ? 4 : (prescale == 3 ? 2 : 1)
    setStandaloneSSGClock(cpuClockHz / ssgDivider)
  }

  private func setStandaloneSSGClock(_ clock: Int) {
    let ssgClock = Int64(clock)
    ssgToneBase = UInt32((1 << (Self.ssgToneShift - 2)) * ssgClock / Int64(Self.synthesisRate))
    ssgNoiseBase = UInt32((1 << (Self.ssgNoiseShift - 2)) * ssgClock / Int64(Self.synthesisRate))
    ssgEnvelopeBase = UInt32((1 << (Self.ssgEnvShift - 2)) * ssgClock / Int64(Self.synthesisRate))
    for channel in 0..<3 { updateSSGToneStep(channel) }
    updateSSGNoiseStep()
    updateSSGEnvelopeStep()
  }

  /// Reset to power-on state.
  package func reset() {
    registers = Array(repeating: 0x00, count: 256)
    registers[0x0E] = 0xFF  // Port A (joystick) - no buttons pressed
    registers[0x0F] = 0xFF  // Port B - no buttons pressed
    extRegisters = Array(repeating: 0x00, count: 256)
    selectedAddr = 0
    selectedExtAddr = 0
    timerAValue = 0
    timerBValue = 0
    timerACounter = 0
    timerBCounter = 0
    timerAEnabled = false
    csmPulseActive = false
    ch3KeyMask = 0
    timerBEnabled = false
    timerAOverflow = false
    timerBOverflow = false
    timerAIRQEnable = false
    timerBIRQEnable = false
    statusMask = 0xE3  // ~0x1C: mask bits 2,3,4 (EOS, BRDY, ZERO)
    irqControl = 0x1F
    irqAsserted = false
    busyStatusCounter = 0
    ssgTonePeriod = [0, 0, 0]
    ssgToneCounter = [0, 0, 0]
    ssgToneOutput = [true, true, true]
    ssgVolume = [0, 0, 0]
    ssgNoisePeriod = 0
    ssgNoiseCounter = 0
    ssgNoiseLFSR = 14321
    ssgNoiseOutput = true
    ssgMixer = 0xFF
    ssgEnvPeriod = 0
    ssgEnvCounter = 0
    ssgEnvShape = 0
    ssgEnvPosition = 0
    ssgEnvHolding = false
    ssgTonePhase = [0, 0, 0]
    ssgToneStep = Array(repeating: Self.ssgTonePeriodBase, count: 3)
    ssgNoisePhase = 0
    ssgNoiseStep = Self.ssgNoisePeriodBase
    ssgEnvelopePhase = 0
    ssgEnvelopeStep = Self.ssgEnvelopePeriodBase * 2
    ssgOutputLevel = [0, 0, 0]
    audioSampleAccum = 0
    audioBuffer = []
    fmSpatialBuffer = []
    ssgSpatialBuffer = []
    adpcmSpatialBuffer = []
    rhythmSpatialBuffer = []
    cdSpatialBuffer = []
    resetPostProcessors()
    resetRateConverter()
    fmKeyOnMask = 0
    fmSynth.reset()
    // Re-apply the user's debug mute mask: fmSynth.reset() does not touch
    // channelMask/rhythmMask, but be explicit so future changes don't regress.
    fmSynth.channelMask = debugChannelMask.fm
    fmSynth.rhythmMask  = debugChannelMask.rhythm
    chorusFM.reset()
    chorusSSG.reset()
    fmPanDetected = false
    fmSampleCounter = 0
    fmFNumMain = Array(repeating: 0, count: 6)
    fmFNum3 = Array(repeating: 0, count: 3)
    fmOutputL = 0
    fmOutputR = 0
    rhythmOutputL = 0
    rhythmOutputR = 0
    adpcmStartAddr = 0
    adpcmStopAddr = 0
    adpcmPlaying = false
    adpcmAccum = 0
    adpcmStepSize = 127
    adpcmDeltaN = 0
    adpcmTotalLevel = 0
    adpcmRateAccum = 0
    adpcmOutputSample = 0
    adpcmPlaybackCounter = 0
    adpcmPlaybackDelta = 32
    adpcmDecodedOutput = 0
    adpcmOutputStage0 = 0
    adpcmOutputStage1 = 0
    adpcmControl1 = 0
    adpcmControl2 = 0xC0  // default: both L+R enabled
    adpcmStatusFlags = 0
    adpcmMemAddr = 0
    adpcmLimitAddr = 0x3FFFFF
    adpcmReadBuffer = 0
    adpcmReadPrefetch = 0
    beepOn = false
    singSignal = false
    beepPhase = 0.0
    clearPendingBeepChanges()
  }

  // MARK: - BEEP Timing

  /// Record a port 0x40 write of BEEP (bit 5) and SING (bit 7) made at the
  /// machine T-state `tState`.
  ///
  /// Synthesis runs in batches behind the CPU, so the change takes effect when
  /// synthesis reaches `tState`, not when the batch starts. Programs that
  /// switch these bits faster than the output rate (PWM volume, chords on the
  /// 1-bit speaker) are heard as the average level over each synthesis sample.
  package func writeBeepPort(beep: Bool, sing: Bool, at tState: UInt64) {
    guard beep != latestBeepWrite.beep || sing != latestBeepWrite.sing else { return }
    latestBeepWrite = (beep, sing)
    if pendingBeepChanges.count >= Self.maxPendingBeepChanges {
      let oldest = pendingBeepChanges.removeFirst()
      beepOn = oldest.beep
      singSignal = oldest.sing
    }
    pendingBeepChanges.append(BeepPortChange(tState: tState, beep: beep, sing: sing))
  }

  /// Anchor synthesis to the machine T-state `tState`, applying any change
  /// still queued. The machine calls this where synthesis has caught up with
  /// the CPU, before it runs on.
  package func syncBeepClock(to tState: UInt64) {
    if let last = pendingBeepChanges.last {
      beepOn = last.beep
      singSignal = last.sing
      pendingBeepChanges.removeAll(keepingCapacity: true)
    }
    beepClock = tState
  }

  /// Drop queued changes and make the current BEEP/SING state the latest
  /// write. Called on reset and after a state load sets `beepOn` and
  /// `singSignal` directly.
  package func clearPendingBeepChanges() {
    pendingBeepChanges.removeAll(keepingCapacity: true)
    latestBeepWrite = (beepOn, singSignal)
    singUnits = 0
    beepOnlyUnits = 0
  }

  // MARK: - Timing

  /// Advance timers and synthesis by the given number of T-states.
  package func tick(tStates: Int) {
    if busyStatusCounter > 0 {
      busyStatusCounter = max(0, busyStatusCounter - tStates)
    }

    if timerAEnabled {
      timerACounter += tStates
      let period = (1024 - Int(timerAValue)) * timerATStatesPerTick
      if period > 0 && timerACounter >= period {
        if csmModeEnabled {
          startCSMPulse()
        }
        if timerAIRQEnable {
          timerAOverflow = true
          updateIRQLine()
        }
        while timerACounter >= period {
          timerACounter -= period
        }
      }
    }

    if timerBEnabled {
      timerBCounter += tStates
      let period = (256 - Int(timerBValue)) * timerBTStatesPerTick
      if period > 0 && timerBCounter >= period {
        if timerBIRQEnable {
          timerBOverflow = true
          updateIRQLine()
        }
        while timerBCounter >= period {
          timerBCounter -= period
        }
      }
    }

    fmSampleCounter += tStates
    while fmSampleCounter >= fmTStatesPerSample {
      fmSampleCounter -= fmTStatesPerSample
    }

    // Synthesize up to each queued BEEP/SING change, then switch.
    if pendingBeepChanges.isEmpty {
      advanceAudio(tStates: tStates)
    } else {
      let end = beepClock &+ UInt64(tStates)
      var done = 0
      var applied = 0
      for change in pendingBeepChanges {
        guard change.tState < end else { break }
        let offset = change.tState > beepClock
          ? min(tStates, Int(change.tState - beepClock)) : 0
        if offset > done {
          advanceAudio(tStates: offset - done)
          done = offset
        }
        beepOn = change.beep
        singSignal = change.sing
        applied += 1
      }
      pendingBeepChanges.removeFirst(applied)
      advanceAudio(tStates: tStates - done)
    }
    beepClock &+= UInt64(tStates)
  }

  /// Advance synthesis by `tStates`, generating the samples that fall in it
  /// (`synthesisRate`, Bresenham accumulator: no integer truncation drift).
  /// BEEP and SING hold their current state throughout.
  private func advanceAudio(tStates: Int) {
    guard tStates > 0 else { return }
    let clockHz = cpuClockHz
    var units = tStates * Self.synthesisRate
    while audioSampleAccum + units >= clockHz {
      let part = max(0, clockHz - audioSampleAccum)
      accumulateBeep(units: part)
      units -= part
      audioSampleAccum += part - clockHz
      synthesizeSample(clockHz: clockHz)
    }
    audioSampleAccum += units
    accumulateBeep(units: units)
  }

  /// Credit `units` of the current synthesis sample to the BEEP/SING state.
  @inline(__always)
  private func accumulateBeep(units: Int) {
    if singSignal {
      singUnits += units
    } else if beepOn {
      beepOnlyUnits += units
    }
  }

  /// BEEP/SING level for the synthesis sample just completed: the fraction of
  /// it for which the speaker line was high. SING holds the line high; BEEP
  /// gates a 2400Hz square wave, whose phase is sampled once per sample.
  private func takeBeepSample(clockHz: Int) -> Int {
    defer {
      singUnits = 0
      beepOnlyUnits = 0
    }
    guard singUnits > 0 || beepOnlyUnits > 0 else {
      beepPhase = 0.0
      return 0
    }
    let squareHigh = beepPhase < 0.5  // 50% duty cycle
    let highUnits = singUnits + (squareHigh ? beepOnlyUnits : 0)
    beepPhase += Self.beepFrequency / Double(Self.synthesisRate)
    if beepPhase >= 1.0 { beepPhase -= 1.0 }
    let duty = min(1.0, Float(highUnits) / Float(clockHz))
    return Int(Self.beepLevel * FM.sampleScale * duty)
  }

  /// Generate one sample of every source, and an output frame if one is due.
  private func synthesizeSample(clockHz: Int) {
    advanceADPCM()
    // Everything below only produces sound. ADPCM above stays: programs
    // poll its EOS flag.
    guard audioOutputEnabled else {
      singUnits = 0
      beepOnlyUnits = 0
      return
    }
    generateFMSamples()
    advanceRhythm()
    let ssg = generateSSGSample()

    var beepSample = takeBeepSample(clockHz: clockHz)
    if let source = speakerLevelSource {
      beepSample += Int(Self.speakerSourceLevel * FM.sampleScale * Float(source()))
    }

    let (mixL, mixR) = mixOutputFrame(
      fmLeft: fmOutputL,
      fmRight: fmOutputR,
      ssgSample: ssg,
      adpcmSample: Int(adpcmOutputSample),
      rhythmLeft: rhythmOutputL,
      rhythmRight: rhythmOutputR,
      beepSample: beepSample
    )
    rateConverter.write(Float(mixL) / FM.sampleScale, Float(mixR) / FM.sampleScale,
                        pair: ConverterPair.mix)
    writeStems(ssgSample: ssg, beepSample: beepSample)

    if rateConverter.advance() { emitOutputFrame() }
  }

  /// Hand each source on its own to the rate converter, for the immersive
  /// output.
  private func writeStems(ssgSample: Float, beepSample: Int) {
    guard immersiveOutputEnabled else {
      convertingStems = false
      return
    }
    if !convertingStems {
      convertingStems = true
      for pair in ConverterPair.stems { rateConverter.clear(pair: pair) }
    }
    let mask = debugOutputMask
    let scale = FM.sampleScale

    // FM: stereo with original hardware panning, includes BEEP
    let fmL = mask.contains(.fm) ? limitMix(Self.clipToChip(fmOutputL)) : 0
    let fmR = mask.contains(.fm) ? limitMix(Self.clipToChip(fmOutputR)) : 0
    rateConverter.write(Float(fmL + beepSample) / scale, Float(fmR + beepSample) / scale,
                        pair: ConverterPair.fm)

    // SSG: mono → stereo (same value both channels)
    let ssgRaw: Float = mask.contains(.ssg)
      ? Float(Int((ssgSample * 16384.0).rounded())) / scale
      : 0
    rateConverter.write(ssgRaw, ssgRaw, pair: ConverterPair.ssg)

    // ADPCM: stereo with original L/R pan from adpcmControl2
    let adL = mask.contains(.adpcm) && (adpcmControl2 & 0x80) != 0
      ? Float(Int(adpcmOutputSample)) / scale : 0
    let adR = mask.contains(.adpcm) && (adpcmControl2 & 0x40) != 0
      ? Float(Int(adpcmOutputSample)) / scale : 0
    rateConverter.write(adL, adR, pair: ConverterPair.adpcm)

    // Rhythm: stereo with original per-instrument panning
    let rhL = mask.contains(.rhythm) ? limitMix(Self.clipToChip(rhythmOutputL)) : 0
    let rhR = mask.contains(.rhythm) ? limitMix(Self.clipToChip(rhythmOutputR)) : 0
    rateConverter.write(Float(rhL) / scale, Float(rhR) / scale, pair: ConverterPair.rhythm)
  }

  /// Append the frame the rate converter has due, at `sampleRate`, with
  /// what belongs to the output rather than the chip: CD audio, already a
  /// finished 44.1kHz recording, and the CD-mix stage.
  private func emitOutputFrame() {
    var (outL, outR) = rateConverter.output(pair: ConverterPair.mix)
    var externalL: Float = 0
    var externalR: Float = 0
    if let source = externalSampleSource {
      let (l, r) = source()
      externalL = Float(Int(l) >> Self.externalSampleShift) / FM.sampleScale
      externalR = Float(Int(r) >> Self.externalSampleShift) / FM.sampleScale
      outL += externalL
      outR += externalR
    }
    if !unclampedAudioEnabled {
      outL = max(-1, min(Self.outputMax, outL))
      outR = max(-1, min(Self.outputMax, outR))
    }

    // Perform a requested delay-line clear here, on the thread that owns
    // them, rather than in the `cdMixEnabled` setter.
    if postProcessorResetRequested {
      postProcessorResetRequested = false
      resetPostProcessors()
    }
    let cdMix = cdMixEnabled
    if cdMix {
      (outL, outR) = postProcessor.process(left: outL, right: outR)
    }
    audioBuffer.append(outL)
    audioBuffer.append(outR)

    // `convertingStems`, not `immersiveOutputEnabled`: the host may switch
    // that between the two halves of one sample.
    guard convertingStems else { return }

    // Low-pass only: reverb is suppressed on the immersive path.
    func stem(_ pair: Int) -> (Float, Float) {
      let (l, r) = rateConverter.output(pair: pair)
      guard cdMix else { return (l, r) }
      return spatialPostProcessors[pair - ConverterPair.fm].process(left: l, right: r, reverb: false)
    }
    let fm = stem(ConverterPair.fm)
    fmSpatialBuffer.append(fm.0)
    fmSpatialBuffer.append(fm.1)
    let ssg = stem(ConverterPair.ssg)
    ssgSpatialBuffer.append(ssg.0)
    ssgSpatialBuffer.append(ssg.1)
    let adpcm = stem(ConverterPair.adpcm)
    adpcmSpatialBuffer.append(adpcm.0)
    adpcmSpatialBuffer.append(adpcm.1)
    let rhythm = stem(ConverterPair.rhythm)
    rhythmSpatialBuffer.append(rhythm.0)
    rhythmSpatialBuffer.append(rhythm.1)
    cdSpatialBuffer.append(externalL)
    cdSpatialBuffer.append(externalR)
  }

  // MARK: - FM Synthesis

  /// Current FM output samples
  package var fmOutputL: Int = 0
  package var fmOutputR: Int = 0

  /// Current rhythm output samples
  package var rhythmOutputL: Int = 0
  package var rhythmOutputR: Int = 0

  static func saturate16(_ value: Int) -> Int {
    max(FM.sampleMin, min(FM.sampleMax, value))
  }

  /// The chip's own clip: it sums FM, ADPCM and rhythm in 18 bits and sends
  /// 16 to its DAC. Those sources are carried here at twice the chip's scale,
  /// so the limit is one bit higher.
  static func clipToChip(_ value: Int) -> Int {
    max(FM.sampleMin * 2, min(FM.sampleMax * 2 + 1, value))
  }

  private func limitMix(_ value: Int) -> Int {
    unclampedAudioEnabled ? value : Self.saturate16(value)
  }

  func mixOutputFrame(
    fmLeft: Int,
    fmRight: Int,
    ssgSample: Float,
    adpcmSample: Int,
    rhythmLeft: Int,
    rhythmRight: Int,
    beepSample: Int
  ) -> (Int, Int) {
    let mask = debugOutputMask

    // Summed inside the chip.
    var mixL = mask.contains(.fm) ? fmLeft : 0
    var mixR = mask.contains(.fm) ? fmRight : 0
    if mask.contains(.adpcm) && debugChannelMask.adpcm {
      if (adpcmControl2 & 0x80) != 0 { mixL += adpcmSample }
      if (adpcmControl2 & 0x40) != 0 { mixR += adpcmSample }
    }
    if mask.contains(.rhythm) {
      mixL += rhythmLeft
      mixR += rhythmRight
    }
    mixL = Self.clipToChip(mixL)
    mixR = Self.clipToChip(mixR)

    // Mixed in outside it: SSG has a pin of its own.
    if mask.contains(.ssg) {
      let ssgScaled = Int((ssgSample * 16384.0).rounded())
      // Same gating as the FM path in generateFMSamples(): suppressed once the
      // program pans an FM channel itself, and immersive takes priority (the
      // two modes are mutually exclusive).
      if pseudoStereoEnabled && !fmPanDetected && !immersiveOutputEnabled {
        let (sl, sr) = chorusSSG.process(monoSample: ssgScaled)
        mixL += sl
        mixR += sr
      } else {
        mixL += ssgScaled
        mixR += ssgScaled
      }
    }

    // BEEP (mono, added to both channels)
    mixL = limitMix(mixL + beepSample)
    mixR = limitMix(mixR + beepSample)

    return (mixL, mixR)
  }

  /// Generate one FM sample from all 6 channels via FMSynthesizer.
  private func generateFMSamples() {
    let (l, r) = fmSynth.generateSample()
    if csmPulseActive { endCSMPulse() }
    // Immersive takes priority over pseudo-stereo: the chorus would leak
    // into the spatial FM buffer (fmOutputL/R feeds fmSpatialBuffer below),
    // and the two modes are mutually exclusive by design.
    if pseudoStereoEnabled && !fmPanDetected && !immersiveOutputEnabled {
      let (cl, cr) = chorusFM.process(monoSample: l)
      fmOutputL = cl
      fmOutputR = cr
    } else {
      fmOutputL = l
      fmOutputR = r
    }
  }

  /// Advance rhythm sample playback (called at FM rate).
  private func advanceRhythm() {
    let (l, r) = fmSynth.generateRhythm()
    rhythmOutputL = l
    rhythmOutputR = r
  }

  // MARK: - ADPCM Synthesis

  /// 13-bit fixed-point unit (1.0 = 8192) for ADPCM interpolation
  private static let adpcmFixedPointUnit = 1 << 13   // 8192
  private static let adpcmFixedPointShift = 13

  /// Advance ADPCM playback by one FM sample period.
  private func advanceADPCM() {
    if adpcmPlaying {
      // Delta-N cannot ask for more than one nibble per FM sample, but a
      // standalone chip clocked above the PC-8801's can fall more than one
      // decode step behind, so fully catch up (decoding every pending
      // nibble) instead of decoding at most once per sample. Skipping
      // nibbles here lets the adaptive step size run away, producing loud,
      // distorted output.
      while adpcmPlaying && adpcmPlaybackCounter < 0 {
        adpcmPlaybackCounter += Self.adpcmFixedPointUnit
        decodeADPCMOutput()
      }
      if !adpcmPlaying {
        // Playback ended mid-catch-up: the counter may still be negative
        // (it only reaches >= 0 via the increment above, which stops as
        // soon as the sample ends). Clamp so the interpolation below can't
        // read it as a negative weight and emit a sign-flipped sample.
        adpcmPlaybackCounter = max(adpcmPlaybackCounter, 0)
      }

      let sample: Int
      if adpcmPlaying {
        sample = (adpcmPlaybackCounter * adpcmOutputStage0 +
          (Self.adpcmFixedPointUnit - adpcmPlaybackCounter) * adpcmOutputStage1) >> Self.adpcmFixedPointShift
      } else {
        sample = (adpcmPlaybackCounter * adpcmOutputStage1) >> Self.adpcmFixedPointShift
      }

      adpcmOutputSample = Float(sample)
      adpcmPlaybackCounter -= adpcmPlaybackDelta
      return
    }

    guard adpcmOutputStage0 != 0 || adpcmOutputStage1 != 0 else {
      resetADPCMOutputPipeline()
      return
    }

    if adpcmPlaybackCounter < 0 {
      adpcmOutputStage0 = adpcmOutputStage1
      adpcmOutputStage1 = 0
      adpcmPlaybackCounter += Self.adpcmFixedPointUnit
    }

    adpcmOutputSample = Float((adpcmPlaybackCounter * adpcmOutputStage1) >> Self.adpcmFixedPointShift)
    adpcmPlaybackCounter -= adpcmPlaybackDelta

    if adpcmOutputStage0 == 0, adpcmOutputStage1 == 0, adpcmPlaybackCounter <= 0 {
      resetADPCMOutputPipeline()
    }
  }

  /// Decode one ADPCM step and update the interpolation stages.
  private func decodeADPCMOutput() {
    adpcmOutputStage0 = adpcmOutputStage1
    let ram = decodeADPCMNibble()
    let scaled = (ram * Int(adpcmTotalLevel) * 16) >> 13
    adpcmOutputStage1 = adpcmDecodedOutput + scaled
    adpcmDecodedOutput = scaled
  }

  /// Decode one ADPCM nibble from ADPCM RAM and advance playback position.
  /// Follows fmgen ReadRAMN for both 1-bit and 8-bit RAM layouts.
  private func decodeADPCMNibble() -> Int {
    let nibble: Int
    let shouldCheckStop: Bool

    if adpcmCPUFed {
      let byte = extRegisters[0x08]
      let isHighNibble = (adpcmMemAddr & 1) == 0
      nibble = Int(isHighNibble ? byte >> 4 : byte & 0x0F)
      adpcmMemAddr ^= 1
      if !isHighNibble {
        // Both nibbles synthesized: the chip asks for the next byte. The
        // decoder reads reg 0x08 again for the next nibble, whether or not
        // the CPU has written it.
        // TODO: what the chip does on such an underrun, and whether a reg
        // 0x08 write clears BRDY, are not in the manual; its sequence clears
        // the flag with $10=$80 after each write, which works either way.
        adpcmStatusFlags |= 0x08
        updateIRQLine()
      }
      shouldCheckStop = false
    } else if adpcmUsesEightBitRAMLayout {
      let base = Int((adpcmMemAddr >> 4) & 0x7FFF)
      let bank = Int((adpcmMemAddr >> 1) & 0x07)
      let mask = UInt8(1 << bank)
      let planeBase = base + (((~Int(adpcmMemAddr) & 1) != 0) ? 0x20000 : 0)
      guard planeBase + 0x18000 < adpcmRAM.count else {
        adpcmPlaying = false
        return adpcmAccum
      }

      var data = Int(adpcmRAM[planeBase + 0x18000] & mask)
      data = data * 2 + Int(adpcmRAM[planeBase + 0x10000] & mask)
      data = data * 2 + Int(adpcmRAM[planeBase + 0x08000] & mask)
      data = data * 2 + Int(adpcmRAM[planeBase + 0x00000] & mask)
      nibble = data >> bank
      adpcmMemAddr &+= 1
      shouldCheckStop = (adpcmMemAddr & 1) == 0
    } else {
      let ramAddr = Int((adpcmMemAddr >> 4) & 0x3FFFF)
      guard ramAddr < adpcmRAM.count else {
        adpcmPlaying = false
        return adpcmAccum
      }

      let byte = adpcmRAM[ramAddr]
      adpcmMemAddr &+= 8

      // fmgen ReadRAMN: high nibble first, then low nibble
      let isHighNibble = (adpcmMemAddr & 8) != 0
      if isHighNibble {
        nibble = Int((byte >> 4) & 0x0F)
      } else {
        nibble = Int(byte & 0x0F)
      }
      shouldCheckStop = !isHighNibble
    }

    // Yamaha ADPCM-B decode (fmgen DecodeADPCMBSample)
    adpcmAccum = max(FM.sampleMin, min(FM.sampleMax,
                                       adpcmAccum + Self.adpcmDeltaTable[nibble] * adpcmStepSize / 8))
    adpcmStepSize = max(127, min(24576,
                                 adpcmStepSize * Self.adpcmStepAdjTable[nibble] / 64))
    let decoded = adpcmAccum

    // fmgen checks stop/limit after the second nibble in either RAM layout.
    guard shouldCheckStop else { return decoded }

    // Check for end of sample
    let internalStopAddr = (adpcmStopAddr + 1) << 6
    if adpcmMemAddr == internalStopAddr {
      if adpcmControl1 & 0x10 != 0 {
        // Repeat mode
        adpcmMemAddr = adpcmStartAddr << 6
        adpcmAccum = 0
        adpcmStepSize = 127
        adpcmStatusFlags |= 0x04  // Set EOS
        updateIRQLine()
        return decoded
      } else {
        adpcmMemAddr &= 0x3FFFFF
        adpcmPlaying = false
      }
      adpcmStatusFlags |= 0x04  // Set EOS
      updateIRQLine()
    }
    if adpcmMemAddr == adpcmLimitAddr {
      adpcmMemAddr = 0
    }

    return decoded
  }

  /// fmgen adplbase = 8192 * (clock/72) / outputRate. Synthesis runs at
  /// clock/72, so this is one unit.
  private static let adpcmPlaybackBase: Int = adpcmFixedPointUnit

  private func updateADPCMPlaybackDelta() {
    let deltaN = max(256, Int(adpcmDeltaN))
    adpcmPlaybackDelta = max(1, (deltaN * adpcmBase) >> 16)
  }

  /// Set by every CPU write to ADPCM RAM, until the host clears it. Host
  /// bookkeeping, not chip state, so save states leave it out.
  package var adpcmRAMWritten = false

  private func writeADPCMRAMByte(_ value: UInt8) {
    adpcmRAMWritten = true
    if adpcmUsesEightBitRAMLayout {
      let base = Int((adpcmMemAddr >> 4) & 0x7FFF)
      let bank = Int((adpcmMemAddr >> 1) & 0x07)
      let mask = UInt8(1 << bank)
      var shifted = UInt16(value) << bank
      let offsets = [0x00000, 0x08000, 0x10000, 0x18000, 0x20000, 0x28000, 0x30000, 0x38000]
      for offset in offsets {
        let idx = base + offset
        let planeValue = UInt8(shifted & 0x00FF) & mask
        adpcmRAM[idx] = (adpcmRAM[idx] & ~mask) | planeValue
        shifted >>= 1
      }
      adpcmMemAddr &+= 2
      return
    }

    let ramAddr = Int((adpcmMemAddr >> 4) & 0x3FFFF)
    if ramAddr < adpcmRAM.count {
      adpcmRAM[ramAddr] = value
    }
    adpcmMemAddr &+= 16
  }

  private func resetADPCMOutputPipeline() {
    adpcmRateAccum = 0
    adpcmOutputSample = 0
    adpcmPlaybackCounter = 0
    adpcmDecodedOutput = 0
    adpcmOutputStage0 = 0
    adpcmOutputStage1 = 0
  }

  // MARK: - SSG Synthesis

  /// Generate one SSG audio sample (mono, -1.0 to 1.0).
  private func generateSSGSample() -> Float {
    let enabledMask = (~ssgMixer) & 0x3F
    let activeVolume = (ssgVolume[0] | ssgVolume[1] | ssgVolume[2]) & 0x1F
    guard enabledMask != 0 || activeVolume != 0 else {
      return 0
    }

    // Keep the high-frequency tone gate without allocating per-sample arrays.
    var toneEnabledMask = enabledMask & 0x07
    for ch in 0..<3 where ssgToneStep[ch] > Self.ssgToneStepLimit {
      toneEnabledMask &= ~(1 << ch)
    }

    var sample = 0
    var lastNoiseBit = 0

    for _ in 0..<Self.ssgOversamplingCount {
      let envIndex = Int((ssgEnvelopePhase >> (Self.ssgEnvShift + Self.ssgOversamplingShift)) & 0x3F)
      let envelopeLevel = Self.ssgEnvelopeTable[Int(ssgEnvShape & 0x0F)][envIndex]
      let noiseIndex = Int(
        (ssgNoisePhase >> (Self.ssgNoiseShift + Self.ssgOversamplingShift + 6))
          & UInt32(Self.ssgNoiseTableSize - 1)
      )
      let noiseShift = Int(
        (ssgNoisePhase >> (Self.ssgNoiseShift + Self.ssgOversamplingShift + 1)) & 31
      )
      lastNoiseBit = Int((Self.ssgNoiseTable[noiseIndex] >> noiseShift) & 1)

      for ch in 0..<3 {
        let toneBit = (toneEnabledMask & (1 << ch)) != 0
          ? Int((ssgTonePhase[ch] >> (Self.ssgToneShift + Self.ssgOversamplingShift)) & 1)
          : 1
        let noiseBit = (enabledMask & (1 << (ch + 3))) != 0 ? lastNoiseBit : 1
        let gate = toneBit & noiseBit
        // Per-channel mute mask (debug only; branch is always-taken in normal use).
        let ssgMuted = (debugChannelMask.ssg >> ch) & 1 == 0
        // Disabled tone/noise inputs are held high by the PSG mixer.
        // Software uses this as a volume-DAC path for SSG speech.
        if !ssgMuted {
          let level = (ssgVolume[ch] & 0x10) != 0 ? envelopeLevel : ssgOutputLevel[ch]
          sample += gate != 0 ? level : -level
        }
        ssgTonePhase[ch] &+= ssgToneStep[ch]
      }

      ssgNoisePhase &+= ssgNoiseStep
      ssgEnvelopePhase &+= ssgEnvelopeStep
      if ssgEnvelopePhase >= Self.ssgEnvelopeWrap {
        if (ssgEnvShape & 0x0B) != 0x0A {
          ssgEnvelopePhase |= Self.ssgEnvelopeHoldBit
        }
        ssgEnvelopePhase &= Self.ssgEnvelopeWrap - 1
      }
    }

    updateSSGDebugState(noiseBit: lastNoiseBit)
    return Float(sample) / Float(Self.ssgOversamplingCount * 0x4000)
  }

  /// SSG 16-step volume table (legacy, kept for reference).
  package static let ssgVolumeTable: [Float] = [
    0.0,            // 0  (silence)
    0.00781250,     // 1  pow(2, -7.0)
    0.01104854,     // 2  pow(2, -6.5)
    0.01562500,     // 3  pow(2, -6.0)
    0.02209709,     // 4  pow(2, -5.5)
    0.03125000,     // 5  pow(2, -5.0)
    0.04419417,     // 6  pow(2, -4.5)
    0.06250000,     // 7  pow(2, -4.0)
    0.08838835,     // 8  pow(2, -3.5)
    0.12500000,     // 9  pow(2, -3.0)
    0.17677670,     // 10 pow(2, -2.5)
    0.25000000,     // 11 pow(2, -2.0)
    0.35355339,     // 12 pow(2, -1.5)
    0.50000000,     // 13 pow(2, -1.0)
    0.70710678,     // 14 pow(2, -0.5)
    1.00000000,     // 15 pow(2,  0.0)
  ]

  /// SSG 32-step volume table (OPNA mode, fmgen/BubiC compatible).
  /// Step factor: 2^(1/4) ≈ 1.189207115 per level (~1.5 dB/step).
  /// Fixed volume (0-15) maps to odd indices [1,3,5,...,31] (same 3 dB/step as 16-step).
  /// Envelope uses all 32 levels for smooth transitions.
  package static let ssgVolumeTable32: [Float] = {
    var table = [Float](repeating: 0, count: 32)
    // Entry 31 = max (1.0), each step divides by 2^(1/4)
    var level: Float = 1.0
    let step: Float = 1.0 / 1.189207115  // 2^(-1/4)
    for i in stride(from: 31, through: 2, by: -1) {
      table[i] = level
      level *= step
    }
    // Entries 0 and 1 = silence
    table[0] = 0
    table[1] = 0
    return table
  }()

  private static let ssgEmitTable: [Int] = {
    var table = [Int](repeating: 0, count: 32)
    var level = Double(0x4000) / 3.0
    for i in stride(from: 31, through: 2, by: -1) {
      table[i] = Int(level)
      level /= 1.189207115
    }
    return table
  }()

  private static let ssgNoiseTable: [UInt32] = {
    var table = [UInt32](repeating: 0, count: ssgNoiseTableSize)
    var noise = 14_321
    for i in 0..<ssgNoiseTableSize {
      var bits: UInt32 = 0
      for _ in 0..<32 {
        bits = (bits << 1) | UInt32(noise & 1)
        noise = (noise >> 1) | (((noise << 14) ^ (noise << 16)) & 0x10000)
      }
      table[i] = bits
    }
    return table
  }()

  private static let ssgEnvelopeTable: [[Int]] = {
    let table1: [UInt8] = [
      2, 0, 2, 0, 2, 0, 2, 0, 1, 0, 1, 0, 1, 0, 1, 0,
      2, 2, 2, 0, 2, 1, 2, 3, 1, 1, 1, 3, 1, 2, 1, 0,
    ]
    let table2: [UInt8] = [0, 0, 31, 31]
    let table3: [Int] = [0, 1, -1, 0]

    var tables = Array(repeating: Array(repeating: 0, count: 64), count: 16)
    for shape in 0..<16 {
      for half in 0..<2 {
        var value = Int(table2[Int(table1[shape * 2 + half])])
        for step in 0..<32 {
          tables[shape][half * 32 + step] = ssgEmitTable[value]
          value += table3[Int(table1[shape * 2 + half])]
        }
      }
    }
    return tables
  }()

  private func updateSSGToneStep(_ ch: Int) {
    let raw = Int(ssgTonePeriod[ch] & 0x0FFF)
    ssgToneStep[ch] = raw > 0 ? ssgToneBase / UInt32(raw) : ssgToneBase
  }

  private func updateSSGNoiseStep() {
    let raw = Int(ssgNoisePeriod & 0x1F)
    ssgNoiseStep = raw > 0 ? ssgNoiseBase / UInt32(raw) : ssgNoiseBase
  }

  private func updateSSGEnvelopeStep() {
    let raw = Int(ssgEnvPeriod)
    ssgEnvelopeStep = raw > 0
      ? ssgEnvelopeBase / UInt32(raw)
      : ssgEnvelopeBase * 2
  }

  /// Rebuild every step that depends on `synthesisRate` from the registers.
  /// Save states store the steps, and older ones were made at 44.1kHz.
  func refreshRateDependentSteps() {
    for channel in 0..<3 { updateSSGToneStep(channel) }
    updateSSGNoiseStep()
    updateSSGEnvelopeStep()
    updateADPCMPlaybackDelta()
  }

  private func updateSSGOutputLevel(_ ch: Int) {
    ssgOutputLevel[ch] = Self.ssgEmitTable[Int(ssgVolume[ch] & 0x0F) * 2 + 1]
  }

  private func updateSSGDebugState(noiseBit: Int) {
    // In-place writes, not `.map`: this runs on every generated SSG sample,
    // and `.map` allocated a fresh 3-element array each call (~13% of Release
    // CPU time in profiling — see docs/develop/RELEASE_PERFORMANCE.md).
    for ch in 0..<3 {
      ssgToneCounter[ch] = Int(ssgTonePhase[ch])
      ssgToneOutput[ch] =
        ((ssgTonePhase[ch] >> (Self.ssgToneShift + Self.ssgOversamplingShift)) & 1) != 0
    }
    ssgNoiseCounter = Int(ssgNoisePhase)
    ssgNoiseOutput = noiseBit != 0
    ssgEnvCounter = Int(ssgEnvelopePhase)
    ssgEnvPosition = Int((ssgEnvelopePhase >> (Self.ssgEnvShift + Self.ssgOversamplingShift)) & 0x3F)
    ssgEnvHolding = (ssgEnvelopePhase & Self.ssgEnvelopeHoldBit) != 0
    ssgNoiseLFSR = Self.ssgNoiseTable[
      Int(
        (ssgNoisePhase >> (Self.ssgNoiseShift + Self.ssgOversamplingShift + 6))
          & UInt32(Self.ssgNoiseTableSize - 1)
      )
    ]
  }

  // MARK: - Port I/O

  /// Read port 0x44: status register
  package func readStatus() -> UInt8 {
    var status: UInt8 = 0
    if timerAOverflow { status |= 0x01 }
    if timerBOverflow { status |= 0x02 }
    if busyStatusCounter > 0 { status |= 0x80 }
    return status
  }

  /// When true, report Sound Board ID as YM2203 (OPN) instead of YM2608 (OPNA).
  /// Programs that check register 0xFF will see 0x00 and skip OPNA-specific features.
  package var forceOPNMode: Bool = false

  /// Read port 0x45: data read
  package func readData() -> UInt8 {
    // Register 0xFF: Sound Board ID (QUASI88/BubiC confirmed)
    // 0x00 = YM2203 (OPN), 0x01 = YM2608 (OPNA)
    if selectedAddr == 0xFF {
      return forceOPNMode ? 0x00 : 0x01
    }
    // SSG Port A/B: joystick input (active-low, 0xFF = no buttons pressed)
    if selectedAddr == 0x0E || selectedAddr == 0x0F {
      return 0xFF
    }
    return registers[Int(selectedAddr)]
  }

  /// Read port 0x46: extended status (fmgen ReadStatusEx)
  /// Bit layout: [5]=PCMBSY, [3]=BRDY (forced on), [2]=EOS, [1]=TimerB, [0]=TimerA
  /// BRDY is always forced on (status | 0x08) then masked by statusMask.
  package func readExtStatus() -> UInt8 {
    // YM2203 has no second register bank on 0x46/0x47; return open bus.
    if forceOPNMode { return 0xFF }
    var status: UInt8 = 0
    if timerAOverflow { status |= 0x01 }
    if timerBOverflow { status |= 0x02 }
    status |= adpcmStatusFlags  // EOS (bit 2), etc.
    if busyStatusCounter > 0 { status |= 0x80 }
    // BRDY is always ready (fmgen) except in CPU-fed synthesis, where the
    // decoder sets it after each byte.
    let brdy: UInt8 = adpcmCPUFed ? 0 : 0x08
    return ((status | brdy) & statusMask) | (adpcmPlaying ? 0x20 : 0)
  }

  /// Read port 0x47: extended data read
  package func readExtData() -> UInt8 {
    if forceOPNMode { return 0xFF }
    if selectedExtAddr == 0x08, (adpcmControl1 & 0x60) == 0x20 {
      return readADPCMRAMByte()
    }
    return extRegisters[Int(selectedExtAddr)]
  }

  /// Read one byte through the reg 0x08 pipeline (fmgen GetReg(0x108)).
  /// Returns the byte fetched two reads ago, then fetches the next from ADPCM
  /// RAM (fmgen ReadRAM) and advances memaddr. DARK SHRINE's TROUBADOUR RAM
  /// DISK discards exactly two reads before each 256-byte sector.
  private func readADPCMRAMByte() -> UInt8 {
    let data = adpcmReadBuffer
    adpcmReadBuffer = adpcmReadPrefetch

    if adpcmUsesEightBitRAMLayout {
      let base = Int((adpcmMemAddr >> 4) & 0x7FFF)
      let bank = Int((adpcmMemAddr >> 1) & 0x07)
      let mask = UInt8(1 << bank)
      if base + 0x38000 < adpcmRAM.count {
        var byte: UInt8 = 0
        let offsets = [0x00000, 0x08000, 0x10000, 0x18000, 0x20000, 0x28000, 0x30000, 0x38000]
        for (i, offset) in offsets.enumerated() {
          if (adpcmRAM[base + offset] & mask) != 0 {
            byte |= UInt8(1 << i)
          }
        }
        adpcmReadPrefetch = byte
      }
      adpcmMemAddr &+= 2
    } else {
      let ramAddr = Int((adpcmMemAddr >> 4) & 0x3FFFF)
      if ramAddr < adpcmRAM.count {
        adpcmReadPrefetch = adpcmRAM[ramAddr]
      }
      adpcmMemAddr &+= 16
    }

    let internalStopAddr = (adpcmStopAddr + 1) << 6
    if adpcmMemAddr == internalStopAddr {
      adpcmStatusFlags |= 0x04
      adpcmMemAddr &= 0x3FFFFF
      updateIRQLine()
    }
    if adpcmMemAddr == adpcmLimitAddr {
      adpcmMemAddr = 0
    }

    return data
  }

  /// The value the chip behaves as if `register` held. `registers` and
  /// `extRegisters` only record writes, and three registers reset to
  /// something other than zero: the FM pan bits (0xB4–0xB6 in both banks,
  /// L+R), the SSG mixer (0x07) and the ADPCM pan (secondary 0x01, L+R). A
  /// program written for the OPN never writes the FM pan and relies on that
  /// default.
  package func effectiveRegister(secondary: Bool, _ register: UInt8) -> UInt8 {
    let raw = secondary ? extRegisters[Int(register)] : registers[Int(register)]
    switch (secondary, register) {
    case (_, 0xB4...0xB6):
      let ch = fmSynth.ch[Int(register - 0xB4) + (secondary ? 3 : 0)]
      return raw & 0x3F | (ch.panLeft ? 0x80 : 0) | (ch.panRight ? 0x40 : 0)
    case (false, 0x07):
      return ssgMixer
    case (true, 0x01):
      return adpcmControl2
    default:
      return raw
    }
  }

  /// Write port 0x44: address select (SSG + FM ch1-3)
  package func writeAddr(_ value: UInt8) {
    selectedAddr = value
    armBusyStatus(cycles: Self.addressWaitCycles(secondary: false, value))
    if let prescale = standaloneOPNPrescale {
      switch value {
      case 0x2D: setStandaloneOPNPrescale(6)
      case 0x2E where prescale == 6: setStandaloneOPNPrescale(3)
      case 0x2F: setStandaloneOPNPrescale(2)
      default: break
      }
    }
  }

  /// Write port 0x45: data write (SSG + FM ch1-3)
  package func writeData(_ value: UInt8) {
    registers[Int(selectedAddr)] = value
    armBusyStatus(cycles: Self.dataWaitCycles(secondary: false, selectedAddr))
    if standaloneOPNPrescale != nil {
      switch selectedAddr {
      case 0x00...0x0D, 0x24...0x27, 0x30...0xB2:
        break
      case 0x28:
        handleKeyOnOff(value: value & ~0x04)
        return
      default:
        return
      }
    }
    handleRegisterWrite(addr: selectedAddr, value: value)
  }

  /// Write port 0x46: address select (ADPCM + FM ch4-6)
  package func writeExtAddr(_ value: UInt8) {
    selectedExtAddr = value
    armBusyStatus(cycles: Self.addressWaitCycles(secondary: true, value))
  }

  /// Write port 0x47: data write (ADPCM + FM ch4-6)
  package func writeExtData(_ value: UInt8) {
    extRegisters[Int(selectedExtAddr)] = value
    armBusyStatus(cycles: Self.dataWaitCycles(secondary: true, selectedExtAddr))
    handleExtRegisterWrite(addr: selectedExtAddr, value: value)
  }


  // MARK: - Register Handling

  /// Slot order mapping: YM2608 register slot → operator index
  private static let slotMap = [0, 2, 1, 3]

  /// Key On register channel mapping: register bits → internal channel index
  private static let keyOnChannelMap: [Int: Int] = [0: 0, 1: 1, 2: 2, 4: 3, 5: 4, 6: 5]

  /// SL table (fmgen sltable): register value → sustain level
  private static let sltable: [UInt32] = [
    0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 124
  ]

  private func handleRegisterWrite(addr: UInt8, value: UInt8) {
    switch addr {
    case 0x00...0x0D:
      handleSSGRegister(addr: addr, value: value)
    case 0x10...0x1D:
      handleRhythmRegister(addr: addr, value: value)
    case 0x22:
      fmSynth.setLFOFreq(value)
    case 0x24...0x27:
      handleTimerRegister(addr: addr, value: value)
    case 0x28:
      handleKeyOnOff(value: value)
    case 0x29:
      irqControl = value
      fmSynth.extendedChannelsEnabled = (value & 0x80) != 0
    default:
      handleFMRegister(addr: addr, value: value, channelBase: 0)
    }
  }

  private func handleSSGRegister(addr: UInt8, value: UInt8) {
    switch addr {
    case 0x00...0x05:
      let ch = Int(addr) / 2
      if addr & 1 == 0 {
        ssgTonePeriod[ch] = (ssgTonePeriod[ch] & 0xF00) | UInt16(value)
      } else {
        ssgTonePeriod[ch] = (ssgTonePeriod[ch] & 0x0FF) | (UInt16(value & 0x0F) << 8)
      }
      updateSSGToneStep(ch)
    case 0x06:
      ssgNoisePeriod = value & 0x1F
      updateSSGNoiseStep()
    case 0x07:
      ssgMixer = value
    case 0x08...0x0A:
      let ch = Int(addr) - 0x08
      ssgVolume[ch] = value & 0x1F
      updateSSGOutputLevel(ch)
    case 0x0B:
      ssgEnvPeriod = (ssgEnvPeriod & 0xFF00) | UInt16(value)
      updateSSGEnvelopeStep()
    case 0x0C:
      ssgEnvPeriod = (ssgEnvPeriod & 0x00FF) | (UInt16(value) << 8)
      updateSSGEnvelopeStep()
    case 0x0D:
      ssgEnvShape = value & 0x0F
      ssgEnvPosition = 0
      ssgEnvCounter = 0
      ssgEnvHolding = false
      ssgEnvelopePhase = 0
    default:
      break
    }
  }

  private func handleTimerRegister(addr: UInt8, value: UInt8) {
    switch addr {
    case 0x24:
      timerAValue = (timerAValue & 0x003) | (UInt16(value) << 2)
    case 0x25:
      timerAValue = (timerAValue & 0x3FC) | UInt16(value & 0x03)
    case 0x26:
      timerBValue = value
    case 0x27:
      let timerAWasEnabled = timerAEnabled
      let timerBWasEnabled = timerBEnabled
      timerAEnabled = (value & 0x01) != 0
      timerBEnabled = (value & 0x02) != 0
      timerAIRQEnable = (value & 0x04) != 0
      timerBIRQEnable = (value & 0x08) != 0
      if timerAWasEnabled != timerAEnabled {
        timerACounter = 0
      }
      if timerBWasEnabled != timerBEnabled {
        timerBCounter = 0
      }
      if value & 0x10 != 0 {
        timerAOverflow = false
      }
      if value & 0x20 != 0 {
        timerBOverflow = false
      }
      updateIRQLine()
      applyChannel3FrequencyRouting()
      applyCSMTotalLevelRouting()
      // Starting Timer A loads it, which pulses the keys like an overflow.
      if csmModeEnabled && timerAEnabled && !timerAWasEnabled {
        startCSMPulse()
      }
    default:
      break
    }
  }

  private func handleRhythmRegister(addr: UInt8, value: UInt8) {
    switch addr {
    case 0x10:
      if value & 0x80 == 0 {
        fmSynth.rhythmKey |= value & 0x3F
        for i in 0..<6 {
          if value & (1 << i) != 0 {
            fmSynth.rhythm[i].pos = 0
          }
        }
      } else {
        fmSynth.rhythmKey &= ~value
      }
    case 0x11:
      fmSynth.rhythmTL = Int8(~value & 0x3F)
    case 0x18...0x1D:
      let idx = Int(addr - 0x18)
      fmSynth.rhythm[idx].pan = (value >> 6) & 3
      fmSynth.rhythm[idx].level = Int8(~value & 0x1F)
    default:
      break
    }
  }

  private func handleKeyOnOff(value: UInt8) {
    let chBits = value & 0x07
    guard let ch = Self.keyOnChannelMap[Int(chBits)] else { return }
    let ratio = fmSynth.ratio
    let opBits = (value >> 4) & 0x0F
    if ch == 2 { ch3KeyMask = opBits }
    for i in 0..<4 {
      if (opBits >> i) & 1 != 0 {
        fmSynth.ch[ch].op[i].doKeyOn(ratio: ratio)
      } else {
        fmSynth.ch[ch].op[i].doKeyOff(ratio: ratio)
      }
    }
    // Maintain fmKeyOnMask (debug only; never read in sample-gen hot path).
    if opBits != 0 {
      fmKeyOnMask |= UInt8(1 << ch)
    } else {
      fmKeyOnMask &= ~UInt8(1 << ch)
    }
  }

  /// Handle extended register writes (ADPCM, rhythm, FM ch4-6).
  private func handleExtRegisterWrite(addr: UInt8, value: UInt8) {
    switch addr {
    // ADPCM-B Control Register 1 (ext reg 0x00, fmgen control1)
    case 0x00:
      let wasCPUFed = adpcmCPUFed
      adpcmControl1 = value
      // BRDY is latched only in CPU-fed synthesis; drop one left from it.
      adpcmStatusFlags &= ~0x08
      if value & 0x80 == 0 || (wasCPUFed && !adpcmCPUFed) {
        // Clearing START ends synthesis, from the CPU or the external memory
        // (manual §5-2, control 1). fmgen kept external playback running,
        // and moved the address counter on every start-address write, which
        // is what let the next sound be heard at all; see case 0x02.
        adpcmPlaying = false
      }
      if (value & 0xE0) == 0xA0, !adpcmPlaying {
        // Playback from the external memory (START, MEM; not REC). With
        // MEM = 0 the data comes through reg 0x08 instead (`adpcmCPUFed`).
        // fmgen started RAM playback on START alone.
        // Playback start (fmgen: memaddr=startaddr, adpcmx=0, adpcmd=127)
        adpcmPlaying = true
        adpcmMemAddr = adpcmStartAddr << 6
        adpcmAccum = 0
        adpcmStepSize = 127
        resetADPCMOutputPipeline()
        updateADPCMPlaybackDelta()
      }
      if (value & 0x60) == 0x60, (value & 0x80) == 0 {
        // Write mode: initialize memaddr to start address
        adpcmMemAddr = adpcmStartAddr << 6
        adpcmStatusFlags &= ~0x04  // Clear EOS
        updateIRQLine()
      }
      if (value & 0x60) == 0x20, (value & 0x80) == 0 {
        // Memory read mode: initialize memaddr to start address
        adpcmMemAddr = adpcmStartAddr << 6
        adpcmStatusFlags &= ~0x04  // Clear EOS
        adpcmReadBuffer = 0
        adpcmReadPrefetch = 0
        updateIRQLine()
      }
      if value & 0x01 != 0 {
        adpcmPlaying = false
      }
      updateIRQLine()

    // ADPCM-B Control Register 2 (ext reg 0x01, fmgen control2)
    case 0x01:
      adpcmControl2 = value

    case 0x02, 0x03:
      // extRegisters already updated by writeExtData before this call
      adpcmStartAddr = UInt32(extRegisters[0x03]) << 8 | UInt32(extRegisters[0x02])
      // A transfer takes the address from here, because the manual's
      // sequences (§5-3) set the mode first. Synthesis does not: it takes the
      // address when START rises and at each repeat, so the conditions for
      // the next pass can be written while this one plays.
      if !adpcmPlaying {
        adpcmMemAddr = adpcmStartAddr << 6
      }

    case 0x04, 0x05:
      adpcmStopAddr = UInt32(extRegisters[0x05]) << 8 | UInt32(extRegisters[0x04])

    // ADPCM-B Data Write (ext reg 0x08)
    case 0x08:
      if adpcmCPUFed {
        // The first byte starts synthesis (manual §5-2, control 1 D7).
        if !adpcmPlaying {
          adpcmPlaying = true
          adpcmMemAddr = 0
          adpcmAccum = 0
          adpcmStepSize = 127
          resetADPCMOutputPipeline()
          updateADPCMPlaybackDelta()
        }
      } else if (adpcmControl1 & 0x60) == 0x60 {
        // Write data to ADPCM RAM (fmgen WriteRAM, 1-bit/8-bit layouts)
        writeADPCMRAMByte(value)

        let internalStopAddr = (adpcmStopAddr + 1) << 6
        if adpcmMemAddr == internalStopAddr {
          adpcmStatusFlags |= 0x04  // Set EOS (bit 2)
          adpcmMemAddr &= 0x3FFFFF
          updateIRQLine()
        }
        if adpcmMemAddr == adpcmLimitAddr {
          adpcmMemAddr = 0
        }
      }

    // Delta-N keeps the register pair exactly as written. The 256 floor is
    // fmgen's, and fmgen applies it to the value it derives from the two
    // registers (`deltan = adpcmreg[5]*256+adpcmreg[4]; deltan = Max(256,
    // deltan)`), never to the stored bytes — see `updateADPCMPlaybackDelta()`.
    // Clamping the stored pair instead destroys the low byte whenever software
    // writes the low register first with a value under 256, because 256 is
    // 0x0100 and its low byte is zero. あたしのぱ・ぴ・ぷ・ぺ・ぽ writes
    // 0x09=0xDD then 0x0A=0x24, and lost that 0xDD: delta-N became 0x2400
    // instead of 0x24DD, playing its one 256KB ADPCM stream 2.3% slow while
    // the 600Hz RTC tick the animation counts stayed correct, so the picture
    // drifted ahead of the song by about 1.5s over its 66 seconds.
    case 0x09:
      adpcmDeltaN = (adpcmDeltaN & 0xFF00) | UInt16(value)
      updateADPCMPlaybackDelta()
    case 0x0A:
      adpcmDeltaN = (adpcmDeltaN & 0x00FF) | (UInt16(value) << 8)
      updateADPCMPlaybackDelta()

    case 0x0B:
      adpcmTotalLevel = value

    // ADPCM-B Limit Address (ext reg 0x0C-0x0D)
    case 0x0C, 0x0D:
      let limitL = UInt32(extRegisters[0x0C])
      let limitH = UInt32(extRegisters[0x0D])
      adpcmLimitAddr = ((limitH << 8 | limitL) + 1) << 6

    // ADPCM-B Flag Control (register 0x10 in bank 1, fmgen SetADPCMBReg)
    case 0x10:
      if value & 0x80 != 0 {
        // IRQ RESET clears the ADPCM flags only (fmgen: status &= 0x03).
        // TODO: the manual (§5-2, $10 D7) says every status flag, the timer
        // flags included. Doing that changes what 45 of 1,103 titles see:
        // their drivers write 0x80 here while a timer flag is set, and
        // 怨霊戦記 takes a different path after its ADPCM RAM transfer.
        // Which one the chip does is unmeasured, so keep fmgen.
        adpcmStatusFlags = 0
      } else {
        // Set status mask: bits set in value are masked out
        // fmgen: stmask = ~(data & 0x1f)
        statusMask = ~(value & 0x1F)
      }
      updateIRQLine()

    default:
      handleFMRegister(addr: addr, value: value, channelBase: 3)
    }
  }

  /// Decode FM register writes for channels.
  private func handleFMRegister(addr: UInt8, value: UInt8, channelBase: Int) {
    let a = Int(addr)

    // Operator parameter registers: 0x30-0x9F
    if a >= 0x30 && a < 0xA0 {
      let ch = a & 0x03
      guard ch < 3 else { return }
      let opAndReg = (a - 0x30) / 4
      let regGroup = opAndReg / 4
      let slot = opAndReg % 4
      let op = Self.slotMap[slot]

      let chIdx = channelBase + ch
      guard chIdx < 6 else { return }

      switch regGroup {
      case 0:  // 0x30-0x3F: DT1/MUL
        fmSynth.ch[chIdx].op[op].detune = UInt32((value >> 4) & 0x07) * 32
        fmSynth.ch[chIdx].op[op].multiple = UInt32(value & 0x0F)
        fmSynth.ch[chIdx].op[op].paramChanged = true
      case 1:  // 0x40-0x4F: TL
        fmSynth.ch[chIdx].op[op].setTL(UInt32(value & 0x7F))
      case 2:  // 0x50-0x5F: KS/AR
        fmSynth.ch[chIdx].op[op].ks = UInt32((value >> 6) & 0x03)
        fmSynth.ch[chIdx].op[op].ar = UInt32(value & 0x1F) * 2
        fmSynth.ch[chIdx].op[op].paramChanged = true
      case 3:  // 0x60-0x6F: AM/DR
        fmSynth.ch[chIdx].op[op].amon = (value & 0x80) != 0
        fmSynth.ch[chIdx].op[op].dr = UInt32(value & 0x1F) * 2
        fmSynth.ch[chIdx].op[op].paramChanged = true
      case 4:  // 0x70-0x7F: SR
        fmSynth.ch[chIdx].op[op].sr = UInt32(value & 0x1F) * 2
        fmSynth.ch[chIdx].op[op].paramChanged = true
      case 5:  // 0x80-0x8F: SL/RR
        fmSynth.ch[chIdx].op[op].sl = Self.sltable[Int((value >> 4) & 0x0F)]
        fmSynth.ch[chIdx].op[op].rr = UInt32(value & 0x0F) * 4 + 2
        fmSynth.ch[chIdx].op[op].paramChanged = true
      case 6:  // 0x90-0x9F: SSG-EG
        fmSynth.ch[chIdx].op[op].setSSGEC(value)
      default:
        break
      }
    }

    // Channel-level registers: 0xA0-0xBF
    if a >= 0xA0 && a < 0xC0 {
      let ch = a & 0x03
      guard ch < 3 else { return }
      let chIdx = channelBase + ch

      if channelBase == 0, a >= 0xA8, a < 0xB0 {
        let specialIdx = ch
        switch a & 0xFC {
        case 0xAC:
          // High byte: latch only
          break
        case 0xA8:
          // Low byte: read both bytes and apply
          let lowAddr = UInt8(0xA8 + specialIdx)
          let highAddr = UInt8(0xAC + specialIdx)
          let low = UInt32(registers[Int(lowAddr)])
          let high = UInt32(registers[Int(highAddr)]) << 8
          fmFNum3[specialIdx] = low | high
          applyChannel3FrequencyRouting()
        default:
          break
        }
        return
      }

      switch a & 0xFC {
      case 0xA4:
        // High byte: latch only (already written to registers[])
        break
      case 0xA0:
        // Low byte: read both bytes from registers and apply
        let lowAddr = UInt8((a & 0x03) + 0xA0)
        let highAddr = UInt8((a & 0x03) + 0xA4)
        let low: UInt32
        let high: UInt32
        if channelBase == 0 {
          low = UInt32(registers[Int(lowAddr)])
          high = UInt32(registers[Int(highAddr)]) << 8
        } else {
          low = UInt32(extRegisters[Int(lowAddr)])
          high = UInt32(extRegisters[Int(highAddr)]) << 8
        }
        fmFNumMain[chIdx] = low | high
        applyMainChannelFrequency(chIdx)
      case 0xB0:
        // Feedback / Algorithm
        fmSynth.ch[chIdx].fb = feedbackShiftTable[Int((value >> 3) & 0x07)]
        fmSynth.ch[chIdx].setAlgorithm(Int(value & 0x07))
      case 0xB4:
        // Pan / LFO sensitivity
        let panL = (value & 0x80) != 0
        let panR = (value & 0x40) != 0
        fmSynth.ch[chIdx].panLeft = panL
        fmSynth.ch[chIdx].panRight = panR
        if !(panL && panR) { fmPanDetected = true }
        fmSynth.ch[chIdx].pmsIndex = Int(value & 0x07)
        // Set AM sensitivity on all operators
        let ms = UInt32(value)
        for i in 0..<4 {
          fmSynth.ch[chIdx].op[i].ms = ms
          fmSynth.ch[chIdx].op[i].paramChanged = true
        }
      default:
        break
      }
    }
  }

  private var ch3PerOperatorFreqEnabled: Bool {
    (registers[0x27] & 0xC0) != 0
  }

  /// Mode bits 7-6 = 10 only. 11 is channel 3 special mode without CSM
  /// (fmgen `(regtc & 0xc0) == 0x80`).
  ///
  /// The YM2608 application manual (table 2-10) prints 01 as CSM and 10 as
  /// the effect sound mode; that table is wrong. Silpheed's opening speech
  /// writes 0x94/0x95 (bits 7-6 = 10, Timer A loaded) to reg 0x27, rewrites
  /// Timer A for every pitch period and never keys channel 3 on through reg
  /// 0x28, so it is heard only if 10 makes Timer A key the channel on.
  private var csmModeEnabled: Bool {
    (registers[0x27] & 0xC0) == 0x80
  }

  /// Key channel 3 on for one sample. TL goes into the envelope as its starting
  /// level, so a TL written during the pulse waits for the next one.
  private func startCSMPulse() {
    let ratio = fmSynth.ratio
    for i in 0..<4 {
      fmSynth.ch[2].op[i].doKeyOn(ratio: ratio)
      fmSynth.ch[2].op[i].egLevel |= Int(fmSynth.ch[2].op[i].tl) * 8
      fmSynth.ch[2].op[i].egUpdate()
    }
    csmPulseActive = true
  }

  /// End the pulse. A key held through reg 0x28 stays on.
  private func endCSMPulse() {
    csmPulseActive = false
    for i in 0..<4 where ch3KeyMask & (1 << i) == 0 {
      fmSynth.ch[2].op[i].doKeyOff(ratio: fmSynth.ratio)
    }
  }

  func applyCSMTotalLevelRouting() {
    let enabled = csmModeEnabled
    for i in 0..<4 where fmSynth.ch[2].op[i].tlInEnvelope != enabled {
      fmSynth.ch[2].op[i].tlInEnvelope = enabled
      fmSynth.ch[2].op[i].paramChanged = true
    }
  }

  private func updateIRQLine() {
    let statusBits = (timerAOverflow ? UInt8(0x01) : 0)
      | (timerBOverflow ? UInt8(0x02) : 0)
      | adpcmStatusFlags
    let active = (statusBits & statusMask & irqControl) != 0
    if active {
      if !irqAsserted {
        irqAsserted = true
        onTimerIRQ?()
      }
    } else {
      irqAsserted = false
    }
  }

  // BUSY (status bit 7) after a write, from the YM2608 application manual
  // §1-5. The waits are in φM cycles. The flag only covers the FM and rhythm
  // parts: SSG and ADPCM writes need no wait and do not raise it.

  /// Wait after selecting `register`: 17 cycles for FM and rhythm.
  static func addressWaitCycles(secondary: Bool, _ register: UInt8) -> Int {
    switch (secondary, register) {
    case (false, 0x10...0x1D), (false, 0x21...0xB6), (true, 0x30...0xB6): 17
    default: 0
    }
  }

  /// Wait after writing data to `register`.
  static func dataWaitCycles(secondary: Bool, _ register: UInt8) -> Int {
    switch (secondary, register) {
    case (false, 0x10): 576
    case (false, 0x11...0x1D), (false, 0x21...0x9E), (true, 0x30...0x9E): 83
    case (false, 0xA0...0xB6), (true, 0xA0...0xB6): 47
    default: 0
    }
  }

  /// Raise BUSY for `cycles` φM cycles, keeping a longer wait already running.
  private func armBusyStatus(cycles: Int) {
    guard cycles > 0 else { return }
    let cpuClock = clock8MHz ? Self.cpuClockHz8MHz : Self.cpuClockHz4MHz
    let tStates = (cycles * cpuClock + Self.masterClockHz - 1) / Self.masterClockHz
    busyStatusCounter = max(busyStatusCounter, tStates)
  }

  private func applyMainChannelFrequency(_ chIdx: Int) {
    guard chIdx >= 0 && chIdx < fmFNumMain.count else { return }
    if chIdx == 2 {
      applyChannel3FrequencyRouting()
      return
    }
    fmSynth.ch[chIdx].setFNum(fmFNumMain[chIdx])
  }

  private func applyChannel3FrequencyRouting() {
    guard ch3PerOperatorFreqEnabled else {
      fmSynth.ch[2].setFNum(fmFNumMain[2])
      return
    }

    fmSynth.ch[2].op[0].setFNum(fmFNum3[1])
    fmSynth.ch[2].op[1].setFNum(fmFNum3[2])
    fmSynth.ch[2].op[2].setFNum(fmFNum3[0])
    fmSynth.ch[2].op[3].setFNum(fmFNumMain[2])
  }

  // MARK: - Rhythm Sample Loading

  /// Load rhythm WAV sample (signed 16-bit PCM, mono).
  /// Index: 0=BD, 1=SD, 2=TOP, 3=HH, 4=TOM, 5=RIM
  package func loadRhythmSample(index: Int, data: [Int16], sampleRate: Int) {
    fmSynth.loadRhythmSample(index: index, data: data, sampleRate: sampleRate)
  }
}
