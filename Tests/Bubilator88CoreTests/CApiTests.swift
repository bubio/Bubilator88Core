import Foundation
import Testing
@testable import Bubilator88Core
import CApi

/// The C ABI functions that mirror what the macOS app uses, called the way
/// the Windows shell calls them.
@Suite("C ABI Tests")
struct CApiTests {

  /// Run `body` with a fresh handle, destroyed afterwards.
  private func withHandle(_ body: (UnsafeMutableRawPointer) -> Void) {
    let handle = b88_create()
    defer { b88_destroy(handle) }
    body(handle)
  }

  /// Call a size-then-copy string function twice, as a host would.
  private func readString(_ fill: (UnsafeMutablePointer<UInt8>?, Int32) -> Int32) -> String? {
    let length = fill(nil, 0)
    guard length >= 0 else { return nil }
    var buffer = [UInt8](repeating: 0xEE, count: Int(length) + 1)
    let again = buffer.withUnsafeMutableBufferPointer { fill($0.baseAddress, Int32($0.count)) }
    #expect(again == length)
    #expect(buffer[Int(length)] == 0)
    return String(bytes: buffer[0..<Int(length)], encoding: .utf8)
  }

  private func readBytes(_ fill: (UnsafeMutablePointer<UInt8>?, Int32) -> Int32) -> [UInt8] {
    let length = fill(nil, 0)
    guard length > 0 else { return [] }
    var buffer = [UInt8](repeating: 0, count: Int(length))
    _ = buffer.withUnsafeMutableBufferPointer { fill($0.baseAddress, Int32($0.count)) }
    return buffer
  }

  @Test func settingsReadBack() {
    withHandle { h in
      b88_set_dipsw1(h, 0xC2)
      #expect(b88_get_dipsw1(h) == 0xC2)
      b88_set_dipsw2(h, 0xB9)
      #expect(b88_get_dipsw2(h) == 0xB9)
      b88_set_memory_wait_dip(h, 1)
      #expect(b88_get_memory_wait_dip(h) == 1)
      b88_set_cpu_overclock(h, 4)
      #expect(b88_get_cpu_overclock(h) == 4)
      b88_set_force_opn(h, 1)
      #expect(b88_get_force_opn(h) == 1)
      #expect(b88_get_pcg_enabled(h) == 1)  // fitted by default
      b88_set_pcg_enabled(h, 0)
      #expect(b88_get_pcg_enabled(h) == 0)
    }
  }

  @Test func badStemIsRejected() {
    withHandle { h in
      var out = [Float](repeating: 0, count: 8)
      #expect(b88_drain_audio_stem(h, 5, &out, 4) == -1)
      #expect(b88_drain_audio_stem(h, -1, &out, 4) == -1)
      #expect(b88_drain_audio_stem(h, 0, &out, 4) == 0)
      #expect(b88_drain_audio_stem(h, 4, &out, 4) == 0)
    }
  }

  @Test func immersiveStemsFollowTheMix() {
    withHandle { h in
      b88_set_immersive_output(h, 1)
      _ = b88_run_frame(h)
      var mix = [Float](repeating: 0, count: 8192)
      let pairs = b88_drain_audio(h, &mix, 4096)
      #expect(pairs > 0)
      var stem = [Float](repeating: 0, count: 8192)
      #expect(b88_drain_audio_stem(h, 1, &stem, 4096) == pairs)
      #expect(b88_drain_audio_stem(h, 4, &stem, 4096) == pairs)
    }
  }

  /// A main ROM that keys on a loud FM channel with all three SSG channels,
  /// then loops for ever.
  private func loudROM() -> [UInt8] {
    // Register, value pairs. Built up in steps: as one expression this is too
    // much for the type checker of Swift 6.3.
    var table: [UInt8] = [
      0x29, 0x80, 0xB0, 0x07, 0xB4, 0xC0,
      0x07, 0x38, 0x00, 100, 0x08, 0x0F, 0x09, 0x0F, 0x0A, 0x0F,
    ]
    for slot: UInt8 in [0, 4, 8, 12] {
      table += [0x30 + slot, 1, 0x40 + slot, 0, 0x50 + slot, 0x1F] as [UInt8]
      table += [0x60 + slot, 0, 0x70 + slot, 0, 0x80 + slot, 0xFF] as [UInt8]
    }
    table += [0xA4, 0x24, 0xA0, 0x0E, 0x28, 0xF0] as [UInt8]
    let program: [UInt8] = [
      0xF3,                       // DI
      0x21, 0x12, 0x00,           // LD HL,table
      0x06, UInt8(table.count / 2),  // LD B,count
      0x7E, 0xD3, 0x44, 0x23,     // loop: LD A,(HL) / OUT (44h),A / INC HL
      0x7E, 0xD3, 0x45, 0x23,     // LD A,(HL) / OUT (45h),A / INC HL
      0x10, 0xF6,                 // DJNZ loop
      0x18, 0xFE,                 // JR $
    ]
    var rom = [UInt8](repeating: 0, count: 0x8000)
    rom.replaceSubrange(0..<program.count, with: program)
    rom.replaceSubrange(program.count..<(program.count + table.count), with: table)
    return rom
  }

