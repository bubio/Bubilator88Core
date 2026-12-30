// CApi.swift — C ABI shim for the Windows native port.
//
// The emulation core (Bubilator88Core / Z80 / FMSynthesis / Peripherals) is a
// single Swift source of truth. To avoid a divergent second implementation,
// the Windows shell (C# + WinUI 3) drives the SAME Swift core through this
// thin `@_cdecl` layer compiled into `Bubilator88C.dll` and called via
// P/Invoke. macOS keeps static-linking Bubilator88Core directly and never sees
// this file.
//
// Design:
//   * An opaque handle (`UnsafeMutableRawPointer`) wraps a `B88Context` that
//     owns a `PC88` and a reusable RGBA buffer.
//   * Frames come from `PC88.render`, the same compositing the macOS app
//     uses, so the host receives finished RGBA and never re-implements
//     palette math — this is what keeps macOS and Windows pixel-identical.
//
// Export note: every `@_cdecl` function here must be `public`. On Windows,
// Swift exports a DLL's public symbols by itself; a function that is not
// public builds fine but is missing from the DLL, and P/Invoke fails at run
// time. CI compares the DLL's export table with the `@_cdecl` names.

import Bubilator88Automation
@_spi(Debug) import Bubilator88Core
import Foundation

/// Owns one emulated machine plus its render scratch state.
public final class B88Context {
  let pc88 = PC88()
  /// Reusable 640×400 RGBA buffer; rendered into, then copied to the host.
  var pixelBuffer = [UInt8](repeating: 0, count: ScreenRenderer.bufferSize400)
  /// Last save-state blob produced by `b88_save_state`, stashed so the host
  /// can query the length and then copy it out in a second call (the blob is
  /// variable-length: RAM + disk images, so the host can't pre-size a buffer).
  var saveStateBlob: [UInt8] = []
  var vgmBlob: [UInt8] = []
  /// Stereo samples taken from the core but not yet handed to the host.
  /// `b88_drain_audio` returns at most what the host asks for, while
  /// `PC88.takeAudioSamples()` takes everything, so the rest waits here. Cleared
  /// wherever the core clears its own buffer (reset, state load), so a stale
  /// tail never plays after either.
  var pendingAudio: [Float] = []

  /// Per-drive FDD sound event counters, sampled + cleared by
  /// `b88_fdd_sound_events`. Distinct from `PC88.takeDiskActivity()` (which
  /// the LED indicator uses) because the host needs to tell a seek step
  /// (mechanical click) apart from a read/write access (buzz) to play the
  /// matching synthesized sound. The macOS app plays straight from
  /// `PC88.onFDDEvent`; the C ABI polls, so the events are counted here.
  ///
  /// `fddSeekCount` is a COUNT, not a boolean: the host only samples once per
  /// rendered frame (~16.7ms), but a multi-track seek can fire `onSeekStep`
  /// several times within that window (step rate is as low as ~1ms on a 2HD
  /// disk — see `UPD765A.srtClocks`), and macOS plays one discrete click per
  /// step with no throttling (real drives audibly "rattle" across multiple
  /// tracks). Collapsing that to a single bool would silently drop steps and make
  /// seeks on Windows sound like one dull tock instead of a train of clicks.
  /// `fddAccessPulse` stays a bool because `FddSound.PlayReadAccess`'s 30ms per-drive throttle
  /// already exceeds one frame's duration, so multiple accesses within a frame
  /// can never produce more than one audible hit anyway.
  var fddSeekCount: [Int32] = [0, 0]
  var fddAccessPulse: [Bool] = [false, false]

  /// The immersive-audio stems (FM, SSG, ADPCM, rhythm, then CD audio) taken
  /// from the core alongside `pendingAudio` and not yet drained by
  /// `b88_drain_audio_stem`.
  /// Empty unless immersive output is on.
  var pendingStems: [[Float]] = [[], [], [], [], []]

  /// Drives that `PC88.onDiskWritten` reported since `b88_take_disk_written`
  /// last looked. macOS starts its write-back timer from the callback; the
  /// C ABI polls instead.
  var diskWritten: [Bool] = [false, false]
  /// Last image taken by `b88_take_dirty_disk`, for `b88_take_dirty_disk_read`.
  var dirtyDiskBlob: [UInt8] = []

