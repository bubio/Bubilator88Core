import PC88Types
import Peripherals
import Testing

/// Write Data, Write Deleted Data and Format Track.
@Suite("UPD765A writes")
struct UPD765AWriteTests {
  typealias Sector = D88Disk.Sector

  private static func side(
    _ c: UInt8, _ h: UInt8, _ records: ClosedRange<UInt8>, n: UInt8 = 0
  ) -> [Sector] {
    records.map { Sector(c, h, $0, n: n) }
  }

  private static func block(_ fill: UInt8, _ count: Int = 128) -> [UInt8] {
    [UInt8](repeating: fill, count: count)
  }

  // MARK: - Write Data

  @Test("A byte every 128 clocks, an interrupt for each, and the result at once")
  func writePacing() {
    for code: UInt8 in [0x45, 0x49] {
      let rig = FDCRig(nil, D88Disk([0: Self.side(0, 0, 1...2)]))
      let fdc = rig.fdc
      rig.transfer(code, drive: 1, eot: 2)
      #expect(rig.accesses == [1])
      #expect(rig.interrupts == 1)
      #expect(fdc.interruptPending)
      #expect(fdc.readStatus() == 0xB0)
      rig.send(1)
      #expect(!fdc.interruptPending)
      #expect(fdc.readStatus() == 0x30)
      // Too early: ignored.
      rig.send(0xEE)
      #expect(fdc.dataIndex == 1)

      fdc.tick(tStates: 100)
      fdc.tick(tStates: 27)
      #expect(fdc.readStatus() == 0x30)
      #expect(rig.interrupts == 1)
      fdc.tick(tStates: 1)
      #expect(fdc.readStatus() == 0xB0)
      #expect(fdc.interruptPending)
      #expect(rig.interrupts == 2)
      fdc.tick(tStates: 1_000)
      #expect(rig.interrupts == 2)
      rig.send(2)
      fdc.tick(tStates: 127)
      #expect(!fdc.writeByteReady)

      rig.write((3...128).map { UInt8($0) })
      // The sector is on the disk, and the next one can start at once.
      let first = FDCRig.Write(drive: 1, track: 0, c: 0, h: 0, r: 1, data: (1...128).map { UInt8($0) })
      #expect(rig.writes == [first])
      #expect(fdc.readStatus() == 0xB0)
      #expect(fdc.interruptPending)
      #expect(rig.interrupts == 129)

      rig.write(Self.block(0x5A))
      #expect(rig.writes == [first, .init(drive: 1, track: 0, c: 0, h: 0, r: 2, data: Self.block(0x5A))])
      #expect(fdc.phase == .result)
      #expect(fdc.interruptPending)
      #expect(rig.interrupts == 257)
      #expect(rig.result() == [0x01, 0, 0, 0, 0, 2, 0])
    }
  }

  /// A write lays down the data mark and the data, so all it needs is the ID.
  @Test("A sector without a data field gets one of the size its N gives", arguments: [
    (0, 128), (1, 256), (3, 1024), (7, 16_384), (0xF7, 16_384)
  ] as [(UInt8, Int)])
  func writeMissingData(n: UInt8, size: Int) {
    let rig = FDCRig(D88Disk([0: [Sector(0, 0, 1, n: n, size: 0), Sector(0, 0, 2, n: n, size: 5)]]))
    rig.transfer(0x45, n: n, eot: 2)
    #expect(rig.write(Self.block(7, size + 9)) == size + 5)
    #expect(rig.writes.map(\.r) == [1, 2])
    #expect(rig.writes.map(\.data) == [Self.block(7, size), Self.block(7, 5)])
    #expect(rig.result() == [0, 0, 0, 0, 0, 2, n])
    #expect(rig.fdc.commandLog.map(\.dataSize) == [size + 5])
  }