  /// The largest magnitude `b88_drain_audio` hands out while `loudROM` plays.
  private func loudPeak(unclamped: Int32?) -> Float {
    var peak: Float = 0
    withHandle { h in
      let rom = loudROM()
      b88_load_rom(h, 0, rom, Int32(rom.count))
      if let unclamped { b88_set_unclamped_audio(h, unclamped) }
      b88_reset(h, 0)  // the setting must survive it
      var out = [Float](repeating: 0, count: 8192)
      for _ in 0..<10 {
        _ = b88_run_frame(h)
        let pairs = Int(b88_drain_audio(h, &out, 4096))
        peak = out.prefix(pairs * 2).reduce(peak) { max($0, abs($1)) }
      }
    }
    return peak
  }

  @Test func unclampedAudioPassesFullScale() {
    #expect(loudPeak(unclamped: 1) > 1.2)
  }

  @Test func audioIsClampedUnlessAskedOtherwise() {
    for setting in [nil, 0] as [Int32?] {
      let peak = loudPeak(unclamped: setting)
      #expect(peak > 0.99 && peak <= 1)
    }
    b88_set_unclamped_audio(nil, 1)  // a null handle is ignored
  }

  @Test func tapeMountAndEject() {
    withHandle { h in
      #expect(b88_is_tape_loaded(h) == 0)
      let cmt: [UInt8] = [0xD3, 0xD3, 0xD3, 0x41]
      #expect(b88_mount_tape(h, cmt, Int32(cmt.count)) == 2)
      #expect(b88_is_tape_loaded(h) == 1)
      #expect(b88_tape_progress(h) == 0)
      b88_eject_tape(h)
      #expect(b88_is_tape_loaded(h) == 0)
    }
  }

  @Test func emptyDriveHasNoName() {
    withHandle { h in
      #expect(b88_disk_name(h, 0, nil, 0) == -1)
      #expect(b88_is_write_protected(h, 0) == 0)
      #expect(b88_take_disk_written(h) == 0)
      #expect(b88_take_dirty_disk(h, 0) == 0)
    }
  }

  @Test func pastedTextPressesKeys() {
    withHandle { h in
      #expect(b88_paste_is_idle(h) == 1)
      b88_paste_text(h, "a")
      #expect(b88_paste_is_idle(h) == 0)
      for _ in 0..<12 { b88_paste_tick(h) }
      #expect(b88_paste_is_idle(h) == 1)
    }
  }

  @Test func cancelStopsEveryTypist() {
    withHandle { h in
      b88_paste_text(h, "LIST\n")
      b88_tape_autoboot_start(h)
      #expect(b88_tape_autoboot_phase(h) == 1)
      b88_paste_cancel(h)
      #expect(b88_paste_is_idle(h) == 1)
      #expect(b88_tape_autoboot_phase(h) == 0)
    }
  }

  @Test func memoryImageNeedsTheRightSize() {
    withHandle { h in
      let short = [UInt8](repeating: 0, count: 16)
      #expect(b88_memory_image_boot_start(h, short, Int32(short.count)) == 0)
      #expect(b88_memory_image_boot_tick(h) == 0)
      let image = [UInt8](repeating: 0, count: PC88.memoryImageSize)
      #expect(b88_memory_image_boot_start(h, image, Int32(image.count)) == 1)
      #expect(b88_memory_image_boot_tick(h) == 1)
    }
  }

