import FMSynthesis
import Peripherals
import Logging
import Z80

private let busLog = Logger(label: "Bubilator88Core.Pc88Bus")

/// Format a byte as a zero-padded 2-digit hex string (no Foundation needed)
@inline(__always) private func hex(_ v: UInt8) -> String {
  let s = String(v, radix: 16, uppercase: true)
  return s.count == 1 ? "0\(s)" : s
}

/// PC-8801-FA Bus implementation — memory map, I/O port dispatch.
///
/// Memory layout (default, N88-BASIC V2 ROM mode):
///   0x0000-0x5FFF: N88-BASIC ROM (24KB)
///   0x6000-0x7FFF: N88-BASIC ROM / Ext ROM bank (8KB)
///   0x8000-0x83FF: Text window (1KB via port 0x70)
///   0x8400-0xBFFF: Main RAM
///   0xC000-0xFFFF: GVRAM (plane selected) or Main RAM
///
/// Unimplemented ports return 0xFF.
package final class Pc88Bus: Bus {

  package enum TextDisplayMode: Equatable, CustomStringConvertible {
    case disabled
    case enabled
    case attributesOnly

    package var description: String {
      switch self {
      case .disabled:
        return "disabled"
      case .enabled:
        return "enabled"
      case .attributesOnly:
        return "attributesOnly"
      }
    }
  }

  // MARK: - Memory

  /// 64KB Main RAM
  package var mainRAM: [UInt8] = Array(repeating: 0x00, count: 65536)

  /// Graphic VRAM: 3 planes x 16KB
  /// Index 0=Blue, 1=Red, 2=Green
  package var gvram: [[UInt8]] = Array(repeating: Array(repeating: 0x00, count: 0x4000), count: 3)

  // MARK: - ROM

  /// N88-BASIC ROM (32KB). Nil if not loaded.
  package var n88BasicROM: [UInt8]?

  /// N-BASIC ROM (32KB). Nil if not loaded.
  package var nBasicROM: [UInt8]?

  /// N88 Extended ROM banks (4 banks x 8KB). Nil if not loaded.
  package var n88ExtROM: [[UInt8]]?

  /// PC-8801MC CD BIOS (64KB). Nil if not loaded.
  package var cdBiosROM: [UInt8]?

  /// The CD BIOS fills 0x0000-0x7FFF in place of BASIC: its lower half
  /// with RMODE=0, its upper half with RMODE=1. On at reset when the drive
  /// is fitted (the CPU starts in it), then set by port 0x99.
  ///
  /// Port 0x99, from the CD BIOS's own writes: it is on with (value & 0x11)
  /// == 0x10. 0x10 is what the BIOS records for the state it starts in
  /// (0x007A), and what it writes before copying its own code out of
  /// 0x5283 (0x491D). 0x00 goes back to BASIC — written before jumping to
  /// 0x0000 to boot without the CD (0x0315) and by the games that leave the
  /// BIOS. 0x11 comes with selecting an N88 extension ROM bank through
  /// port 0x32 (0x0597), which needs BASIC.
  package var cdBiosMapped = false

  /// The CD-ROM drive, for ports 0x90-0x9F (bar 0x99).
  package weak var cdrom: CDROMDrive?

  /// PCG-8800 card (ports 0x00-0x03 and 0x0C-0x0F, write-only).
  package weak var pcg: PCG8800?

  // MARK: - Banking State

  /// Port 0x31 bit 1 (RMODE): false=N-BASIC, true=N88-BASIC
  package var romModeN88: Bool = true

  /// Port 0x31 bit 2 (MMODE): false=ROM at 0x0000-0x7FFF, true=RAM
  package var ramMode: Bool = false

  /// Currently selected GVRAM plane (0-2), or -1 for main RAM.
  /// Controlled by port 0x5C-0x5F writes.
  package var gvramPlane: Int = -1

  /// Port 0x35 bit 7 (GAM): GVRAM access mode enable (Extended mode ALU access).
  package var gamMode: Bool = false

  /// Port 0x32 bit 6 (EVRAM): Extended VRAM access mode.
  /// false = Independent mode (port 0x5C-0x5F controls GVRAM plane access)
  /// true  = Extended mode (port 0x35 bit 7 controls ALU GVRAM access)
  /// Reference: QUASI88 MISC_CTRL_EVRAM, main_memory_vram_mapping()
  package var evramMode: Bool = false

  /// Port 0x71: Extended ROM bank select (active low)
  package var extROMBank: UInt8 = 0xFF

  /// Port 0x32 bit 0-1 (EROMSL): N88 ext ROM bank number
  package var n88ExtROMSelect: UInt8 = 0

  /// Port 0x71 bit 0 (EXT_ROM_NOT): Ext ROM area enable (0x6000-0x7FFF), active low
  package var extROMEnabled: Bool = false

  /// Port 0x71 bits 7-1: external expansion ROM select lines (active low).
  /// Bubilator does not emulate external ROM boards yet, so any selected bit makes
  /// the 0x6000-0x7FFF window behave like an empty socket (open bus).
  private var externalExtROMSelected: Bool {
    (extROMBank & 0xFE) != 0xFE
  }

  /// Port 0x70: Text window offset
  package var textWindowOffset: UInt8 = 0

  // MARK: - Display Control

  /// Port 0x30 write: system control register
  package var port30w: UInt8 = 0

  /// Port 0x52: background/border color (bit 5=R, bit 4=G, bit 3=B)
  package var borderColor: UInt8 = 0

  /// Analog background color register (analog counterpart of QUASI88 vram_bg_palette).
  /// Updated by writing port 0x54 with bit 7 set while in analog mode.
  /// Physically the border color (outside the visible 640x400 area); independent
  /// of the graphics palette[0].
  package var analogBgPalette: (b: UInt8, r: UInt8, g: UInt8) = (0, 0, 0)

  /// Port 0x53: layer display control (QUASI88: grph_pile)
  /// All bits are SUPPRESS flags (1 = hide layer)
  /// bit 0: text layer suppress (GRPH_PILE_TEXT)
  /// bit 1: Blue GVRAM plane suppress (GRPH_PILE_BLUE)
  /// bit 2: Red GVRAM plane suppress (GRPH_PILE_RED)
  /// bit 3: Green GVRAM plane suppress (GRPH_PILE_GREEN)
  package var layerControl: UInt8 = 0

  /// Color/mono mode: true = color, false = mono
  package var colorMode: Bool = true

  /// Column width: true = 80 columns, false = 40 columns
  package var columns80: Bool = true

  /// Analog palette mode (512 colors): controlled by port 0x32 bit 5 (MISC_CTRL_ANALOG).
  /// false = 8-color digital, true = 512-color analog
  package var analogPalette: Bool = false

  /// Port 0x31 bit 3 (GRPH_CTRL_VDISP): GVRAM display enable.
  /// false = graphics hidden, true = graphics visible.
  /// Reference: QUASI88 GRPH_CTRL_VDISP (0x08), BubiC Port31_GRAPH
  package var graphicsDisplayEnabled: Bool = true

  /// Port 0x31 bit 4 (GRPH_CTRL_COLOR): Graphics color/mono mode.
  /// false = mono/attribute mode, true = 8-color mode.
  /// Reference: QUASI88 GRPH_CTRL_COLOR (0x10), BubiC Port31_HCOLOR
  package var graphicsColorMode: Bool = true

  /// Port 0x31 bit 0 (GRPH_CTRL_200): 200/400 line mode select.
  /// true = 200-line mode, false = 400-line mode.
  /// Reference: QUASI88 GRPH_CTRL_200 (0x01), BubiC Port31_200LINE
  package var mode200Line: Bool = true

  /// Which CRT is attached (DIP SW1 bit 8). Owned by `Machine`, mirrored
  /// here because port 0x40 bit 1 (SHG) reports it back to software — and,
  /// from Step 4 on, because the V1S GVRAM wait depends on it.
  package var monitorType: MonitorType = .khz24

  /// True when 400-line monochrome mode is active.
  /// 400-line mode requires: mode200Line=false AND graphicsColorMode=false.
  /// Blue plane = upper 200 lines, Red plane = lower 200 lines.
  package var is400LineMode: Bool {
    !mode200Line && !graphicsColorMode
  }

  // MARK: - Extended RAM

  /// Extended RAM: up to N cards × 4 banks × 32KB. Default 1 card = 128KB.
  /// 8 cards = 1MB (QUASI88-compatible extended addressing via port 0xE3
  /// bits 4-5). Indexed as [card][bank][offset], each bank is 32KB.
  /// Nil if no extended RAM is installed.
  package var extRAM: [[[UInt8]]]?

  /// Number of installed extended RAM cards. Derived from `extRAM.count`.
  /// Selects the port 0xE3 bank decode range (cards × 4 banks).
  package var extramCardCount: Int { extRAM?.count ?? 0 }

  /// Port 0xE2 bit 0 (WREN): Extended RAM write enable
  package var extRAMWriteEnable: Bool = false

  /// Port 0xE2 bit 4 (RDEN): Extended RAM read enable
  package var extRAMReadEnable: Bool = false

  /// Selected card index (decoded from port 0xE3 according to card count).
  /// 0xFF = out-of-range select, returns 0xFF on read.
  package var extRAMCard: Int = 0

  /// Selected bank index within the card (0-3).
  package var extRAMBank: Int = 0

  /// Last raw value written to port 0xE3 (for readback).
  package var extRAMBankRaw: UInt8 = 0

  // MARK: - Kanji ROM

  /// Kanji ROM Level 1 data (128KB). Nil if not loaded.
  package var kanjiROM1: [UInt8]?

  /// Kanji ROM Level 2 data (128KB). Nil if not loaded.
  package var kanjiROM2: [UInt8]?

  // MARK: - Dictionary ROM

  /// Dictionary ROM, JISYO.ROM (512KB: 32 banks of 16KB). The kana-kanji
  /// conversion dictionary of the PC-8801MA and later. Nil if not loaded,
  /// and then ports 0xF0/0xF1 do nothing, as on a machine without one.
  package var dictionaryROM: [UInt8]?

  /// Port 0xF0: the 16KB bank of the dictionary ROM that the 0xC000-0xFFFF
  /// window shows.
  package var dictionaryBank: UInt8 = 0

  /// Port 0xF1 bit 0 = 0: the dictionary ROM fills 0xC000-0xFFFF for reads
  /// wherever GVRAM is not selected. Writes still reach RAM underneath.
  package var dictionaryMapped = false

  /// Kanji ROM Level 1 address register (ports 0xE8-0xE9)
  package var kanjiAddr1: UInt16 = 0

  /// Kanji ROM Level 2 address register (ports 0xEC-0xED)
  package var kanjiAddr2: UInt16 = 0

  // MARK: - ALU State

  /// Port 0x34: ALU control register 1 (per-plane operations)
  package var aluControl1: UInt8 = 0

  /// Port 0x35: ALU control register 2 (GAM, GDM, compare data)
  package var aluControl2: UInt8 = 0

  /// ALU registers: loaded during ALU-mode GVRAM reads, used by GDM write-back modes.
  /// [0]=Blue, [1]=Red, [2]=Green. Reference: BubiC alu_reg[3]
  package var aluReg: [UInt8] = [0, 0, 0]

  // MARK: - System State

  /// Port 0x31 full register value (for mode tracking)
  package var port31: UInt8 = 0

  /// Port 0x32 full register value
  package var port32: UInt8 = 0

  /// Port 0x40 write register (beep, joystick, calendar, CRT sync)
  package var port40w: UInt8 = 0

  /// Port 0x40 write bit 4 (GHSM): graphic high-speed mode.
  /// When set, the video circuit releases the GVRAM bus early, so a V1S/N
  /// machine no longer pays the long display-period GVRAM wait.
  /// Reference: `SPECS/IO_PORT_MAP.md` port 0x40 write bit 4, BubiC
  /// `pc88.cpp` `Port40_GHSM`.
  @inline(__always)
  package var port40GHSM: Bool { (port40w & 0x10) != 0 }

  /// CPU clock: true=8MHz, false=4MHz
  package var cpuClock8MHz: Bool = true

  /// Boot mode axis: DIP SW3-S0, reported as port 0x31 read bit 6.
  /// 0 = standard (V1S, or N-BASIC), 1 = high speed (V1H / V2).
  ///
  /// This is BubiC's `config.boot_mode == MODE_PC88_V1S || MODE_PC88_N`
  /// (`pc88.cpp:1880` computes the same bit from it). It decides which
  /// GVRAM wait table applies and how the 0xF000 range is routed — it is
  /// *not* the memory-wait DIP, which is `memoryWaitDip` below.
  @inline(__always)
  package var bootModeStandard: Bool { (dipSw2 & 0x40) == 0 }

  /// Memory wait DIP: DIP SW1 bit 6 ("メモリウェイト", ON = add 1 WAIT).
  ///
  /// An axis of its own, independent of `bootModeStandard`. It does not
  /// appear in port 0x30 (`SPECS/DIP_SWITCH.md` — the port only carries
  /// SW1-1..SW1-5), so software cannot read it back and it lives here
  /// rather than in `dipSw1`. Off by default, matching BubiC's
  /// `DIPSWITCH_DEFAULT`. Survives `reset()`, like a real switch.
  package var memoryWaitDip: Bool = false

  /// VRTC flag (set by CRTC during vertical blanking)
  package var vrtcFlag: Bool = false

  /// When true, port 0x09 bit 0 (STOP key) is forced low to skip disk boot
  /// and start N88-BASIC directly (simulates holding STOP during power-on).
  /// Default false: cold boot shows "How many files?" prompt (correct behavior).
  /// Warm boot (STOP held) skips workspace LDIR init, causing E69F garbage.
  package var directBasicBoot: Bool = false

  /// Memory WAIT: accumulated wait T-states from memory access, added by
  /// `addMainWait` / `addTvramWait` / `addGvramWait`. `Machine` reads and
  /// clears this after each CPU step. See `MEMORY_WAIT_STATES.md` for the
  /// tables; the figures range from 0 to 141 T-states for one access.
  package var pendingWaitStates: Int = 0

  /// V2 high-speed text RAM (0xF000-0xFFFF, 4KB).
  /// Separate buffer from mainRAM, used when tvramEnabled=true.
  package var tvram: [UInt8] = Array(repeating: 0x00, count: 4096)

  /// When true, CPU and DMA accesses to 0xF000-0xFFFF route to tvram instead of mainRAM.
  /// Controlled by Port 0x32 bit 4 (TMODE): TMODE=0 → tvram enabled, TMODE=1 → mainRAM.
  package var tvramEnabled: Bool = false

  // MARK: - Mid-frame video registers

  /// The registers `RasterVideoState` tracks, as they are now.
  package var rasterVideoState: RasterVideoState {
    RasterVideoState(
      palette: palette,
      borderColor: borderColor,
      analogBackground: analogBgPalette,
      graphicsDisplayEnabled: graphicsDisplayEnabled,
      graphicsColorMode: graphicsColorMode,
      mode200Line: mode200Line
    )
  }

  /// The frame the CRTC is drawing, and the last one it finished — which is
  /// the one the host renders. nil until a frame has been logged in full.
  private var rasterFrameInProgress = RasterFrame(start: Pc88Bus.powerOnRasterState)
  package private(set) var rasterFrameCompleted: RasterFrame?
  private var rasterLastState = Pc88Bus.powerOnRasterState

  /// Past this many changes a frame, further ones are dropped. 400 lines of
  /// all eight palette entries fit with room to spare.
  private static let rasterLogLimit = 8192

  private static let powerOnRasterState = RasterVideoState(
    palette: Pc88Bus.defaultPalette, borderColor: 0, analogBackground: (0, 0, 0),
    graphicsDisplayEnabled: true, graphicsColorMode: true, mode200Line: true)

  /// Log a write to one of the mid-frame registers, with the scan line it
  /// landed on. Writes that change nothing are not logged.
  private func noteRasterWrite() {
    guard let crtc else { return }
    let now = rasterVideoState
    guard now != rasterLastState else { return }
    rasterLastState = now
    guard rasterFrameInProgress.changes.count < Self.rasterLogLimit else { return }
    rasterFrameInProgress.changes.append((crtc.scanline, now))
  }

  /// The CRTC is back at scan line 0: the frame just drawn is complete.
  package func beginRasterFrame() {
    rasterFrameInProgress.blankingStart = crtc?.dynamicBlankingStart ?? 0
    rasterFrameCompleted = rasterFrameInProgress
    let now = rasterVideoState
    rasterLastState = now
    rasterFrameInProgress = RasterFrame(start: now)
  }

  /// Forget the log, after the registers were set wholesale (reset, load).
  package func resetRasterLog() {
    let now = rasterVideoState
    rasterLastState = now
    rasterFrameInProgress = RasterFrame(start: now)
    rasterFrameCompleted = nil
  }

  // MARK: - Palette

  /// 8-entry palette. Each entry: (blue, red, green) in 3-bit (0-7) range.
  /// Port 0x54-0x5B: each port sets one palette entry.
  /// Digital mode: bit 0=B, bit 1=R, bit 2=G (1 bit per color, stored as 0 or 7).
  /// Analog mode: bit 6=0 → bits 0-2=B, 3-5=R; bit 6=1 → bits 0-2=G.
  package var palette: [(b: UInt8, r: UInt8, g: UInt8)] = Pc88Bus.defaultPalette

  /// Default 8-color palette (standard PC-8801)
  package static let defaultPalette: [(b: UInt8, r: UInt8, g: UInt8)] = [
    (0, 0, 0),  // 0: Black
    (7, 0, 0),  // 1: Blue
    (0, 7, 0),  // 2: Red
    (7, 7, 0),  // 3: Magenta
    (0, 0, 7),  // 4: Green
    (7, 0, 7),  // 5: Cyan
    (0, 7, 7),  // 6: Yellow
    (7, 7, 7),  // 7: White
  ]

  // MARK: - Keyboard

  /// Keyboard reference for port 0x00-0x0E reads
  package weak var keyboard: Keyboard?

  // MARK: - Component References (weak to avoid retain cycles)

  /// Interrupt controller reference for port 0xE4/0xE6 writes
  package weak var interruptController: InterruptControllerRef?

  /// CRTC reference for port 0x50/0x51
  package weak var crtc: CRTC?

  /// YM2608 reference for port 0x44-0x47
  package weak var sound: YM2608?

  /// Logs OPNA data writes as VGM while set. `nil` by default so the port
  /// write path pays only a pointer comparison.
  package var vgmLogger: VGMLogger?

  /// Called when SINTM transitions from masked→unmasked (port 0x32 bit 7: 1→0).
  /// Machine wires this to re-request sound IRQ if the OPNA line is still active.
  package var onSoundUnmask: (() -> Void)?

  /// Debug: main CPU PC, updated by Machine before each step
  package var debugMainPC: UInt16 = 0

  /// Debug: the main CPU is acknowledging an interrupt, set by Machine's
  /// debugger path while it does.
  package var debugInInterrupt = false

  /// SubSystem reference for port 0xFC-0xFF
  package weak var subSystem: SubSystem?

  /// DMA controller reference for port 0x60-0x68
  package weak var dma: DMAController?

  /// uPD1990A calendar chip for port 0x10 / port 0x40 bit 4
  package var calendar: UPD1990A?

  /// μPD8251 USART for port 0x20/0x21 (CMT / RS-232C)
  package var usart: I8251?

  /// Cassette deck — pumps bytes into `usart` while motor is on and
  /// port 0x30 has CMT selected.
  package var cassette: CassetteDeck?

  /// PC-8801 bus mouse (PC-8872). When `enabled`, intercepts OPN port A/B
  /// reads (port 0x45 with reg 0x0E/0x0F selected) and is strobed via
  /// port 0x40 bit 6.
  package var mouse: Mouse?

  /// Current T-state, updated by Machine before each CPU step. Used by the
  /// mouse strobe to measure inter-strobe timing.
  package var currentTState: UInt64 = 0

  // MARK: - Trace

  /// Optional callback invoked on every I/O read/write for trace logging.
  /// Parameters: (port, value, isWrite)
  package var onIOAccess: ((UInt16, UInt8, Bool) -> Void)?

  // MARK: - Debugger access hooks

  /// Optional debugger hooks invoked on every main-bus access. Each
  /// is `nil` by default so the hot path pays only a single pointer
  /// comparison when no debugger is attached. The debugger uses
  /// these to implement memory / I/O breakpoints — it updates its
  /// own paused-state flag; the caller does not inspect a return
  /// value because we cannot unwind a mid-instruction fetch anyway.
  package var onDebuggerMemRead:  ((UInt16) -> Void)?
  package var onDebuggerMemWrite: ((UInt16, UInt8) -> Void)?
  package var onDebuggerIORead:   ((UInt16) -> Void)?
  package var onDebuggerIOWrite:  ((UInt16, UInt8) -> Void)?

  /// Tracks unimplemented ports that have been read (for debugging).
  /// Each port is logged once on first access.
  package var unimplementedReadPorts: Set<UInt8> = []

  /// Tracks unimplemented ports that have been written (for debugging).
  package var unimplementedWritePorts: Set<UInt8> = []

  #if DEBUG
  /// Recent I/O on ports that affect text DMA / overlay eligibility.
  package private(set) var recentTextDMAIO: [TextDMADebugSnapshot.IOEvent] = []
  private let recentTextDMAIOMax = 40
  #endif

  // MARK: - Init

  package init() {}

  /// Reset bus-visible registers and peripheral state.
  ///
  /// A power-on reset initializes DRAM/VRAM to their characteristic startup
  /// pattern. The front-panel RESET key does not clear those RAM contents, and
  /// some software deliberately asks the user to reset after installing data
  /// or flags in RAM.
  package func reset(preserveRAM: Bool = false) {
    if !preserveRAM {
      powerOnRAMInit()
      gvram = Array(repeating: Array(repeating: 0x00, count: 0x4000), count: 3)
      // Extended RAM keeps its installed capacity; only the contents go.
      if let ext = extRAM {
        extRAM = ext.map { card in card.map { Array(repeating: 0x00, count: $0.count) } }
      }
    }

    romModeN88 = true
    ramMode = false
    cdBiosMapped = false
    dictionaryBank = 0
    dictionaryMapped = false
    gvramPlane = -1
    gamMode = false
    evramMode = false
    extROMBank = 0xFF
    n88ExtROMSelect = 0
    extROMEnabled = false
    textWindowOffset = 0
    aluControl1 = 0
    aluControl2 = 0
    aluReg = [0, 0, 0]
    port31 = 0
    port32 = 0
    port40w = 0
    cpuClock8MHz = true
    vrtcFlag = false
    palette = Pc88Bus.defaultPalette
    extRAMWriteEnable = false
    extRAMReadEnable = false
    extRAMCard = 0
    extRAMBank = 0
    extRAMBankRaw = 0
    kanjiAddr1 = 0
    kanjiAddr2 = 0
    port30w = 0
    borderColor = 0
    analogBgPalette = (0, 0, 0)
    layerControl = 0
    colorMode = true
    columns80 = true
    analogPalette = false
    graphicsDisplayEnabled = true
    graphicsColorMode = true
    mode200Line = true
    resetRasterLog()
    pendingWaitStates = 0
    if !preserveRAM {
      powerOnTVRAMInit()
    }
    tvramEnabled = true  // Port 0x32 initial=0x00 → TMODE=0 → tvram enabled
    nBasicROMWarned = false
    calendar?.reset()
    unimplementedReadPorts.removeAll()
    unimplementedWritePorts.removeAll()
    #if DEBUG
    recentTextDMAIO.removeAll()
    #endif
  }

  // MARK: - Power-on RAM Init

  /// QUASI88-compatible power-on RAM pattern.
  ///
  /// On real hardware the charge pattern of the DRAM cells makes 0x00 and 0xFF
  /// alternate. The N88-BASIC ROM's initialization code depends on it.
  private func powerOnRAMInit() {
    // QUASI88-compatible: power_on_ram_init (pc88main.c:3274-3333)
    // DRAM power-on pattern — some commercial software depends on specific values.
    mainRAM = Array(repeating: 0x00, count: 65536)

    // Step 1: 0x0000-0x3FFF — address-dependent 0x00/0xFF alternating blocks
    for addrBase in stride(from: 0, to: 0x4000, by: 0x100) {
      var data: UInt8

      if (addrBase & 0x0D00) == 0x0100 || (addrBase & 0x0D00) == 0x0C00 {
        data = 0xFF  // x100, x300, xC00, xE00
      } else if (addrBase & 0x0F00) == 0x0500 && (addrBase & 0x2000) == 0x0000 {
        data = 0xFF  // 0500, 1500
      } else if (addrBase & 0x0F00) == 0x0A00 && (addrBase & 0x3000) != 0x0000 {
        data = 0xFF  // 1A00, 2A00, 3A00
      } else {
        data = 0x00
      }

      for i in 0..<4 {
        let base = addrBase + i * 64
        for j in 0..<16 { mainRAM[base + j] = data }
        for j in 16..<32 { mainRAM[base + j] = data ^ 0xFF }
        for j in 32..<48 { mainRAM[base + j] = data }
        for j in 48..<64 { mainRAM[base + j] = data ^ 0xFF }
        data ^= 0xFF
      }
    }

    // Step 2: 0x4000-0x7FFF — bitwise inverse of 0x0000-0x3FFF
    for addr in 0x4000..<0x8000 {
      mainRAM[addr] = mainRAM[addr &- 0x4000] ^ 0xFF
    }

    // Step 3: 0x8000-0xFFFF — mirror descending from 0x7F00
    for addrBase in stride(from: 0x8000, to: 0x10000, by: 0x100) {
      let srcBase = 0x7F00 &- (addrBase &- 0x8000)
      for i in 0..<0x100 {
        mainRAM[addrBase + i] = mainRAM[srcBase + i]
      }
    }

    // Step 4: 0xFF00-0xFFFE = 0xFF, 0xFFFF = 0x00
    // Required by: スキーム (0xFFFF==0x00), 天使たちの午後2 (0xFFF8..0xFFFF OR != 0)
    for addr in 0xFF00..<0xFFFF {
      mainRAM[addr] = 0xFF
    }
    mainRAM[0xFFFF] = 0x00

    // Warm boot save area: directBasicBoot path (STOP key held) skips ROM LDIR
    // and 0x72CD reads E6C0-E6C2 → ports 0x30/0x40/0x31. Pre-initialize with safe defaults.
    mainRAM[0xE6C0] = 0x01  // port 0x30: 80-column, color mode
    mainRAM[0xE6C1] = 0x00  // port 0x40: all controls off
    mainRAM[0xE6C2] = 0x01  // port 0x31: 200LINE=1, MMODE=0, RMODE=0

    // N88-BASIC's stack base (EB07-EB08), which the ROM leaves unset when it boots
    // a disk. テニスフリーク stores a marker (88H) at FFFF, jumps to BASIC's Ok, and
    // runs only when a RESET then finds the marker. The pattern above gives 0000
    // here, so BASIC's first push lands on FFFF and wipes the marker every time;
    // with FFFF, the other phase of the same DRAM stripes, it starts at FFFE.
    mainRAM[0xEB07] = 0xFF
    mainRAM[0xEB08] = 0xFF
  }

  /// Power-on pattern of the text RAM tail.
  ///
  /// F000-FFFF reads text RAM from the first instruction on (port 0x32 TMODE=0),
  /// so the tail pattern set in main RAM by `powerOnRAMInit` is hidden behind
  /// it. FF00-FFFE are 0xFF and FFFF is 0x00 here too. The IPL of
  /// 天使たちの午後2 clears RAM and restarts when FFF8-FFFF are not all zero, so
  /// with all zeros it skipped that and stalled on a cold boot.
  private func powerOnTVRAMInit() {
    tvram = Array(repeating: 0x00, count: 4096)
    for i in 0xF00..<0xFFF { tvram[i] = 0xFF }
  }

  // MARK: - Bus Protocol

  /// Main RAM / ROM access wait states, following BubiC `pc88.cpp`
  /// `get_main_wait()`. See `MEMORY_WAIT_STATES.md` §2.2.
  ///
  /// At 4MHz only a read with the memory-wait DIP on costs anything. At
  /// 8MHz every access costs 1T (this is not an 8MHzH machine) and the DIP
  /// adds a second one to reads and writes alike.
  @inline(__always)
  private func addMainWait(read: Bool) {
    if cpuClock8MHz {
      pendingWaitStates += 1
      if memoryWaitDip { pendingWaitStates += 1 }
    } else if memoryWaitDip && read {
      pendingWaitStates += 1
    }
  }

  /// TVRAM (0xF000-0xFFFF) access wait states, following BubiC `pc88.cpp`
  /// `get_tvram_wait()`. See `MEMORY_WAIT_STATES.md` §2.3.
  ///
  /// At 8MHz the figures are fixed — BubiC's comment is "memory wait do not
  /// effect" — so the DIP only shows up in the 4MHz read.
  @inline(__always)
  private func addTvramWait(read: Bool) {
    if cpuClock8MHz {
      pendingWaitStates += read ? 2 : 1
    } else if memoryWaitDip && read {
      pendingWaitStates += 1
    }
  }

  /// GVRAM access wait states, following BubiC `pc88.cpp` `get_gvram_wait()`
  /// (the "XM8 version 1.20" wait model). See `MEMORY_WAIT_STATES.md` §2.4
  /// for the full table.
  ///
  /// The V1S/N figures are the ones that matter. While the graphic screen is
  /// being displayed, the video circuit holds the GVRAM bus for most of the
  /// scanline and the CPU waits 68 to 141 T-states for a single byte — one to
  /// two orders of magnitude more than an ordinary memory access. That is why
  /// PC-88 software waits for VRTC before touching GVRAM, and it is what
  /// paces every V1S title's drawing.
  ///
  /// Two things call the wait off: vertical blanking, when the video circuit
  /// is not fetching, and GHSM (port 0x40 write bit 4), which releases the bus
  /// early. Either one drops V1S/N back to the V1H/V2 figures.
  ///
  /// A 24kHz monitor costs more than a 15kHz one (114/141 against 68/90) —
  /// more scanlines, more fetching. The ratio is 1.57, not the 2.0 the line
  /// count would suggest; no primary source for that number has been found,
  /// so it is carried over from the reference implementations as-is.
  @inline(__always)
  private func addGvramWait(read: Bool) {
    guard graphicsDisplayEnabled else {
      // Graphic off: 8MHz is a flat +3; at 4MHz only a read with the
      // memory-wait DIP on costs anything.
      if cpuClock8MHz {
        pendingWaitStates += 3
      } else if memoryWaitDip && read {
        pendingWaitStates += 1
      }
      return
    }
    if videoHoldsGvramBus {
      // V1S / N, graphic displayed, video circuit holding the bus.
      pendingWaitStates += gvramAccessWait
      return
    }
    // V1H/V2, or V1S/N let off by GHSM or vertical blanking.
    if cpuClock8MHz {
      pendingWaitStates += vrtcFlag ? 3 : 5
    } else if !vrtcFlag {
      pendingWaitStates += 2
    }
  }

  /// True while the video circuit is holding the GVRAM bus: V1S/N, graphics
  /// on screen, GHSM off, and the beam in the active display.
  @inline(__always)
  private var videoHoldsGvramBus: Bool {
    graphicsDisplayEnabled && bootModeStandard && !port40GHSM && !vrtcFlag
  }

  /// What one GVRAM byte costs while the video circuit has the bus.
  @inline(__always)
  private var gvramAccessWait: Int {
    if cpuClock8MHz {
      return monitorType == .khz24 ? 141 : 90
    }
    return monitorType == .khz24 ? 114 : 68
  }

  /// What an opcode fetch costs — anywhere in memory — while the video
  /// circuit has the GVRAM bus and the 0xC000-0xFFFF window is on it.
  ///
  /// vraminfo: 「V1 モードでは VRAM を「選択しているだけで」実行速度が
  /// 遅くなります。メモリ空間の $C000-$FFFF がメイン RAM 以外の状態に
  /// あるときは実行速度が低下します」. Its test is an empty register loop
  /// at 0xB000 that never touches 0xC000 and up: 6 seconds with main RAM in
  /// the window, 22 seconds with a plane selected.
  ///
  /// The loop sets the figure. It is 36.6 T-states an iteration against
  /// 134.1, and it fetches four opcodes an iteration; the 36.6 already
  /// includes the time the text DMA takes (`scheduleTextDMASteal`). Fitting
  /// the fetch charge so that VRAMTEST V (the same loop) runs 3.65 times
  /// slower with a plane selected gives 34 T-states at 4MHz / 24kHz, three
  /// tenths of what an access itself costs.
  ///
  /// The page's other measurement does not agree any more.
  /// `LINE (0,0)-(639,199),I,BF` seven times over takes 34 seconds in
  /// standard mode against 17 with GHSM on, 202 T-states a byte written. The
  /// DMA's share leaves 168 of CPU time, and the access wait explains 112, so
  /// BASIC's four-odd fetches a byte get only ~14 each. BASIC's fetch count
  /// is a guess and the loop is a clean measurement, so the loop wins.
  ///
  /// The other three cases (8MHz, 15kHz) follow the access wait by the same
  /// ratio, for want of anything to measure them against.
  @inline(__always)
  private var gvramSelectedFetchWait: Int {
    gvramAccessWait * 3 / 10
  }

  /// True when the 0xC000-0xFFFF window is showing GVRAM rather than main
  /// RAM / TVRAM, mirroring BubiC `pc88.cpp` `update_gvram_sel()`.
  ///
  /// In EVRAM mode (port 0x32 bit 6) the ALU takes over and the window counts
  /// as selected only when GAM (port 0x35 bit 7) is on; otherwise it follows
  /// the plane latch set by ports 0x5C-0x5F.
  @inline(__always)
  private var gvramSelected: Bool {
    evramMode ? gamMode : gvramPlane >= 0
  }

  /// Opcode fetch (M1) wait states, following BubiC `pc88.cpp`
  /// `get_m1_wait()`. See `MEMORY_WAIT_STATES.md` §2.1.
  ///
  /// This is charged *on top of* the ordinary read wait for the same address
  /// — BubiC's `fetch_op` does `read_data8w` first and then adds the M1
  /// figure — so `opcodeRead` calls `memRead` and then this.
  ///
  /// At 8MHz the figure is always 0, and the memory-wait DIP being on also
  /// silences it, so the whole thing only bites at 4MHz with the DIP off.
  /// There it splits by boot mode: V1S/N pays 1T on *every* opcode fetch
  /// regardless of address (M1 happens once per instruction, so that is
  /// roughly a 10% slowdown), while V1H/V2 pays only when fetching from the
  /// TVRAM window at 0xF000 and that window is really showing TVRAM.
  @inline(__always)
  private func addM1Wait(_ addr: UInt16) {
    guard !cpuClock8MHz, !memoryWaitDip else { return }
    if bootModeStandard {
      // V1S or N
      pendingWaitStates += 1
      return
    }
    // V1H or V2 — TVRAM only.
    if addr & 0xF000 == 0xF000 && !gvramSelected && tvramEnabled {
      pendingWaitStates += 1
    }
  }

  package func opcodeRead(_ addr: UInt16) -> UInt8 {
    let value = memRead(addr)
    addM1Wait(addr)
    // Selecting GVRAM is enough to slow the CPU down, wherever it happens to
    // be running from — see `gvramSelectedFetchWait`. Charged per fetch, so
    // it is the whole program that slows, not just the drawing.
    if gvramSelected && videoHoldsGvramBus {
      pendingWaitStates += gvramSelectedFetchWait
    }
    return value
  }

  package func memRead(_ addr: UInt16) -> UInt8 {
    onDebuggerMemRead?(addr)
    switch addr {
    case 0x0000..<0x6000:
      addMainWait(read: true)
      // Extended RAM read
      if extRAMReadEnable, let ext = extRAM,
         extRAMCard < ext.count, extRAMBank < ext[extRAMCard].count {
        return ext[extRAMCard][extRAMBank][Int(addr)]
      }
      // 0x0000-0x5FFF: ROM (24KB) or RAM
      if ramMode {
        return mainRAM[Int(addr)]
      }
      return readROM(addr)

    case 0x6000..<0x8000:
      addMainWait(read: true)
      // Extended RAM read
      if extRAMReadEnable, let ext = extRAM,
         extRAMCard < ext.count, extRAMBank < ext[extRAMCard].count {
        return ext[extRAMCard][extRAMBank][Int(addr)]
      }
      // MMODE=1 (64KB RAM mode): return mainRAM (QUASI88 confirmed)
      if ramMode {
        return mainRAM[Int(addr)]
      }
      // The CD BIOS covers the whole ROM area. Every BIOS path that selects
      // an extension ROM switches the CD BIOS off first (0x0597).
      if cdBiosMapped {
        return readROM(addr)
      }
      // Ext ROM (4th ROM / external expansion) is only valid in N88 mode.
      // QUASI88 pc88main.c:411-422: in N-BASIC mode, 0x6000-0x7FFF always
      // comes from main_rom_n[0x6000] regardless of port 0x71 state.
      if romModeN88 {
        // 0x6000-0x7FFF: ROM bank
        // When ext ROM is selected (port 0x71 bit 0 = 0):
        //   - If ext ROM data loaded → return ext ROM bank data
        //   - If ext ROM not loaded → return 0xFF (open bus, like empty socket)
        // When ext ROM is NOT selected → return standard ROM
        if extROMEnabled {
          if let extBanks = n88ExtROM {
            let bank = Int(n88ExtROMSelect & 0x03)
            if bank < extBanks.count {
              return extBanks[bank][Int(addr) - 0x6000]
            }
          }
          return 0xFF  // ext ROM selected but not loaded → open bus
        }
        // Port 0x71 bits 7-1 select external expansion ROMs (active low).
        // If any external slot is selected and no board is emulated, the bus is open.
        // The internal N88 ext ROM line (bit 0) has priority when also active.
        if externalExtROMSelected {
          return 0xFF
        }
      }
      return readROM(addr)

    case 0x8000..<0x8400:
      addMainWait(read: true)
      // Text window: with MMODE=0 and RMODE=0 (N88-BASIC ROM), map to an
      // address in mainRAM based on textWindowOffset.
      // Reference: QUASI88 pc88main.c:555, BubiC pc88.cpp:777.
      // BubiC never diverts a text-window access to tvram, not even in the
      // F000h range; it always reads and writes the RAM shadow directly.
      if !ramMode && romModeN88 {
        let ramAddr = (Int(textWindowOffset) << 8) + Int(addr & 0x03FF)
        return mainRAM[ramAddr & 0xFFFF]
      }
      return mainRAM[Int(addr)]

    case 0x8400..<0xC000:
      addMainWait(read: true)
      // Always main RAM
      return mainRAM[Int(addr)]

    case 0xC000...0xFFFF:
      // GVRAM or main RAM (QUASI88 main_memory_vram_mapping + ALU_read)
      let offset = Int(addr) - 0xC000
      if evramMode {
        if gamMode {
          // ALU read: load all 3 planes into registers, return comparison
          addGvramWait(read: true)
          aluReg[0] = gvram[0][offset]
          aluReg[1] = gvram[1][offset]
          aluReg[2] = gvram[2][offset]
          var b = aluReg[0]; if (aluControl2 & 0x01) == 0 { b ^= 0xFF }
          var r = aluReg[1]; if (aluControl2 & 0x02) == 0 { r ^= 0xFF }
          var g = aluReg[2]; if (aluControl2 & 0x04) == 0 { g ^= 0xFF }
          return b & r & g
        }
        // evramMode + !gamMode: mainRAM/tvram access
        return readDictionaryOrMain(addr)
      }
      // Independent mode: bank access via gvramPlane
      if gvramPlane >= 0 && gvramPlane < 3 {
        addGvramWait(read: true)
        return gvram[gvramPlane][offset]
      }
      return readDictionaryOrMain(addr)

    default:
      return mainRAM[Int(addr)]
    }
  }

  /// `memRead` without its side effects: the wait states it charges, the ALU
  /// latches an ALU-mode GVRAM read loads, and the debugger's read hook. For
  /// tools that look at memory without disturbing the run.
  package func peek(_ addr: UInt16) -> UInt8 {
    let waits = pendingWaitStates
    let latches = aluReg
    let hook = onDebuggerMemRead
    onDebuggerMemRead = nil
    defer {
      pendingWaitStates = waits
      aluReg = latches
      onDebuggerMemRead = hook
    }
    return memRead(addr)
  }

  /// `memWrite` without the wait states it charges or the debugger's write
  /// hook: the store the CPU would make, for tools that patch memory.
  package func poke(_ addr: UInt16, value: UInt8) {
    let waits = pendingWaitStates
    let hook = onDebuggerMemWrite
    onDebuggerMemWrite = nil
    defer {
      pendingWaitStates = waits
      onDebuggerMemWrite = hook
    }
    memWrite(addr, value: value)
  }

  /// What the CPU reaches through each part of the address space right now,
  /// following the same decisions as `memRead` and `memWrite`.
  package func mappingDescription() -> [(start: UInt16, end: UInt16, read: String, write: String)] {
    func extRAMSelected(_ enabled: Bool) -> Bool {
      guard enabled, let ext = extRAM else { return false }
      return extRAMCard < ext.count && extRAMBank < ext[extRAMCard].count
    }
    let extName = "ext-ram card \(extRAMCard) bank \(extRAMBank)"
    let extRead = extRAMSelected(extRAMReadEnable)
    let lowWrite = extRAMSelected(extRAMWriteEnable) ? extName : "ram"
    let rom = cdBiosMapped ? "cd-bios" : romModeN88 ? "n88-rom" : "n-rom"

    var map: [(start: UInt16, end: UInt16, read: String, write: String)] = []
    map.append((0x0000, 0x5FFF, extRead ? extName : ramMode ? "ram" : rom, lowWrite))

    let upperROM: String
    if extRead {
      upperROM = extName
    } else if ramMode {
      upperROM = "ram"
    } else if !cdBiosMapped && romModeN88 && extROMEnabled {
      let bank = Int(n88ExtROMSelect & 0x03)
      upperROM = bank < (n88ExtROM?.count ?? 0) ? "n88-ext-rom bank \(bank)" : "open bus"
    } else if !cdBiosMapped && romModeN88 && externalExtROMSelected {
      upperROM = "open bus"
    } else {
      upperROM = rom
    }
    map.append((0x6000, 0x7FFF, upperROM, lowWrite))

    if !ramMode && romModeN88 {
      let base = Int(textWindowOffset) << 8
      let window = String(format: "ram %04X-%04X (text window)", base, (base + 0x3FF) & 0xFFFF)
      map.append((0x8000, 0x83FF, window, window))
    } else {
      map.append((0x8000, 0x83FF, "ram", "ram"))
    }
    map.append((0x8400, 0xBFFF, "ram", "ram"))

    if evramMode && gamMode {
      map.append((0xC000, 0xFFFF, "gvram-alu", "gvram-alu"))
    } else if !evramMode && (0..<3).contains(gvramPlane) {
      let plane = ["gvram-blue", "gvram-red", "gvram-green"][gvramPlane]
      map.append((0xC000, 0xFFFF, plane, plane))
    } else {
      let dictionary = dictionaryMapped && dictionaryROM != nil ? "dictionary-rom bank \(dictionaryBank)" : nil
      let text = cpuUsesTvramForTextArea ? "tvram" : "ram"
      map.append((0xC000, 0xEFFF, dictionary ?? "ram", "ram"))
      map.append((0xF000, 0xFFFF, dictionary ?? text, text))
    }
    return map
  }

  /// Where a write to `addr` lands right now, following the same decisions
  /// as `memWrite`, and whether the GVRAM ALU decides the bytes. Through the
  /// ALU it is every plane the ALU changes. Empty when the write goes nowhere.
  package func writeLocations(_ addr: UInt16) -> (locations: [MemoryLocation], viaALU: Bool) {
    func ram(_ offset: Int) -> [MemoryLocation] { [MemoryLocation(.region(.mainRAM), offset)] }
    let planes: [PC88.MemoryRegion] = [.gvramBlue, .gvramRed, .gvramGreen]
    switch addr {
    case 0x0000..<0x8000:
      if extRAMWriteEnable, let ext = extRAM, extRAMCard < ext.count, extRAMBank < ext[extRAMCard].count {
        return ([MemoryLocation(.extRAM(card: extRAMCard, bank: extRAMBank), Int(addr))], false)
      }
      return (ram(Int(addr)), false)
    case 0x8000..<0x8400:
      if !ramMode && romModeN88 {
        return (ram(((Int(textWindowOffset) << 8) + Int(addr & 0x03FF)) & 0xFFFF), false)
      }
      return (ram(Int(addr)), false)
    case 0x8400..<0xC000:
      return (ram(Int(addr)), false)
    default:
      let offset = Int(addr) - 0xC000
      if evramMode && gamMode {
        let written: [Int] = switch aluControl2 & 0x30 {
        case 0x00:
          // A plane whose two control bits are both set is left alone.
          (0..<3).filter { (aluControl1 >> $0) & 0x11 != 0x11 }
        case 0x10: [0, 1, 2]
        case 0x20: [0]
        default: [1]
        }
        return (written.map { MemoryLocation(.region(planes[$0]), offset) }, true)
      }
      if !evramMode && (0..<3).contains(gvramPlane) {
        return ([MemoryLocation(.region(planes[gvramPlane]), offset)], false)
      }
      if cpuUsesTvramForTextArea && addr >= 0xF000 {
        return ([MemoryLocation(.region(.textVRAM), Int(addr) - 0xF000)], false)
      }
      return (ram(Int(addr)), false)
    }
  }

  package func memWrite(_ addr: UInt16, value: UInt8) {
    onDebuggerMemWrite?(addr, value)
    switch addr {
    case 0x0000..<0x8000:
      addMainWait(read: false)
      // Extended RAM write (in-place to avoid CoW copy of nested arrays)
      if extRAMWriteEnable, extRAM != nil,
         extRAMCard < extRAM!.count, extRAMBank < extRAM![extRAMCard].count {
        extRAM![extRAMCard][extRAMBank][Int(addr)] = value
        return
      }
      mainRAM[Int(addr)] = value

    case 0x8000..<0x8400:
      addMainWait(read: false)
      // Text window: with MMODE=0 and RMODE=0 (N88-BASIC ROM).
      if !ramMode && romModeN88 {
        let ramAddr = (Int(textWindowOffset) << 8) + Int(addr & 0x03FF)
        mainRAM[ramAddr & 0xFFFF] = value
      } else {
        mainRAM[Int(addr)] = value
      }

    case 0x8400..<0xC000:
      addMainWait(read: false)
      mainRAM[Int(addr)] = value

    case 0xC000...0xFFFF:
      // GVRAM or main RAM (QUASI88/BubiC: dual-mode logic)
      let offset = Int(addr) - 0xC000
      if evramMode {
        if gamMode {
          // ALU write: GDM selects operation mode
          addGvramWait(read: false)
          let gdm = aluControl2 & 0x30
          switch gdm {
          case 0x00: applyALU(addr: offset, value: value)
          case 0x10:
            gvram[0][offset] = aluReg[0]
            gvram[1][offset] = aluReg[1]
            gvram[2][offset] = aluReg[2]
          case 0x20: gvram[0][offset] = aluReg[1]
          default:   gvram[1][offset] = aluReg[0]  // 0x30
          }
        } else {
          // evramMode + !gamMode: mainRAM/tvram access
          writeMainOrTvram(addr, value: value)
        }
      } else if gvramPlane >= 0 && gvramPlane < 3 {
        // Independent mode: direct write to selected plane
        addGvramWait(read: false)
        gvram[gvramPlane][offset] = value
      } else {
        writeMainOrTvram(addr, value: value)
      }

    default:
      mainRAM[Int(addr)] = value
    }
  }

  /// True when CPU accesses to 0xF000-0xFFFF should target the dedicated
  /// tvram buffer. Per QUASI88 `pc88main.c:365-370`/`:583-605`:
  ///   - V1S / !high_mode: always tvram (TMODE is ignored on CPU side —
  ///     the hidden main_high_ram bank is exclusive to high mode).
  ///   - V1H/V2 + TMODE=0: tvram (text display).
  ///   - V1H/V2 + TMODE=1: mainRAM (main_high_ram hidden buffer).
  @inline(__always)
  private var cpuUsesTvramForTextArea: Bool {
    // bootModeStandard == !swH == !high_mode
    tvramEnabled || bootModeStandard
  }

  /// Read from the dictionary ROM when it is mapped, else main RAM or tvram
  /// (0xC000-0xFFFF with no GVRAM selected). Mapped, the ROM covers the
  /// whole window, the text area at 0xF000 included.
  @inline(__always)
  private func readDictionaryOrMain(_ addr: UInt16) -> UInt8 {
    if dictionaryMapped, let rom = dictionaryROM {
      addMainWait(read: true)
      let index = Int(dictionaryBank) << 14 | Int(addr & 0x3FFF)
      return index < rom.count ? rom[index] : 0xFF
    }
    return readMainOrTvram(addr)
  }

  /// Read from mainRAM or tvram (0xC000-0xFFFF fallthrough path).
  @inline(__always)
  private func readMainOrTvram(_ addr: UInt16) -> UInt8 {
    if cpuUsesTvramForTextArea && addr >= 0xF000 {
      addTvramWait(read: true)
      return tvram[Int(addr) - 0xF000]
    }
    addMainWait(read: true)
    return mainRAM[Int(addr)]
  }

  /// A byte written by DMA (the CD-ROM drive on channel 1). DMA addresses
  /// main RAM directly — no ROM, text window or GVRAM mapping and no wait
  /// for the CPU — except that the text area above 0xF000 goes where a CPU
  /// write would, so the CPU can read it back.
  package func dmaWrite(_ addr: UInt16, value: UInt8) {
    if addr >= 0xF000 && cpuUsesTvramForTextArea {
      tvram[Int(addr) - 0xF000] = value
    } else {
      mainRAM[Int(addr)] = value
    }
  }

  /// Write to mainRAM or tvram (0xC000-0xFFFF fallthrough path).
  @inline(__always)
  private func writeMainOrTvram(_ addr: UInt16, value: UInt8) {
    if cpuUsesTvramForTextArea && addr >= 0xF000 {
      addTvramWait(read: false)
      tvram[Int(addr) - 0xF000] = value
      return
    }
    addMainWait(read: false)
    mainRAM[Int(addr)] = value
  }

  package func ioRead(_ port: UInt16) -> UInt8 {
    onDebuggerIORead?(port)
    let rawPort = UInt8(port & 0xFF)
    let port8 = normalizeIOPort(rawPort)
    let value = _ioReadInternal(port8)
    #if DEBUG
    recordTextDMAIO(port: port8, value: value, isWrite: false)
    #endif
    onIOAccess?(UInt16(rawPort), value, false)
    return value
  }

  private func _ioReadInternal(_ port8: UInt8) -> UInt8 {
    switch port8 {
    // Keyboard matrix (0x00-0x0E)
    // Port 0x09 row 9 bit 0 = STOP key.
    // At boot, ROM checks this bit: bit0=0 (STOP pressed) → skip disk boot → direct BASIC.
    // We force bit 0 = 0 when no disk is mounted to simulate holding STOP at boot,
    // matching real PC-88 behavior for diskless operation (direct N88-BASIC start).
    case 0x09:
      let row9 = keyboard?.readRow(0x09) ?? 0xFF
      // directBasicBoot only applies in N88-BASIC ROM mode.
      // N-BASIC ROM has its own STOP key check that must see raw state.
      if directBasicBoot && romModeN88 { return row9 & 0xFE }
      return row9

    case 0x00...0x0E:
      return keyboard?.readRow(port8) ?? 0xFF

    // USART (uPD8251C) — CMT / RS-232C
    case 0x20:
      return usart?.readData() ?? 0x00
    case 0x21:
      return usart?.readStatus() ?? 0x05

    // DIP switch 1
    case 0x30:
      return dipSwitch1()

    // DIP switch 2
    case 0x31:
      return dipSwitch2()

    // Port 0x32 read
    case 0x32:
      return port32

    // Port 0x40 read: VRTC flag, control signals
    // QUASI88 (pc88main.c:3199 in_ctrl_signal): exposes the ROM/DISK
    // boot strap on bit 3 via `ctrl_boot = boot_from_rom ? SW_ROMBOOT : 0`.
    // The N88 IPL ROM reads this bit at boot to choose ROM vs disk boot,
    // so dipSw2 bit 3 MUST surface here — without it the auto-switch in
    // `EmulatorViewModel.performReset` is invisible to the BIOS and the
    // machine always falls into "Insert correct disk" prompts even with
    // drive 0 empty. (BubiC's port 0x40 omits bit 3, but BubiC handles
    // boot-mode selection via a separate internal path; copying that
    // shape without the matching plumbing breaks the strap entirely.)
    // bits: 7-6=always 1, 5=VRTC, 4=calendar CDO, 3=ROM boot strap, 2=DCD
    case 0x40:
      var value: UInt8 = 0xC0  // bits 7-6 always 1
      if vrtcFlag { value |= 0x20 }  // bit 5: VRTC
      if calendar?.cdo == true { value |= 0x10 }  // bit 4: calendar CDO
      if (dipSw2 & 0x08) != 0 { value |= 0x08 }  // bit 3: ROM boot strap
      // bit 2: USART DCD. With a tape loaded, reflects CMT carrier
      // detection; otherwise defaults to 1 (matches QUASI88 stub).
      if let deck = cassette, deck.isLoaded {
        if deck.dcd { value |= 0x04 }
      } else {
        value |= 0x04
      }
      // bit 1: SHG — monitor type (hardware config).
      // XM8: hireso ? 0 : 2. QUASI88: HIGH_MODE ? 0 : 2.
      // PC-8801-FA has a 24kHz monitor (hireso) → bit 1 = 0.
      // 15kHz monitor → bit 1 = 1 (0x02).
      // Until 1.5.0 this comment described the spec but nothing ever set the
      // bit, so software always saw a 24kHz monitor. `.khz24` stays the
      // default precisely so that titles which branch on SHG (400-line
      // capability) keep the behaviour they have today.
      if monitorType == .khz15 { value |= 0x02 }
      return value

    // YM2608 ports
    case 0x44:
      return sound?.readStatus() ?? 0x00

    case 0x45:
      // Bus mouse intercept: when mouse mode is active, the OPN port A/B
      // (SSG reg 0x0E/0x0F) reads return mouse movement/buttons instead.
      if let m = mouse, m.enabled, let s = sound {
        if s.selectedAddr == 0x0E { return m.readData() }
        if s.selectedAddr == 0x0F { return m.readButtons() }
      }
      return sound?.readData() ?? 0x00

    case 0x46:
      return sound?.readExtStatus() ?? 0x00

    case 0x47:
      return sound?.readExtData() ?? 0x00

    // CRTC
    case 0x50:
      return crtc?.readParameter() ?? 0x00

    case 0x51:
      return crtc?.readStatus() ?? 0x00

    // GVRAM plane state — one-hot bitmask | 0xF8
    // QUASI88: (1 << memory_bank) | 0xF8  (bank: 0=B, 1=R, 2=G, 3=main)
    // BubiC: gvram_plane | 0xF8  (plane: 1=B, 2=R, 4=G, 0=main)
    // Returns: 0xF9=Blue, 0xFA=Red, 0xFC=Green, 0xF8=mainRAM
    case 0x5C:
      let bank = gvramPlane < 0 ? 3 : gvramPlane
      return UInt8(truncatingIfNeeded: (1 << bank) | 0xF8)

    // DMA controller
    case 0x60...0x68:
      return dma?.ioRead(port8) ?? 0xFF

    // CPU clock indicator (QUASI88: CPU_CLOCK_4HMZ = 0x80)
    case 0x6E:
      return cpuClock8MHz ? 0x00 : 0x80

    // Text window offset
    case 0x70:
      return textWindowOffset

    // Extended ROM bank select (read-back: returns last written value)
    // QUASI88/BubiC: both initialize to 0xFF and return the written value
    case 0x71:
      return extROMBank

    // Extended RAM mode (QUASI88: ~ext_ram_ctrl | 0xEE)
    case 0xE2:
      let ctrl: UInt8 = (extRAMReadEnable ? 0x01 : 0) | (extRAMWriteEnable ? 0x10 : 0)
      return ~ctrl | 0xEE

    // Extended RAM card/bank select readback.
    // QUASI88 non-linear ("実機っぽく") encoding (`pc88main.c:1772-1804`):
    //   cards<=4: bank | 0xF0
    //   cards==8: bank<8 → bank | 0xF0, else ((bank & 0x18)<<1) | (bank & 0x07)
    // Returns 0xFF when no card is selected. Software probes installed
    // capacity by writing each bank value and checking the readback.
    case 0xE3:
      let cards = extramCardCount
      guard cards > 0, extRAMCard != 0xFF else { return 0xFF }
      let bank = (extRAMCard << 2) | (extRAMBank & 0x03)
      if cards <= 4 {
        return UInt8(bank & 0x0F) | 0xF0
      }
      if cards == 8 {
        if bank < 8 { return UInt8(bank) | 0xF0 }
        return UInt8(((bank & 0x18) << 1) | (bank & 0x07))
      }
      return 0xFF

    // Kanji ROM Level 1 data (port 0xE9 = left, 0xE8 = right)
    case 0xE8:
      // Read right half of kanji glyph row
      if let rom = kanjiROM1 {
        let addr = Int(kanjiAddr1) * 2 + 1
        if addr < rom.count { return rom[addr] }
      }
      return 0xFF

    case 0xE9:
      // Read left half of kanji glyph row
      if let rom = kanjiROM1 {
        let addr = Int(kanjiAddr1) * 2
        if addr < rom.count { return rom[addr] }
      }
      return 0xFF

    // Kanji ROM Level 2 data (port 0xED = left, 0xEC = right)
    case 0xEC:
      // Read right half of kanji glyph row
      if let rom = kanjiROM2 {
        let addr = Int(kanjiAddr2) * 2 + 1
        if addr < rom.count { return rom[addr] }
      }
      return 0xFF

    case 0xED:
      // Read left half of kanji glyph row
      if let rom = kanjiROM2 {
        let addr = Int(kanjiAddr2) * 2
        if addr < rom.count { return rom[addr] }
      }
      return 0xFF

    // PIO (sub-CPU communication)
    case 0xFC...0xFF:
      return subSystem?.pioRead(port: port8) ?? 0xFF

    // CD-ROM drive. The CD BIOS treats 0xCD from port 0x99 as a machine
    // that switches it through port 0x71 instead (0x0524); not this one.
    case 0x90...0x9F where port8 != 0x99:
      return cdrom?.ioRead(port8) ?? 0xFF

    default:
      if unimplementedReadPorts.insert(port8).inserted {
        busLog.debug("Unimplemented I/O READ port 0x\(hex(port8))")
      }
      return 0xFF  // Unmapped ports return 0xFF
    }
  }

  package func ioWrite(_ port: UInt16, value: UInt8) {
    onDebuggerIOWrite?(port, value)
    let rawPort = UInt8(port & 0xFF)
    let port8 = normalizeIOPort(rawPort)
    #if DEBUG
    recordTextDMAIO(port: port8, value: value, isWrite: true)
    #endif
    onIOAccess?(UInt16(rawPort), value, true)

    switch port8 {
    // Port 0x00: PCG-8800 pattern data, and the QUASI88-compatible
    // high-speed CMT load trigger. Hudson's boot monitor exits BASIC
    // after CLOAD, drops two `OUT 0,0` (PCG reset), then `G BA00` —
    // the fast-loader runs on the first OUT and copies the machine-code
    // body from the tape into RAM so the G command has somewhere to
    // jump to. See QUASI88 pc88main.c:960-967.
    //
    // Like QUASI88, the fast-loader stays off when DIP switch 1 selects
    // N-BASIC while a PCG is fitted: PCG-8100/8800 software is N-BASIC
    // software and writes port 0x00 for every pattern byte, which would
    // otherwise eat a mounted tape. Without a card, N-BASIC keeps the
    // fast-loader, as before the PCG existed.
    case 0x00:
      if let pcg {
        pcg.write(port: port8, value: value)
        if !dipSwitchSelectsNBasic { performHighSpeedTapeLoad() }
      } else {
        performHighSpeedTapeLoad()
      }

    // PCG-8800: address, control and code select; 8253 counters.
    case 0x01...0x03, 0x0C...0x0F:
      pcg?.write(port: port8, value: value)

    // USART (uPD8251C)
    case 0x20:
      usart?.writeData(value)
    case 0x21:
      usart?.writeControl(value)

    // Port 0x30: System control (QUASI88: SYS_CTRL)
    case 0x30:
      port30w = value
      columns80 = (value & 0x01) != 0       // bit 0: SYS_CTRL_80 (1=80col, 0=40col)
      colorMode = (value & 0x02) == 0       // bit 1: SYS_CTRL_MONO (0=color, 1=mono)
      // bit 3: MTON (cassette motor), bit 5: BS (USART channel
      // 0=CMT, 1=RS-232C).
      if let deck = cassette {
        deck.motorOn = (value & 0x08) != 0
        deck.cmtSelected = (value & 0x20) == 0
      }

    // Port 0x31: Graphics control, ROM/RAM select
    case 0x31:
      port31 = value
      // QUASI88: GRPH_CTRL_200=0x01, GRPH_CTRL_64RAM=0x02, GRPH_CTRL_N=0x04
      mode200Line = (value & 0x01) != 0   // bit 0: 200LINE (1=200, 0=400)
      ramMode = (value & 0x02) != 0       // bit 1: MMODE (0=ROM/RAM, 1=64K RAM)
      romModeN88 = (value & 0x04) == 0    // bit 2: RMODE (0=N88-BASIC, 1=N-BASIC)
      graphicsDisplayEnabled = (value & 0x08) != 0  // bit 3: GRPH_CTRL_VDISP
      graphicsColorMode = (value & 0x10) != 0       // bit 4: GRPH_CTRL_COLOR
      crtc?.mode200Line = mode200Line
      noteRasterWrite()
      busLog.debug("Port 0x31 write=0x\(hex(value)) 200L=\(mode200Line) ramMode=\(ramMode) romN88=\(romModeN88) gDisp=\(graphicsDisplayEnabled) gColor=\(graphicsColorMode)")

    // Port 0x32: Misc control (QUASI88: MISC_CTRL)
    case 0x32:
      port32 = value
      n88ExtROMSelect = value & 0x03      // bit 0-1: MISC_CTRL_EBANK
      // bit 4: MISC_CTRL_TEXT_MAIN (TMODE: 0=tvram, 1=mainRAM)
      tvramEnabled = (value & 0x10) == 0
      analogPalette = (value & 0x20) != 0 // bit 5: MISC_CTRL_ANALOG
      // bit 6: MISC_CTRL_EVRAM (extended VRAM access mode)
      evramMode = (value & 0x40) != 0
      // QUASI88: main_memory_vram_mapping() resets memory_bank to MAIN
      // when entering evramMode. "ワードラゴンで使用 by peach"
      if evramMode {
        gvramPlane = -1
      }
      // bit 7: SINTM (sound interrupt mask)
      let wasMasked = interruptController?.maskSound ?? true
      interruptController?.maskSound = (value & 0x80) != 0
      // Re-request sound IRQ on unmask transition (handles timer overflow while masked)
      if wasMasked && (value & 0x80) == 0 {
        onSoundUnmask?()
      }
      busLog.debug("Port 0x32: val=0x\(hex(value)) evram=\(evramMode) analog=\(analogPalette) SINTM=\((value & 0x80) != 0)")

    // Port 0x34: ALU control 1
    case 0x34:
      aluControl1 = value

    // Port 0x35: ALU control 2
    case 0x35:
      aluControl2 = value
      gamMode = (value & 0x80) != 0  // bit 7: GAM (ALU2_CTRL_VACCESS)
      if gamMode { busLog.debug("GAM enabled (port 0x35 = 0x\(hex(value)))") }

    // Port 0x10: Printer data + calendar command/data
    case 0x10:
      calendar?.writeCommand(value)

    // Port 0x40: Beep, joystick, calendar, CRT sync
    case 0x40:
      // Bus mouse strobe: bit 6 (JOP1) transition advances the read phase.
      // Detect the change against the previous port40w before updating it.
      if let m = mouse, m.enabled, ((value ^ port40w) & 0x40) != 0 {
        m.strobe(now: currentTState, clock8MHz: cpuClock8MHz)
      }
      port40w = value
      calendar?.writeControl(value)
      sound?.writeBeepPort(beep: (value & 0x20) != 0, sing: (value & 0x80) != 0,
                           at: currentTState)

    // YM2608 ports
    case 0x44: sound?.writeAddr(value)
    case 0x45:
      sound?.writeData(value)
      if let vgmLogger, let sound {
        vgmLogger.log(secondary: false, register: sound.selectedAddr, value: value,
                      tState: currentTState,
                      cpuClockHz: VGMLogger.cpuClockHz(eightMHz: cpuClock8MHz))
      }
    case 0x46: sound?.writeExtAddr(value)
    case 0x47:
      sound?.writeExtData(value)
      if let vgmLogger, let sound {
        vgmLogger.log(secondary: true, register: sound.selectedExtAddr, value: value,
                      tState: currentTState,
                      cpuClockHz: VGMLogger.cpuClockHz(eightMHz: cpuClock8MHz))
      }

    // CRTC ports
    case 0x50: crtc?.writeParameter(value)
    case 0x51:
      busLog.debug("CRTC writeCommand 0x\(hex(value))")
      crtc?.writeCommand(value)

    // Background/border color
    case 0x52:
      borderColor = value
      noteRasterWrite()

    // Layer display control
    case 0x53:
      layerControl = value

    // Palette registers (8 entries, port 0x54-0x5B)
    case 0x54...0x5B:
      let index = Int(port8 - 0x54)
      if analogPalette {
        // Analog 512-color mode: bit 6 selects which components to write.
        // QUASI88 (pc88main.c:1238-1248)
        // bit 6=0: bits 0-2 = Blue (3-bit), bits 3-5 = Red (3-bit)
        // bit 6=1: bits 0-2 = Green (3-bit)
        //
        // Port 0x54 is special: an analog write with bit 7 set updates the
        // background color register (QUASI88 vram_bg_palette, the analog
        // counterpart of port 0x52), NOT graphics palette[0]. Routing such
        // bit-7 writes into palette[0] lets a game's intended border-color
        // value clobber the background plane color (Archon: navy background
        // turned white). Ports 0x55-0x5B ignore bit 7.
        if port8 == 0x54 && (value & 0x80) != 0 {
          if (value & 0x40) == 0 {
            analogBgPalette.b = value & 0x07
            analogBgPalette.r = (value >> 3) & 0x07
          } else {
            analogBgPalette.g = value & 0x07
          }
        } else if (value & 0x40) == 0 {
          palette[index].b = value & 0x07
          palette[index].r = (value >> 3) & 0x07
        } else {
          palette[index].g = value & 0x07
        }
      } else {
        // Digital 8-color mode: 1 bit per color (3 bits total)
        // QUASI88 (pc88main.c:1219-1236): bit 0=B, bit 1=R, bit 2=G
        let b: UInt8 = (value & 0x01) != 0 ? 7 : 0
        let r: UInt8 = (value & 0x02) != 0 ? 7 : 0
        let g: UInt8 = (value & 0x04) != 0 ? 7 : 0
        palette[index] = (b: b, r: r, g: g)
      }
      noteRasterWrite()

    // GVRAM bank select
    case 0x5C: gvramPlane = 0   // Blue
    case 0x5D: gvramPlane = 1   // Red
    case 0x5E: gvramPlane = 2   // Green
    case 0x5F: gvramPlane = -1  // Main RAM

    // DMA controller
    case 0x60...0x68:
      dma?.ioWrite(port8, value: value)

    // Text window offset
    case 0x70:
      textWindowOffset = value

    // Extended ROM bank select
    case 0x71:
      extROMBank = value
      extROMEnabled = (value & 0x01) == 0  // bit 0: EXT_ROM_NOT (active low)
      busLog.debug(
        "Port 0x71: val=0x\(hex(value)) extROMEnabled=\(extROMEnabled) externalSelected=\(externalExtROMSelected)"
      )

    // Text window offset increment
    case 0x78:
      textWindowOffset &+= 1

    // Interrupt control (port 0xE4)
    case 0xE4:
      interruptController?.writeControlPort(value)

    // Interrupt mask (port 0xE6)
    case 0xE6:
      interruptController?.writeMaskPort(value)

    // Extended RAM mode (port 0xE2)
    case 0xE2:
      extRAMReadEnable = (value & 0x01) != 0
      extRAMWriteEnable = (value & 0x10) != 0
      busLog.debug("Port 0xE2: val=0x\(hex(value)) readEnable=\(extRAMReadEnable) writeEnable=\(extRAMWriteEnable)")

    // Extended RAM card/bank select (port 0xE3).
    // QUASI88 non-linear ("実機っぽく") decode (`pc88main.c:1378-1404`):
    //   cards<=4: bank = data & 0x0F (valid if bank < cards*4)
    //   cards==8: bank = ((data & 0x30) >> 1) | (data & 0x07) (5-bit, 32 banks)
    // Out-of-range values disable selection (extRAMCard = 0xFF).
    case 0xE3:
      extRAMBankRaw = value
      let cards = extramCardCount
      var flatBank = -1
      if cards <= 4 {
        let b = Int(value & 0x0F)
        if b < cards * 4 { flatBank = b }
      } else if cards == 8 {
        // The readback of banks 0-7 is F0-F7 (see the 0xE3 read), and software
        // that saves port 0xE3 with IN and restores it with OUT writes exactly
        // that back (N88-日本語BASIC FR does, around its bank-switch
        // trampoline, and then runs from the bank it saved). Taking F0-F7 as
        // bank 24-31 mapped empty RAM over the BASIC ROM, so they select banks
        // 0-7 again.
        if (value & 0xF8) == 0xF0 {
          flatBank = Int(value & 0x07)
        } else if (value & 0x08) == 0 {
          // Bit 3 must be 0 (QUASI88: valid patterns 00-07,10-17,20-27,30-37).
          let b = Int(((value & 0x30) >> 1) | (value & 0x07))
          if b < 32 { flatBank = b }
        }
      }
      if flatBank >= 0 {
        extRAMCard = flatBank >> 2
        extRAMBank = flatBank & 0x03
      } else {
        extRAMCard = 0xFF
        extRAMBank = 0
      }
      busLog.debug("Port 0xE3: val=0x\(hex(value)) card=\(extRAMCard) bank=\(extRAMBank)")

    // Kanji ROM Level 1 address (port 0xE8=low, 0xE9=high)
    case 0xE8:
      // Address low byte
      kanjiAddr1 = (kanjiAddr1 & 0xFF00) | UInt16(value)
    case 0xE9:
      // Address high byte
      kanjiAddr1 = (kanjiAddr1 & 0x00FF) | (UInt16(value) << 8)

    // Kanji ROM Level 1 read trigger (port 0xEA/0xEB) — write is address set
    case 0xEA, 0xEB:
      break  // Read-only data ports; writes ignored

    // Kanji ROM Level 2 address (port 0xEC=low, 0xED=high)
    case 0xEC:
      // Address low byte
      kanjiAddr2 = (kanjiAddr2 & 0xFF00) | UInt16(value)
    case 0xED:
      // Address high byte
      kanjiAddr2 = (kanjiAddr2 & 0x00FF) | (UInt16(value) << 8)

    // Dictionary ROM. Following XM8 1.20: a bank number of 0x20 or more is
    // ignored rather than masked, and port 0xF1 takes only 0x00 (map) and
    // 0x01 (unmap).
    case 0xF0:
      if value < 0x20 { dictionaryBank = value }
    case 0xF1:
      if value <= 0x01 { dictionaryMapped = value == 0x00 }

    // PIO (sub-CPU communication)
    case 0xFC...0xFF:
      subSystem?.pioWrite(port: port8, value: value)

    // CD BIOS mapping; see `cdBiosMapped`.
    case 0x99:
      cdBiosMapped = (cdrom?.enabled ?? false) && cdBiosROM != nil && value & 0x11 == 0x10

    // CD-ROM drive
    case 0x90...0x9F:
      cdrom?.ioWrite(port8, value: value)

    default:
      if unimplementedWritePorts.insert(port8).inserted {
        busLog.debug("Unimplemented I/O WRITE port 0x\(hex(port8)) val=0x\(hex(value))")
      }
      // Unmapped port writes are ignored
    }
  }

  /// The FA still exposes a few legacy partially-decoded I/O ranges.
  /// Keep the alias set narrow so we do not collide with implemented FA-era ports.
  private func normalizeIOPort(_ port: UInt8) -> UInt8 {
    switch port {
    case 0x11...0x1F:
      return 0x10
    case 0x22, 0x24, 0x26, 0x28, 0x2A, 0x2C, 0x2E:
      return 0x20
    case 0x23, 0x25, 0x27, 0x29, 0x2B, 0x2D, 0x2F:
      return 0x21
    default:
      return port
    }
  }

  // MARK: - CMT High-Speed Load (QUASI88-compatible)

  /// Mirrors QUASI88 `sio_tape_highspeed_load()` (pc88main.c:2502-2585).
  /// Hudson titles (ALPHOS, etc.) write `OUT 0,0` from their BASIC stub
  /// to copy the machine-code body from tape directly into RAM, then
  /// jump there with `G xxxx`. Format: find `0x3A`, read addr_H, addr_L,
  /// checksum (sum == 0 mod 256); then loop `0x3A`, size, size bytes,
  /// checksum until size == 0. Any failure aborts silently — real
  /// hardware doesn't do this at all, so giving up matches QUASI88's
  /// behavior of leaving memory untouched.
  private func performHighSpeedTapeLoad() {
    guard let deck = cassette, deck.isLoaded else { return }

    // X88000M's tape image uses block-based access with inter-block
    // wait that naturally prevents the USART from over-delivering
    // past the BASIC section. Our flat buffer has no such boundary,
    // so BASIC's interrupt handler may have consumed a few bytes past
    // the program body — eating into the first Hudson 0x3A header.
    // Back up slightly so the scan can find it. 16 bytes covers the
    // worst observed overrun (~4 bytes).
    deck.seek(to: max(0, deck.bufPtr - 16))
    let startPtr = deck.bufPtr

    // Search for a valid Hudson header: 0x3A + addrH + addrL + chk
    // where (addrH + addrL + chk) & 0xFF == 0. When a checksum fails,
    // seek back to right after the 0x3A so we don't accidentally skip
    // a valid header whose 0x3A byte fell within the 3 consumed bytes.
    var addr = 0
    headerSearch: while true {
      var c: UInt8 = 0
      repeat {
        guard let b = deck.readByte() else { return }
        c = b
      } while c != 0x3A

      let afterMarker = deck.bufPtr  // position right after the 0x3A
      guard let aH = deck.readByte(),
            let aL = deck.readByte(),
            let aChk = deck.readByte() else { return }
      let headerSum = Int(aH) + Int(aL) + Int(aChk)
      if (headerSum & 0xFF) == 0 {
        addr = (Int(aH) << 8) | Int(aL)
        busLog.info("CMT fast-load: addr=0x\(hex16(UInt16(addr))) startPtr=\(startPtr) markerAt=\(afterMarker - 1)")
        break headerSearch
      }
      // Checksum failed — one of the 3 consumed bytes might itself
      // be a valid 0x3A marker. Seek back so the next scan picks it.
      deck.seek(to: afterMarker)
    }

    var blockCount = 0
    var totalBytes = 0
    while true {
      var c: UInt8 = 0
      repeat {
        guard let b = deck.readByte() else { return }
        c = b
      } while c != 0x3A

      guard let sizeByte = deck.readByte() else { return }
      if sizeByte == 0 {
        busLog.info("CMT fast-load: done (blocks=\(blockCount) bytes=\(totalBytes) endPtr=\(deck.bufPtr))")
        return
      }
      var blockSum = Int(sizeByte)

      for _ in 0..<Int(sizeByte) {
        guard let d = deck.readByte() else { return }
        blockSum += Int(d)
        // Write directly to mainRAM, bypassing the bus decode path
        // that would accumulate wait states and route through
        // GVRAM/ALU/extRAM. Matches QUASI88's main_mem_write().
        mainRAM[addr & 0xFFFF] = d
        addr = (addr + 1) & 0xFFFF
      }

      guard let bChk = deck.readByte() else { return }
      blockSum += Int(bChk)
      if (blockSum & 0xFF) != 0 { return }
      blockCount += 1
      totalBytes += Int(sizeByte)
    }
  }

  private func hex16(_ v: UInt16) -> String { String(format: "%04X", v) }

  // MARK: - ROM Read

  /// Ensures the "N-BASIC ROM not loaded" warning is emitted only once.
  private var nBasicROMWarned: Bool = false

  private func readROM(_ addr: UInt16) -> UInt8 {
    if cdBiosMapped, let rom = cdBiosROM {
      let offset = (romModeN88 ? 0 : 0x8000) + Int(addr)
      return offset < rom.count ? rom[offset] : 0xFF
    }
    if romModeN88 {
      // RMODE=0: N88-BASIC ROM (default)
      if let rom = n88BasicROM, Int(addr) < rom.count { return rom[Int(addr)] }
    } else {
      // RMODE=1: N-BASIC ROM
      if let rom = nBasicROM, Int(addr) < rom.count { return rom[Int(addr)] }
      // Return 0xFF when N80.ROM is not loaded, as real hardware does.
      if !nBasicROMWarned {
        busLog.warning("N-BASIC ROM (N80.ROM) not loaded — reads return 0xFF. Boot may fail.")
        nBasicROMWarned = true
      }
    }
    return 0xFF
  }

  // MARK: - DIP Switches

  /// DIP switch 1 value (port 0x30 read)
  /// QUASI88 (pc88main.c:1655): dipsw_1 | 0xc0 — bits 7-6 always 1
  /// Physical DIP convention: ON = bit cleared (0), OFF = bit set (1)
  /// bit 0 (SW_N88): 1=N88-BASIC, 0=N-BASIC (mode switch, not physical DIP)
  /// bit 1 (SW1-1): 0=Terminal mode, 1=BASIC mode
  /// bit 2 (SW1-2): 0=80 columns, 1=40 columns
  /// bit 3 (SW1-3): 0=25 lines, 1=20 lines
  /// bit 4 (SW1-4): 0=S parameter on, 1=S parameter off
  /// bit 5 (SW1-5): 0=DEL code process, 1=DEL code ignore
  /// BubiC: (mode==N ? 0 : 1) | 0xC2; QUASI88 V2: 0xDB
  package var dipSw1: UInt8 = 0xC3

  /// DIP switch 2 base value.
  /// bit 7 (SW_V1): 0=V2 mode, 1=V1 mode
  /// bit 6 (SW_H):  0=Standard speed, 1=High speed
  /// bit 5-4: serial baud rate / parity
  /// bit 3 (SW_ROMBOOT): 0=disk boot, 1=ROM boot — latched at reset
  ///        for the internal boot-mode decision only; real hardware does
  ///        not expose this bit on any readable I/O port.
  /// bit 2-0: serial settings
  /// Port 0x31 read forces bit 3 high (BubiC/QUASI88-compatible).
  /// Default base 0x71 = V2 mode, high speed, disk boot selected.
  package var dipSw2: UInt8 = 0x71

  /// DIP switch 1 bit 0 (SW_N88) is clear: the machine boots N-BASIC.
  package var dipSwitchSelectsNBasic: Bool { (dipSw1 & 0x01) == 0 }

  private func dipSwitch1() -> UInt8 {
    return dipSw1 | 0xC0
  }

  private func dipSwitch2() -> UInt8 {
    // Port 0x31 does not expose the disk/ROM boot strap bit directly.
    // Real hardware and BubiC return the mode/config bits with bit 3 high;
    // the disk boot strap is instead visible via port 0x40 bit 3.
    dipSw2 | 0x08
  }

  // MARK: - Text VRAM Access

  /// Current text display mode.
  /// Color mode + port 0x53 bit 0 = fully hidden.
  /// Mono/attribute graphics + port 0x53 bit 0 = glyphs hidden, attributes remain active.
  package var textDisplayMode: TextDisplayMode {
    // QUASI88: (dmac_mode & 0x4) && crtc_active && (crtc_intr_mask == 3)
    // dmaUnderrun not checked here — QUASI88/XM8 always render text
    // when DMA is active. Underrun flag is still set in performTextDMATransfer
    // for CRTC status register reads by the game.
    guard dma?.channels[2].enabled ?? false,
          crtc?.displayEnabled ?? false,
          (crtc?.intrMask ?? 0) == 3,
          (dma?.textVRAMCount ?? 0) > 0 else {
      return .disabled
    }
    guard (layerControl & 0x01) != 0 else {
      return .enabled
    }
    return graphicsColorMode ? .disabled : .attributesOnly
  }

  /// Whether text glyphs should be rendered as an overlay.
  package var textDisplayEnabled: Bool {
    textDisplayMode == .enabled
  }

  /// Read a byte for text DMA transfer.
  /// Text DMA always sources the dedicated tvram buffer for 0xF000-0xFFFF.
  /// Per QUASI88 `pc88main.c:365-370`: "text display processing always
  /// refers to main_ram" (what QUASI88 calls main_ram[0xF000] is our
  /// dedicated `tvram` buffer). CPU access is what gets redirected by
  /// TMODE+high_mode — the hidden buffer at 0xF000 lives in mainRAM.
  @inline(__always)
  private func readDMAByte(_ addr: Int) -> UInt8 {
    let maskedAddr = addr & 0xFFFF
    if maskedAddr >= 0xF000 {
      return tvram[maskedAddr - 0xF000]
    }
    return mainRAM[maskedAddr]
  }

  /// Transfer text VRAM data into CRTC's internal DMA buffer (called at VRTC).
  /// BubiC: dmac.run(2, rowBytes) → RAM→buffer per char row during active display.
  /// We do the entire transfer at VRTC for simplicity.
  package func performTextDMATransfer() {
    guard let crtc = crtc else { return }

    crtc.startDMATransfer()
    scheduleTextDMAEnd()
    scheduleTextDMASteal()

    guard let transferBytes = textDMATransferBytes(), let dma = dma else { return }
    let expectedBytes = Int(crtc.linesPerScreen) * crtc.bytesPerDMARow
    let rowBytes = crtc.bytesPerDMARow
    let bytesToTerminalCount = Int(dma.textVRAMCount) + 1 - dma.textOffset

    // Row by row, because a special control character in a row's attribute
    // area acts on everything below it and can stop the transfer itself.
    var transferred = 0
    while transferred < transferBytes {
      let chunk = rowBytes > 0 ? min(rowBytes, transferBytes - transferred) : transferBytes
      for _ in 0..<chunk {
        crtc.writeDMABuffer(readDMAByte(Int(dma.nextTextDMAAddress())))
      }
      transferred += chunk
      guard chunk == rowBytes,
            let control = specialControl(bufferRow: transferred / rowBytes - 1) else { continue }
      // I (bit 2) is left out on purpose: vraminfo set it on hardware and
      // 「何もおきません」 — status N and E stayed 0.
      if control & 0x02 != 0, crtc.displayStopOffset == Int.max {
        crtc.displayStopOffset = transferred  // V: display stops below this row
      }
      if control & 0x01 != 0 { break }  // D: the DMA stops here
    }

    // The underrun flag still follows the planned count: rows the CRTC cut
    // itself are not data it asked for and missed.
    crtc.dmaUnderrun = transferBytes < expectedBytes

    // A D bit cut the frame short: the terminal count is never reached (so no
    // TC2 and no auto-load reload this frame), and the rows that were not
    // fetched cost the CPU nothing.
    if transferred < min(transferBytes, bytesToTerminalCount) {
      crtc.textDMAEndScanline = -1
    }
    if transferred < transferBytes, rowBytes > 0 {
      crtc.textDMAStealRows = (transferred + rowBytes - 1) / rowBytes
    }
  }

  /// The special control character a row's attribute area carries, if any.
  ///
  /// vraminfo: the pair's first byte — normally the column the attribute
  /// starts at — is written `$E0` or `$60`, a column that cannot exist, and
  /// the second byte holds I/V/D. It uses one of the row's attribute slots
  /// (「20 以上は指定禁止。特殊制御文字も含む」), so any slot can hold one;
  /// M88 looks at the last slot only, with the loop over all of them left
  /// disabled as unverified.
  ///
  /// Non-transparent mode is skipped: it needs two bytes a row of its own
  /// (「特殊制御文字を有効にした場合、各行 2byte 余分に」) which the row size
  /// does not carry yet.
  private func specialControl(bufferRow: Int) -> UInt8? {
    guard let crtc = crtc, crtc.specialControlEnabled, !crtc.attrNonTransparent else { return nil }
    let attrsPerLine = Int(crtc.attrsPerLine)
    guard attrsPerLine > 0, crtc.bytesPerDMARow > 0 else { return nil }
    let attrBase = bufferRow * crtc.bytesPerDMARow + Int(crtc.charsPerLine)
    for i in 0..<attrsPerLine {
      let offset = attrBase + i * 2
      // Read the buffer directly: a V bit further up already blanks what
      // `readDMABuffer` returns, and a D bit below it still has to be seen.
      guard offset + 1 < crtc.dmaBufferPtr else { return nil }
      if crtc.dmaBuffer[offset] & 0x7F == 0x60 {
        return crtc.dmaBuffer[offset + 1]
      }
    }
    return nil
  }

  /// Re-derive where the display stops from the DMA buffer, for a save state
  /// loaded mid-frame (the buffer is saved, the derived stop is not).
  package func recomputeTextDisplayStop() {
    guard let crtc = crtc, crtc.bytesPerDMARow > 0 else { return }
    crtc.displayStopOffset = Int.max
    let rows = crtc.dmaBufferPtr / crtc.bytesPerDMARow
    for row in 0..<rows {
      guard let control = specialControl(bufferRow: row) else { continue }
      if control & 0x02 != 0 {
        crtc.displayStopOffset = (row + 1) * crtc.bytesPerDMARow
        return
      }
      if control & 0x01 != 0 { return }
    }
  }

  /// Bytes the text DMA moves in one frame, or nil when it does not run.
  ///
  /// The transfer ends at terminal count: a count shorter than the screen
  /// leaves the rest of the rows without data (underrun), it does not wrap
  /// round and fill them. Sorcerian relies on that — it asks for 13 rows on
  /// a 25-row screen. The reload at terminal count is what the next frame
  /// starts from, so a count longer than the screen carries on instead.
  private func textDMATransferBytes() -> Int? {
    guard let crtc = crtc, let dma = dma,
          dma.channels[2].enabled else { return nil }
    let count = Int(dma.textVRAMCount)
    // DMA count = 0: no transfer
    guard count > 0 else { return nil }
    let expectedBytes = Int(crtc.linesPerScreen) * crtc.bytesPerDMARow
    return min(expectedBytes, count + 1 - dma.textOffset)
  }

  /// Tell the CRTC on which scanline this frame's text DMA ends (TC2).
  ///
  /// The uPD3301 fetches each row during the row before it, so the row that
  /// holds the last byte is fetched one row early — before vertical blank,
  /// as vraminfo measured. A count that outlasts this frame reaches no TC
  /// at all: with 6000 bytes and a 3000-byte screen it comes every other
  /// frame, which is what makes the two screens alternate.
  package func scheduleTextDMAEnd() {
    guard let crtc = crtc else { return }
    guard let transferBytes = textDMATransferBytes(), let dma = dma,
          crtc.bytesPerDMARow > 0 else {
      crtc.textDMAEndScanline = -1
      return
    }
    let bytesLeft = Int(dma.textVRAMCount) + 1 - dma.textOffset
    guard bytesLeft <= transferBytes else {
      crtc.textDMAEndScanline = -1
      return
    }
    let lastRow = (bytesLeft - 1) / crtc.bytesPerDMARow
    crtc.textDMAEndScanline = max(0, lastRow - 1) * Int(crtc.charLinesPerRow)
  }

  /// Tell the CRTC how many rows this frame's text DMA fetches while the
  /// display runs, and what each row costs the main CPU.
  ///
  /// Only V1S/N: there the text VRAM is main RAM and the DMA takes the bus
  /// from the CPU to read it. V1H/V2 moved it to a bank of its own for
  /// exactly this reason (vraminfo: 「何故 V2 モードでテキスト VRAM が分離
  /// したのかというと、ひとえに遅かったからです」).
  ///
  /// A byte costs the i8257's four DMA states plus whatever a main RAM read
  /// waits. The page's empty loop puts a number on it: 6 seconds for 65536×10
  /// iterations of a 30 T-state loop is 36.6 T-states an iteration, so the
  /// CPU loses 18% of its time. 3000 bytes a frame at 4 T-states each is 17%
  /// of a 4MHz 24kHz frame (5.9 seconds); TIME$ counts whole seconds, which
  /// leaves anything from about 2.6 to 5.6 in range. Nothing measures 8MHz.
  package func scheduleTextDMASteal() {
    guard let crtc = crtc else { return }
    guard bootModeStandard, crtc.bytesPerDMARow > 0,
          let transferBytes = textDMATransferBytes() else {
      crtc.textDMAStealRows = 0
      crtc.textDMAStealPerRow = 0
      return
    }
    let rowBytes = crtc.bytesPerDMARow
    crtc.textDMAStealRows = (transferBytes + rowBytes - 1) / rowBytes
    crtc.textDMAStealPerRow = rowBytes * (Self.dmaStatesPerByte + mainReadWaitStates)
  }

  /// Clock states the i8257 spends on one transfer (S1-S4).
  package static let dmaStatesPerByte = 4

  /// What `addMainWait(read: true)` charges, without charging it.
  private var mainReadWaitStates: Int {
    if cpuClock8MHz { return memoryWaitDip ? 2 : 1 }
    return memoryWaitDip ? 1 : 0
  }

  /// Read text character data from CRTC DMA buffer.
  ///
  /// uPD3301 DMA format: each row is (charsPerLine + attrsPerLine) bytes.
  /// Character codes are the first `charsPerLine` bytes of each row.
  /// Returns flattened character data (cols × rows).
  package func readTextVRAM() -> [UInt8] {
    guard let crtc = crtc else { return Array(repeating: 0x00, count: 2000) }
    let cols = Int(crtc.charsPerLine)
    let rows = Int(crtc.linesPerScreen)
    let rowStride = crtc.bytesPerDMARow
    let totalChars = cols * rows

    var data = [UInt8](repeating: 0x00, count: totalChars)
    for row in 0..<rows {
      let rowBase = row * rowStride  // buffer-internal offset
      for col in 0..<cols {
        // uPD3301 stores characters as a contiguous block in both
        // transparent and non-transparent modes (in non-transparent
        // there is no separate attribute area — the row is char-only,
        // monochrome, see vraminfo.html and BubiC's `80 + attrib.num*2`
        // where attrib.num=0 in non-transparent).
        data[row * cols + col] = crtc.readDMABuffer(at: rowBase + col)
      }
    }
    return data
  }

  /// Read text attribute data from CRTC DMA buffer and expand to per-character attributes.
  ///
  /// uPD3301 transparent mode: attribute data follows characters in each row,
  /// stored as (position, value) pairs. The attribute applies from that
  /// column position until the next attribute change.
  ///
  /// Per uPD3301 behavior (confirmed via BubiC): attributes persist across rows.
  /// Position byte bit 7 is LC flag and masked off (& 0x7F).
  /// All attrsPerLine pairs are processed (no early termination).
  /// The smallest position always reads as X=0; in 40-column mode pairs at
  /// odd X are ignored (vraminfo).
  ///
  /// Returns expanded per-character attribute array (cols × rows).
  package func readTextAttributes() -> [UInt8] {
    guard let crtc = crtc else { return Array(repeating: 0xE0, count: 2000) }
    let cols = Int(crtc.charsPerLine)
    let rows = Int(crtc.linesPerScreen)
    let rowStride = crtc.bytesPerDMARow
    let attrsPerLine = Int(crtc.attrsPerLine)
    let totalChars = cols * rows
    // XM8: attrib.data initial = 0xE0 (no reverseDisplay).
    // reverseDisplay XOR is applied only in set_attrib effect branch.
    let defaultAttr: UInt8 = 0xE0

    var data = [UInt8](repeating: defaultAttr, count: totalChars)

    let nonTransparent = crtc.attrNonTransparent

    // Attribute persists across rows (uPD3301 behavior, confirmed via BubiC)
    var currentAttr: UInt8 = defaultAttr

    for row in 0..<rows {
      let rowBase = row * rowStride  // buffer-internal offset

      if nonTransparent {
        // Non-transparent mode (uPD3301 AttrMode 4/5): row holds chars
        // only, no attribute area. Display is monochrome with the
        // default attribute applied uniformly.
        let monoAttr = defaultAttr
        for col in 0..<cols {
          data[row * cols + col] = monoAttr
        }
      } else {
        currentAttr &= 0xF3
        if (crtc.displayMode & 0x01) != 0 || attrsPerLine == 0 {
          currentAttr = defaultAttr
          for col in 0..<cols {
            data[row * cols + col] = currentAttr
          }
          continue
        }

        let attrBase = rowBase + cols
        var flags = Array(repeating: false, count: 128)
        let specialControlOn = crtc.specialControlEnabled

        // vraminfo: in 40-column mode a pair at an odd X is ignored —
        // neither its position nor its value takes effect. A special control
        // character ($E0/$60 in the position byte) is ignored the same way:
        // it takes a slot but is not an attribute. Returns nil for both.
        func column(ofPair i: Int) -> Int? {
          let x = Int(crtc.readDMABuffer(at: attrBase + i * 2) & 0x7F)
          if specialControlOn && x == 0x60 { return nil }
          return !columns80 && (x & 1) != 0 ? nil : x
        }

        // BubiC expands transparent attributes by first marking the
        // effective columns in reverse order, masking the position
        // byte with 0x7F, then consuming attribute values in their
        // original stream order as each marked column is reached.
        for i in stride(from: attrsPerLine - 1, through: 0, by: -1) {
          if let x = column(ofPair: i) { flags[x] = true }
        }

        // vraminfo: the row's first attribute starts at X=0 whatever
        // position was written. Positions are taken in sorted order, so
        // the first one is the smallest, not the first in the stream —
        // Exective pads with $80 (X=0) after its real pairs and relies on
        // that pad claiming the first value.
        if let first = flags.firstIndex(of: true), first > 0 {
          flags[first] = false
          flags[0] = true
        }

        var pairIndex = 0
        for col in 0..<cols {
          if flags[col] {
            while column(ofPair: pairIndex) == nil { pairIndex += 1 }
            let raw = crtc.readDMABuffer(at: attrBase + pairIndex * 2 + 1)
            _ = remapAttribute(raw, currentAttr: &currentAttr)
            pairIndex += 1
          }
          data[row * cols + col] = currentAttr
        }
      }
    }

    // QUASI88: crtc_reverse_display && GRPH_CTRL_COLOR → XOR ATTR_REVERSE on all cells.
    // Applied after attribute expansion as a separate pass.
    if crtc.reverseDisplay && graphicsColorMode {
      for i in 0..<data.count {
        data[i] ^= 0x01  // toggle ATTR_REVERSE
      }
    }

    return data
  }

  #if DEBUG
  package func textDMADebugSnapshot() -> TextDMADebugSnapshot {
    let dmaState = TextDMADebugSnapshot.DMAState(
      enabled: dma?.channels[2].enabled ?? false,
      mode: dma?.channels[2].mode ?? 0,
      address: dma?.textVRAMAddress ?? 0,
      count: dma?.textVRAMCount ?? 0
    )
    let expectedDMABytes = (crtc?.bytesPerDMARow ?? 0) * Int(crtc?.linesPerScreen ?? 0)
    let crtcState = TextDMADebugSnapshot.CRTCState(
      displayEnabled: crtc?.displayEnabled ?? false,
      intrMask: crtc?.intrMask ?? 0,
      dmaUnderrun: crtc?.dmaUnderrun ?? true,
      dmaBufferPtr: crtc?.dmaBufferPtr ?? 0,
      charsPerLine: Int(crtc?.charsPerLine ?? 0),
      linesPerScreen: Int(crtc?.linesPerScreen ?? 0),
      bytesPerDMARow: crtc?.bytesPerDMARow ?? 0,
      expectedDMABytes: expectedDMABytes,
      attrNonTransparent: crtc?.attrNonTransparent ?? false
    )
    let busState = TextDMADebugSnapshot.BusState(
      textDisplayMode: textDisplayMode.description,
      layerControl: layerControl,
      graphicsColorMode: graphicsColorMode,
      tvramEnabled: tvramEnabled
    )

    let rawHead = paddedBytes(from: crtc?.dmaBuffer.prefix(64), to: 64)
    let textChars = readTextVRAM()
    let textAttrs = readTextAttributes()
    let row0Chars = paddedBytes(from: textChars.prefix(80), to: 80)
    let row0Attrs = paddedBytes(from: textAttrs.prefix(80), to: 80)

    var rowsToDump: [Int] = [0, 1, 2, 3]
    for row in 0..<Int(crtc?.linesPerScreen ?? 0) {
      let rowStart = row * 80
      let rowEnd = min(rowStart + 80, textChars.count)
      guard rowStart < rowEnd else { break }
      let hasVisibleChars = textChars[rowStart..<rowEnd].contains { byte in
        byte != 0x00 && byte != 0x20
      }
      if hasVisibleChars {
        rowsToDump.append(row)
      }
    }
    rowsToDump = Array(Set(rowsToDump)).sorted().prefix(8).map { $0 }

    let rowStates: [TextDMADebugSnapshot.RowState] = rowsToDump.compactMap { row in
      guard row >= 0, row < Int(crtc?.linesPerScreen ?? 0) else { return nil }
      let rowBase = row * (crtc?.bytesPerDMARow ?? 0)
      let charStart = row * 80
      let charEnd = min(charStart + 80, textChars.count)
      let attrEnd = min(charStart + 80, textAttrs.count)
      let rawCharsEnd = min(rowBase + Int(crtc?.charsPerLine ?? 0), crtc?.dmaBufferPtr ?? 0)
      let rawAttrStart = rowBase + Int(crtc?.charsPerLine ?? 0)
      let rawAttrEnd = min(rowBase + (crtc?.bytesPerDMARow ?? 0), crtc?.dmaBufferPtr ?? 0)
      return TextDMADebugSnapshot.RowState(
        row: row,
        rawChars: paddedBytes(
          from: crtc?.dmaBuffer[rowBase..<rawCharsEnd],
          to: Int(crtc?.charsPerLine ?? 0)
        ),
        rawAttrBytes: rawAttrStart < rawAttrEnd
          ? Array((crtc?.dmaBuffer[rawAttrStart..<rawAttrEnd]) ?? [])
          : [],
        expandedChars: paddedBytes(
          from: charStart < charEnd ? textChars[charStart..<charEnd] : nil,
          to: Int(crtc?.charsPerLine ?? 0)
        ),
        expandedAttributes: paddedBytes(
          from: charStart < attrEnd ? textAttrs[charStart..<attrEnd] : nil,
          to: Int(crtc?.charsPerLine ?? 0)
        )
      )
    }

    return TextDMADebugSnapshot(
      dma: dmaState,
      crtc: crtcState,
      bus: busState,
      rawDMABufferHead: rawHead,
      textRow0Chars: row0Chars,
      textRow0Attributes: row0Attrs,
      rowStates: rowStates,
      recentIO: recentTextDMAIO
    )
  }

  @inline(__always)
  private func recordTextDMAIO(port: UInt8, value: UInt8, isWrite: Bool) {
    guard isTextDMADebugPort(port) else { return }
    if recentTextDMAIO.count == recentTextDMAIOMax {
      recentTextDMAIO.removeFirst()
    }
    recentTextDMAIO.append(.init(port: port, value: value, isWrite: isWrite))
  }

  @inline(__always)
  private func isTextDMADebugPort(_ port: UInt8) -> Bool {
    switch port {
    case 0x31, 0x32, 0x50, 0x51, 0x53, 0x64, 0x65, 0x68:
      return true
    default:
      return false
    }
  }

  private func paddedBytes(from slice: ArraySlice<UInt8>?, to count: Int) -> [UInt8] {
    var result = slice.map(Array.init) ?? []
    if result.count < count {
      result.append(contentsOf: repeatElement(0, count: count - result.count))
    }
    return result
  }
  #endif

  /// Remap raw uPD3301 attribute byte to internal expanded format.
  ///
  /// Raw format (uPD3301/BubiC):
  ///   Interpretation is selected by CRTC mode bit 1, not by port 0x30 mono/color.
  ///   CRTC color mode:
  ///     COLOR_SWITCH(0x08) set   → G(7) R(6) B(5) GRAPH(4) + switch(3)
  ///     COLOR_SWITCH(0x08) clear → UNDER(5) UPPER(4) REVERSE(2) BLINK(1) SECRET(0)
  ///   CRTC mono mode:
  ///     GRAPH(7) UNDER(5) UPPER(4) REVERSE(2) BLINK(1) SECRET(0)
  ///
  /// Expanded internal format (QUASI88 ATTR_*):
  ///   G(7) R(6) B(5) GRAPH(4) LOWER(3) UPPER(2) SECRET(1) REVERSE(0)
  private func remapAttribute(_ raw: UInt8, currentAttr: inout UInt8) -> UInt8 {
    let crtcUsesColorAttributes = ((crtc?.displayMode ?? 0) & 0x02) != 0
    if crtcUsesColorAttributes {
      if (raw & 0x08) != 0 {
        // COLOR_SWITCH set: color attribute — update G/R/B/GRAPH, keep effects
        currentAttr = (currentAttr & 0x0F) | (raw & 0xF0)
      } else {
        // Mono-style effects: keep existing color, remap effect bits
        // MONO_UNDER(0x20)>>2 → ATTR_LOWER(0x08)
        // MONO_UPPER(0x10)>>2 → ATTR_UPPER(0x04)
        // MONO_REVERSE(0x04)>>2 → ATTR_REVERSE(0x01)
        // MONO_SECRET(0x01)<<1 → ATTR_SECRET(0x02)
        currentAttr = (currentAttr & 0xF0)
          | ((raw & 0x34) >> 2)
          | ((raw & 0x01) << 1)
        currentAttr ^= blinkMask(raw: raw)
      }
    } else {
      // B&W mode: force white foreground, remap all effect bits
      // MONO_GRAPH(0x80)>>3 → ATTR_GRAPH(0x10)
      currentAttr = 0xE0
        | ((raw & 0x80) >> 3)
        | ((raw & 0x34) >> 2)
        | ((raw & 0x01) << 1)
      currentAttr ^= blinkMask(raw: raw)
    }
    return currentAttr
  }

  /// BubiC pc88.cpp:4286 — when raw BLINK (bit 1) is set and SECRET (bit 0)
  /// is clear, XOR the internal SECRET bit with the CRTC blink phase so the
  /// glyph is hidden during the blink-off period. SECRET blanks only the
  /// glyph, so under/upper lines remain visible (vraminfo #51).
  @inline(__always)
  private func blinkMask(raw: UInt8) -> UInt8 {
    guard (raw & 0x02) != 0, (raw & 0x01) == 0 else { return 0 }
    return crtc?.blinkAttribBit ?? 0
  }

  // MARK: - GVRAM Rendering with Layer Control

  private static let zeroPlane: [UInt8] = Array(repeating: 0, count: 0x4000)

  /// Returns GVRAM planes with display control applied.
  /// Port 0x31 bit 3 (GRPH_CTRL_VDISP): master graphics display enable.
  /// Port 0x53 bits 1-3: per-plane suppress (mono/attrib mode only per BubiC).
  /// In color mode (GRPH_CTRL_COLOR=1), Port 0x53 plane suppress is ignored (BubiC confirmed).
  ///
  /// The two port 0x31 bits can be given, for a band of the screen drawn with
  /// the values they had partway down the frame (`RasterFrame`).
  package func renderGVRAMPlanes() -> (blue: [UInt8], red: [UInt8], green: [UInt8]) {
    renderGVRAMPlanes(graphicsDisplayEnabled: graphicsDisplayEnabled,
                      graphicsColorMode: graphicsColorMode)
  }

  package func renderGVRAMPlanes(
    graphicsDisplayEnabled: Bool, graphicsColorMode: Bool
  ) -> (blue: [UInt8], red: [UInt8], green: [UInt8]) {
    // Master switch: Port 0x31 bit 3 (GRPH_CTRL_VDISP)
    guard graphicsDisplayEnabled else {
      return (Self.zeroPlane, Self.zeroPlane, Self.zeroPlane)
    }
    // In color mode, Port 0x53 plane suppress is ignored (BubiC draw_640x200_color_graph)
    if graphicsColorMode {
      return (gvram[0], gvram[1], gvram[2])
    }
    // Mono/attrib mode: apply per-plane suppress
    let blue  = (layerControl & 0x02) != 0 ? Self.zeroPlane : gvram[0]
    let red   = (layerControl & 0x04) != 0 ? Self.zeroPlane : gvram[1]
    let green = (layerControl & 0x08) != 0 ? Self.zeroPlane : gvram[2]
    return (blue, red, green)
  }

  // MARK: - ALU Operations

  private func applyALU(addr: Int, value: UInt8) {
    // Per-plane operations defined by port 0x34 (QUASI88: ALU1_ctrl)
    // Non-contiguous bits: Blue=0x11, Red=0x22, Green=0x44
    // Loop shifts mode right by 1 each iteration, extracts bits 0 and 4 (mask 0x11)
    var mode = aluControl1
    for plane in 0..<3 {
      switch mode & 0x11 {
      case 0x00:  // AND NOT (clear bits)
        gvram[plane][addr] &= ~value
      case 0x01:  // OR (set bits)
        gvram[plane][addr] |= value
      case 0x10:  // XOR
        gvram[plane][addr] ^= value
      default:    // 0x11: NOP
        break
      }
      mode >>= 1
    }
  }
}
