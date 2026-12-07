import PC88Types

/// uPD3301 CRTC behavioral model.
///
/// Manages scanline timing, VRTC (vertical retrace) flag,
/// and VSYNC interrupt generation.
///
/// Display modes:
///   200-line color: 640x200, 8 colors (3 planes)
///   400-line mono:  640x400, B&W
///
/// Timing (200-line, 60Hz NTSC):
///   Total lines per frame: 262
///   Active display: ~200 lines
///   Vertical blanking: ~62 lines
///   T-states per scanline: clock / 60Hz / 262
///
/// Command set (bits 7-5):
///   0x00 (cmd=0): Reset          — 5 parameter bytes (display format)
///   0x20 (cmd=1): Start Display  — no params, bit 0 = reverse
///   0x40 (cmd=2): Set Int Mask   — no extra params, bits 1-0 = mask
///   0x60 (cmd=3): Read Light Pen — clears LP flag
///   0x80 (cmd=4): Load Cursor    — 2 parameter bytes (X, Y), bit 0 = enable
///   0xA0 (cmd=5): Reset Int      — clears interrupt flags
///   0xC0 (cmd=6): Reset Counters — clears interrupt flags
package final class CRTC {

  // MARK: - Display Parameters

  /// Which monitor the machine is wired to. Decides the reset-time geometry
  /// and, via `Machine.tStatesPerFrame`, the length of a scanline. Applied at
  /// reset only, as on real hardware (it is a DIP switch).
  package var monitorType: MonitorType

  /// Cached scanline geometry, derived from the CRTC's own SET PARAMETER
  /// values — updated by `updateDynamicScanlines()`.
  ///
  /// Both are in CRTC scanline units, which is *not* the same as displayed
  /// graphic lines: a 24kHz 200-line screen is 25 rows of `char_height` 16,
  /// so it counts 400 active lines out of 448, not 200 out of 262.
  ///
  /// This used to special-case 200-line mode to the NTSC constant 262. That
  /// was wrong on two counts — 262 is not a PC-8801 line count, and it made
  /// the frame rate independent of the monitor — but it did guard a real
  /// transient; see `updateDynamicScanlines()`.
  package private(set) var dynamicTotalScanlines: Int = 0
  package private(set) var dynamicBlankingStart: Int = 0

  /// Recalculate cached scanline values after mode or parameter changes.
  ///
  /// The geometry is whatever software programmed, full stop: this is XM8's
  /// `(height + vretrace) * char_height` (`pc88.cpp:2499`) with no correction
  /// applied. The only rejection is structural nonsense — a zeroed or
  /// inside-out CRTC, which would divide the frame into nothing.
  ///
  /// **Why there is no plausibility clamp.** The old code forced 262 lines in
  /// 200-line mode and clamped the 400-line formula to >= 262, because the
  /// power-on defaults (`char_height` 8, `vretrace` 1) produced (25+1)×8 = 208
  /// lines in the window between "software flipped port 0x31" and "software
  /// wrote the matching SET PARAMETER" — and 208 breaks VRTC timing badly
  /// enough to hang boot. `reset()` now seeds monitor-correct defaults (448 at
  /// 24kHz, 256 at 15kHz), so that window never contains invalid geometry and
  /// the clamp has nothing left to defend.
  ///
  /// A frame-rate window is *not* an acceptable replacement, tempting as it
  /// looks. On a 15kHz monitor the 448-line geometry every title writes is
  /// 15,980 / 448 = 35.7Hz — outside any "plausible CRT" range, and yet
  /// exactly what the formula yields. Rejecting it would freeze the CRTC at
  /// its reset geometry and make the 15kHz setting quietly ignore software.
  private func updateDynamicScanlines() {
    let total = (Int(linesPerScreen) + vretrace) * Int(charLinesPerRow)
    let active = Int(linesPerScreen) * Int(charLinesPerRow)
    guard total > 0, active > 0, active < total else { return }
    dynamicTotalScanlines = total
    dynamicBlankingStart = active
  }

  /// Recompute the cached geometry from the current parameters.
  ///
  /// Needed after a bulk restore (save state) where the parameters are
  /// assigned one at a time: an intermediate combination can be structurally
  /// invalid and get rejected, so the settled values need one more pass.
  package func refreshScanlineGeometry() {
    updateDynamicScanlines()
  }

  // MARK: - State

  /// Current scanline (0-261)
  package var scanline: Int = 0

  /// VRTC flag — true during vertical blanking
  package var vrtcFlag: Bool = false

  /// Accumulator for scanline timing, in 1/`dynamicTotalScanlines` of a
  /// T-state — see `tick(tStates:tStatesPerFrame:)` for why it is scaled.
  package var tStateAccumulator: Int = 0

  /// Whether display is enabled (CRTC start command issued)
  package var displayEnabled: Bool = false

  /// 200-line mode (true) or 400-line mode (false).
  ///
  /// Purely a display-mode flag as far as the CRTC is concerned: scanline
  /// geometry comes from the SET PARAMETER values alone. (It used to switch
  /// the line count to the NTSC 262; see `updateDynamicScanlines()`.)
  package var mode200Line: Bool = true

  // MARK: - uPD3301 Registers

  /// Parameter bytes written via port 0x50
  package var parameters: [UInt8] = []
  package var parameterIndex: Int = 0
  package var expectedParameters: Int = 0
  package var currentCommand: UInt8 = 0

  /// Characters per line (from Reset param 0)
  package var charsPerLine: UInt8 = 80

  /// Lines per screen (from Reset param 1)
  package var linesPerScreen: UInt8 = 25 {
    didSet { updateDynamicScanlines() }
  }

  /// Character lines per row (from Reset param 2, bits 4-0 + 1)
  package var charLinesPerRow: UInt8 = 8 {
    didSet { updateDynamicScanlines() }
  }

  /// Skip line flag (from Reset param 2, bit 7)
  package var skipLine: Bool = false

  /// Display mode (from Reset param 4, bits 7-5):
  ///   bit 7: non-transparent (1) / transparent (0)
  ///   bit 6: color (1) / mono (0)
  ///   bit 5: no attributes (1) / attributes (0)
  package var displayMode: UInt8 = 0

  /// Attribute mode: false = transparent (position/value pairs), true = non-transparent
  package var attrNonTransparent: Bool = false

  /// AT1-AT0,SC: the settings with SC=0 (00,0 / 01,0 / 10,0) let a special
  /// control character in the attribute area stop the display or the DMA.
  package var specialControlEnabled: Bool { (displayMode & 0x01) == 0 }

  /// Height of a text row in lines of a 400-line screen: the lines per row
  /// the CRTC was given, doubled on a 15kHz monitor (200 lines shown twice).
  /// vraminfo: 「25 行の時に 1 文字は 400/25=16 ドットだったのが倍の 50 行のときは
  /// 400/50=8 ドット」.
  package var textRowHeight400: Int {
    Int(charLinesPerRow) * textLinesPerRaster400
  }

  /// Lines of a 400-line screen one CRTC raster covers: 1 on a 24kHz
  /// monitor, 2 on a 15kHz one (200 lines shown twice).
  package var textLinesPerRaster400: Int {
    monitorType == .khz24 ? 1 : 2
  }

  /// Attribute bytes per line (from Reset param 4, bits 4-0 + 1)
  package var attrsPerLine: UInt8 = 20

  /// Bytes per DMA row.
  ///
  /// uPD3301 attribute modes (param 4 bits 7-5):
  /// - TRANSPARENT (0/2): char block + attribute pair block = charsPerLine + attrsPerLine * 2
  /// - NONETRANSPARENT (4/5): char block only = charsPerLine (attributes not stored in VRAM,
  ///   display is monochrome). Confirmed via vraminfo.html and BubiC pc88.cpp:2836
  ///   `dmac.run(2, 80 + crtc.attrib.num * 2)` where attrib.num = 0 in non-transparent.
  package var bytesPerDMARow: Int {
    if attrNonTransparent {
      return Int(charsPerLine)
    }
    return Int(charsPerLine) + Int(attrsPerLine) * 2
  }

  /// Interrupt mask (from Set Interrupt Mask command, bits 1-0)
  /// Text display requires intrMask == 3 (both bits set)
  package var intrMask: UInt8 = 0

  /// Reverse display flag (from Start Display command, bit 0)
  package var reverseDisplay: Bool = false

  /// Cursor position and enable
  package var cursorX: Int = -1
  package var cursorY: Int = -1
  package var cursorEnabled: Bool = false
  /// Cursor shape and blink, C1-C0 of reset parameter 3: bit 1 picks a
  /// block over an underline, bit 0 makes it blink.
  package var cursorMode: UInt8 = 0

  /// Whether the cursor is lit this frame. With `honouringBlink` false (a
  /// paused or still picture) a shown cursor is always lit; otherwise a
  /// blinking one (C0 = 1) follows the blink phase and a steady one stays
  /// lit.
  package func cursorLit(honouringBlink: Bool) -> Bool {
    cursorEnabled && !(honouringBlink && cursorMode & 0x01 != 0 && blinkCursorOff)
  }

  /// Blink rate in frames (BubiC pc88.cpp:4012,4076 — default 24,
  /// reset param 1 bits 7-6 give 32/64/96/128).
  package var blinkRate: Int = 24

  /// Frame-scoped blink counter. Advanced once per rendered frame.
  package var blinkCounter: Int = 0

  /// XOR mask applied to internal SECRET bit (0x02) during blink-off phase.
  /// BubiC pc88.cpp:4178 — reuses the SECRET bit to hide blinking text.
  package var blinkAttribBit: UInt8 = 0

  /// CRTC hardware cursor blink-off flag. True = cursor is HIDDEN this frame.
  /// BubiC pc88.cpp:4179-4181 — toggles twice per `blinkRate` window, so the
  /// cursor blinks at ~rate/2 cadence (≈ 0.2s @ rate=24, 60Hz) — about twice
  /// as fast as the attribute BLINK rate.
  package var blinkCursorOff: Bool = false

  /// Advance blink counter. Called once per rendered frame.
  /// BubiC pc88.cpp:4173 — counter wraps at `blinkRate`, attribute BLINK
  /// is masked while counter is below `blinkRate / 4` (off ~25%, on ~75%).
  package func updateBlink() {
    blinkCounter += 1
    if blinkCounter > blinkRate { blinkCounter = 0 }
    blinkAttribBit = blinkCounter < blinkRate / 4 ? 0x02 : 0x00
    let q = blinkRate / 4
    let h = blinkRate / 2
    blinkCursorOff = (blinkCounter <= q) || (h <= blinkCounter && blinkCounter <= 3 * q)
  }

  /// Vertical retrace lines (from Reset param 3, bits 7-5)
  package var vretrace: Int = 1 {
    didSet { updateDynamicScanlines() }
  }

  /// Status flags
  package var dataReady: Bool = false    // DMA data ready; not in the status read (kept in save states)
  package var lightPen: Bool = false     // Light pen detect (unused)
  package var underrun: Bool = false     // DMA underrun

  // MARK: - DMA Buffer (BubiC-style)

  /// Internal DMA buffer — captures text VRAM snapshot during VRTC.
  /// BubiC: buffer[120*200] (24KB), written by DMA transfer, read by renderer.
  package var dmaBuffer: [UInt8] = Array(repeating: 0, count: 24000)

  /// Write pointer into dmaBuffer (number of bytes transferred).
  package var dmaBufferPtr: Int = 0

  /// True when DMA buffer read exceeds written data (underrun → suppress text).
  package var dmaUnderrun: Bool = false

  // MARK: - Interrupt callback

  /// Called when VSYNC occurs. Machine should wire this to InterruptController.
  package var onVSYNC: (() -> Void)?

  /// Scanline on which the frame's text DMA transfers its last byte, or -1
  /// for none. Set by the bus at each VRTC; not saved (it is recomputed).
  package var textDMAEndScanline: Int = -1

  /// Called on `textDMAEndScanline` while the display runs. Machine wires
  /// this to the DMAC's terminal count.
  package var onTextDMAEnd: (() -> Void)?

  /// Called when the scan line counter wraps to 0, the top of a frame.
  package var onFrameStart: (() -> Void)?

  /// Character rows whose text the DMA fetches during this frame's display,
  /// and what fetching one row takes away from the main CPU. Zero when the
  /// DMA does not hold the CPU (V1H/V2, or channel 2 off). Set by the bus at
  /// each VRTC; not saved (it is recomputed).
  package var textDMAStealRows: Int = 0
  package var textDMAStealPerRow: Int = 0

  /// T-states the text DMA has held the main CPU for and that the machine
  /// has not charged yet. Machine moves them into the CPU's wait states.
  package var pendingStolenTStates: Int = 0

  // MARK: - Init

  package init(monitorType: MonitorType = .khz24) {
    self.monitorType = monitorType
    reset()
  }

  // MARK: - DMA Buffer Operations

  /// Buffer offset the display stops at.
  ///
  /// A special control character with V=1 stops the display below the row it
  /// sits in, down to the last row (vraminfo). Everything from here on reads
  /// back as 0, so both the characters and the attributes of those rows go
  /// blank. `Int.max` while no special control character stopped the display.
  package var displayStopOffset: Int = Int.max

  /// Prepare buffer for new frame DMA transfer (called at VRTC start).
  package func startDMATransfer() {
    dmaBuffer.withUnsafeMutableBufferPointer { buf in
      buf.baseAddress!.initialize(repeating: 0, count: buf.count)
    }
    dmaBufferPtr = 0
    dmaUnderrun = false
    displayStopOffset = Int.max
  }

  /// Write one byte into DMA buffer (called during DMA transfer).
  @inline(__always)
  package func writeDMABuffer(_ data: UInt8) {
    dmaBuffer[dmaBufferPtr & 0x3FFF] = data
    dmaBufferPtr += 1
  }

  /// Read one byte from DMA buffer (called by renderer). Returns 0 if offset exceeds written data.
  @inline(__always)
  package func readDMABuffer(at offset: Int) -> UInt8 {
    if offset < dmaBufferPtr && offset < displayStopOffset {
      return dmaBuffer[offset]
    }
    return 0
  }

  /// Reset to power-on state.
  ///
  /// `monitorType` is *not* cleared here — it is a DIP switch, so the caller
  /// sets it before resetting and it survives the reset.
  package func reset() {
    displayStopOffset = Int.max
    scanline = 0
    vrtcFlag = false
    tStateAccumulator = 0
    displayEnabled = false
    mode200Line = true
    parameters = []
    parameterIndex = 0
    expectedParameters = 0
    currentCommand = 0
    charsPerLine = 80
    linesPerScreen = 25
    charLinesPerRow = monitorType.resetCharLinesPerRow
    skipLine = false
    displayMode = 0
    attrNonTransparent = false
    attrsPerLine = 20
    intrMask = 0
    reverseDisplay = false
    cursorX = -1
    cursorY = -1
    cursorEnabled = false
    cursorMode = 0
    blinkRate = 24
    blinkCounter = 0
    blinkAttribBit = 0
    vretrace = monitorType.resetVretrace
    dataReady = false
    lightPen = false
    underrun = false
    dmaBuffer.withUnsafeMutableBufferPointer { buf in
      buf.baseAddress!.initialize(repeating: 0, count: buf.count)
    }
    dmaBufferPtr = 0
    dmaUnderrun = true  // No data yet → underrun until first DMA transfer
    textDMAEndScanline = -1
    textDMAStealRows = 0
    textDMAStealPerRow = 0
    pendingStolenTStates = 0
    updateDynamicScanlines()
  }

  // MARK: - Timing

  /// Advance CRTC by the given number of T-states, given the exact length of
  /// a whole frame.
  ///
  /// A scanline lasts `tStatesPerFrame / dynamicTotalScanlines` T-states, which
  /// is hardly ever a whole number: 72,067 / 448 = 160.86 at 4MHz on a 24kHz
  /// monitor. Dividing first and then counting whole T-states per line throws
  /// the remainder away — 387 T-states, 2.4 scanlines, every frame — so the
  /// frame boundary walks through the picture instead of staying put. The
  /// accumulator therefore counts in 1/`dynamicTotalScanlines` of a T-state
  /// and the division never happens.
  package func tick(tStates: Int, tStatesPerFrame: Int) {
    guard tStatesPerFrame > 0 else { return }
    var accumulator = tStateAccumulator + tStates * dynamicTotalScanlines

    while accumulator >= tStatesPerFrame {
      accumulator -= tStatesPerFrame
      // Callbacks observe the accumulator after the elapsed scanline is deducted.
      tStateAccumulator = accumulator
      advanceScanline()
    }
    tStateAccumulator = accumulator
  }

  private func advanceScanline() {
    scanline += 1

    let total = dynamicTotalScanlines
    if scanline >= total {
      scanline = 0
      onFrameStart?()
    }

    // STOP DISPLAY stops the uPD3301's DMA requests, so no terminal count.
    if scanline == textDMAEndScanline && displayEnabled {
      onTextDMAEnd?()
    }

    // In V1S the text VRAM is main RAM, so the DMA fetching each row holds
    // the CPU off the bus (vraminfo: 「DMA コントローラがアクセスするために
    // メイン CPU が止められてしまい」). Charged at the top of each row;
    // STOP DISPLAY ends the DMA requests and with them the stealing.
    if textDMAStealRows > 0 && displayEnabled && scanline < dynamicBlankingStart {
      let pitch = Int(charLinesPerRow)
      if pitch > 0 && scanline % pitch == 0 && scanline / pitch < textDMAStealRows {
        pendingStolenTStates += textDMAStealPerRow
      }
    }

    // VRTC flag: active during vertical blanking
    let wasVRTC = vrtcFlag
    vrtcFlag = scanline >= dynamicBlankingStart

    // Rising edge of VRTC → VSYNC interrupt
    if vrtcFlag && !wasVRTC {
      updateBlink()
      onVSYNC?()
    }
  }

  // MARK: - Port I/O

  /// Read status register (port 0x51).
  /// uPD3301 status bits:
  ///   bit 7-5: 0 (vraminfo; M88M sets nothing there either)
  ///   bit 4 (0x10): VE — display enabled
  ///   bit 3 (0x08): U — DMA underrun
  ///   bit 2 (0x04): N — special control character interrupt
  ///   bit 1 (0x02): E — display end interrupt
  ///   bit 0 (0x01): LP — light pen input
  /// BubiC: if underrun, clears VE on read
  ///
  /// BubiC also reports DR (bit 7) and VRTC (bit 5), which is where these
  /// bits came from. Vertical retrace is read from port 0x40 bit 5.
  package func readStatus() -> UInt8 {
    var status: UInt8 = 0
    if displayEnabled { status |= 0x10 }   // bit 4: VE
    if underrun {
      status |= 0x08                     // bit 3: U (underrun)
      status &= ~0x10                    // BubiC: underrun masks VE on read
    }
    if lightPen { status |= 0x01 }         // bit 0: LP
    return status
  }

  /// Write command register (port 0x51).
  package func writeCommand(_ value: UInt8) {
    let cmd = value & 0xE0  // Upper 3 bits = command

    switch cmd {
    case 0x00:
      // Reset — 5 parameter bytes follow
      // BubiC: status &= ~0x16; status |= 0x80 (keep DR set)
      displayEnabled = false
      underrun = false
      dmaBufferPtr = 0     // Clear buffer → underrun until next DMA transfer
      dmaUnderrun = true
      dataReady = true  // DR stays set after reset (BubiC confirmed)
      cursorX = -1
      cursorY = -1
      expectedParameters = 5
      parameterIndex = 0
      parameters = Array(repeating: 0, count: 5)

    case 0x20:
      // Start Display — no parameters
      // BubiC: status |= 0x90; status &= ~8 (set DR + VE, clear underrun)
      reverseDisplay = (value & 0x01) != 0
      displayEnabled = true
      underrun = false
      dataReady = true  // DR set on Start Display (BubiC confirmed)

    case 0x40:
      // Set Interrupt Mask — bits 1-0 of command byte
      if (value & 0x01) == 0 {
        // BubiC: status = 0x80 (reset all but DR)
        displayEnabled = false
      }
      intrMask = value & 0x03

    case 0x60:
      // Read Light Pen — clears LP flag
      lightPen = false

    case 0x80:
      // Load Cursor Position — 2 parameter bytes follow
      cursorEnabled = (value & 0x01) != 0
      if !cursorEnabled {
        cursorX = -1
        cursorY = -1
      }
      expectedParameters = 2
      parameterIndex = 0
      parameters = Array(repeating: 0, count: 2)

    case 0xA0:
      // Reset Interrupt
      break

    case 0xC0:
      // Reset Counters
      break

    default:
      break
    }

    currentCommand = cmd
  }

  /// Write parameter register (port 0x50).
  package func writeParameter(_ value: UInt8) {
    if parameterIndex < expectedParameters {
      parameters[parameterIndex] = value
      parameterIndex += 1

      // Parse parameters when all received
      if parameterIndex == expectedParameters {
        switch currentCommand {
        case 0x00:
          parseResetParameters()
        case 0x80:
          parseCursorParameters()
        default:
          break
        }
      }
    }
  }

  /// Read parameter register (port 0x50) — typically for light pen data.
  package func readParameter() -> UInt8 {
    return 0x00
  }

  // MARK: - Parameter Parsing

  private func parseResetParameters() {
    guard parameters.count >= 5 else { return }

    // Parameter 0: characters per line (bits 6-0 + 2)
    charsPerLine = (parameters[0] & 0x7F) + 2

    // Parameter 1: lines per screen (bits 5-0 + 1), blink rate (bits 7-6).
    // Taken as written, as XM8 does: QUASI88 rounds to 20/25, which hides
    // vraminfo's 32- and 50-row screens.
    linesPerScreen = (parameters[1] & 0x3F) + 1
    // BubiC pc88.cpp:4076 — blink.rate = 32 * ((data >> 6) + 1) → 32/64/96/128 frames
    blinkRate = 32 * (Int((parameters[1] >> 6) & 0x03) + 1)

    // Parameter 2: char height (bits 4-0 + 1), cursor mode (bits 6-5), skip line (bit 7)
    charLinesPerRow = (parameters[2] & 0x1F) + 1
    cursorMode = (parameters[2] >> 5) & 0x03
    skipLine = (parameters[2] & 0x80) != 0

    // Parameter 3: vertical retrace (bits 7-5 + 1)
    vretrace = Int((parameters[3] >> 5) & 0x07) + 1

    // Parameter 4: display mode (bits 7-5), attribute count (bits 4-0 + 1)
    displayMode = (parameters[4] >> 5) & 0x07
    attrNonTransparent = (parameters[4] & 0x80) != 0
    let attrField = (parameters[4] & 0x1F) + 1
    attrsPerLine = (displayMode & 0x01) != 0 ? 0 : min(attrField, 20)
    updateDynamicScanlines()
  }

  private func parseCursorParameters() {
    guard parameters.count >= 2 else { return }
    if cursorEnabled {
      cursorX = Int(parameters[0])
      cursorY = Int(parameters[1])
    }
  }
}