  @Test func saveStateCarriesThumbnailAndHostSections() {
    withHandle { h in
      let thumb: [UInt8] = [1, 2, 3]
      let tag = b88_fourcc("AMTA")
      let meta = Array("{}".utf8)
      var extra: [UInt8] = []
      for v in [tag, UInt32(meta.count)] {
        extra += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
      }
      extra += meta
      let length = b88_save_state_ex(h, thumb, Int32(thumb.count), extra, Int32(extra.count))
      #expect(length > 0)
      var blob = [UInt8](repeating: 0, count: Int(length))
      #expect(b88_save_state_read(h, &blob, length) == length)

      #expect(b88_state_timestamp(blob, Int32(blob.count)) > 0)
      let got = readBytes { b88_state_section(blob, Int32(blob.count), tag, $0, $1) }
      #expect(got == meta)
      #expect(b88_state_section(blob, Int32(blob.count), b88_fourcc("NONE"), nil, 0) == -1)
      #expect(b88_load_state(h, blob, Int32(blob.count)) == 1)
    }
  }

  @Test func patFileIsListedByGroup() {
    let text = "[Infinite lives]\n0100:C000:09\n"
    let data = Array(text.utf8)
    let listing = readString { b88_pat_parse(data, Int32(data.count), $0, $1) }
    let expected = PATFile.parse(text)
    #expect(listing?.hasPrefix("G\t" + (expected.first?.name ?? "")) == true)
    let codes = listing?.split(separator: "\n").filter { $0.hasPrefix("C\t") } ?? []
    #expect(!codes.isEmpty)
    #expect(codes.count == expected.first?.codes.count)
  }

  @Test func screenTextAndGlyph() {
    withHandle { h in
      #expect(readString { b88_copy_text(h, $0, $1) } != nil)
      #expect(b88_glyph(h, 0x41, nil, 0) == 8)
    }
  }

  @Test func cdDrive() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("b88-cd-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(count: 2352 * 20).write(to: dir.appendingPathComponent("disc.bin"))
    try """
    FILE "disc.bin" BINARY
      TRACK 01 MODE1/2352
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 01 00:00:10
    """.write(to: dir.appendingPathComponent("disc.cue"), atomically: true, encoding: .utf8)
    try "FILE \"gone.bin\" BINARY\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\n"
      .write(to: dir.appendingPathComponent("gone.cue"), atomically: true, encoding: .utf8)

    withHandle { h in
      #expect(b88_cd_track_count(h) == 0)
      #expect(b88_mount_cd(h, dir.appendingPathComponent("disc.cue").path) == 2)
      #expect(b88_cd_track_count(h) == 2)
      #expect(b88_mount_cd(h, dir.appendingPathComponent("disc.bin").path) == 2)
      #expect(b88_mount_cd(h, dir.appendingPathComponent("gone.cue").path) == -2)
      #expect(b88_mount_cd(h, dir.appendingPathComponent("none.cue").path) == -1)
      #expect(b88_reattach_cd(h, dir.appendingPathComponent("disc.cue").path) == 2)
      b88_eject_cd(h)
      #expect(b88_cd_track_count(h) == 0)
      #expect(b88_cd_activity(h) == 0)
      #expect(b88_adpcm_load_activity(h) == 0)

      b88_set_cd_drive(h, 1)
      b88_reset(h, 0)
      #expect(b88_is_cd_drive_active(h) == 0)  // no CD BIOS yet
      let bios = [UInt8](repeating: 0x76, count: 0x10000)
      b88_load_cd_bios(h, bios, Int32(bios.count))
      b88_reset(h, 0)
      #expect(b88_is_cd_drive_active(h) == 1)
      b88_unload_cd_bios(h)
      b88_reset(h, 0)
      #expect(b88_is_cd_drive_active(h) == 0)
      b88_load_cd_bios(h, bios, Int32(bios.count))
      b88_reset(h, 0)
      #expect(b88_is_cd_drive_active(h) == 1)
      b88_set_cd_drive(h, 0)
      b88_reset(h, 0)
      #expect(b88_is_cd_drive_active(h) == 0)
    }
  }

  // MARK: - MCP

  @Test func mcpMessagesRoundTrip() throws {
    withHandle { h in
      func send(_ json: String) -> String {
        let bytes = Array(json.utf8)
        let length = bytes.withUnsafeBufferPointer { b88_mcp_handle(h, $0.baseAddress, Int32($0.count)) }
        guard length > 0 else { return "" }
        let reply = readBytes { b88_mcp_reply(h, $0, $1) }
        #expect(reply.count == Int(length))
        return String(decoding: reply, as: UTF8.self)
      }
      #expect(send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#) == #"{"id":1,"jsonrpc":"2.0","result":{}}"#)
      #expect(send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).isEmpty)
      let run = send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run_frames","arguments":{"frames":2}}}"#)
      #expect(run.contains("Ran 2 frame(s)."))
    }
  }
}