  /// Text typed as key presses (Paste Text), and the two sequencers that type
  /// through it: Tape Auto Boot and the `.n80` memory-image load. The same
  /// trio the macOS view model keeps.
  let pasteQueue = TextPasteQueue()
  let tapeAutoBoot = TapeAutoBoot()
  let memoryImageBoot = MemoryImageBoot()

  /// The debugger shared by successive app-owned MCP sessions.
  let mcpAppDebugger = Debugger()

  /// The MCP server behind `b88_mcp_handle`, made on first use.
  lazy var mcp = MCPHandler(tools: AutomationTools(host: PC88AutomationHost(pc88: pc88)))
  /// The last reply from `b88_mcp_handle`, for `b88_mcp_reply`.
  var mcpReply: [UInt8] = []

  init() {
    pc88.onFDDEvent = { [weak self] drive, event in
      guard let self, drive < 2 else { return }
      switch event {
      case .seekStep: self.fddSeekCount[drive] += 1
      case .access:   self.fddAccessPulse[drive] = true
      }
    }
    pc88.onDiskWritten = { [weak self] drive in
      guard let self, drive >= 0, drive < 2 else { return }
      self.diskWritten[drive] = true
    }
  }
}

@inline(__always)
func context(_ handle: UnsafeMutableRawPointer?) -> B88Context? {
  guard let handle else { return nil }
  return Unmanaged<B88Context>.fromOpaque(handle).takeUnretainedValue()
}

@inline(__always)
func bytes(_ ptr: UnsafePointer<UInt8>?, _ len: Int32) -> [UInt8] {
  guard let ptr, len > 0 else { return [] }
  return Array(UnsafeBufferPointer(start: ptr, count: Int(len)))
}

/// Copy `data` into a host buffer of `cap` bytes. Returns `data.count`, the
/// size the host needs, whether or not it all fitted; pass a nil buffer to
/// ask for the size first.
@inline(__always)
func copyOut(_ data: [UInt8], _ out: UnsafeMutablePointer<UInt8>?, _ cap: Int32) -> Int32 {
  if let out, cap > 0 {
    let n = min(Int(cap), data.count)
    data.withUnsafeBufferPointer { src in
      if n > 0 { out.update(from: src.baseAddress!, count: n) }
    }
  }
  return Int32(data.count)
}

/// Copy `text` as NUL-terminated UTF-8 into a host buffer of `cap` bytes,
/// cutting it short if needed. Returns the UTF-8 length without the NUL;
/// pass a nil buffer to ask for it first (allocate one byte more).
@inline(__always)
func copyOutString(_ text: String, _ out: UnsafeMutablePointer<UInt8>?, _ cap: Int32) -> Int32 {
  let utf8 = Array(text.utf8)
  if let out, cap > 0 {
    let n = min(Int(cap) - 1, utf8.count)
    utf8.withUnsafeBufferPointer { src in
      if n > 0 { out.update(from: src.baseAddress!, count: n) }
    }
    out[n] = 0
  }
  return Int32(utf8.count)
}

/// A NUL-terminated UTF-8 string from the host, or nil.
@inline(__always)
func string(_ ptr: UnsafePointer<CChar>?) -> String? {
  guard let ptr else { return nil }
  return String(cString: ptr)
}

// MARK: - Lifecycle

@_cdecl("b88_create")
public func b88_create() -> UnsafeMutableRawPointer {
  Unmanaged.passRetained(B88Context()).toOpaque()
}

@_cdecl("b88_destroy")
public func b88_destroy(_ handle: UnsafeMutableRawPointer?) {
  guard let handle else { return }
  Unmanaged<B88Context>.fromOpaque(handle).release()
}

// MARK: - ROM loading
//
// kind:  0=N88  1=N80(N-BASIC)  2=DISK(sub-CPU)  3=FONT
//        4=KANJI1  5=KANJI2  6=JISYO (dictionary)  10..13=N88 ext bank 0..3

@_cdecl("b88_load_rom")
public func b88_load_rom(_ handle: UnsafeMutableRawPointer?,
                         _ kind: Int32,
                         _ ptr: UnsafePointer<UInt8>?,
                         _ len: Int32) {
  guard let c = context(handle) else { return }
  let data = bytes(ptr, len)
  guard !data.isEmpty else { return }
  switch kind {
  case 0:  c.pc88.loadROM(.n88Basic, data: data)
  case 1:  c.pc88.loadROM(.nBasic, data: data)
  case 2:  c.pc88.loadROM(.disk, data: data)
  case 3:  c.pc88.loadROM(.font, data: data)
  case 4:  c.pc88.loadROM(.kanji1, data: data)
  case 5:  c.pc88.loadROM(.kanji2, data: data)
  case 6:  c.pc88.loadDictionaryROM(data)
  case 10, 11, 12, 13:
    c.pc88.loadROM(.n88Ext(bank: Int(kind - 10)), data: data)
  default: break
  }
}

