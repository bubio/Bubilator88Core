import PC88Types
import Peripherals
import Testing

/// A read with N larger than the recorded sector goes on through the gaps and
/// the following sectors. These tests lay the track out from the IBM System 34
/// (MFM) format and compare every byte.
@Suite("UPD765A raw track")
struct UPD765ARawTrackTests {
  typealias Sector = D88Disk.Sector

  // MARK: - Reference

  /// CRC-CCITT with FFFF at the start, one bit at a time.
  private static func crc(_ bytes: [UInt8]) -> [UInt8] {
    var register = 0xFFFF
    for byte in bytes {
      for bit in (0..<8).reversed() {
        let feedback = (register >> 15) ^ Int(byte >> UInt8(bit) & 1)
        register = register * 2 % 0x10000
        if feedback == 1 { register ^= 0x1021 }
      }
    }
    return [UInt8(register / 256), UInt8(register % 256)]
  }

  /// The bytes of a track, and where the data field of each sector starts.
  private static func layOut(
    _ sectors: [Sector], capacity: Int, gap3: Int
  ) -> (bytes: [UInt8], data: [Int]) {
    func gap(_ count: Int) -> [UInt8] { [UInt8](repeating: 0x4E, count: count) }
    let sync = [UInt8](repeating: 0, count: 12)

    var track = gap(80) + sync + [0xC2, 0xC2, 0xC2, 0xFC] + gap(50)
    var data: [Int] = []
    for sector in sectors {
      let id: [UInt8] = [0xA1, 0xA1, 0xA1, 0xFE, sector.c, sector.h, sector.r, sector.n]
      track += sync + id + crc(id) + gap(22)
      guard !sector.data.isEmpty else {
        data.append(track.count)
        continue
      }
      let field = [0xA1, 0xA1, 0xA1, sector.deleted ? 0xF8 : 0xFB] + sector.data
      data.append(track.count + sync.count + 4)
      track += sync + field + crc(field) + gap(gap3)
    }
    track += gap(max(0, capacity - track.count))
    return (track, data)
  }

  private static func continuous(_ track: [UInt8], from start: Int, count: Int) -> [UInt8] {
    (0..<count).map { track[(start + $0) % track.count] }
  }

  // MARK: - Tests

  /// N=7 asks for 16384 bytes, more than twice around a 2D track, so the
  /// comparison covers everything on it.
  private static func check(
    _ sectors: [Sector], type: D88Disk.DiskType = .twoD, capacity: Int = 6250, gap3: Int,
    startAt index: Int = 0
  ) {
    let (track, data) = layOut(sectors, capacity: capacity, gap3: gap3)
    let start = sectors[index]
    let expected = continuous(track, from: data[index], count: 16_384)
    let id = [start.c, start.h, start.r, start.n]

    // From cylinder 20h on, a Read Data takes a sector of the wrong size.
    let read = FDCRig(D88Disk([0: sectors], type: type))
    read.transfer(c: start.c, h: start.h, r: start.r, n: 7, eot: start.r)
    #expect(read.fdc.dataBuffer == expected, "\(type) \(id)")
    #expect(read.fdc.executionReadSectors.count == 1)
    #expect([read.fdc.st0, read.fdc.st1] == [0x40, 0x20])

    // So does one with EOT < R.
    let logical = FDCRig(D88Disk([0: sectors], type: type))
    logical.transfer(c: start.c, h: start.h, r: start.r, n: 7, eot: 0)
    #expect(logical.fdc.dataBuffer == expected, "\(type) \(id)")

    // N above 7 is as large as 7.
    for (n, eot) in [(UInt8(8), start.r), (9, 0)] {
      let larger = FDCRig(D88Disk([0: sectors], type: type))
      larger.transfer(c: start.c, h: start.h, r: start.r, n: n, eot: eot)
      #expect(larger.fdc.dataBuffer == expected, "\(type) \(id)")
    }

    if index == 0 {
      let diagnostic = FDCRig(D88Disk([0: sectors], type: type))
      diagnostic.transfer(0x42, c: start.c, h: start.h, r: start.r, n: 8, eot: start.r)
      #expect(diagnostic.fdc.dataBuffer == expected, "\(type) \(id)")
    }
  }

  /// Sectors with a different content each, so that no two places look alike.
  private static func track(_ count: UInt8, n: UInt8, size: Int? = nil) -> [Sector] {
    (1...count).map { r in
      var sector = Sector(0x20, 1, r, n: n, size: size)
      sector.data = sector.data.indices.map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(r) &* 31) }
      return sector
    }
  }

  @Test("Standard formats have the gap 3 of their format")
  func standardGaps() {
    Self.check(Self.track(16, n: 1), gap3: 51)
    Self.check(Self.track(9, n: 2), gap3: 80, startAt: 4)
    Self.check(Self.track(5, n: 3), gap3: 116, startAt: 4)
    Self.check(Self.track(16, n: 1), type: .twoDD, gap3: 51)
    Self.check(Self.track(26, n: 1), type: .twoHD, capacity: 10_410, gap3: 54)
    Self.check(Self.track(15, n: 2), type: .twoHD, capacity: 10_410, gap3: 84)
    Self.check(Self.track(8, n: 3), type: .twoHD, capacity: 10_410, gap3: 116)
    // 2HD disks with a 2D layout, and layouts of neither.
    Self.check(Self.track(16, n: 1), type: .twoHD, capacity: 10_410, gap3: 51)
    Self.check(Self.track(26, n: 1), gap3: 32)
    Self.check(Self.track(3, n: 0), gap3: 32, startAt: 1)
  }

  @Test("Deleted marks, IDs without data, and tracks longer than the format allows")
  func unusualTracks() {
    var mixed = Self.track(4, n: 1)
    mixed[1].deleted = true
    mixed[2].data = []
    mixed[3].data = Array(mixed[3].data.prefix(100))
    Self.check(mixed, gap3: 32)
    Self.check(mixed, gap3: 32, startAt: 1)
    // An ID without a data field reads on from where its data would be.
    Self.check(mixed, gap3: 32, startAt: 2)
    Self.check(Self.track(12, n: 3), gap3: 32, startAt: 7)
  }

  @Test("A read of the wrong size takes only what it needs, then the sectors after it")
  func mismatchThenSequence() {
    let sectors = Self.track(3, n: 1)
    let (track, data) = Self.layOut(sectors, capacity: 6250, gap3: 32)
    let rig = FDCRig(D88Disk([0: sectors]))
    rig.transfer(c: 0x20, h: 1, r: 2, n: 2, eot: 3)
    #expect(rig.fdc.dataBuffer == Self.continuous(track, from: data[1], count: 512))
    #expect(rig.fdc.executionReadSectors.count == 1)

    // EOT < R: the following slots keep their own size.
    rig.fdc.terminalCount()
    _ = rig.result()
    rig.transfer(c: 0x20, h: 1, r: 1, n: 2, eot: 0)
    #expect(rig.fdc.executionReadSectors.map(\.data.count) == [512])
    rig.fdc.terminalCount()
    _ = rig.result()

    var high = sectors
    for index in high.indices { high[index].r += 0x10 }
    let slots = FDCRig(D88Disk([0: high]))
    slots.transfer(c: 0x20, h: 1, r: 0x11, n: 2, eot: 3)
    #expect(slots.fdc.executionReadSectors.map(\.data.count) == [512, 256, 256])
  }
}
