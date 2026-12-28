import FMSynthesis
import Foundation
import Logging
import Peripherals
import Z80

private let machineLog = Logger(label: "Bubilator88Core.Machine")

/// Map the low-level numeric port id used by `PIO8255.PIOAccess`
/// (0=A / 1=B / 2=C) onto the debugger's labelled enum.
@inline(__always)
private func portIDToFlow(_ raw: UInt8) -> PIOFlowEntry.Port {
  switch raw {
  case 0:  return .a
  case 1:  return .b
  default: return .c
  }
}

@inline(__always) private func hex(_ v: UInt8) -> String {
  let s = String(v, radix: 16, uppercase: true)
  return s.count == 1 ? "0\(s)" : s
}

@inline(__always) private func hex(_ v: UInt16) -> String {
  let s = String(v, radix: 16, uppercase: true)
  return String(repeating: "0", count: max(0, 4 - s.count)) + s
}

/// Machine — top-level orchestrator for the PC-8801-FA emulator.
///
/// Owns all components. Drives time via tick().
/// Devices cannot advance independently.
///
/// ### Why `@unchecked Sendable`?
/// A `Machine` is confined to a single thread — the host's emulation queue —
/// for its whole lifetime, and `tick()` is synchronous by construction: the
/// Z80 loop cannot `await`, so an actor would be unusable here. The type is
/// `Sendable` in the sense that the reference is handed to that one queue and
/// never touched concurrently. **Callers must keep that contract: all access
/// from one serial queue, no concurrent reads from the UI thread.**
package final class Machine: @unchecked Sendable {

  // MARK: - Components

  package let cpu: Z80
  package let bus: Pc88Bus
  package let interruptBox: InterruptControllerBox
  package let keyboard: Keyboard
  package let dma: DMAController
  package let crtc: CRTC
  package let fontROM: FontROM
  package let sound: YM2608
  package let subSystem: SubSystem
  package let calendar: UPD1990A
  package let usart: I8251
  package let cassette: CassetteDeck
  /// PC-8801MC CD-ROM drive. Present on every machine; it only answers when
  /// `cdDriveInstalled` and the CD BIOS were in place at the last reset.
  package let cdrom: CDROMDrive
  /// PCG-8800 card. Only connected while `pcgEnabled`; its ports are
  /// write-only and the display keeps the CG ROM until software selects PCG
  /// RAM.
  package let pcg: PCG8800

  /// Whether the PCG-8800 card is fitted. On by default. Off, the card is
  /// back in its power-on state and disconnected: its ports reach nothing,
  /// as on a machine without one, the text display uses the CG ROM, and it
  /// makes no sound. Takes effect at once; travels in save states.
  package var pcgEnabled: Bool = true {
    didSet {
      guard pcgEnabled != oldValue else { return }
      bus.pcg = pcgEnabled ? pcg : nil
      pcg.reset()
    }
  }

  /// The card while it is fitted.
  package var fittedPCG: PCG8800? { pcgEnabled ? pcg : nil }
  package let mouse: Mouse

  /// Total T-states elapsed since reset
  package var totalTStates: UInt64 = 0

  // MARK: - Trace

  /// Trace log entry for debugging boot issues
  package struct TraceEntry {
    package let pc: UInt16
    package let opcode: UInt8
    package let ioPort: UInt16?
    package let ioValue: UInt8?
    package let isWrite: Bool
  }

  /// Enable/disable execution trace logging
  package var traceEnabled: Bool = false {
    didSet {
      if traceEnabled {
        bus.onIOAccess = { [weak self] port, value, isWrite in
          self?.pendingIOTraces.append((port: port, value: value, isWrite: isWrite))
        }
      } else {
        bus.onIOAccess = nil
      }
    }
  }

  /// Collected trace entries (capped at traceMaxEntries)
  package var traceLog: [TraceEntry] = []

  /// Maximum number of trace entries to keep
  package var traceMaxEntries: Int = 10_000

  /// Pending I/O accesses captured during current instruction
  private var pendingIOTraces: [(port: UInt16, value: UInt8, isWrite: Bool)] = []

  // MARK: - Debugger

  /// Attached debugger, or `nil` for full-speed normal execution.
  ///
  /// When `nil` the hot path is untouched. When set, `run(tStates:)`
  /// routes through `debugRun(tStates:)` which consults the debugger
  /// before every main-CPU instruction and installs a sub-CPU hook
  /// on ``SubSystem``.
  package var debugger: Debugger? {
    didSet {
      if let dbg = debugger {
        subSystem.subCPUStepHook = { [weak dbg] pc in
          guard let dbg else { return true }
          return dbg.shouldStepSub(pc: pc)
        }
        subSystem.onSubPreStep = { [weak dbg, weak self] in
          guard let dbg, let self else { return }
          let sub = self.subSystem.subCpu
          dbg.recordSubTraceEntry(InstructionTraceEntry(
            pc: sub.pc,
            af: sub.af, bc: sub.bc, de: sub.de, hl: sub.hl,
            ix: sub.ix, iy: sub.iy,
            sp: sub.sp,
            af2: sub.af2, bc2: sub.bc2, de2: sub.de2, hl2: sub.hl2,
            i: sub.i, r: sub.r
          ))
        }
        bus.onDebuggerMemRead  = { [weak dbg] addr in dbg?.noteMemoryRead(addr) }
        bus.onDebuggerMemWrite = { [weak dbg, weak self] addr, value in
          dbg?.noteMemoryWrite(addr, value: value) {
            guard let bus = self?.bus else { return nil }
            let (locations, viaALU) = bus.writeLocations(addr)
            return (locations, MemoryWrite(
              pc: bus.debugMainPC, address: addr, value: value, viaALU: viaALU,
              duringInterrupt: bus.debugInInterrupt, tState: bus.currentTState
            ))
          }
        }
        bus.onDebuggerIORead   = { [weak dbg] port in dbg?.noteIORead(port) }
        bus.onDebuggerIOWrite  = { [weak dbg] port, value in dbg?.noteIOWrite(port, value: value) }
        subSystem.pio.onPIOAccess = { [weak dbg, weak self] event in
          guard let dbg, let self else { return }
          dbg.recordPIOFlow(PIOFlowEntry(
            mainPC: self.cpu.pc,
            subPC: self.subSystem.subCpu.pc,
            side: event.side == .main ? .main : .sub,
            port: portIDToFlow(event.port),
            isWrite: event.isWrite,
            value: event.value
          ))
        }
        subSystem.pio.onPIOControlWrite = { [weak dbg, weak self] side, value in
          guard let dbg, let self else { return }
          dbg.recordPIOFlow(PIOFlowEntry(
            mainPC: self.cpu.pc,
            subPC: self.subSystem.subCpu.pc,
            side: side == .main ? .main : .sub,
            port: .control,
            isWrite: true,
            value: value
          ))
        }
      } else {
        subSystem.subCPUStepHook = nil
        subSystem.onSubPreStep = nil
        bus.onDebuggerMemRead  = nil
        bus.onDebuggerMemWrite = nil
        bus.onDebuggerIORead   = nil
        bus.onDebuggerIOWrite  = nil
        subSystem.pio.onPIOAccess = nil
        subSystem.pio.onPIOControlWrite = nil
      }
    }
  }

  /// After a reset or a state load. New memory makes the last writers seen
  /// describe bytes that are gone; the T-state count jumps, so a region
  /// open across it would time nothing real.
  package func forgetDebugHistory(memoryReplaced: Bool) {
    // Writers are seen only while tracked, which keeps a debugger attached.
    if memoryReplaced { debugger?.clearWriteHistory() }
    profiler?.abandonOpenRegions()
  }

  /// Counts the main CPU's T-states by instruction address while set. It
  /// sees only the debugger path (`tick`); the fast path never looks.
  package var profiler: Profiler?

  /// Sub-CPU fractional clock accumulator (BubiC `d_cpu[i].accum_clocks`).
  ///
  /// After each main opcode we add `subUpdateClocks × main_cycles` here, then
  /// shift right by 10 to extract whole sub-CPU cycles to dispatch. The
  /// residual sub-1024 remainder is preserved across opcodes so the main/sub
  /// speed ratio is honoured exactly over the long run.
  ///
  /// See `BubiC-8801MA/src/vm/event.cpp:205-231` (`accum_clocks`,
  /// `update_clocks`).
  package var subAccumClocks: Int = 0

  /// Sub-CPU over-run debt in sub cycles.
  ///
  /// Z80 opcodes are atomic, so a dispatch of 2 sub cycles can still execute
  /// a 4T NOP — we owe the scheduler 2 sub cycles. BubiC handles this via
  /// the sub Z80's carried-over `icount`; since our `SubSystem.runSubCPU`
  /// starts each call with a fresh budget, we instead track the debt
  /// explicitly and work it off before dispatching new work.
  package var subDebt: Int = 0

  /// Q10 main→sub scaling factor (BubiC `d_cpu[i].update_clocks`).
  ///
  /// `1024 × sub_clock / main_clock`. For PC-88 (sub=4MHz):
  /// - main 8MHz → 512
  /// - main 4MHz → 1024
  ///
  /// See `BubiC-8801MA/src/vm/event.cpp:152`.
  private var subUpdateClocks: Int {
    clock8MHz ? 512 : 1024
  }

  /// Clock mode: true = 8MHz, false = 4MHz
  package var clock8MHz: Bool = true {
    willSet {
      // Count the time so far at the old rate before it changes.
      bus.vgmLogger?.catchUp(to: totalTStates, cpuClockHz: vgmCPUClockHz)
    }
    didSet {
      bus.cpuClock8MHz = clock8MHz
      sound.clock8MHz = clock8MHz
      cassette.cpuClockHz = cpuClock
      cdrom.cpuClockHz = cpuClock
    }
  }

  /// Which CRT is attached (DIP SW1 bit 8). Drives the scanline length, the
  /// CRTC's reset geometry and port 0x40 bit 1 (SHG).
  ///
  /// Applied at reset only, like the real DIP switch — setting it mid-run
  /// changes the line time immediately but leaves the CRTC geometry alone,
  /// which is not a state real hardware can be in.
  package var monitorType: MonitorType = .khz24 {
    didSet {
      crtc.monitorType = monitorType
      bus.monitorType = monitorType
    }
  }

  /// Memory wait DIP (DIP SW1 bit 6). Adds one wait state to main memory,
  /// TVRAM and graphic-off GVRAM accesses; see `MEMORY_WAIT_STATES.md` §2.
  /// Separate from the boot mode (`Pc88Bus.bootModeStandard`), which is
  /// what decides the GVRAM wait table.
  package var memoryWaitDip: Bool = false {
    didSet { bus.memoryWaitDip = memoryWaitDip }
  }

  /// CPU clock in Hz.
  ///
  /// The real figures, not the round ones: BubiC `pc8801.h:132`
  /// (`CPU_CLOCKS 3993624`) and XM8 `pc8801.cpp:94`. The 0.16% difference
  /// from 8.0/4.0 MHz is inaudible, but every derived period below is
  /// supposed to be hardware-accurate, so start from the hardware number.
  package var cpuClock: Double {
    clock8MHz ? 7_987_248.0 : 3_993_624.0
  }

  /// T-states per VSYNC frame.
  ///
  /// Derived, not constant. The physical primary is the monitor's horizontal
  /// frequency; the CRTC's SET PARAMETER values say how many scanlines make a
  /// frame; the frame period follows. A 25-row screen is 62.42Hz on a 15kHz
  /// monitor and 55.42Hz on a 24kHz one — never 60Hz, which is what this
  /// used to hardcode (`133_333 = 8_000_000 / 60`).
  ///
  /// Rounded at the frame level rather than at the line level so that the
  /// VRTC period — the thing games actually pace off — carries no truncation
  /// error. The CRTC divides this by the scanline count as it counts, so the
  /// remainder is not lost either (`CRTC.tick(tStates:tStatesPerFrame:)`).
  package var tStatesPerFrame: Int {
    let lines = crtc.dynamicTotalScanlines
    guard lines > 0 else { return 0 }
    return Int((cpuClock * Double(lines) / monitorType.horizontalFrequency).rounded())
  }

  /// VSYNC frequency in Hz, for the host's frame pacer and the FPS readout.
  /// 55.42Hz on a 24kHz monitor with a 25-row screen; 62.42Hz on a 15kHz one.
  package var frameRate: Double {
    let lines = crtc.dynamicTotalScanlines
    guard lines > 0 else { return 0 }
    return monitorType.horizontalFrequency / Double(lines)
  }

  /// CPU overclock multiplier (1 = real speed, 2 = 2×, 4 = 4×).
  ///
  /// "Processing-loss compensation" mode: CPU executes N× more
  /// instructions per wall-clock frame, while CRTC, FM/SSG, RTC, and
  /// sub-CPU progress at real speed. Game music tempo and 60Hz frame
  /// pacing are preserved; CPU-bound scenes regain headroom.
  ///
  /// Only honored by the fast path of `run(tStates:)`. Debugger / trace
  /// paths fall back to 1× (rare during normal play).
  package var cpuOverclock: Int = 1 {
    didSet {
      if cpuOverclock < 1 { cpuOverclock = 1 }
      if cpuOverclock > 8 { cpuOverclock = 8 }
    }
  }

  // MARK: - RTC Timing

  /// T-states accumulated toward next RTC tick
  package var rtcCounter: Int = 0

  /// T-states per RTC tick (600Hz). Rebased onto the real CPU clock along
  /// with `tStatesPerFrame` — 8,000,000/600 would drift against it.
  private var tStatesPerRTC: Int {
    clock8MHz ? 13_312 : 6_656  // 7,987,248/600 and 3,993,624/600
  }

  // MARK: - Init

  package init() {
    self.cpu = Z80()
    self.bus = Pc88Bus()
    self.interruptBox = InterruptControllerBox()
    self.keyboard = Keyboard()
    self.dma = DMAController()
    self.crtc = CRTC()
    self.fontROM = FontROM()
    self.sound = YM2608()
    self.subSystem = SubSystem()
    self.calendar = UPD1990A()
    self.usart = I8251()
    self.cassette = CassetteDeck(usart: usart)
    self.cassette.cpuClockHz = 7_987_248.0  // `clock8MHz` starts true
    self.mouse = Mouse()
    self.cdrom = CDROMDrive()
    self.cdrom.cpuClockHz = 7_987_248.0
    self.pcg = PCG8800(sampleRate: YM2608.synthesisRate)

    // Wire up: Bus holds weak refs to components
    bus.keyboard = keyboard
    bus.dma = dma
    bus.interruptController = interruptBox
    bus.crtc = crtc
    bus.sound = sound
    bus.subSystem = subSystem
    bus.calendar = calendar
    bus.usart = usart
    bus.cassette = cassette
    bus.mouse = mouse
    bus.cdrom = cdrom
    bus.pcg = pcg
    cdrom.dma = dma
    cdrom.writeMemory = { [unowned bus] address, value in
      bus.dmaWrite(address, value: value)
    }
    sound.externalSampleSource = { [unowned cdrom] in
      cdrom.nextSample()
    }
    sound.speakerLevelSource = { [unowned self] in
      self.fittedPCG?.nextSampleLevel() ?? 0
    }

    // Wire CRTC VSYNC → interrupt controller + bus VRTC flag
    crtc.onVSYNC = { [weak self] in
      self?.interruptBox.controller.request(level: .vrtc)
      self?.bus.vrtcFlag = true
      self?.dma.beginVerticalRetrace()
      self?.bus.performTextDMATransfer()
      self?.mouse.vsync()
    }
    crtc.onTextDMAEnd = { [weak self] in
      self?.dma.reachTerminalCount(channel: 2)
    }
    crtc.onFrameStart = { [weak self] in
      self?.bus.beginRasterFrame()
    }

    // Wire YM2608 timer IRQ → interrupt controller
    sound.onTimerIRQ = { [weak self] in
      self?.interruptBox.controller.request(level: .sound)
    }

    // Wire I8251 RxRDY line → i8214 level 0 (RS-232C / CMT). Matches
    // BubiC `SIG_PC88_USART_IRQ` semantics: raise on RxRDY 0→1, drop
    // on RxRDY 1→0 (data port read) so the next byte can re-fire.
    usart.onRxReady = { [weak self] in
      self?.interruptBox.controller.request(level: .rxrdy)
    }
    usart.onRxReadyCleared = { [weak self] in
      self?.interruptBox.controller.clearPending(level: .rxrdy)
    }

    // Re-request sound IRQ when SINTM is unmasked (port 0x32 bit 7: 1→0)
    bus.onSoundUnmask = { [weak self] in
      guard let self = self, self.sound.irqLineActive else { return }
      self.interruptBox.controller.request(level: .sound)
    }

    // Legacy sub-system command completion → INT3
    subSystem.onInterrupt = { [weak self] in
      self?.interruptBox.controller.request(level: .int3)
    }
  }

  /// Reset the machine.
  ///
  /// The default is a cold/power-on reset: main RAM, VRAM, extended RAM and
  /// the YM2608's ADPCM RAM return to their power-on contents. Use
  /// `preserveRAM` for the PC-88 front-panel RESET behavior where all of them
  /// remain available across the CPU and device reset sequence.
  package func reset(preserveRAM: Bool = false) {
    let vgmADPCM = prepareVGMLoggerForJump()
    defer { resyncVGMLogger(previousADPCM: vgmADPCM) }
    cpu.reset()
    bus.reset(preserveRAM: preserveRAM)
    interruptBox.controller.reset()
    keyboard.reset()
    dma.reset()
    crtc.reset()
    sound.reset()
    if !preserveRAM {
      // ADPCM RAM survives the RESET key but not a power cycle.
      // `YM2608.reset()` does not touch it.
      sound.adpcmRAM = Array(repeating: 0x00, count: sound.adpcmRAM.count)
    }
    subSystem.reset()
    calendar.reset()
    usart.reset()
    mouse.reset()
    cdrom.reset()
    cdrom.enabled = isCDDriveFitted
    pcg.reset(preserveRAM: preserveRAM)
    bus.cdBiosMapped = cdrom.enabled
    totalTStates = 0
    rtcCounter = 0
    subAccumClocks = 0
    subDebt = 0
    clock8MHz = true
    forgetDebugHistory(memoryReplaced: !preserveRAM)
    traceLog.removeAll()
    pendingIOTraces.removeAll()

    // Note: IM2 is set by the N88-BASIC ROM init code (IM 2 instruction).
    // Z80 reset leaves IM=0, which is correct — the ROM will set IM2 before EI.

    // Re-wire callbacks (reset may clear them)
    if traceEnabled {
      bus.onIOAccess = { [weak self] port, value, isWrite in
        self?.pendingIOTraces.append((port: port, value: value, isWrite: isWrite))
      }
    }
    crtc.onVSYNC = { [weak self] in
      self?.interruptBox.controller.request(level: .vrtc)
      self?.bus.vrtcFlag = true
      self?.dma.beginVerticalRetrace()
      self?.bus.performTextDMATransfer()
      self?.mouse.vsync()
    }
    crtc.onTextDMAEnd = { [weak self] in
      self?.dma.reachTerminalCount(channel: 2)
    }
    crtc.onFrameStart = { [weak self] in
      self?.bus.beginRasterFrame()
    }
    sound.onTimerIRQ = { [weak self] in
      self?.interruptBox.controller.request(level: .sound)
    }
    bus.onSoundUnmask = { [weak self] in
      guard let self = self, self.sound.irqLineActive else { return }
      self.interruptBox.controller.request(level: .sound)
    }
    subSystem.onInterrupt = { [weak self] in
      self?.interruptBox.controller.request(level: .int3)
    }
    usart.onRxReady = { [weak self] in
      self?.interruptBox.controller.request(level: .rxrdy)
    }
    usart.onRxReadyCleared = { [weak self] in
      self?.interruptBox.controller.clearPending(level: .rxrdy)
    }
  }

  // MARK: - Boot strap (DIPSW2 bit 3)

  /// DIPSW2 bit 3 is the boot strap: disk boot (bit3=0) or straight to ROM
  /// (bit3=1). Falling back to a ROM boot when drive 0 is empty avoids the ~30
  /// second IPL timeout.
  package static let bootStrapBit: UInt8 = 0x08

  /// Pure function returning `base` with the boot strap bit applied.
  /// `hasDiskInDrive0 == true` → disk boot (bit3=0)、`false` → ROM boot (bit3=1)。
  package static func resolvedBootStrap(base: UInt8, hasDiskInDrive0: Bool) -> UInt8 {
    hasDiskInDrive0 ? (base & ~bootStrapBit) : (base | bootStrapBit)
  }

  /// Derives DIPSW2 bit 3 from whether drive 0 is currently occupied and writes
  /// the result to `bus.dipSw2`. With `base` omitted the current `bus.dipSw2` is
  /// the starting point, so only bit 3 changes.
  ///
  /// With the CD drive fitted the machine boots from the CD BIOS, so it is
  /// left on disk boot, the factory setting: the ROM-boot fallback exists
  /// only to skip the floppy timeout, and CD software runs with the disk
  /// unit in use (Mirrors waits forever for it on a ROM boot).
  package func applyBootStrap(base: UInt8? = nil) {
    let start = base ?? bus.dipSw2
    bus.dipSw2 = Machine.resolvedBootStrap(
      base: start,
      hasDiskInDrive0: subSystem.drives[0] != nil || isCDDriveFitted)
  }

  /// Drive the sub-CPU on the elapsed main-CPU time window using BubiC's
  /// fractional accumulator (`event.cpp:205-231`).
  ///
  /// Called once per main opcode (after pending wait states have been
  /// folded in). Over-run debt is tracked because — unlike BubiC's sub
  /// Z80 which carries `icount` between calls — our `runSubCPU` starts
  /// each invocation with a fresh budget, so an atomic opcode consuming
  /// more than the requested budget would otherwise steal wall-clock
  /// time from the main CPU.
  @inline(__always)
  private func driveSub(mainCycles: Int) {
    guard !subSystem.useLegacyMode, mainCycles > 0 else { return }

    subAccumClocks += subUpdateClocks * mainCycles
    var subBudget = subAccumClocks >> 10
    guard subBudget > 0 else { return }
    subAccumClocks -= subBudget << 10

    if subDebt > 0 {
      let pay = subDebt < subBudget ? subDebt : subBudget
      subDebt -= pay
      subBudget -= pay
    }

    if subBudget > 0 {
      let executed = subSystem.runSubCPU(maxTStates: subBudget)
      if executed > subBudget {
        subDebt &+= executed - subBudget
      }
      // If the sub refused to run (returned 0, e.g. DI+HALT deadlock),
      // the budget is simply dropped — we must not re-accumulate it or
      // the scheduler would spin forever trying to advance a dead CPU.
    }
  }

  // MARK: - Execution

  /// Hand the time the text DMA held the CPU to the next instruction as wait
  /// states, so every device sees it pass while the CPU gets nothing done.
  @inline(__always)
  private func chargeStolenTStates() {
    guard crtc.pendingStolenTStates > 0 else { return }
    bus.pendingWaitStates += crtc.pendingStolenTStates
    crtc.pendingStolenTStates = 0
  }

  /// Execute one CPU instruction and advance all devices.
  /// Returns the number of T-states consumed.
  @discardableResult
  package func tick() -> Int {
    let cycles: Int
    let pc = cpu.pc
    let halted = cpu.halted
    bus.debugMainPC = pc
    bus.currentTState = totalTStates
    sound.syncBeepClock(to: totalTStates)
    profiler?.willExecute(pc: pc, halted: halted, now: totalTStates)
    // Debugger trace ring buffer (captured BEFORE stepping so the
    // register snapshot reflects the state leading INTO the
    // instruction). Also triggered on direct tick() calls so
    // DebugSession.stepMain() feeds the trace correctly.
    if let dbg = debugger {
      dbg.recordTraceEntry(InstructionTraceEntry(
        pc: cpu.pc,
        af: cpu.af, bc: cpu.bc, de: cpu.de, hl: cpu.hl,
        ix: cpu.ix, iy: cpu.iy,
        sp: cpu.sp,
        af2: cpu.af2, bc2: cpu.bc2, de2: cpu.de2, hl2: cpu.hl2,
        i: cpu.i, r: cpu.r
      ))
    }
    if traceEnabled {
      let tracePC = cpu.pc
      pendingIOTraces.removeAll(keepingCapacity: true)
      cycles = cpu.step(bus: bus)
      if traceLog.count < traceMaxEntries {
        let opcode = bus.memRead(tracePC)
        if pendingIOTraces.isEmpty {
          traceLog.append(TraceEntry(pc: tracePC, opcode: opcode, ioPort: nil, ioValue: nil, isWrite: false))
        } else {
          for io in pendingIOTraces {
            traceLog.append(TraceEntry(pc: tracePC, opcode: opcode, ioPort: io.port, ioValue: io.value, isWrite: io.isWrite))
          }
        }
      }
    } else {
      cycles = cpu.step(bus: bus)
    }

    // Consume VRAM WAIT states accumulated during this instruction
    let waitCycles = bus.pendingWaitStates
    bus.pendingWaitStates = 0
    let totalCycles = cycles + waitCycles
    profiler?.didExecute(pc: pc, halted: halted, cycles: totalCycles, waits: waitCycles)

    // Advance all timing-driven devices
    crtc.tick(tStates: totalCycles, tStatesPerFrame: tStatesPerFrame)
    chargeStolenTStates()
    sound.tick(tStates: totalCycles)
    cassette.tick(tStates: totalCycles)
    cdrom.tick(tStates: totalCycles)
    driveSub(mainCycles: totalCycles)

    // Sync VRTC flag from CRTC to bus
    bus.vrtcFlag = crtc.vrtcFlag

    // RTC (600Hz) — separate from CRTC
    rtcCounter += totalCycles
    if rtcCounter >= tStatesPerRTC {
      rtcCounter -= tStatesPerRTC
      interruptBox.controller.request(level: .rtc)
    }

    totalTStates += UInt64(totalCycles)

    // Interrupt dispatch
    if cpu.iff1, let irq = interruptBox.controller.resolve() {
      bus.debugInInterrupt = true
      let waitsBefore = bus.pendingWaitStates
      let ackCycles = cpu.interrupt(vector: irq.vectorOffset, bus: bus)
      bus.debugInInterrupt = false
      profiler?.didAcknowledgeInterrupt(cycles: ackCycles, waits: bus.pendingWaitStates - waitsBefore)
      interruptBox.controller.acknowledge(level: irq.level)

      // Advance devices by interrupt acknowledge cycles too
      crtc.tick(tStates: ackCycles, tStatesPerFrame: tStatesPerFrame)
      chargeStolenTStates()
      sound.tick(tStates: ackCycles)
      cassette.tick(tStates: ackCycles)
      cdrom.tick(tStates: ackCycles)
      totalTStates += UInt64(ackCycles)
      rtcCounter += ackCycles
    }

    return totalCycles
  }

  /// Run for approximately the given number of T-states.
  /// Returns actual T-states executed.
  @discardableResult
  package func run(tStates target: Int) -> Int {
    // Synthesis has caught up with the CPU here (every path flushes its
    // batch before returning), so anchor it for the port 0x40 timestamps.
    sound.syncBeepClock(to: totalTStates)
    // Debugger path: honour pause state, check PC breakpoints, and
    // enforce step-one-instruction semantics. Tick-based for clarity.
    if let debugger {
      return debugRun(tStates: target, debugger: debugger)
    }
    // Fast path: when trace is disabled, inline the hot loop to avoid per-instruction
    // function call overhead from tick().
    guard !traceEnabled else {
      var executed = 0
      while executed < target {
        executed += tick()
      }
      return executed
    }

    // Hoisted out of the loop, but the CRTC can be reprogrammed mid-frame and
    // the frame length follows the scanline count, so re-read it when that
    // count moves (an Int compare per instruction).
    var _scanlines = crtc.dynamicTotalScanlines
    var _tStatesPerFrame = tStatesPerFrame
    let _tStatesPerRTC = tStatesPerRTC
    let _soundBatchThreshold = sound.fmTStatesPerSample  // 144 at 8MHz, 72 at 4MHz
    let _overclock = max(1, cpuOverclock)
    let cpuTarget = target * _overclock
    var cpuExecuted = 0
    var executed = 0  // real wall-clock T-states (devices)
    var realFracAccum = 0
    var soundAccum = 0

    while cpuExecuted < cpuTarget {
      bus.currentTState = totalTStates
      let cycles = cpu.step(bus: bus)

      let waitCycles = bus.pendingWaitStates
      bus.pendingWaitStates = 0
      let totalCpuCycles = cycles + waitCycles

      // Devices progress in real wall-clock T-states (= cpu / N).
      realFracAccum += totalCpuCycles
      let realCycles = realFracAccum / _overclock
      realFracAccum -= realCycles * _overclock

      if realCycles > 0 {
        if crtc.dynamicTotalScanlines != _scanlines {
          _scanlines = crtc.dynamicTotalScanlines
          _tStatesPerFrame = tStatesPerFrame
        }
        crtc.tick(tStates: realCycles, tStatesPerFrame: _tStatesPerFrame)
        chargeStolenTStates()
        cassette.tick(tStates: realCycles)
        cdrom.tick(tStates: realCycles)
        soundAccum += realCycles
        if soundAccum >= _soundBatchThreshold {
          sound.tick(tStates: soundAccum)
          soundAccum = 0
        }
        driveSub(mainCycles: realCycles)
        bus.vrtcFlag = crtc.vrtcFlag

        rtcCounter += realCycles
        if rtcCounter >= _tStatesPerRTC {
          rtcCounter -= _tStatesPerRTC
          interruptBox.controller.request(level: .rtc)
        }

        totalTStates += UInt64(realCycles)
        executed += realCycles
      }

      cpuExecuted += totalCpuCycles

      if cpu.iff1, let irq = interruptBox.controller.resolve() {
        let ackCycles = cpu.interrupt(vector: irq.vectorOffset, bus: bus)
        interruptBox.controller.acknowledge(level: irq.level)
        realFracAccum += ackCycles
        let ackReal = realFracAccum / _overclock
        realFracAccum -= ackReal * _overclock
        if ackReal > 0 {
          crtc.tick(tStates: ackReal, tStatesPerFrame: _tStatesPerFrame)
          chargeStolenTStates()
          cassette.tick(tStates: ackReal)
          cdrom.tick(tStates: ackReal)
          soundAccum += ackReal
          totalTStates += UInt64(ackReal)
          rtcCounter += ackReal
          executed += ackReal
        }
        cpuExecuted += ackCycles
      }
    }

    // Flush remaining accumulated sound T-states
    if soundAccum > 0 {
      sound.tick(tStates: soundAccum)
    }

    return executed
  }

  /// Debugger-aware run loop.
  ///
  /// - If already paused, returns 0 immediately.
  /// - Before each instruction: consults `shouldStepMain(pc:)` for
  ///   PC breakpoints, then captures a trace ring-buffer entry.
  /// - If a memory/IO/sub-PC breakpoint fires mid-instruction, the
  ///   post-tick check breaks the loop.
  ///
  /// Single-stepping is no longer handled here: the debugger's UI
  /// layer stops Metal, calls `tick()` directly, and resumes Metal
  /// later. This keeps the hot path simpler and matches the
  /// "stop-step-render" model used by X88000-class debuggers.
  private func debugRun(tStates target: Int, debugger: Debugger) -> Int {
    if debugger.isPaused { return 0 }
    var executed = 0
    while executed < target {
      if !debugger.shouldStepMain(pc: cpu.pc) {
        break  // PC breakpoint on the next instruction
      }
      // Trace capture is done inside tick() when the debugger
      // is attached, so the direct-tick step path and this
      // normal run path share the same code.
      executed += tick()
      if debugger.isPaused {
        break  // mid-frame breakpoint (mem/io/sub-PC) fired
      }
    }
    return executed
  }

  /// Frame counter for freeze detection
  private var diagFrameCount: Int = 0
  package private(set) var diagFreezeDetected = false
  private var diagFreezePC: UInt16 = 0
  private var diagFreezeCount: Int = 0


  /// T-states from here to the top of the CRTC's next frame.
  ///
  /// The accumulator counts in 1/scanlines of a T-state (`CRTC.tick`), so the
  /// whole sum is taken in those units and divided once, rounding up: landing
  /// a T-state early would leave the frame one scanline short.
  private var tStatesToFrameStart: Int {
    let lines = crtc.dynamicTotalScanlines
    guard lines > 0 else { return tStatesPerFrame }
    let remaining = (lines - crtc.scanline) * tStatesPerFrame - crtc.tStateAccumulator
    return (remaining + lines - 1) / lines
  }

  /// Run up to the top of the next CRTC frame.
  @discardableResult
  package func runFrame() -> Int {
    noteFrameStart()
    // Stop where the CRTC starts its next frame, rather than after a fixed
    // number of T-states. The host renders the picture when this returns, so
    // the boundary decides which instant of the frame it sees; anchored to
    // scanline 0 it sees the screen the CRTC is about to draw — text fetched
    // by the DMA during the retrace just gone, palette and mode as the frame
    // begins. A fixed budget instead left the boundary wherever the last CRTC
    // reprogramming happened to drop it, so the same software showed a
    // different instant in the app and in BootTester. Recomputed every frame,
    // so the T-states an instruction runs past the boundary come off the next
    // frame instead of accumulating.
    return run(tStates: max(1, tStatesToFrameStart))
  }

  /// Run slice `index` of `count` roughly equal slices of the current frame,
  /// and report whether the frame has ended — the same boundary `runFrame()`
  /// stops at.
  ///
  /// Each slice takes its share of whatever is left to the frame boundary, so
  /// the T-states one slice runs past its budget come off the later ones and
  /// the frame still ends at the top of the CRTC frame. The last slice
  /// (`index == count - 1`) always ends the frame. A slice ends it early if it
  /// runs past the boundary or a debugger breakpoint stops it; the caller then
  /// starts over at slice 0.
  package func runFrameSlice(_ index: Int, of count: Int) -> Bool {
    if index == 0 { noteFrameStart() }
    let remaining = max(1, tStatesToFrameStart)
    let slicesLeft = count - index
    guard slicesLeft > 1 else {
      run(tStates: remaining)
      return true
    }
    let executed = run(tStates: (remaining + slicesLeft - 1) / slicesLeft)
    return executed >= remaining || (debugger?.isPaused ?? false)
  }

  private func noteFrameStart() {
    diagFrameCount += 1
    // Detect freeze: same PC for 3 consecutive checks (every ~1s)
    if diagFrameCount % 60 == 0 {
      let pc = cpu.pc
      if pc == diagFreezePC {
        diagFreezeCount += 1
      } else {
        diagFreezePC = pc
        diagFreezeCount = 1
      }
      if diagFreezeCount == 3 && !diagFreezeDetected {
        diagFreezeDetected = true
        machineLog.warning("FREEZE detected at PC=0x\(hex(pc))")
      }
    }
  }

  // MARK: - VGM Logging

  /// Whether OPNA writes are being logged as VGM.
  package var isVGMLogging: Bool { bus.vgmLogger != nil }

  private var vgmCPUClockHz: Int { VGMLogger.cpuClockHz(eightMHz: bus.cpuClock8MHz) }

  /// Start logging OPNA writes as VGM, from the chip's current state.
  /// Restarts the log if one is running.
  package func startVGMLogging() {
    bus.vgmLogger = VGMLogger(chip: sound, tState: totalTStates, cpuClockHz: vgmCPUClockHz)
  }

  /// Stop logging and return the VGM file, or `nil` if no log was running.
  package func stopVGMLogging(gameName: String) -> [UInt8]? {
    guard let logger = bus.vgmLogger else { return nil }
    bus.vgmLogger = nil
    return logger.finish(tState: totalTStates, cpuClockHz: vgmCPUClockHz, gameName: gameName)
  }

  /// Before a reset or state load: count the time played up to it and return
  /// the ADPCM RAM the player holds, for `resyncVGMLogger`. Empty when no
  /// log is running.
  func prepareVGMLoggerForJump() -> [UInt8] {
    guard let logger = bus.vgmLogger else { return [] }
    logger.catchUp(to: totalTStates, cpuClockHz: vgmCPUClockHz)
    return sound.adpcmRAM
  }

  /// Carry a running VGM log across a reset or state load, which move the
  /// T-state counter and replace the chip state.
  func resyncVGMLogger(previousADPCM: [UInt8]) {
    bus.vgmLogger?.resync(chip: sound, previousADPCM: previousADPCM,
                          tState: totalTStates, cpuClockHz: vgmCPUClockHz)
  }

  // MARK: - ROM Loading

  /// Load N88-BASIC ROM from data.
  package func loadN88BasicROM(_ data: [UInt8]) {
    bus.n88BasicROM = data
  }

  /// Load N-BASIC ROM from data.
  package func loadNBasicROM(_ data: [UInt8]) {
    bus.nBasicROM = data
  }

  /// Load N88 extended ROM bank (0-3, 8KB each).
  package func loadN88ExtROM(bank: Int, data: [UInt8]) {
    if bus.n88ExtROM == nil {
      bus.n88ExtROM = Array(repeating: Array(repeating: 0x00, count: 0x2000), count: 4)
    }
    guard bank >= 0 && bank < 4 else { return }
    let size = min(data.count, 0x2000)
    bus.n88ExtROM![bank] = Array(data.prefix(size)) + Array(repeating: 0x00, count: max(0, 0x2000 - size))
  }

  /// Load font ROM from data (256 chars × 8 bytes = 2048 bytes).
  package func loadFontROM(_ data: [UInt8]) {
    fontROM.load(data)
  }

  /// Load Kanji ROM Level 1 data (128KB).
  package func loadKanjiROM1(_ data: [UInt8]) {
    bus.kanjiROM1 = data
  }

  /// Load Kanji ROM Level 2 data (128KB).
  package func loadKanjiROM2(_ data: [UInt8]) {
    bus.kanjiROM2 = data
  }

  /// Load the dictionary ROM, JISYO.ROM (512KB).
  package func loadDictionaryROM(_ data: [UInt8]) {
    bus.dictionaryROM = data
  }

  /// Load DISK.ROM firmware for sub-CPU (8KB).
  /// Load the PC-8801MC CD BIOS (64KB). Takes effect at the next reset.
  package func loadCDBios(_ data: [UInt8]) {
    bus.cdBiosROM = data
  }

  /// Drop the CD BIOS. Like loading it, this takes effect at the next reset.
  package func unloadCDBios() {
    bus.cdBiosROM = nil
  }

  /// Whether a CD-ROM drive is fitted. Applied at reset, like the hardware.
  package var cdDriveInstalled = false

  /// The drive will be active from the next reset: fitted, with the CD
  /// BIOS loaded.
  package var isCDDriveFitted: Bool {
    cdDriveInstalled && bus.cdBiosROM != nil
  }

  /// Insert a disc.
  package func mountCD(_ disc: CDDisc) {
    cdrom.mount(disc)
  }

  /// Put a disc back after loading a save state, keeping the drive's state.
  package func reattachCD(_ disc: CDDisc) {
    cdrom.attach(disc)
  }

  /// Take the disc out.
  package func ejectCD() {
    cdrom.eject()
  }

  package func loadDiskROM(_ data: [UInt8]) {
    subSystem.diskROM = data
  }

  /// Load rhythm WAV sample data for YM2608 (signed 16-bit PCM).
  package func loadRhythmSample(index: Int, data: [Int16], sampleRate: Int) {
    sound.loadRhythmSample(index: index, data: data, sampleRate: sampleRate)
  }

  /// Install extended RAM (cards × banks × 32KB).
  /// Default: 1 card, 4 banks = 128KB. cards=0 disables extended RAM.
  /// cards=8 enables 1MB linear addressing via port 0xE3 (QUASI88-compatible).
  package func installExtRAM(cards: Int = 1, banksPerCard: Int = 4) {
    if cards <= 0 {
      bus.extRAM = nil
      return
    }
    let bank = Array(repeating: UInt8(0x00), count: 0x8000) // 32KB
    let card = Array(repeating: bank, count: banksPerCard)
    bus.extRAM = Array(repeating: card, count: cards)
  }

  // MARK: - Disk Operations

  /// Mount a D88 disk image in the specified drive.
  package func mountDisk(drive: Int, disk: D88Disk) {
    subSystem.mountDisk(drive: drive, disk: disk)
  }

  /// Eject disk from the specified drive.
  package func ejectDisk(drive: Int) {
    subSystem.ejectDisk(drive: drive)
  }

  /// Set the write-protect flag on the disk mounted in the specified drive.
  package func setWriteProtect(drive: Int, protected: Bool) {
    subSystem.setWriteProtect(drive: drive, protected: protected)
  }

  /// Return whether the disk in the specified drive is write-protected.
  package func isWriteProtected(drive: Int) -> Bool {
    subSystem.isWriteProtected(drive: drive)
  }

  // MARK: - Tape Operations

  /// Mount a cassette image. Accepts T88 or raw CMT; the format is
  /// detected from the 24-byte T88 signature.
  @discardableResult
  package func mountTape(data: Data) -> TapeFormat {
    return cassette.load(data: data)
  }

  /// Eject the cassette.
  package func ejectTape() {
    cassette.eject()
  }

  package func rewindTape() {
    cassette.rewindToStart()
  }
}