// MARK: - YM2608 rhythm samples
//
// The OPNA rhythm (BD/SD/TOP/HH/TOM/RIM) needs external WAV samples to make any
// sound — without them the rhythm channels are silent. macOS loads these from
// the app-support dir (EmulatorViewModel+Disk.swift); the Windows shell reads
// the same 2608_*.WAV files and passes their raw bytes here. We parse the WAV
// in the core so both shells share one parser.
//
// index: 0=BD 1=SD 2=TOP 3=HH 4=TOM 5=RIM (order must match the host's file list)
@_cdecl("b88_load_rhythm_sample")
public func b88_load_rhythm_sample(_ handle: UnsafeMutableRawPointer?,
                                   _ index: Int32,
                                   _ ptr: UnsafePointer<UInt8>?,
                                   _ len: Int32) {
  guard let c = context(handle) else { return }
  let data = bytes(ptr, len)
  guard let (samples, sampleRate) = parseWAV(data) else { return }
  c.pc88.loadRhythmSample(index: Int(index), data: samples, sampleRate: sampleRate)
}

/// Parse a RIFF/WAVE blob and extract signed 16-bit PCM samples + sample rate.
/// Mirrors `EmulatorViewModel+Disk.swift`'s parser. Returns nil if not a 16-bit
/// PCM WAVE.
private func parseWAV(_ data: [UInt8]) -> (samples: [Int16], sampleRate: Int)? {
  guard data.count > 44 else { return nil }
  // "RIFF" .... "WAVE"
  guard data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46 else { return nil }
  guard data[8] == 0x57, data[9] == 0x41, data[10] == 0x56, data[11] == 0x45 else { return nil }

  var sampleRate = 44100
  var bitsPerSample = 16
  var numChannels = 1
  var dataOffset = 0
  var dataSize = 0

  var offset = 12
  while offset + 8 <= data.count {
    let chunkID = String(bytes: data[offset..<offset+4], encoding: .ascii) ?? ""
    let chunkSize = Int(data[offset+4]) | Int(data[offset+5]) << 8 |
      Int(data[offset+6]) << 16 | Int(data[offset+7]) << 24
    if chunkID == "fmt " {
      numChannels = Int(data[offset+10]) | Int(data[offset+11]) << 8
      sampleRate = Int(data[offset+12]) | Int(data[offset+13]) << 8 |
        Int(data[offset+14]) << 16 | Int(data[offset+15]) << 24
      bitsPerSample = Int(data[offset+22]) | Int(data[offset+23]) << 8
    } else if chunkID == "data" {
      dataOffset = offset + 8
      dataSize = chunkSize
      break
    }
    offset += 8 + chunkSize
    if chunkSize & 1 != 0 { offset += 1 }  // Word-align
  }

  guard dataOffset > 0, bitsPerSample == 16, numChannels > 0 else { return nil }
  let sampleCount = min(dataSize, data.count - dataOffset) / (2 * numChannels)
  var samples = [Int16](repeating: 0, count: sampleCount)
  for i in 0..<sampleCount {
    let byteOffset = dataOffset + i * 2 * numChannels
    samples[i] = Int16(bitPattern: UInt16(data[byteOffset]) | UInt16(data[byteOffset+1]) << 8)
  }
  return (samples, sampleRate)
}

// MARK: - Disk

/// Parses a (possibly multi-image) D88 blob and mounts image `imageIndex` on
/// `drive`. Returns the number of images found in the blob (0 = parse failure
/// or index out of range).
@_cdecl("b88_mount_disk")
public func b88_mount_disk(_ handle: UnsafeMutableRawPointer?,
                           _ drive: Int32,
                           _ ptr: UnsafePointer<UInt8>?,
                           _ len: Int32,
                           _ imageIndex: Int32) -> Int32 {
  guard let c = context(handle) else { return 0 }
  let data = bytes(ptr, len)
  guard !data.isEmpty else { return 0 }
  let disks = D88Disk.parseAll(data: data)
  let idx = Int(imageIndex)
  guard idx >= 0, idx < disks.count else { return Int32(disks.count) }
  c.pc88.mountDisk(drive: Int(drive), disk: disks[idx])
  return Int32(disks.count)
}

