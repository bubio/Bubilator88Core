import PC88Types
import Peripherals
import Testing

/// Read Data, Read Deleted Data, Read Track and Read ID: which sectors they
/// return, in what time, and what the result phase says afterwards.
@Suite("UPD765A reads")
struct UPD765AReadTests {
  typealias Sector = D88Disk.Sector

  /// Sectors R = `records` of one side, each filled with its own R plus `base`.
  private static func side(
    _ c: UInt8, _ h: UInt8, _ records: ClosedRange<UInt8>, n: UInt8 = 0, base: UInt8 = 0
  ) -> [Sector] {
    records.map { Sector(c, h, $0, n: n, fill: $0 + base) }
  }

  // MARK: - Transfer

  @Test("A byte every 128 clocks, an interrupt for each, and a pause before the result")
  func readPacing() {
    var sector = Sector(0, 0, 1)
    sector.data = (0..<128).map { UInt8($0) }
    for code: UInt8 in [0x46, 0x4C, 0x42] {
      let rig = FDCRig(nil, D88Disk([0: [sector]]))
      let fdc = rig.fdc
      var observed: [[Int]] = []
      fdc.onReadDataByte = { observed.append([Int($0), $1 ? 1 : 0, $2, $3, $4, $5 ? 1 : 0]) }

      rig.transfer(code, drive: 1, eot: 1)
      #expect(rig.accesses == [1])
      #expect(rig.interrupts == 1)
      #expect(fdc.interruptPending)
      #expect(fdc.readStatus() == 0xF0)
      #expect(fdc.readData() == 0)
      #expect(!fdc.interruptPending)
      #expect(fdc.readStatus() == 0x70)

      // Too early: FF, and the byte is not lost.
      fdc.seekMoving[2] = true
      #expect(fdc.readData() == 0xFF)
      fdc.seekMoving[2] = false
      #expect(observed == [[0, 1, 0, 0, 128, 0], [0xFF, 0, 1, 0, 128, 1]])

      fdc.tick(tStates: 100)
      fdc.tick(tStates: 27)
      #expect(fdc.readStatus() == 0x70)
      #expect(rig.interrupts == 1)
      fdc.tick(tStates: 1)
      #expect(fdc.readStatus() == 0xF0)
      #expect(fdc.interruptPending)
      #expect(rig.interrupts == 2)
      // A byte that is ready stays ready, without another interrupt.
      fdc.tick(tStates: 1_000)
      #expect(rig.interrupts == 2)
      #expect(fdc.readData() == 1)
      // Lateness does not shorten the next byte time.
      fdc.tick(tStates: 127)
      #expect(!fdc.readByteReady)
      #expect(rig.read() == (2..<128).map { UInt8($0) })
      #expect(rig.interrupts == 128)

      #expect(fdc.phase == .execution)
      #expect(!fdc.interruptPending)
      #expect(fdc.readStatus() == 0x70)
      fdc.tick(tStates: 500)
      fdc.tick(tStates: 299)
      #expect(fdc.phase == .execution)
      #expect(fdc.readData() == 0xFF)
      #expect(rig.interrupts == 128)
      fdc.tick(tStates: 1)
      #expect(fdc.phase == .result)
      #expect(fdc.interruptPending)
      #expect(rig.interrupts == 129)
      #expect(fdc.readStatus() == 0xD0)
      #expect(rig.result() == [0x41, 0x80, 0, 0, 0, 1, 0])
      #expect(!fdc.interruptPending)
    }
  }

  @Test("The debug hook sees any drive that is seeking")
  func readHookSeekFlag() {
    for drive in 0..<4 {
      let rig = FDCRig(D88Disk([0: [Sector(0, 0, 1)]]))
      var flags: [Bool] = []
      rig.fdc.onReadDataByte = { flags.append($5) }
      rig.transfer(eot: 1)
      rig.fdc.seekMoving[drive] = true
      _ = rig.fdc.readData()
      _ = rig.fdc.readData()
      #expect(flags == [true, true])
    }
  }