  @Test("A written data field can be read, and stays in the saved image")
  func readBackMissingData() throws {
    for (status, size) in [(0x00, 0), (0xF0, 0), (0xB0, 0), (0xF0, 128)] as [(UInt8, Int)] {
      var disk = D88Disk([0: [Sector(0, 0, 1, size: size, status: status), Sector(0, 0, 2, fill: 2)]])
      let data = Self.block(7)
      let written = disk.writeSector(track: 0, c: 0, h: 0, r: 1, data: data)
      #expect(written)
      let image = try #require(disk.serialize())
      let rig = FDCRig(try #require(D88Disk.parse(data: image)))
      rig.transfer(eot: 2)
      let (read, result) = rig.readToEnd()
      #expect(read == data + Self.block(2), "\(status) \(size)")
      #expect(result == [0x40, 0x80, 0, 0, 0, 2, 0])
    }
  }

  @Test("Writing a sector that has data keeps its status")
  func writeKeepsStatus() {
    var disk = D88Disk([0: [Sector(0, 0, 1, status: 0xB0), Sector(0, 0, 2, size: 0, status: 0xF0)]])
    let written = [
      disk.writeSector(track: 0, c: 0, h: 0, r: 1, data: Self.block(7)),
      disk.writeSector(track: 0, c: 0, h: 0, r: 2, data: [])
    ]
    #expect(written == [true, true])
    #expect(disk.tracks[0].map(\.status) == [0xB0, 0xF0])
  }

  @Test("A terminal count drops the sector it interrupts")
  func writeTerminalCount() {
    // Bytes written -> sectors on the disk, R and ST0 of the result.
    let cases: [(bytes: Int, written: [UInt8], id: [UInt8], head: UInt8)] = [
      (0, [], [0, 1], 0), (127, [], [0, 1], 0), (128, [1], [0, 2], 0), (129, [1], [0, 2], 0),
      (256, [1, 2], [1, 1], 0), (257, [1, 2], [1, 1], 1), (384, [1, 2, 1], [1, 2], 1)
    ]
    for (bytes, written, id, head) in cases {
      let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...2), 1: Self.side(0, 1, 1...2)]))
      rig.transfer(0xC5, eot: 2)
      #expect(rig.write([UInt8](repeating: 9, count: bytes)) == bytes)
      rig.fdc.tick(tStates: 128)
      let before = rig.interrupts
      (rig.fdc.st1, rig.fdc.st2) = (0xFF, 0xFF)
      rig.fdc.terminalCount()
      #expect(rig.interrupts == before + 1)
      #expect((rig.fdc.readByteReady, rig.fdc.writeByteReady) == (false, false))
      #expect(rig.writes.map(\.r) == written)
      #expect(rig.result() == [head << 2, 0, 0, 0] + id + [0], "\(bytes)")
    }
  }

  @Test("A terminal count that is still set when a sector ends stops the write there")
  func terminalCountPendingAtSectorEnd() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...2)]))
    rig.transfer(0x45, eot: 2)
    rig.fdc.tc = true
    #expect(rig.write([UInt8](repeating: 9, count: 256)) == 128)
    #expect(rig.writes.map(\.r) == [1])
    #expect(rig.result() == [0, 0, 0, 0, 0, 1, 0])
  }

  @Test("Multi-track writes go on with R=1 on head 1 only after EOT on head 0")
  func multiTrack() {
    func written(
      _ code: UInt8 = 0xC5, head: UInt8 = 0, eot: UInt8 = 3, on tracks: [Int: [Sector]]
    ) -> [[Int]] {
      let rig = FDCRig(D88Disk(tracks))
      rig.fdc.pcn[0] = 1
      rig.transfer(code, head: head, c: 1, r: 2, eot: eot)
      while rig.fdc.phase == .execution, rig.write([9]) == 1 {}
      #expect(rig.result() == [
        UInt8(rig.writes.last!.track % 2 * 4), 0, 0, 1, rig.writes.last!.h, rig.writes.last!.r, 0
      ])
      #expect(rig.fdc.commandLog.map(\.dataSize) == [rig.writes.count * 128])
      #expect(rig.fdc.commandLog.map(\.command) == ["WriteData"])
      return rig.writes.map { [$0.track, Int($0.h), Int($0.r)] }
    }
    let (side0, side1) = (Self.side(1, 0, 1...4), Self.side(1, 1, 1...4))
    #expect(written(on: [2: side0, 3: side1]) == [[2, 0, 2], [2, 0, 3], [3, 1, 1], [3, 1, 2], [3, 1, 3]])
    #expect(written(0x45, on: [2: side0, 3: side1]) == [[2, 0, 2], [2, 0, 3]])
    #expect(written(head: 1, on: [2: side0, 3: side1]) == [[3, 1, 2], [3, 1, 3]])
    #expect(written(eot: 5, on: [2: side0, 3: side1]) == [[2, 0, 2], [2, 0, 3], [2, 0, 4]])
    #expect(written(on: [2: side0]) == [[2, 0, 2], [2, 0, 3]])
    #expect(written(on: [2: side0, 3: Self.side(1, 1, 2...4)]) == [[2, 0, 2], [2, 0, 3]])
    #expect(written(on: [2: side0, 3: Self.side(9, 1, 1...4)]) == [[2, 0, 2], [2, 0, 3]])
  }

  @Test("R...EOT writes accept another size and stop at a missing R")
  func writeSequence() {
    let track = [
      Sector(0, 0, 1), Sector(0, 0, 2, n: 2), Sector(0, 0, 3, n: 1), Sector(0, 0, 3), Sector(0, 0, 5)
    ]
    let rig = FDCRig(D88Disk([0: track]))
    rig.transfer(0x45, eot: 5)
    rig.write([UInt8](repeating: 9, count: 128 + 512 + 128))
    #expect(rig.writes.map(\.r) == [1, 2, 3])
    #expect(rig.writes.map(\.data.count) == [128, 512, 128])
    #expect(rig.result() == [0, 0, 0, 0, 0, 3, 0])

    rig.transfer(0x45, r: 2, n: 0, eot: 2)
    #expect(rig.write([UInt8](repeating: 9, count: 1024)) == 512)
    #expect(rig.result() == [0, 0, 0, 0, 0, 2, 2])

    let top = FDCRig(D88Disk([0: Self.side(0, 0, 0xFE...0xFF)]))
    top.transfer(0x45, r: 0xFE, eot: 0xFF)
    top.write([UInt8](repeating: 9, count: 256))
    #expect(top.writes.map(\.r) == [0xFE, 0xFF])
  }

  @Test("The track under the head comes first, then the double-stepped, then the command's")
  func trackChoice() {
    let sector = [Sector(6, 0, 1)]
    func track(_ tracks: [Int], control: UInt8 = 0) -> Int? {
      let rig = FDCRig(D88Disk(Dictionary(uniqueKeysWithValues: tracks.map { ($0, sector) })))
      rig.fdc.pcn[0] = 2
      rig.fdc.setDriveControl(control)
      rig.transfer(0x45, c: 6, eot: 1)
      rig.write([UInt8](repeating: 9, count: 128))
      return rig.writes.first?.track
    }
    #expect(track([4, 8, 12]) == 4)
    #expect(track([8, 12]) == 8)
    #expect(track([8, 12], control: 4) == 12)
    #expect(track([12]) == 12)
    #expect(track([8], control: 4) == nil)
  }

  @Test("The head of the command, not its H, selects the sector to write")
  func writeHead() {
    let rig = FDCRig(nil, D88Disk([1: Self.side(0, 1, 1...1)]))
    rig.transfer(0x45, drive: 1, head: 1, h: 0, eot: 1)
    #expect(rig.fdc.st0 == 5)
    rig.write([UInt8](repeating: 9, count: 128))
    #expect(rig.writes.map(\.h) == [1])
    #expect(rig.result() == [5, 0, 0, 0, 1, 1, 0])
  }

  @Test("Not found, and past the last track: No Data and Missing Address Mark")
  func writeNotFound() {
    for (cylinder, c) in [(UInt8(0), UInt8(0)), (82, 90)] {
      let rig = FDCRig(nil, D88Disk([1: Self.side(0, 1, 1...2)]))
      rig.fdc.pcn[1] = cylinder
      rig.fdc.st2 = 0xFF
      rig.transfer(0x45, drive: 1, head: 1, c: c, r: 3, eot: 4)
      #expect(rig.fdc.phase == .result)
      #expect(rig.fdc.interruptPending)
      #expect(rig.interrupts == 1)
      #expect(rig.result() == [0x45, 0x05, 0, c, 1, 3, 0])
      #expect(rig.writes.isEmpty)
    }
  }

  @Test("Write-protected disks refuse writes and formats")
  func writeProtected() {
    let disk = D88Disk([1: Self.side(0, 1, 1...2)], writeProtected: true)
    let rig = FDCRig(nil, disk)
    rig.fdc.st2 = 0xFF
    rig.transfer(0x45, drive: 1, head: 1, eot: 2)
    #expect(rig.fdc.phase == .result)
    #expect(rig.fdc.interruptPending)
    #expect(rig.interrupts == 1)
    #expect(rig.result() == [0x45, 0x02, 0, 0, 1, 1, 0])

    rig.fdc.st2 = 0xFF
    rig.send(0x4D, 0x05, 1, 2, 0x1B, 0xE5)
    #expect(rig.fdc.phase == .result)
    #expect(rig.fdc.interruptPending)
    #expect(rig.interrupts == 2)
    #expect(rig.result() == [0x45, 0x02, 0, 0, 1, 1, 1])
    #expect(rig.accesses == [1, 1])
    #expect(rig.fdc.commandLog.map(\.command) == ["WriteData:WP", "FormatTrack:WP"])
    #expect(rig.fdc.commandLog.map(\.dataSize) == [0, 0])
    #expect(rig.writes.isEmpty)
    #expect(rig.formats.isEmpty)
  }

  // MARK: - Format Track

  @Test("Format Track asks for four ID bytes a sector, then formats the track under the head")
  func format() {
    let rig = FDCRig(nil, D88Disk())
    let fdc = rig.fdc
    fdc.pcn[1] = 7
    (fdc.st1, fdc.st2) = (0xFF, 0xFF)
    rig.send(0x4D, 0x05, 1, 3, 0x1B, 0xE5)
    #expect(rig.accesses == [1])
    #expect(fdc.phase == .execution)
    #expect(fdc.interruptPending)
    #expect(fdc.readStatus() == 0xB0)
    let ids: [UInt8] = [7, 1, 1, 1, 7, 1, 3, 2, 8, 0, 2, 0]
    rig.send(ids[0])
    #expect(!fdc.interruptPending)
    #expect(fdc.readStatus() == 0x30)
    rig.send(0xEE)
    fdc.tick(tStates: 127)
    #expect(rig.interrupts == 0)
    #expect(fdc.readStatus() == 0x30)
    fdc.tick(tStates: 1)
    #expect(rig.interrupts == 1)
    #expect(fdc.readStatus() == 0xB0)
    rig.write(Array(ids[1..<11]))
    #expect(fdc.phase == .execution)
    #expect(rig.formats.isEmpty)
    rig.write([ids[11]])
    #expect(rig.formats == [.init(
      drive: 1, track: 15, ids: [[7, 1, 1, 1], [7, 1, 3, 2], [8, 0, 2, 0]], fillByte: 0xE5)])
    #expect(fdc.phase == .result)
    #expect(fdc.interruptPending)
    #expect(rig.interrupts == 12)
    #expect(!fdc.writeByteReady)
    #expect(rig.result() == [0x05, 0, 0, 8, 0, 2, 0])
    #expect(fdc.commandLog.map(\.command) == ["FormatTrack"])
    #expect(fdc.commandLog.map(\.dataSize) == [12])
  }

  @Test("A format the disk refuses ends as not writable")
  func formatRefused() {
    for connected in [true, false] {
      let rig = FDCRig(D88Disk())
      rig.acceptsWrites = false
      if !connected { rig.fdc.formatTrack = nil }
      rig.send(0x4D, 0x00, 0, 1, 0x1B, 0xE5)
      rig.write([0, 0, 1, 0])
      #expect(rig.result() == [0x40, 0x02, 0, 0, 0, 1, 0])
    }
  }

  @Test("A terminal count cancels a format")
  func formatTerminalCount() {
    let rig = FDCRig(D88Disk())
    rig.send(0x4D, 0x00, 0, 2, 0x1B, 0xE5)
    rig.write([0, 0, 1, 0, 0])
    rig.fdc.tick(tStates: 128)
    rig.fdc.terminalCount()
    #expect(rig.fdc.phase == .idle)
    #expect(!rig.fdc.writeByteReady)
    #expect(rig.formats.isEmpty)
  }

  @Test("A format of zero sectors asks for nothing until a terminal count")
  func formatNothing() {
    let rig = FDCRig(D88Disk())
    rig.send(0x4D, 0x00, 0, 0, 0x1B, 0xE5)
    #expect(rig.fdc.readStatus() == 0x10)
    rig.send(0xEE)
    #expect(rig.fdc.phase == .execution)
    rig.fdc.terminalCount()
    #expect(rig.fdc.phase == .idle)
    #expect(rig.formats.isEmpty)
  }
}