@_cdecl("b88_eject_disk")
public func b88_eject_disk(_ handle: UnsafeMutableRawPointer?, _ drive: Int32) {
  context(handle)?.pc88.ejectDisk(drive: Int(drive))
}

/// Probe a (possibly multi-image) D88 blob WITHOUT mounting. Returns the image
/// count (0 = not a parseable D88). Per-image metadata is written to `outUtf8`
/// as a NUL-terminated UTF-8 string: one line per image, newline-separated, each
/// line being TAB-separated `name\t<diskTypeRaw>\t<writeProtected>` where
/// diskTypeRaw is the D88 type byte (0=2D, 16=2DD, 32=2HD) and writeProtected is
/// 0/1. An empty name field means the host substitutes a "<file> #<i>" fallback.
/// Pass `outUtf8 == nil` to query just the count.
///
/// Stateless — no handle needed; the host holds the bytes and calls this once at
/// mount time to build the per-drive image menu / selection dialog.
@_cdecl("b88_d88_probe")
public func b88_d88_probe(_ ptr: UnsafePointer<UInt8>?,
                          _ len: Int32,
                          _ outUtf8: UnsafeMutablePointer<UInt8>?,
                          _ outCap: Int32) -> Int32 {
  let data = bytes(ptr, len)
  guard !data.isEmpty else { return 0 }
  let disks = D88Disk.parseAll(data: data)
  if let outUtf8, outCap > 0 {
    let lines = disks.map { d in
      "\(d.name)\t\(d.diskType.rawValue)\t\(d.writeProtected ? 1 : 0)"
    }
    let utf8 = Array(lines.joined(separator: "\n").utf8)
    let n = max(0, min(utf8.count, Int(outCap) - 1))
    utf8.withUnsafeBufferPointer { src in
      if n > 0 { outUtf8.update(from: src.baseAddress!, count: n) }
    }
    outUtf8[n] = 0  // NUL-terminate
  }
  return Int32(disks.count)
}

/// Set the write-protect flag on the disk mounted in `drive`.
@_cdecl("b88_set_write_protect")
public func b88_set_write_protect(_ handle: UnsafeMutableRawPointer?,
                                  _ drive: Int32,
                                  _ protected: Int32) {
  context(handle)?.pc88.setWriteProtect(drive: Int(drive), protected: protected != 0)
}

/// Enable/disable the pseudo-stereo (Haas effect) chorus on mono FM/SSG
/// output. Mirrors macOS `EmulatorViewModel.pseudoStereo` →
/// `PC88.pseudoStereoEnabled`. Windows has no immersive-audio
/// mode yet, so unlike macOS there is no mutual-exclusion flag to combine
/// this with.
@_cdecl("b88_set_pseudo_stereo")
public func b88_set_pseudo_stereo(_ handle: UnsafeMutableRawPointer?, _ enabled: Int32) {
  context(handle)?.pc88.pseudoStereoEnabled = enabled != 0
}

/// Enable/disable the CD mix output stage (low-pass + stereo reverb).
/// Mirrors macOS `EmulatorViewModel.cdMix` → `PC88.cdMixEnabled`.
@_cdecl("b88_set_cd_mix")
public func b88_set_cd_mix(_ handle: UnsafeMutableRawPointer?, _ enabled: Int32) {
  context(handle)?.pc88.cdMixEnabled = enabled != 0
}

/// Let the samples of loud scenes pass ±1 instead of clipping them there
/// (`PC88.unclampedAudioEnabled`). Off by default. Turn it on when the host
/// turns the volume down after draining, and limit the samples wherever they
/// are converted to integers.
@_cdecl("b88_set_unclamped_audio")
public func b88_set_unclamped_audio(_ handle: UnsafeMutableRawPointer?, _ enabled: Int32) {
  context(handle)?.pc88.unclampedAudioEnabled = enabled != 0
}

// MARK: - Machine control

/// Set DIP SW1 raw value (e.g. 0xC3 = N88-BASIC, 0xC2 = N-BASIC).
@_cdecl("b88_set_dipsw1")
public func b88_set_dipsw1(_ handle: UnsafeMutableRawPointer?, _ value: Int32) {
  context(handle)?.pc88.dipSw1 = UInt8(truncatingIfNeeded: value)
}