  @Test("The next sector's first byte is ready at once")
  func sectorBoundary() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...2)]))
    rig.transfer(eot: 2)
    _ = rig.read(128)
    #expect(rig.fdc.readStatus() == 0xF0)
    #expect(rig.fdc.interruptPending)
    #expect(rig.interrupts == 129)
    #expect(rig.fdc.executionCurrentSectorIndex == 1)
    #expect(rig.fdc.executionSectorSize == 128)
    #expect(fills(rig.read()) == [2])
  }

  @Test("A terminal count that is still set when a sector ends stops the read there")
  func terminalCountPendingAtSectorEnd() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...2)]))
    rig.transfer(eot: 2)
    rig.fdc.tc = true
    #expect(rig.read().count == 128)
    #expect(!rig.fdc.tc)
    #expect(rig.result() == [0, 0, 0, 0, 0, 2, 0])
  }

  @Test("The command log records what a read is about to transfer")
  func readLog() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...3)]))
    rig.transfer(eot: 3)
    rig.fdc.terminalCount()
    _ = rig.result()
    rig.transfer(r: 9, eot: 9)
    _ = rig.result()
    rig.transfer(0x42, r: 2, n: 1, eot: 4)
    rig.fdc.terminalCount()
    _ = rig.result()
    rig.transfer(0x42, head: 1, eot: 4)
    #expect(rig.fdc.commandLog.map(\.command)
      == ["ReadData", "ReadData:NOTFOUND", "ReadTrack", "ReadTrack:NOTFOUND"])
    #expect(rig.fdc.commandLog.map(\.dataSize) == [384, 0, 768, 0])
  }

  // MARK: - Result C/H/R/N

  /// "ID information when the processor terminates a command", table 2 of the
  /// data sheet, for a transfer stopped by a terminal count.
  private static func idAfterTC(
    mt: Bool, head: UInt8, c: UInt8, r: UInt8, eot: UInt8
  ) -> [UInt8] {
    if r < eot { return [c, head, r + 1] }
    if !mt { return [c + 1, head, 1] }
    return head == 0 ? [c, 1, 1] : [c + 1, 0, 1]
  }

  @Test("Terminal count: the result names the next sector", arguments: [false, true], [0, 1])
  func terminalCountID(mt: Bool, head: UInt8) {
    let eot: UInt8 = 4
    let disk = D88Disk([10: Self.side(5, 0, 1...eot), 11: Self.side(5, 1, 1...eot, base: 0x10)])
    for start in 1...eot {
      var order = (start...eot).map { (h: head, r: $0) }
      if mt && head == 0 { order += (1...eot).map { (h: 1, r: $0) } }
      for (index, last) in order.enumerated() {
        // Stopped in the middle of a sector, and right after its last byte.
        for count in [1, 127, 128] {
          let rig = FDCRig(disk)
          rig.fdc.pcn[0] = 5
          rig.transfer(mt ? 0xC6 : 0x46, head: head, c: 5, r: start, eot: eot)
          let data = rig.read(index * 128 + count)
          #expect(fills(data) == order[...index].map { $0.r + $0.h * 0x10 })
          rig.fdc.terminalCount()
          #expect(rig.fdc.phase == .result)
          #expect(rig.fdc.interruptPending)
          let id = Self.idAfterTC(mt: mt, head: last.h, c: 5, r: last.r, eot: eot)
          #expect(rig.result() == [last.h << 2, 0, 0] + id + [0], "\(start) \(index) \(count)")
        }
      }

      // Read to the end: End of Cylinder on the last sector, or, if the
      // terminal count arrives before the result is read, a normal end.
      let rig = FDCRig(disk)
      rig.fdc.pcn[0] = 5
      rig.transfer(mt ? 0xC6 : 0x46, head: head, c: 5, r: start, eot: eot)
      let last = order[order.count - 1]
      #expect(rig.readToEnd().result == [0x40 | last.h << 2, 0x80, 0, 5, last.h, eot, 0])

      rig.transfer(mt ? 0xC6 : 0x46, head: head, c: 5, r: start, eot: eot)
      _ = rig.read()
      rig.fdc.tick(tStates: UPD765A.readCompletionGraceClocks)
      rig.fdc.terminalCount()
      let id = Self.idAfterTC(mt: mt, head: last.h, c: 5, r: eot, eot: eot)
      #expect(rig.result() == [last.h << 2, 0, 0] + id + [0])
    }
  }

  /// The register is eight bits wide. One case each for a plain read, a
  /// multi-track read that ends on head 1, and an EOT < R read.
  @Test("After cylinder FFh the result names cylinder 0", arguments: [
    (0x46, 0, 1), (0xC6, 1, 1), (0x46, 0, 0x31)
  ] as [(UInt8, UInt8, UInt8)])
  func terminalCountOnLastCylinder(command: UInt8, head: UInt8, r: UInt8) {
    let rig = FDCRig(D88Disk([Int(head): [Sector(0xFF, head, r)]]))
    rig.transfer(command, head: head, c: 0xFF, r: r, eot: 1)
    #expect(rig.read(128).count == 128)
    rig.fdc.terminalCount()
    #expect(rig.result() == [head << 2, 0, 0, 0, 0, 1, 0])
  }

  @Test("A terminal count before the first byte still counts as one sector")
  func terminalCountBeforeFirstByte() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...3)]))
    rig.transfer(eot: 3)
    rig.fdc.terminalCount()
    #expect(rig.result() == [0, 0, 0, 0, 0, 2, 0])
  }

  @Test("Nothing of a read is left behind for the next command")
  func leftovers() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...2)]))
    rig.transfer(eot: 2)
    _ = rig.read(5)
    rig.fdc.tick(tStates: 128)
    rig.fdc.terminalCount()
    #expect((rig.fdc.readByteReady, rig.fdc.writeByteReady) == (false, false))
    _ = rig.result()
    rig.send(0x4A, 0)
    #expect(rig.fdc.readData() == 0xFF)

    // A terminal count cancels Read ID; its delay must not end the next read.
    rig.fdc.terminalCount()
    #expect(rig.fdc.phase == .idle)
    rig.transfer(eot: 2)
    rig.fdc.tick(tStates: UPD765A.readIDBaseClocks)
    #expect(rig.fdc.phase == .execution)
    #expect(fills(rig.read()) == [1, 2])
  }

  @Test("Multi-track goes on with the first sector of the same cylinder on head 1")
  func multiTrackStart() {
    // Head 1 starts at R=3, behind a sector of another cylinder.
    let head1 = [Sector(9, 1, 1, fill: 0xEE)] + Self.side(5, 1, 3...6, base: 0x10)
    let disk = D88Disk([10: Self.side(5, 0, 1...4), 11: head1])
    func data(_ code: UInt8, head: UInt8 = 0, c: UInt8 = 5) -> [UInt8] {
      let rig = FDCRig(disk)
      rig.fdc.pcn[0] = 5
      rig.transfer(code, head: head, c: c, r: head == 0 ? 3 : 5, eot: head == 0 ? 4 : 6)
      return fills(rig.read())
    }
    #expect(data(0xC6) == [3, 4, 0x13, 0x14])
    #expect(data(0x46) == [3, 4])
    #expect(data(0xC6, head: 1) == [0x15, 0x16])

    let other = FDCRig(D88Disk([10: Self.side(5, 0, 1...2), 11: Self.side(9, 1, 1...2)]))
    other.fdc.pcn[0] = 5
    other.transfer(0xC6, c: 5, eot: 2)
    #expect(fills(other.read()) == [1, 2])
  }

  // MARK: - Data errors

  @Test("The sector's D88 status and mark show in ST0-ST2")
  func sectorStatus() {
    for deleted in [false, true] {
      let mark: UInt8 = deleted ? 0x40 : 0
      let cases: [(status: UInt8, st: [UInt8])] = [
        (0x00, [0x00, 0x00, mark]), (0x10, [0x00, 0x00, 0x40]),
        (0xB0, [0x40, 0x20, 0x20 | mark]), (0xA0, [0x40, 0x20, mark]), (0x01, [0x40, 0x20, mark])
      ]
      for (status, st) in cases {
        for code: UInt8 in [0x46, 0x4C, 0x66] {
          let rig = FDCRig(
            nil, D88Disk([1: [Sector(0, 1, 1, fill: 7, deleted: deleted, status: status)]]))
          rig.transfer(code, drive: 1, head: 1, eot: 1)
          #expect(rig.fdc.st0 == st[0] | 5)
          let (data, result) = rig.readToEnd()
          #expect(fills(data) == [7])
          // An error keeps the sector's own ID and is not End of Cylinder.
          let end: [UInt8] = st[0] == 0 ? [0x45, 0x80, st[2]] : [0x45, st[1], st[2]]
          #expect(result == end + [0, 1, 1, 0], "\(status) \(deleted)")

          rig.transfer(code, drive: 1, head: 1, eot: 1)
          _ = rig.read(5)
          rig.fdc.terminalCount()
          let id: [UInt8] = st[0] == 0 ? [1, 1, 1, 0] : [0, 1, 1, 0]
          #expect(rig.result() == [st[0] | 5, st[1], st[2]] + id, "\(status) \(deleted)")
        }
      }
    }
  }

  /// Missing Address Mark with MD: the ID was found, but no data field
  /// follows it. An image that says what was wrong instead is believed.
  @Test("A sector without a data field ends the read with an error", arguments: [
    (0x00, 0, 0x01, 0x01), (0xF0, 0, 0x01, 0x01), (0xE0, 0, 0x01, 0x01),
    (0xB0, 0, 0x20, 0x20), (0xA0, 0, 0x20, 0x00), (0xF0, 128, 0x01, 0x01)
  ] as [(UInt8, Int, UInt8, UInt8)])
  func missingData(status: UInt8, size: Int, st1: UInt8, st2: UInt8) {
    for code: UInt8 in [0x46, 0x4C, 0x66, 0xC6] {
      let rig = FDCRig(D88Disk([1: [Sector(0, 1, 1, size: size, status: status)]]))
      for terminalCount in [false, true] {
        rig.transfer(code, head: 1, eot: 1)
        #expect(rig.fdc.phase == .execution)
        #expect(!rig.fdc.interruptPending)
        #expect(rig.fdc.readStatus() == 0x70)
        if terminalCount { rig.fdc.terminalCount() }
        let (data, result) = rig.readToEnd()
        #expect(data.isEmpty)
        #expect(result == [0x44, st1, st2, 0, 1, 1, 0], "\(code) \(terminalCount)")
      }
      #expect(rig.interrupts == 2)
    }
  }

  @Test("A read stops at the first sector without a data field")
  func missingDataLater() {
    let side0 = Self.side(0, 0, 1...3)
    var gap = side0
    gap[1] = Sector(0, 0, 2, size: 0)
    let plain = FDCRig(D88Disk([0: gap]))
    plain.transfer(eot: 3)
    var (data, result) = plain.readToEnd()
    #expect(fills(data) == [1])
    #expect(result == [0x40, 1, 1, 0, 0, 2, 0])

    // On head 1 of a multi-track read, even as its first sector.
    let both = FDCRig(D88Disk([0: side0, 1: [Sector(0, 1, 1, size: 0), Sector(0, 1, 2)]]))
    both.transfer(0xC6, eot: 3)
    (data, result) = both.readToEnd()
    #expect(fills(data) == [1, 2, 3])
    #expect(result == [0x44, 1, 1, 0, 1, 1, 0])

    // The controller is free for the next command.
    both.transfer(eot: 3)
    #expect(fills(both.readToEnd().data) == [1, 2, 3])
  }

  @Test("Read Track passes over a missing data field")
  func missingDataReadTrack() {
    for status: UInt8 in [0, 0xF0] {
      let rig = FDCRig(D88Disk([0: [Sector(0, 0, 1, size: 0, status: status)]]))
      rig.transfer(0x42, eot: 1)
      let (data, result) = rig.readToEnd()
      #expect(data.count == 128)
      #expect(result == [0x40, 0x80, 0, 0, 0, 1, 0])
    }
  }

  @Test("Not found: No Data on a track with sectors, Missing Address Mark on an empty one")
  func notFound() {
    let rig = FDCRig(nil, D88Disk([0: Self.side(0, 0, 1...2), 2: [Sector(1, 0, 1)]]))
    for (head, st1) in [(UInt8(0), UInt8(0x04)), (1, 0x01)] {
      (rig.fdc.st1, rig.fdc.st2) = (0xFF, 0xFF)
      let before = rig.interrupts
      rig.transfer(drive: 1, head: head, c: 0, r: 7, eot: 8)
      #expect(rig.fdc.phase == .result)
      #expect(rig.fdc.interruptPending)
      #expect(rig.interrupts == before + 1)
      #expect(rig.result() == [0x41 | head << 2, st1, 0, 0, head, 7, 0])
    }
    let before = rig.interrupts
    rig.fdc.interruptPending = false
    rig.transfer(0x42, drive: 1, head: 1, eot: 1)
    #expect(rig.fdc.interruptPending)
    #expect(rig.interrupts == before + 1)
    #expect(rig.result() == [0x45, 0x01, 0, 0, 1, 1, 0])
    // A head beyond the last track of the image.
    rig.fdc.pcn[1] = 82
    rig.transfer(drive: 1, c: 90, eot: 1)
    #expect(rig.result() == [0x41, 0x01, 0, 90, 0, 1, 0])
    rig.transfer(0x42, drive: 1, c: 90, eot: 1)
    #expect(rig.result() == [0x41, 0x01, 0, 90, 0, 1, 0])
  }

  @Test("Each field of the ID must match")
  func wrongID() {
    let disk = D88Disk([0: [Sector(1, 2, 3, n: 1)]])
    for id: [UInt8] in [[9, 2, 3, 1], [1, 9, 3, 1], [1, 2, 9, 1], [1, 2, 3, 0]] {
      let rig = FDCRig(disk)
      rig.transfer(c: id[0], h: id[1], r: id[2], n: id[3], eot: 9)
      #expect(rig.result() == [0x40, 0x04, 0] + id)
      #expect(rig.accesses == [0])
    }
  }

  // MARK: - Which track

  /// Reads R=1... with the head on cylinder 2 of a double-stepping drive, and
  /// returns the fill byte of each 128-byte block. The candidates are track 4
  /// (under the head), 8 (double-stepped) and 12 (cylinder 6 of the command).
  private static func trackChoice(
    head: [Sector] = [], double: [Sector] = [], command: [Sector] = [], doubleStep: Bool = true,
    c: UInt8 = 6, r: UInt8 = 1, n: UInt8 = 0, eot: UInt8 = 3
  ) -> [UInt8] {
    let rig = FDCRig(D88Disk([4: head, 8: double, 12: command]))
    rig.fdc.pcn[0] = 2
    rig.fdc.setDriveControl(doubleStep ? 0x00 : 0x0C)
    rig.transfer(c: c, r: r, n: n, eot: eot)
    return fills(rig.read())
  }

  private static func on(_ base: UInt8, _ records: ClosedRange<UInt8>) -> [Sector] {
    side(6, 0, records, base: base)
  }

  @Test("R...EOT reads take the track under the head unless the command's holds more")
  func trackChoiceNormal() {
    let (head, double, command) = (UInt8(0x10), UInt8(0x20), UInt8(0x30))
    func on(_ base: UInt8, _ last: UInt8) -> [Sector] { Self.on(base, 1...last) }

    #expect(Self.trackChoice(head: on(head, 2), command: on(command, 2)) == [0x11, 0x12])
    #expect(Self.trackChoice(head: on(head, 2), command: on(command, 3)) == [0x31, 0x32, 0x33])
    #expect(Self.trackChoice(head: on(head, 3), command: on(command, 2)) == [0x11, 0x12, 0x13])
    #expect(Self.trackChoice(command: on(command, 1)) == [0x31])
    #expect(Self.trackChoice() == [])

    #expect(Self.trackChoice(head: on(head, 1), double: on(double, 3)) == [0x11])
    #expect(Self.trackChoice(double: on(double, 2), command: on(command, 2)) == [0x21, 0x22])
    #expect(Self.trackChoice(double: on(double, 1), command: on(command, 2)) == [0x31, 0x32])
    #expect(Self.trackChoice(double: on(double, 2), doubleStep: false) == [])

    // R = EOT is still such a read: the longer sector wins.
    #expect(Self.trackChoice(
      head: on(head, 1), command: [Sector(6, 0, 1, fill: 0x31, size: 256)], eot: 1) == [0x31, 0x31])
  }

  @Test("A size mismatch under the head gives way to an exact match on the double-stepped track")
  func trackChoiceSizeMismatch() {
    // C=20h and up accept a sector of another size; see protectionProbe().
    let small = [Sector(0x20, 0, 1, n: 0, fill: 0x11)]
    let exact = [Sector(0x20, 0, 1, n: 1, fill: 0x21)]
    let large = [Sector(0x20, 0, 1, n: 2, fill: 0x22)]
    func choice(head: [Sector], double: [Sector]) -> [UInt8] {
      Array(Self.trackChoice(head: head, double: double, c: 0x20, n: 1, eot: 1).prefix(1))
    }
    #expect(choice(head: small, double: exact) == [0x21])
    #expect(choice(head: small, double: large) == [0x11])
    #expect(choice(head: exact, double: exact.map { Sector($0.c, 0, 1, n: 1, fill: 0x99) }) == [0x21])
    #expect(choice(head: [], double: large) == [0x22])
  }

  @Test("EOT < R reads stay on the track under the head if it has the sector")
  func trackChoiceLogical() {
    let (head, double, command) = (UInt8(0x10), UInt8(0x20), UInt8(0x30))
    func choice(
      _ h: [Sector] = [], _ d: [Sector] = [], _ c: [Sector] = [], doubleStep: Bool = true,
      n: UInt8 = 0
    ) -> [UInt8] {
      Array(Self.trackChoice(
        head: h, double: d, command: c, doubleStep: doubleStep, r: 5, n: n, eot: 1).prefix(1))
    }
    func on(_ base: UInt8) -> [Sector] { Self.on(base, 5...6) }
    func large(_ base: UInt8) -> [Sector] { [Sector(6, 0, 5, n: 1, fill: base + 5)] }

    #expect(choice(on(head), on(double), on(command)) == [0x15])
    #expect(choice(on(head), [], on(command)) == [0x15])
    #expect(choice([], on(double), on(command)) == [0x25])
    #expect(choice([], on(double), on(command), doubleStep: false) == [0x35])
    #expect(choice([], [], on(command)) == [0x35])
    #expect(choice() == [])

    // Size mismatches: an exact match on the double-stepped track wins,
    // otherwise the head's track, then the double-stepped one.
    #expect(choice(large(head), on(double), on(command)) == [0x25])
    #expect(choice(large(head), large(double), on(command)) == [0x15])
    #expect(choice(large(head), [], on(command)) == [0x15])
    #expect(choice([], large(double), on(command)) == [0x25])
    #expect(choice([], [], large(command)) == [0x35])
  }

  @Test("Double-stepping on cylinder 0 has no second track to look at")
  func doubleStepOnCylinder0() {
    let rig = FDCRig(D88Disk([0: Self.side(0, 0, 1...2), 2: Self.side(1, 0, 1...2, base: 0x10)]))
    rig.fdc.setDriveControl(0)
    rig.transfer(c: 1, eot: 2)
    #expect(fills(rig.read()) == [0x11, 0x12])
    rig.fdc.terminalCount()
    _ = rig.result()
    rig.transfer(c: 1, r: 2, eot: 1)
    #expect(fills(rig.read()) == [0x12])
  }

  // MARK: - Which sectors

  /// Reads from track 0 and returns the first byte of each sector as recorded.
  private static func sequence(
    _ sectors: [Sector], c: UInt8 = 0, h: UInt8 = 0, r: UInt8, n: UInt8 = 0, eot: UInt8
  ) -> [UInt8] {
    let rig = FDCRig(D88Disk([0: sectors]))
    rig.transfer(c: c, h: h, r: r, n: n, eot: eot)
    guard rig.fdc.phase == .execution else { return [] }
    return rig.fdc.executionReadSectors.map { $0.data.first ?? 0 }
  }

  @Test("R...EOT is read in order of R, wherever the sectors are on the track")
  func normalSequence() {
    let interleaved = [1, 5, 2, 6, 3, 4].map { Sector(0, 0, $0, fill: $0) }
    #expect(Self.sequence(interleaved, r: 2, eot: 5) == [2, 3, 4, 5])
    #expect(Self.sequence(interleaved, r: 3, eot: 3) == [3])
    #expect(Self.sequence(interleaved, r: 4, eot: 0xFF) == [4, 5, 6])

    let top = [Sector(0, 0, 0xFE, fill: 1), Sector(0, 0, 0xFF, fill: 2)]
    #expect(Self.sequence(top, r: 0xFE, eot: 0xFF) == [1, 2])

    // The sequence stops at the first R whose ID differs in any other field.
    for odd in [Sector(9, 0, 2), Sector(0, 9, 2), Sector(0, 0, 2, n: 1)] {
      let track = [Sector(0, 0, 1, fill: 1), odd, Sector(0, 0, 3, fill: 3)]
      #expect(Self.sequence(track, r: 1, eot: 3) == [1])
    }
  }

  @Test("EOT < R is a slot number: sectors in physical order up to that slot")
  func logicalSequence() {
    let track = [9, 7, 8, 5, 6].enumerated().map { Sector(0, 0, $1, fill: UInt8($0 + 1)) }
    #expect(Self.sequence(track, r: 7, eot: 0) == [2])
    #expect(Self.sequence(track, r: 7, eot: 1) == [2])
    #expect(Self.sequence(track, r: 7, eot: 2) == [2])
    #expect(Self.sequence(track, r: 7, eot: 3) == [2, 3])
    #expect(Self.sequence(track, r: 7, eot: 5) == [2, 3, 4, 5])
    #expect(Self.sequence(track, r: 7, eot: 6) == [2, 3, 4, 5])
    #expect(Self.sequence(track, r: 9, eot: 3) == [1, 2, 3])

    // The slots are counted from the sector with the right N.
    let twins = [Sector(0, 0, 5, n: 1, fill: 1), Sector(0, 0, 5, fill: 2), Sector(0, 0, 6, fill: 3)]
    #expect(Self.sequence(twins, r: 5, eot: 3) == [2, 3])

    let single = FDCRig(D88Disk([0: track]))
    single.transfer(r: 7, eot: 2)
    #expect(single.readToEnd().result == [0x40, 0x80, 0, 0, 0, 7, 0])
  }

  @Test("An EOT < R read with MT set goes on with the IDs recorded on head 1")
  func logicalMultiTrack() {
    let head0 = [Sector(6, 2, 0x31, fill: 1), Sector(6, 3, 0x20, fill: 2)]
    // Head 1 in slot order too, or in order of R if it starts below EOT.
    for head1 in [
      [Sector(6, 7, 0x41, fill: 3), Sector(6, 8, 0x40, fill: 4)],
      [Sector(6, 7, 1, fill: 3), Sector(6, 7, 2, fill: 4)]
    ] {
      let rig = FDCRig(D88Disk([0: head0, 1: head1]))
      rig.transfer(0xC6, c: 6, h: 2, r: 0x31, eot: 2)
      #expect(fills(rig.read(200)) == [1, 2])
      rig.fdc.terminalCount()
      #expect(rig.result() == [4, 0, 0, 6, 7, head1[0].r, 0])
      rig.transfer(0xC6, c: 6, h: 2, r: 0x31, eot: 2)
      #expect(fills(rig.read()) == [1, 2, 3, 4])
    }
  }

  @Test("The result of an EOT < R read follows the recorded IDs")
  func logicalResult() {
    let track = [Sector(6, 2, 0x31, fill: 1), Sector(6, 3, 0x20, fill: 2), Sector(6, 4, 0x27, fill: 3)]
    for (head, mt) in [(UInt8(0), false), (0, true), (1, false), (1, true)] {
      func rig(_ bytes: Int) -> FDCRig {
        let rig = FDCRig(D88Disk([Int(head): track]))
        rig.transfer(mt ? 0xC6 : 0x46, head: head, c: 6, h: 2, r: 0x31, eot: 3)
        _ = rig.read(bytes)
        return rig
      }
      // With MT set, ST0 counts every slot after the first as head 1, even
      // though the read stays on head 0. Not checked against hardware.
      func st0(_ slot: Int) -> UInt8 { head == 1 || (mt && slot > 0) ? 4 : 0 }
      for (bytes, id) in [
        (100, [6, 3, 0x20, 0]), (128, [6, 3, 0x20, 0]), (129, [6, 4, 0x27, 0]),
        (300, [7, mt ? head ^ 1 : 2, 1, 0])
      ] as [(Int, [UInt8])] {
        let rig = rig(bytes)
        rig.fdc.terminalCount()
        #expect(rig.result() == [st0((bytes - 1) / 128), 0, 0] + id, "\(head) \(mt) \(bytes)")
      }
      let end = rig(.max)
      end.fdc.tick(tStates: 800)
      #expect(end.result() == [0x40 | st0(2), 0x80, 0, 6, 4, 0x27, 0], "\(head) \(mt)")
    }
  }

  @Test("A lone sector with R=0 answers to R=1, if the rest of its ID matches")
  func singleR0Sector() {
    let sector = Sector(3, 1, 0, n: 1, fill: 0x91)
    func read(
      _ track: [Sector], c: UInt8 = 3, h: UInt8 = 1, r: UInt8 = 1, n: UInt8 = 1, eot: UInt8 = 2
    ) -> [UInt8] {
      Self.sequence(track, c: c, h: h, r: r, n: n, eot: eot)
    }
    #expect(read([sector]) == [0x91])
    #expect(read([sector], eot: 0) == [0x91])
    #expect(read([sector], r: 2) == [])
    #expect(read([sector], c: 4) == [])
    #expect(read([sector], h: 0) == [])
    #expect(read([sector], n: 0) == [])
    #expect(read([sector, Sector(3, 1, 5, n: 1)]) == [])
    #expect(read([Sector(3, 1, 7, n: 1)]) == [])

    let rig = FDCRig(D88Disk([0: [sector]]))
    rig.transfer(c: 3, h: 1, n: 1, eot: 2)
    _ = rig.read(10)
    rig.fdc.terminalCount()
    #expect(rig.result() == [0, 0, 0, 4, 1, 1, 1])
  }

  // MARK: - Repeated IDs

  @Test("Repeated IDs take turns, on each drive and track on its own")
  func duplicateIDs() {
    let track = [Sector(0, 0, 1, fill: 1), Sector(0, 0, 1, fill: 2), Sector(0, 0, 1, fill: 3)]
    let other = track.map { Sector($0.c, 1, $0.r, fill: $0.data[0] + 0x10) }
    let disk = D88Disk([0: track, 1: other])
    let rig = FDCRig(disk, disk)
    func next(drive: UInt8 = 0, head: UInt8 = 0) -> UInt8? {
      rig.transfer(drive: drive, head: head, r: 1, eot: 1)
      let byte = rig.read(1).first
      rig.fdc.terminalCount()
      _ = rig.result()
      return byte
    }
    #expect([next(), next()] == [1, 2])
    #expect([next(drive: 1), next(head: 1), next(drive: 1)] == [1, 0x11, 2])
    #expect([next(), next(), next(head: 1)] == [3, 1, 0x12])
    rig.fdc.reset()
    #expect(next() == 1)
  }

  @Test("A track that is not read keeps its turn")
  func duplicateNotSelected() {
    let twins = [Sector(6, 0, 1, fill: 1), Sector(6, 0, 1, fill: 2)]
    let rig = FDCRig(D88Disk([4: [Sector(6, 0, 1, fill: 0x11)], 8: twins]))
    rig.fdc.pcn[0] = 2
    rig.fdc.setDriveControl(0)
    rig.transfer(c: 6, eot: 1)
    #expect(fills(rig.read()) == [0x11])
    rig.fdc.terminalCount()
    _ = rig.result()
    rig.fdc.pcn[0] = 4
    rig.transfer(c: 6, eot: 1)
    #expect(fills(rig.read()) == [1])
  }

  @Test("Only sectors that repeat the whole ID take turns")
  func similarIDs() {
    for twin in [Sector(1, 0, 1, fill: 2), Sector(0, 1, 1, fill: 2), Sector(0, 0, 1, n: 1, fill: 2)] {
      let rig = FDCRig(D88Disk([0: [Sector(0, 0, 1, fill: 1), twin]]))
      for _ in 0..<3 {
        rig.transfer(eot: 1)
        #expect(rig.read(1) == [1])
        rig.fdc.terminalCount()
        _ = rig.result()
      }
    }
  }

  @Test("On a track with a repeated R the read follows the track up to EOT")
  func duplicateSequence() {
    func sector(_ r: UInt8, _ fill: UInt8) -> Sector { Sector(0, 0, r, fill: fill) }
    let track = [
      sector(1, 1), sector(3, 2), Sector(9, 0, 7, fill: 0xE1), Sector(0, 9, 7, fill: 0xE2),
      Sector(0, 0, 7, n: 1, fill: 0xE3), sector(3, 3), sector(2, 4), sector(4, 5), sector(5, 6)
    ]
    #expect(Self.sequence(track, r: 1, eot: 4) == [1, 2, 3, 4, 5])
    #expect(Self.sequence(track, r: 2, eot: 4) == [4, 5])
    #expect(Self.sequence(track, r: 5, eot: 5) == [6])
    // The controller itself just counts R up.
    let rig = FDCRig(D88Disk([0: track]))
    rig.transfer(eot: 4)
    _ = rig.read(300)
    rig.fdc.terminalCount()
    #expect(rig.result() == [0, 0, 0, 0, 0, 4, 0])

    // Without an EOT ahead it is in order of R again.
    #expect(Self.sequence(track, r: 4, eot: 9) == [5, 6])

    // A repeat elsewhere, with another C, H or N, changes nothing.
    for twin in [Sector(9, 0, 3), Sector(0, 9, 3), Sector(0, 0, 3, n: 1)] {
      let plain = [sector(3, 3), twin, sector(1, 1), sector(4, 4), sector(2, 2)]
      #expect(Self.sequence(plain, r: 1, eot: 4) == [1, 2, 3, 4])
    }
  }

  // MARK: - Size mismatch

  @Test("From cylinder 20h on, a sector of another size is read with a data error")
  func protectionProbe() {
    for (c, found) in [(UInt8(0x1F), false), (0x20, true), (0x21, true)] {
      let rig = FDCRig(D88Disk([0: [Sector(c, 0, 1, n: 1, fill: 0x5A)]]))
      rig.transfer(c: c, r: 1, n: 0, eot: 1)
      if found {
        // The recorded length is transferred, not the command's.
        #expect(rig.readToEnd() == (
          [UInt8](repeating: 0x5A, count: 256), [0x40, 0x20, 0, c, 0, 1, 0]))
      } else {
        #expect(rig.result() == [0x40, 0x04, 0, c, 0, 1, 0])
      }
    }

    // C, H and R must still match.
    let track = [
      Sector(0x20, 9, 9), Sector(0x20, 0, 9), Sector(9, 9, 5), Sector(0x20, 0, 5, n: 1, fill: 0x5A, size: 128)
    ]
    #expect(Self.sequence(track, c: 0x20, r: 5, eot: 5) == [0x5A])
  }

  @Test("From R=F0h on, only EOT < R asks for the exact size")
  func highRecordSizeMismatch() {
    func read(r: UInt8, eot: UInt8) -> [UInt8] {
      // The others match the command in all but one field.
      Self.sequence([
        Sector(0x20, 0, r, n: 1, fill: 0x5A), Sector(9, 0, r), Sector(0x20, 9, r), Sector(0x20, 0, 9)
      ], c: 0x20, r: r, eot: eot)
    }
    for r: UInt8 in [0xF0, 0xF5] {
      #expect(read(r: r, eot: 1) == [])
      #expect(read(r: r, eot: r) == [0x5A])
      #expect(read(r: r, eot: r + 1) == [0x5A])
    }
    #expect(read(r: 0xEF, eot: 1) == [0x5A])
  }

  @Test("EOT < R accepts another size below R=F0h only")
  func logicalSizeMismatch() {
    for (r, found) in [(UInt8(0xEF), true), (0xF0, false), (0xF1, false)] {
      for n: UInt8 in [0, 2] {
        let rig = FDCRig(D88Disk([0: [
          Sector(9, 0, r, n: 1), Sector(0, 9, r, n: 1), Sector(0, 0, r, n: 1, fill: 0x5A)
        ]]))
        rig.transfer(r: r, n: n, eot: 1)
        if found {
          let (data, result) = rig.readToEnd()
          #expect(data.count == (n == 0 ? 256 : 512))
          #expect(data.prefix(256).allSatisfy { $0 == 0x5A })
          #expect(result == [0x40, 0x20, 0, 0, 0, r, n])
        } else {
          #expect(rig.result() == [0x40, 0x04, 0, 0, 0, r, n])
        }
      }
      let exact = FDCRig(D88Disk([0: [Sector(0, 0, r, fill: 0x5A)]]))
      exact.transfer(r: r, eot: 1)
      #expect(fills(exact.read()) == [0x5A])
    }
  }

  // MARK: - Read Track

  @Test("Read Track repeats the first sector for each R up to EOT, whatever its ID")
  func readTrack() {
    let track = [Sector(1, 0, 5, fill: 0x11), Sector(1, 0, 6, fill: 0x22)]
    // C, H, R, N, EOT -> sectors, ST1
    let cases: [(id: [UInt8], eot: UInt8, count: Int, st1: UInt8)] = [
      ([1, 0, 5, 0], 7, 3, 0), ([1, 0, 5, 0], 5, 1, 0), ([1, 0, 5, 0], 4, 1, 0),
      ([2, 0, 5, 0], 6, 2, 4), ([1, 1, 5, 0], 6, 2, 4), ([1, 0, 6, 0], 6, 1, 4)
    ]
    for (id, eot, count, st1) in cases {
      let rig = FDCRig(D88Disk([2: track]))
      rig.fdc.pcn[0] = 1
      rig.transfer(0x42, c: id[0], h: id[1], r: id[2], n: id[3], eot: eot)
      #expect(rig.fdc.st1 == st1)
      let (data, result) = rig.readToEnd()
      #expect(fills(data) == [UInt8](repeating: 0x11, count: count))
      if st1 == 0 {
        #expect(result == [0x40, 0x80, 0, id[0], id[1], eot, 0])
      } else {
        #expect(result == [0x00, 0x04, 0] + id)
      }
    }

    let short = FDCRig(D88Disk([1: [Sector(1, 1, 5, n: 1, fill: 0x11)]]))
    short.transfer(0x42, head: 1, c: 1, r: 5, n: 0, eot: 9)
    #expect((short.fdc.st0, short.fdc.st1) == (4, 4))
    #expect(short.fdc.executionSectorSequence.map(\.r) == [5, 6, 7, 8, 9])
    #expect(short.read(129).count == 129)
    #expect(short.fdc.executionCurrentSectorIndex == 1)
    #expect(short.fdc.executionReadSectors.map(\.data.count) == [128, 128, 128, 128, 128])
  }

  @Test("Read Track stopped by a terminal count names the next R")
  func readTrackTerminalCount() {
    for mt in [false, true] {
      for (bytes, id) in [
        (5, [1, 0, 6, 0]), (128, [1, 0, 6, 0]), (129, [1, 0, 7, 0]), (300, [2, 0, 1, 0])
      ] as [(Int, [UInt8])] {
        let rig = FDCRig(D88Disk([0: [Sector(1, 0, 5)]]))
        rig.transfer(mt ? 0xC2 : 0x42, c: 1, r: 5, eot: 7)
        _ = rig.read(bytes)
        rig.fdc.terminalCount()
        #expect(rig.result() == [0, 0, 0] + id)
      }
    }
    // EOT < R counts as past the end of the cylinder.
    let rig = FDCRig(nil, D88Disk([1: [Sector(1, 1, 5)]]))
    rig.transfer(0x42, drive: 1, head: 1, c: 1, r: 5, eot: 4)
    #expect(rig.fdc.st0 == 5)
    _ = rig.read(5)
    rig.fdc.terminalCount()
    #expect(rig.result() == [5, 0, 0, 2, 1, 1, 0])
    let head0 = FDCRig(D88Disk([0: [Sector(1, 0, 5)]]))
    head0.transfer(0x42, c: 1, r: 5, eot: 4)
    head0.fdc.terminalCount()
    #expect(head0.result() == [0, 0, 0, 2, 0, 1, 0])
  }

  @Test("Read Track and Read ID use the double-stepped track when the head's is empty")
  func readTrackDoubleStep() {
    let (near, far) = ([Sector(1, 0, 1, fill: 0x11)], [Sector(1, 0, 2, fill: 0x22)])
    for (tracks, control, expected) in [
      ([2: near, 4: far], UInt8(0), UInt8(1)), ([4: far], 0, 2), ([4: far], 4, 0), ([2: near], 0, 1),
      ([:], 0, 0)
    ] as [([Int: [Sector]], UInt8, UInt8)] {
      let rig = FDCRig(D88Disk(tracks))
      rig.fdc.pcn[0] = 1
      rig.fdc.setDriveControl(control)
      rig.transfer(0x42, c: 1, eot: 1)
      #expect(rig.read(1) == (expected == 0 ? [] : [expected * 0x11]))
      rig.fdc.terminalCount()
      _ = rig.result()

      rig.send(0x4A, 0)
      rig.fdc.tick(tStates: UPD765A.readIDBaseClocks)
      let missing: [UInt8] = [0x40, 0x01, 0, 1, 0, 1, 1]
      #expect(rig.result() == (expected == 0 ? missing : [0, 0, 0, 1, 0, expected, 0]))
    }
  }

  // MARK: - Read ID

  @Test("Read ID returns the IDs of the track in turn, one every 51200 clocks")
  func readID() {
    let track = [Sector(1, 2, 3, n: 1), Sector(4, 5, 6, n: 2), Sector(7, 8, 9, n: 3)]
    let rig = FDCRig(D88Disk([1: track]), D88Disk([1: Array(track.prefix(2))]))
    func next(_ drive: UInt8) -> [UInt8] {
      let before = rig.interrupts
      rig.fdc.interruptPending = false
      rig.send(0x4A, 0x04 | drive)
      #expect(rig.fdc.phase == .execution)
      #expect(rig.fdc.readStatus() == 0x10)
      #expect(rig.fdc.readData() == 0xFF)
      rig.fdc.tick(tStates: 51_000)
      rig.fdc.tick(tStates: 199)
      #expect(rig.fdc.phase == .execution)
      #expect(!rig.fdc.interruptPending)
      #expect(rig.interrupts == before)
      rig.fdc.tick(tStates: 1)
      #expect(rig.fdc.phase == .result)
      #expect(rig.fdc.interruptPending)
      #expect(rig.interrupts == before + 1)
      return rig.result()
    }
    #expect(next(0) == [4, 0, 0, 1, 2, 3, 1])
    #expect(next(0) == [4, 0, 0, 4, 5, 6, 2])
    #expect(next(1) == [5, 0, 0, 1, 2, 3, 1])
    #expect(next(0) == [4, 0, 0, 7, 8, 9, 3])
    #expect(next(0) == [4, 0, 0, 1, 2, 3, 1])
    #expect(next(1) == [5, 0, 0, 4, 5, 6, 2])
    #expect(next(1) == [5, 0, 0, 1, 2, 3, 1])
    #expect(rig.accesses.isEmpty)
    #expect(rig.fdc.commandLog.map(\.command) == [String](repeating: "ReadID", count: 7))
    #expect(rig.fdc.commandLog.allSatisfy { $0.dataSize == 0 })
  }

  @Test("Read ID on an unformatted track, or past the last one: Missing Address Mark")
  func readIDMissing() {
    for (cylinder, head) in [(5, 1), (81, 1), (82, 0), (82, 1), (255, 1)] as [(UInt8, UInt8)] {
      let rig = FDCRig(nil, D88Disk())
      rig.fdc.pcn[1] = cylinder
      (rig.fdc.st1, rig.fdc.st2) = (0xFF, 0xFF)
      rig.send(0x4A, 0x01 | head << 2)
      #expect(rig.fdc.phase == .result)
      #expect(rig.fdc.interruptPending)
      #expect(rig.result() == [0x41 | head << 2, 0x01, 0, cylinder, head, 1, 1])
    }
  }
}