/// Re-evaluate the boot strap (DIP SW2 bit 3) from drive-0 occupancy.
/// Pass `dipsw2Base >= 0` to also set the SW2 base (0x71=V2, 0xF1=V1H,
/// 0xB1=V1S); pass a negative value to keep the current base.
@_cdecl("b88_apply_bootstrap")
public func b88_apply_bootstrap(_ handle: UnsafeMutableRawPointer?, _ dipsw2Base: Int32) {
  guard let c = context(handle) else { return }
  if dipsw2Base >= 0 {
    c.pc88.applyBootStrap(base: UInt8(truncatingIfNeeded: dipsw2Base))
  } else {
    c.pc88.applyBootStrap()
  }
}

@_cdecl("b88_reset")
public func b88_reset(_ handle: UnsafeMutableRawPointer?, _ preserveRAM: Int32) {
  guard let c = context(handle) else { return }
  c.pc88.reset(preserveRAM: preserveRAM != 0)
  c.pendingAudio.removeAll()
}

/// Install extended RAM (cards × 4 banks × 32KB). 0=none, 1=128KB, 8=1MB,
/// matching Settings.extramCards on macOS. Mirrors PC88.installExtRAM,
/// called fresh on every boot/reset so the host doesn't need to track state.
@_cdecl("b88_install_ext_ram")
public func b88_install_ext_ram(_ handle: UnsafeMutableRawPointer?, _ cards: Int32) {
  context(handle)?.pc88.installExtRAM(cards: Int(cards), banksPerCard: 4)
}

/// Extended RAM cards installed (0 = none, 1 = 128KB, 8 = 1MB). Used after a
/// save-state load to re-sync the host setting, since the state carries its
/// own extended RAM.
@_cdecl("b88_get_ext_ram_cards")
public func b88_get_ext_ram_cards(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  Int32(context(handle)?.pc88.extRAMCards ?? 0)
}

@_cdecl("b88_set_clock_8mhz")
public func b88_set_clock_8mhz(_ handle: UnsafeMutableRawPointer?, _ on: Int32) {
  context(handle)?.pc88.clock8MHz = (on != 0)
}

/// Query the current CPU clock (1 = 8 MHz, 0 = 4 MHz). Used after a save-state
/// load to re-sync the host UI, since the clock is restored from the state.
@_cdecl("b88_get_clock_8mhz")
public func b88_get_clock_8mhz(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  (context(handle)?.pc88.clock8MHz ?? true) ? 1 : 0
}

/// Select the monitor (SW1-8): 0 = 15kHz, 1 = 24kHz (`MonitorType` raw
/// values). It decides the CRTC's reset geometry, so set it before
/// `b88_reset`. Other values are ignored.
@_cdecl("b88_set_monitor_type")
public func b88_set_monitor_type(_ handle: UnsafeMutableRawPointer?, _ type: Int32) {
  guard let c = context(handle), let t = MonitorType(rawValue: Int(type)) else { return }
  c.pc88.monitorType = t
}

/// Query the monitor: 0 = 15kHz, 1 = 24kHz. Returns 1 for a bad handle.
@_cdecl("b88_get_monitor_type")
public func b88_get_monitor_type(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  Int32(context(handle)?.pc88.monitorType.rawValue ?? MonitorType.khz24.rawValue)
}

/// Memory wait DIP (SW1-6): 1 = on, 0 = off. Set before `b88_reset`,
/// alongside the monitor type.
@_cdecl("b88_set_memory_wait_dip")
public func b88_set_memory_wait_dip(_ handle: UnsafeMutableRawPointer?, _ on: Int32) {
  context(handle)?.pc88.memoryWaitDip = (on != 0)
}

/// PCG-8800: 1 = fitted (the default), 0 = not. Takes effect at once and
/// clears the card; save states carry it.
@_cdecl("b88_set_pcg_enabled")
public func b88_set_pcg_enabled(_ handle: UnsafeMutableRawPointer?, _ on: Int32) {
  context(handle)?.pc88.pcgEnabled = (on != 0)
}

/// CPU overclock multiplier: the CPU runs `multiplier`× faster while the
/// CRTC, sound and RTC keep real time. 1 = real speed; values below 1 are
/// clamped to 1.
@_cdecl("b88_set_cpu_overclock")
public func b88_set_cpu_overclock(_ handle: UnsafeMutableRawPointer?, _ multiplier: Int32) {
  context(handle)?.pc88.cpuOverclock = max(1, Int(multiplier))
}

/// Query the current line mode (1 = native 400-line, 0 = 200-line doubled).
/// The renderer always emits a 640×400 buffer (200-line content is row-doubled),
/// so the host needs this to feed video filters the correct content resolution:
/// in 200-line mode filters operate on the even rows (640×200), matching the
/// macOS EmulatorMetalView which extracts even rows before filtering (see
/// KNOWN_PITFALLS §9 — filters must run at real content resolution).
@_cdecl("b88_is_400line")
public func b88_is_400line(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  (context(handle)?.pc88.is400LineMode ?? false) ? 1 : 0
}

// MARK: - Save state
//
// Mirrors the macOS quick/slot save-state feature (EmulatorViewModel save/load).
// The core owns the binary format (PC88.createSaveState / loadSaveState —
// magic "BU88", versioned, with MAIN/DSK0/DSK1/CMT/META sections + optional
// thumbnail). The host handles only the file layout (slot_N.b88s + sidecar
// meta.json + thumb.png), so both shells write the same .b88s format and a
// state saved on one platform loads on the other.

/// Build a save state and stash it. Returns the blob length in bytes; the host
/// then calls `b88_save_state_read` to copy it out. The thumbnail is generated
/// host-side (separate .thumb.png), so none is embedded here (thumbnail = nil).
@_cdecl("b88_save_state")
public func b88_save_state(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  guard let c = context(handle) else { return 0 }
  c.saveStateBlob = c.pc88.createSaveState()
  return Int32(c.saveStateBlob.count)
}

/// Copy the stashed save-state blob into `outPtr` (capacity `outCap` bytes).
/// Returns bytes copied. Call after `b88_save_state` returned the length.
@_cdecl("b88_save_state_read")
public func b88_save_state_read(_ handle: UnsafeMutableRawPointer?,
                                _ outPtr: UnsafeMutablePointer<UInt8>?,
                                _ outCap: Int32) -> Int32 {
  guard let c = context(handle), let outPtr else { return 0 }
  let n = min(Int(outCap), c.saveStateBlob.count)
  guard n > 0 else { return 0 }
  c.saveStateBlob.withUnsafeBufferPointer { src in
    outPtr.update(from: src.baseAddress!, count: n)
  }
  return Int32(n)
}

/// Load a save-state blob (the bytes of a .b88s file). Restores CPU, bus, sound,
/// sub-system, and mounted disk images. Returns 1 on success, 0 on failure
/// (not a save state, incompatible version, or corrupt data).
@_cdecl("b88_load_state")
public func b88_load_state(_ handle: UnsafeMutableRawPointer?,
                           _ ptr: UnsafePointer<UInt8>?,
                           _ len: Int32) -> Int32 {
  guard let c = context(handle) else { return 0 }
  let data = bytes(ptr, len)
  guard !data.isEmpty else { return 0 }
  do {
    try c.pc88.loadSaveState(data)
    c.pendingAudio.removeAll()
    return 1
  } catch {
    return 0
  }
}

/// Run one frame, up to the top of the CRTC's next frame (one period of
/// `b88_frame_rate`, not 1/60s). Returns T-states executed.
@_cdecl("b88_run_frame")
public func b88_run_frame(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  guard let c = context(handle) else { return 0 }
  return Int32(truncatingIfNeeded: c.pc88.runFrame())
}

/// Apply one group of 88PAR cheat codes to memory, once (`PC88.runPATCodes`).
///
/// `codes` holds `count` codes of 6 bytes each, little-endian:
/// `opcode`, `area`, `address` (2 bytes), `value` (2 bytes) - the fields of
/// `PATCode`. Parsing `.pat` text is left to the caller. Call it once per
/// frame for each enabled group, between frames, from the thread that runs
/// them (the same one that calls `b88_run_frame`).
@_cdecl("b88_pat_run")
public func b88_pat_run(_ handle: UnsafeMutableRawPointer?,
                        _ codes: UnsafePointer<UInt8>?, _ count: Int32) {
  guard let c = context(handle), let codes, count > 0 else { return }
  let list = (0..<Int(count)).map { i -> PATCode in
    let p = codes + i * 6
    return PATCode(opcode: p[0], area: p[1],
                   address: UInt16(p[2]) | UInt16(p[3]) << 8,
                   value: UInt16(p[4]) | UInt16(p[5]) << 8)
  }
  c.pc88.runPATCodes(list)
}

/// Run slice `index` of `count` slices of the current frame
/// (`PC88.runFrameSlice`). Returns 1 once the frame has ended (render then,
/// and start the next frame at slice 0), 0 if it hasn't, -1 for a bad
/// handle or an index outside `0..<count`.
///
/// Pace the calls at `count × frame rate` and drain audio after each one: the
/// point is to spread the writes over the frame, so running all slices
/// back-to-back gains nothing over `b88_run_frame`.
@_cdecl("b88_run_frame_slice")
public func b88_run_frame_slice(_ handle: UnsafeMutableRawPointer?,
                                _ index: Int32, _ count: Int32) -> Int32 {
  guard let c = context(handle), count > 0, index >= 0, index < count else { return -1 }
  return c.pc88.runFrameSlice(Int(index), of: Int(count)) ? 1 : 0
}

/// VSYNC frequency in Hz (`PC88.frameRate`) — about 55.42Hz on a 24kHz
/// monitor and 62.42Hz on a 15kHz one, never exactly 60. Follows the CRTC's
/// programming, so re-read it every frame and pace `b88_run_frame` (or the
/// slices) from it. Returns 0 for a bad handle or before the CRTC is set up;
/// fall back to 60Hz then.
@_cdecl("b88_frame_rate")
public func b88_frame_rate(_ handle: UnsafeMutableRawPointer?) -> Double {
  guard let c = context(handle) else { return 0 }
  return c.pc88.frameRate
}

// MARK: - Input (15-row keyboard matrix, active-low)

@_cdecl("b88_press_key")
public func b88_press_key(_ handle: UnsafeMutableRawPointer?, _ row: Int32, _ bit: Int32) {
  context(handle)?.pc88.pressKey(PC88Key(Int(row), Int(bit)))
}

@_cdecl("b88_release_key")
public func b88_release_key(_ handle: UnsafeMutableRawPointer?, _ row: Int32, _ bit: Int32) {
  context(handle)?.pc88.releaseKey(PC88Key(Int(row), Int(bit)))
}

// MARK: - Video

/// Composite the current frame into the host buffer as 640×400 RGBA8888.
/// `outLen` is the host buffer capacity in bytes; returns bytes written.
@_cdecl("b88_render_rgba")
public func b88_render_rgba(_ handle: UnsafeMutableRawPointer?,
                            _ outPtr: UnsafeMutablePointer<UInt8>?,
                            _ outLen: Int32,
                            _ blinkCursor: Int32) -> Int32 {
  guard let c = context(handle), let outPtr else { return 0 }
  c.pc88.render(into: &c.pixelBuffer, blinkCursor: blinkCursor != 0)
  let n = min(Int(outLen), c.pixelBuffer.count)
  guard n > 0 else { return 0 }
  c.pixelBuffer.withUnsafeBufferPointer { src in
    outPtr.update(from: src.baseAddress!, count: n)
  }
  return Int32(n)
}

/// `b88_render_rgba` with `markTextPixels`: a non-zero `markText` tags every
/// text-layer pixel with alpha `ScreenRenderer.textPixelAlphaTag` (0xFE) so the
/// display shader can leave text out of the scanline dimming.
@_cdecl("b88_render_rgba_ex")
public func b88_render_rgba_ex(_ handle: UnsafeMutableRawPointer?,
                               _ outPtr: UnsafeMutablePointer<UInt8>?,
                               _ outLen: Int32,
                               _ blinkCursor: Int32,
                               _ markText: Int32) -> Int32 {
  guard let c = context(handle), let outPtr else { return 0 }
  c.pc88.render(into: &c.pixelBuffer, blinkCursor: blinkCursor != 0,
                markTextPixels: markText != 0)
  let n = min(Int(outLen), c.pixelBuffer.count)
  guard n > 0 else { return 0 }
  c.pixelBuffer.withUnsafeBufferPointer { src in
    outPtr.update(from: src.baseAddress!, count: n)
  }
  return Int32(n)
}

// MARK: - Audio

/// Drain up to `maxPairs` stereo sample pairs (44.1 kHz, interleaved L,R) from
/// the YM2608 output into `outPtr`. Returns the number of pairs written and
/// clears what was drained from the core buffer. Samples are within ±1 unless
/// `b88_set_unclamped_audio` is on; then loud scenes go past it.
@_cdecl("b88_drain_audio")
public func b88_drain_audio(_ handle: UnsafeMutableRawPointer?,
                            _ outPtr: UnsafeMutablePointer<Float>?,
                            _ maxPairs: Int32) -> Int32 {
  guard let c = context(handle), let outPtr, maxPairs > 0 else { return 0 }
  c.takeAudio()
  let available = c.pendingAudio.count               // interleaved floats
  let wantFloats = Int(maxPairs) * 2
  let copyFloats = min(wantFloats, available)
  guard copyFloats > 0 else { return 0 }
  c.pendingAudio.withUnsafeBufferPointer { src in
    outPtr.update(from: src.baseAddress!, count: copyFloats)
  }
  if copyFloats == available {
    c.pendingAudio.removeAll(keepingCapacity: true)
  } else {
    c.pendingAudio.removeFirst(copyFloats)
  }
  return Int32(copyFloats / 2)
}

/// Adaptive audio rate control. Nudges the YM2608 sample clock so its output
/// rate tracks the host audio device, keeping the host's queued latency
/// (`fillPairs`) near `capacityPairs / 2`. Without this the emulator (paced by
/// the 60 Hz frame loop) and XAudio2 (locked to 44.1 kHz) slowly drift, causing
/// latency growth or dropouts. The same correction macOS applies
/// (`PC88.adjustAudioRate`).
@_cdecl("b88_audio_rate_control")
public func b88_audio_rate_control(_ handle: UnsafeMutableRawPointer?,
                                   _ fillPairs: Int32,
                                   _ capacityPairs: Int32) {
  context(handle)?.pc88.adjustAudioRate(bufferedFrames: Int(fillPairs),
                                        capacityFrames: Int(capacityPairs))
}

// MARK: - Status

/// Read and clear the per-drive disk-access flags. Writes 1/0 into `out0`/`out1`
/// for drive 0 and drive 1, then resets both to false. Mirrors the macOS
/// status-bar indicator, which samples the flags and clears them each tick.
@_cdecl("b88_disk_access")
public func b88_disk_access(_ handle: UnsafeMutableRawPointer?,
                            _ out0: UnsafeMutablePointer<Int32>?,
                            _ out1: UnsafeMutablePointer<Int32>?) {
  guard let c = context(handle) else { return }
  let access = c.pc88.takeDiskActivity()
  out0?.pointee = (access.count > 0 && access[0]) ? 1 : 0
  out1?.pointee = (access.count > 1 && access[1]) ? 1 : 0
}

/// Read and clear the ADPCM RAM write flag: 1 if software has written samples
/// into the sound chip's memory since the last call, else 0.
@_cdecl("b88_adpcm_load_activity")
public func b88_adpcm_load_activity(_ handle: UnsafeMutableRawPointer?) -> Int32 {
  (context(handle)?.pc88.takeADPCMLoadActivity() ?? false) ? 1 : 0
}

/// Read and clear the per-drive FDD *sound* events: seek-step count (mechanical
/// head movement — a COUNT, since several steps can land in one sampled frame;
/// see `B88Context.fddSeekCount`) and read/write access (buzz, a 0/1 pulse),
/// tracked separately from `b88_disk_access` so the host can play the two
/// distinct synthesized sounds macOS uses (`FDDSound.playSeekStep` /
/// `playReadAccess`).
@_cdecl("b88_fdd_sound_events")
public func b88_fdd_sound_events(_ handle: UnsafeMutableRawPointer?,
                                 _ seek0: UnsafeMutablePointer<Int32>?,
                                 _ seek1: UnsafeMutablePointer<Int32>?,
                                 _ access0: UnsafeMutablePointer<Int32>?,
                                 _ access1: UnsafeMutablePointer<Int32>?) {
  guard let c = context(handle) else { return }
  seek0?.pointee = c.fddSeekCount[0]
  seek1?.pointee = c.fddSeekCount[1]
  access0?.pointee = c.fddAccessPulse[0] ? 1 : 0
  access1?.pointee = c.fddAccessPulse[1] ? 1 : 0
  c.fddSeekCount = [0, 0]
  c.fddAccessPulse = [false, false]
}
