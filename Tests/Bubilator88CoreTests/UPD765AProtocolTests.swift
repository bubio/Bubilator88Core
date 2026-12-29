import Bubilator88Core
import PC88Types
import Peripherals
import Testing

/// Everything around the data transfer: the command and result phases, the
/// main status register, seeks, and the sense commands.
@Suite("UPD765A commands, status and seeks")
struct UPD765AProtocolTests {

  // MARK: - Command phase

  struct Shape {
    var command: UPD765A.Command
    var name: String
    var parameters: Int
  }

  /// The commands of the data sheet by the low five bits of the first byte.
  private static let shapes: [UInt8: Shape] = [
    0x02: Shape(command: .readDiagnostic, name: "ReadTrack", parameters: 8),
    0x03: Shape(command: .specify, name: "Specify", parameters: 2),
    0x04: Shape(command: .senseDriveStatus, name: "SenseDrvSt", parameters: 1),
    0x05: Shape(command: .writeData, name: "WriteData", parameters: 8),
    0x06: Shape(command: .readData, name: "ReadData", parameters: 8),
    0x07: Shape(command: .recalibrate, name: "Recalibrate", parameters: 1),
    0x08: Shape(command: .senseIntStatus, name: "SenseIntSt", parameters: 0),
    0x09: Shape(command: .writeDeletedData, name: "WriteDelData", parameters: 8),
    0x0A: Shape(command: .readID, name: "ReadID", parameters: 1),
    0x0C: Shape(command: .readDeletedData, name: "ReadDelData", parameters: 8),
    0x0D: Shape(command: .writeID, name: "FormatTrack", parameters: 5),
    0x0F: Shape(command: .seek, name: "Seek", parameters: 2)
  ]

  @Test("The first byte selects the command, its flags and its parameter count")
  func commandBytes() {
    for first in UInt8.min...UInt8.max {
      let rig = FDCRig(nil, nil)
      rig.fdc.tc = true
      rig.send(first)
      #expect(!rig.fdc.tc, "\(first)")

      guard let shape = Self.shapes[first & 0x1F] else {
        #expect(rig.fdc.command == .invalid, "\(first)")
        #expect(rig.fdc.currentCommandName == "Invalid")
        #expect(rig.fdc.readStatus() == 0xD0, "\(first)")
        #expect(rig.result() == [0x80], "\(first)")
        #expect(rig.fdc.readStatus() == 0x80, "\(first)")
        continue
      }
      #expect(rig.fdc.command == shape.command, "\(first)")
      #expect(rig.fdc.currentCommandName == shape.name)
      #expect(rig.fdc.mt == (first & 0x80 != 0), "\(first)")
      #expect(rig.fdc.mf == (first & 0x40 != 0), "\(first)")
      #expect(rig.fdc.sk == (first & 0x20 != 0), "\(first)")

      var parameters = 0
      while rig.fdc.phase == .command, parameters < 16 {
        #expect(rig.fdc.readStatus() == 0x90, "\(first)")
        rig.send(0)
        parameters += 1
      }
      #expect(parameters == shape.parameters, "\(first)")
    }
  }

  @Test("Parameters land in their registers; unused bits of the unit byte are ignored")
  func parameterBytes() {
    for (unit, drive, head) in [(UInt8(0xF9), 1, 0), (0xFC, 0, 1), (0x06, 2, 1), (0x03, 3, 0)] {
      for code: UInt8 in [0x46, 0x4C, 0x42, 0x45, 0x49] {
        let rig = FDCRig(nil, nil)
        let fdc = rig.fdc
        rig.send(code, unit, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77)
        #expect((fdc.us, fdc.hd) == (drive, head))
        #expect([fdc.chrn.c, fdc.chrn.h, fdc.chrn.r, fdc.chrn.n] == [0x11, 0x22, 0x33, 0x44])
        #expect([fdc.eot, fdc.gpl, fdc.dtl] == [0x55, 0x66, 0x77])
        // No disk: abnormal termination, not ready, and the ID as given.
        #expect(rig.result() == [0x48 | unit & 7, 0, 0, 0x11, 0x22, 0x33, 0x44])
      }

      let format = FDCRig(nil, nil)
      format.send(0x4D, unit, 0x11, 0x22, 0x33, 0x44)
      #expect((format.fdc.us, format.fdc.hd) == (drive, head))
      #expect([format.fdc.chrn.n, format.fdc.sc, format.fdc.gpl, format.fdc.fillByte]
        == [0x11, 0x22, 0x33, 0x44])

      let readID = FDCRig(nil, nil)
      readID.send(0x4A, unit)
      #expect((readID.fdc.us, readID.fdc.hd) == (drive, head))

      let seek = FDCRig(nil, nil)
      seek.send(0x0F, unit, 0x4F)
      #expect((seek.fdc.us, seek.fdc.hd) == (drive, head))
      #expect(seek.fdc.seekTarget[drive] == 0x4F)

      let recalibrate = FDCRig(nil, nil)
      recalibrate.fdc.seekTarget = [9, 9, 9, 9]
      recalibrate.send(0x07, unit)
      #expect(recalibrate.fdc.us == drive)
      #expect(recalibrate.fdc.seekTarget[drive] == 0)
      #expect(recalibrate.fdc.seekTarget.filter { $0 == 9 }.count == 3)
    }
  }

  @Test("Specify sets the step rate, head times and transfer mode")
  func specify() {
    // Steps of 1, 16 and 2 ms in the data sheet, for an 8 MHz clock. The FDC
    // of a 2D drive gets 4 MHz, which doubles them; its clocks are counted
    // at the same 4 MHz.
    for value in UInt8.min...UInt8.max {
      let rig = FDCRig()
      rig.send(0x03, value, value ^ 0xA5)
      let second = Int(value ^ 0xA5)
      #expect(rig.fdc.srtClocks == (16 - Int(value) / 16) * 2 * 4_000, "\(value)")
      #expect(rig.fdc.hutClocks == Int(value) % 16 * 32 * 4_000, "\(value)")
      #expect(rig.fdc.hltClocks == second / 2 * 4 * 4_000, "\(value)")
      #expect(rig.fdc.ndMode == !second.isMultiple(of: 2), "\(value)")
      #expect(rig.fdc.phase == .idle)
      #expect(rig.interrupts == 0)
    }
  }

  @Test("The step rate the disk ROM asks for is 6 ms a track")
  func diskROMStepRate() {
    let rig = FDCRig(nil, nil)
    rig.send(0x03, 0xDA, 0x19)
    rig.send(0x0F, 0x00, 2)
    rig.fdc.tick(tStates: 6 * 4_000 - 1)
    #expect(rig.steps.isEmpty)
    rig.fdc.tick(tStates: 1)
    #expect(rig.steps.map(\.track) == [1])
    rig.fdc.tick(tStates: 6 * 4_000)
    #expect(rig.steps.map(\.track) == [1, 2])
  }

  // MARK: - FDC clock

  /// What the disk ROM sends for 2D, 2DD and 2HD, with the value it writes to
  /// port F4h. The head load time comes out as 48 ms in all three.
  @Test("Bit 5 of the drive control doubles the FDC clock", arguments: [
    (0x00, 0xDA, 0x19, 6), (0x0C, 0xEA, 0x19, 4), (0x2F, 0xDF, 0x31, 3)
  ] as [(UInt8, UInt8, UInt8, Int)])
  func diskROMStepRates(control: UInt8, first: UInt8, second: UInt8, ms: Int) {
    for controlFirst in [true, false] {
      let rig = FDCRig(nil, nil)
      if controlFirst { rig.fdc.setDriveControl(control) }
      rig.send(0x03, first, second)
      rig.fdc.setDriveControl(control)
      rig.send(0x0F, 0x00, 2)
      rig.fdc.tick(tStates: ms * 4_000 - 1)
      #expect(rig.steps.isEmpty)
      rig.fdc.tick(tStates: 1)
      #expect(rig.steps.map(\.track) == [1])
      rig.fdc.tick(tStates: ms * 4_000)
      #expect(rig.steps.map(\.track) == [1, 2])
      rig.send(0x08)
      _ = rig.result()
      rig.send(0x07, 0x00)
      rig.fdc.tick(tStates: ms * 4_000 - 1)
      #expect(rig.steps.count == 2)
      rig.fdc.tick(tStates: 1)
      #expect(rig.steps.count == 3)
    }
  }

  @Test("At 8 MHz bytes come every 64 clocks, and the pauses are half as long")
  func fastTransfers() {
    for (control, half) in [(0x1F, 1), (0x20, 2), (0x2F, 2)] as [(UInt8, Int)] {
      let rig = FDCRig(D88Disk([0: [.init(0, 0, 1)]], type: .twoHD))
      let fdc = rig.fdc
      fdc.setDriveControl(control)
      func waits(_ clocks: Int, for ready: () -> Bool) {
        fdc.tick(tStates: clocks / half - 1)
        #expect(!ready(), "\(control) \(clocks)")
        fdc.tick(tStates: 1)
        #expect(ready(), "\(control) \(clocks)")
      }
      rig.transfer(eot: 1)
      _ = rig.read(1)
      waits(128) { fdc.readByteReady }
      _ = rig.read()
      waits(800) { fdc.phase == .result }
      _ = rig.result()

      rig.transfer(0x45, eot: 1)
      rig.send(1)
      waits(128) { fdc.writeByteReady }
      fdc.terminalCount()
      _ = rig.result()

      rig.send(0x4D, 0x00, 0, 1, 0x1B, 0)
      rig.send(1)
      waits(128) { fdc.writeByteReady }
      fdc.terminalCount()

      rig.send(0x4A, 0x00)
      waits(51_200) { fdc.phase == .result }
    }
  }

  @Test("Port F4h sets the clock, a save state keeps it, and a reset clears it")
  func clockState() throws {
    let system = SubSystem()
    system.subBus.ioWrite(0xF4, value: 0x2F)
    #expect(system.fdc.fastClock)
    var writer = SaveStateWriter()
    system.writeSaveState(to: &writer)
    let restored = SubSystem()
    var reader = SaveStateReader(writer.data)
    try restored.readSaveState(from: &reader)
    #expect(restored.fdc.fastClock)
    system.reset()
    #expect(!system.fdc.fastClock)
    system.subBus.ioWrite(0xF4, value: 0x0F)
    #expect(!system.fdc.fastClock)
  }

  @Test("Commands on a drive without a disk end at once with Not Ready")
  func notReady() {
    let commands: [[UInt8]] = [
      [0x46, 0x05, 1, 2, 3, 4, 5, 6, 7], [0x4C, 0x05, 1, 2, 3, 4, 5, 6, 7],
      [0x42, 0x05, 1, 2, 3, 4, 5, 6, 7], [0x45, 0x05, 1, 2, 3, 4, 5, 6, 7],
      [0x49, 0x05, 1, 2, 3, 4, 5, 6, 7], [0x4A, 0x05], [0x4D, 0x05, 1, 2, 3, 4]
    ]
    let disk = D88Disk([1: [.init(1, 2, 3)]])
    for command in commands {
      let empty = FDCRig(disk, nil)
      let missing = FDCRig(disk)
      let unconnected = FDCRig()
      unconnected.fdc.drives = nil
      for rig in [empty, missing, unconnected] {
        (rig.fdc.st1, rig.fdc.st2) = (0xFF, 0xFF)
        rig.send(command)
        #expect(rig.fdc.phase == .result)
        #expect(rig.fdc.interruptPending)
        #expect(rig.interrupts == 1)
        #expect(rig.accesses.isEmpty)
        let result = rig.result()
        #expect(result.count == 7)
        #expect(Array(result.prefix(3)) == [0x4D, 0, 0], "\(command)")
      }
    }
  }

  // MARK: - Data register and main status register

  @Test("The data register reads FF when there is nothing to read")
  func nothingToRead() {
    let rig = FDCRig(D88Disk([0: [.init(0, 0, 1, fill: 0x11)]]))
    #expect(rig.fdc.readData() == 0xFF)
    rig.send(0x46)
    #expect(rig.fdc.readData() == 0xFF)
    #expect(rig.fdc.phase == .command)

    // A result phase that has run out of bytes returns to idle.
    rig.fdc.phase = .result
    rig.fdc.resultBytes = []
    #expect(rig.fdc.readData() == 0xFF)
    #expect(rig.fdc.phase == .idle)
  }

  @Test("Writes to the data register are ignored in the result phase")
  func writeDuringResult() {
    let rig = FDCRig(nil, nil)
    rig.send(0x08)
    rig.send(0x46)
    #expect(rig.fdc.command == .senseIntStatus)
    #expect(rig.result() == [0x80, 0])
  }

  @Test("Status bits 0-3 show the drives that are seeking")
  func seekBits() {
    for drive in 0..<4 {
      for state in [UPD765A.SeekState.stopped, .moving, .ended, .interrupt] {
        let fdc = UPD765A()
        fdc.seekState[drive] = state
        #expect(fdc.readStatus() == (state == .moving ? 0x80 | 1 << UInt8(drive) : 0x80))
      }
      let fdc = UPD765A()
      #expect(!fdc.isSeeking)
      fdc.seekMoving[drive] = true
      #expect(fdc.isSeeking)
    }
  }

  @Test("Reading the result clears the interrupt unless a seek also raised one")
  func resultClearsInterrupt() {
    for drive in 0..<4 {
      let rig = FDCRig(nil, nil)
      rig.transfer(eot: 1)
      rig.fdc.seekState[drive] = .interrupt
      _ = rig.fdc.readData()
      #expect(rig.fdc.interruptPending)
      rig.fdc.seekState[drive] = .moving
      _ = rig.fdc.readData()
      #expect(!rig.fdc.interruptPending)
    }
  }

  // MARK: - Seek and recalibrate

  @Test("The head moves one track per step time, in and out")
  func seekSteps() {
    for drive in 0..<2 {
      let rig = FDCRig(nil, nil)
      let fdc = rig.fdc
      rig.send(0x03, 0xE0, 0x01)  // 16000 clocks per step
      fdc.pcn[drive] = 5
      rig.send(0x0F, UInt8(drive), 8)
      #expect(fdc.phase == .idle)
      #expect(fdc.readStatus() == 0x80 | 1 << UInt8(drive))
      #expect(fdc.isSeeking)
      #expect(rig.interrupts == 0)

      fdc.tick(tStates: 15_999)
      #expect(rig.steps.isEmpty)
      fdc.tick(tStates: 1)
      #expect(rig.steps == [.init(drive: drive, track: 6)])
      // Time beyond a step counts towards the next one.
      fdc.tick(tStates: 16_010)
      fdc.tick(tStates: 15_989)
      #expect(rig.steps.count == 2)
      #expect(!fdc.interruptPending)
      fdc.tick(tStates: 1)
      #expect(rig.steps.map(\.track) == [6, 7, 8])
      #expect(fdc.pcn[drive] == 8)
      #expect(fdc.interruptPending)
      #expect(rig.interrupts == 1)
      #expect(!fdc.isSeeking)
      #expect(fdc.readStatus() == 0x80)
      fdc.tick(tStates: 1_000_000)
      #expect(rig.interrupts == 1)

      rig.send(0x08)
      #expect(rig.result() == [0x20 | UInt8(drive), 8])
      #expect(!fdc.interruptPending)

      rig.send(0x07, UInt8(drive))
      #expect(fdc.phase == .idle)
      fdc.tick(tStates: 16_000 * 8 - 1)
      #expect(rig.steps.map(\.track) == [6, 7, 8, 7, 6, 5, 4, 3, 2, 1])
      #expect(rig.interrupts == 1)
      fdc.tick(tStates: 1)
      #expect(rig.steps.last == .init(drive: drive, track: 0))
      #expect(rig.interrupts == 2)
      rig.send(0x08)
      #expect(rig.result() == [0x20 | UInt8(drive), 0])
      #expect(fdc.commandLog.map(\.command)
        == ["Specify", "Seek", "SenseIntStatus", "Recalibrate", "SenseIntStatus"])
    }
  }

  @Test("A seek to the current track, and a recalibrate on track 0, end at once")
  func seekWithoutMovement() {
    let rig = FDCRig(nil, nil)
    rig.fdc.pcn[1] = 7
    rig.send(0x0F, 0x01, 7)
    #expect(rig.fdc.phase == .idle)
    #expect(rig.fdc.interruptPending)
    #expect(rig.interrupts == 1)
    #expect(!rig.fdc.isSeeking)
    rig.send(0x08)
    #expect(rig.result() == [0x21, 7])

    rig.send(0x07, 0x00)
    #expect(rig.fdc.phase == .idle)
    #expect(rig.fdc.interruptPending)
    #expect(rig.interrupts == 2)
    #expect(!rig.fdc.isSeeking)
    rig.send(0x08)
    #expect(rig.result() == [0x20, 0])
    #expect(rig.steps.isEmpty)
  }

  @Test("A seek to the current track while the head is about to leave it does not move the head")
  func seekBackBeforeFirstStep() {
    let rig = FDCRig(nil, nil)
    rig.fdc.pcn[0] = 5
    for target: UInt8 in [9, 1] {
      rig.send(0x0F, 0x00, target)
      rig.fdc.tick(tStates: 7_999)
      rig.send(0x0F, 0x00, 5)
      rig.fdc.tick(tStates: 1_000_000)
      #expect(rig.steps.isEmpty)
      #expect(!rig.fdc.isSeeking)
      rig.send(0x08)
      #expect(rig.result() == [0x20, 5])
    }
  }

  /// PC-8801mkIIFR's DISK.ROM counts the drives this way; see
  /// `UPD765A.connectedDrives`.
  @Test("Units 2 and 3 do not exist: seek end with Abnormal Termination and Not Ready")
  func missingUnits() {
    for unit: UInt8 in 2...3 {
      for command in [[0x0F, unit, 5], [0x07, unit]] {
        let rig = FDCRig(nil, nil)
        rig.fdc.pcn[Int(unit)] = 3
        rig.fdc.seekMoving[Int(unit)] = true
        rig.send(command)
        #expect(rig.fdc.phase == .idle)
        #expect(rig.fdc.interruptPending)
        #expect(rig.interrupts == 1)
        #expect(!rig.fdc.isSeeking)
        rig.send(0x08)
        #expect(rig.result() == [0x68 | unit, 3])
        #expect(!rig.fdc.interruptPending)

        // The condition is reported once.
        rig.fdc.seekState[Int(unit)] = .interrupt
        rig.send(0x08)
        #expect(rig.result() == [0x20 | unit, 3])
      }
    }
  }

  @Test("Sense Interrupt Status reports one drive at a time, lowest first")
  func senseInterruptOrder() {
    let rig = FDCRig(nil, nil)
    rig.fdc.pcn = [10, 11, 12, 13]
    rig.fdc.seekState = [.moving, .interrupt, .stopped, .interrupt]
    rig.fdc.interruptPending = true
    rig.send(0x08)
    #expect(rig.fdc.phase == .result)
    #expect(rig.fdc.interruptPending)
    #expect(rig.result() == [0x21, 11])
    rig.fdc.interruptPending = true
    rig.send(0x08)
    #expect(!rig.fdc.interruptPending)
    #expect(rig.result() == [0x23, 13])
    rig.send(0x08)
    #expect(rig.result() == [0x80, 10])
  }

  @Test("A seek that ends during a transfer waits for Sense Interrupt Status")
  func seekEndDuringTransfer() {
    let rig = FDCRig(D88Disk([0: [.init(0, 0, 1)]]), nil)
    rig.send(0x03, 0xF0, 0x01)
    rig.send(0x0F, 0x01, 1)
    rig.transfer(eot: 1)
    _ = rig.read(1)
    let before = rig.interrupts
    // Leave the next byte pending, so that only the seek can interrupt.
    rig.fdc.readByteWaitClocks = 1_000_000
    rig.fdc.tick(tStates: 8_000)
    #expect(rig.fdc.pcn[1] == 1)
    #expect(!rig.fdc.interruptPending)
    #expect(rig.interrupts == before)
    rig.fdc.terminalCount()
    _ = rig.result()
    #expect(rig.fdc.interruptPending)
    rig.send(0x08)
    #expect(rig.result() == [0x21, 1])
  }

  // MARK: - Drive control

  @Test("Drive control bits 2 and 3 choose double or direct stepping")
  func driveControl() {
    for value in UInt8.min...UInt8.max {
      let fdc = UPD765A()
      fdc.pcn = [20, 30, 40, 50]
      fdc.setDriveControl(value)
      let double = [value & 4 == 0, value & 8 == 0]
      #expect(fdc.doubleStep == double + [false, false], "\(value)")
      #expect(fdc.physicalCylinder == [double[0] ? 40 : 20, double[1] ? 60 : 30, 0, 0], "\(value)")
    }
    let fdc = UPD765A()
    fdc.pcn = [0x7F, 0x80, 0, 0]
    fdc.setDriveControl(0)
    #expect(fdc.physicalCylinder == [0xFE, 0x80, 0, 0])
  }

  @Test("A seek moves the physical head two cylinders a step when double-stepping")
  func doubleStepSeek() {
    let rig = FDCRig(nil, nil)
    rig.fdc.setDriveControl(0x08)
    for drive: UInt8 in 0...1 {
      rig.send(0x0F, drive, 3)
      rig.fdc.tick(tStates: 8_000 * 3)
    }
    #expect(rig.fdc.physicalCylinder == [6, 3, 0, 0])
    for drive: UInt8 in 0...1 {
      rig.send(0x0F, drive, 1)
      rig.fdc.tick(tStates: 8_000 * 2)
    }
    #expect(rig.fdc.physicalCylinder == [2, 1, 0, 0])
  }

  // MARK: - Sense Drive Status

  @Test("Sense Drive Status")
  func senseDriveStatus() {
    let plain = D88Disk()
    let protected = D88Disk([:], writeProtected: true)
    for unit: UInt8 in 0..<8 {
      let drive = Int(unit & 3)
      for pcn: UInt8 in [0, 1] {
        let track0: UInt8 = pcn == 0 ? 0x10 : 0
        func st3(_ rig: FDCRig) -> [UInt8] {
          rig.fdc.pcn = [9, 9, 9, 9]
          rig.fdc.pcn[drive] = pcn
          rig.send(0x04, unit)
          return rig.result()
        }
        // Ready even without a disk, but then not two-sided.
        #expect(st3(FDCRig(nil, nil, nil, nil)) == [0x20 | track0 | unit])
        #expect(st3(FDCRig()) == [0x20 | track0 | unit])
        let unconnected = FDCRig()
        unconnected.fdc.drives = nil
        #expect(st3(unconnected) == [0x20 | track0 | unit])

        #expect(st3(FDCRig(plain, plain, plain, plain)) == [0x28 | track0 | unit])
        let rig = FDCRig(protected, protected, protected, protected)
        #expect(st3(rig) == [0x68 | track0 | unit])

        // Right after a disk change, once.
        rig.fdc.diskExchanged[drive] = true
        #expect(st3(rig) == [0x20 | track0 | unit])
        #expect(st3(rig) == [0x68 | track0 | unit])
      }
    }
  }

  // MARK: - Terminal count outside the execution phase

  @Test("A terminal count right after the last byte turns End of Cylinder into a normal end")
  func lateTerminalCount() {
    let reads: Set<UPD765A.Command> = [.readData, .readDeletedData, .readDiagnostic]
    let commands: [UPD765A.Command] = [
      .readData, .readDeletedData, .readDiagnostic, .readID, .writeData, .writeDeletedData, .writeID,
      .senseIntStatus
    ]
    for command in commands {
      for (st0, st1, st2) in [
        (UInt8(0x44), UInt8(0x80), UInt8(0x00)), (0x44, 0x80, 0x40),  // the only two to change
        (0x04, 0x80, 0x00), (0x84, 0x80, 0x00), (0xC4, 0x80, 0x00),
        (0x44, 0x00, 0x00), (0x44, 0xA0, 0x00), (0x44, 0x20, 0x00),
        (0x44, 0x80, 0x01), (0x44, 0x80, 0x60)
      ] {
        let rig = FDCRig()
        let fdc = rig.fdc
        (fdc.command, fdc.phase) = (command, .result)
        (fdc.st0, fdc.st1, fdc.st2) = (st0, st1, st2)
        (fdc.chrn, fdc.eot) = ((c: 7, h: 1, r: 9, n: 1), 9)
        (fdc.executionStartR, fdc.executionStartH, fdc.executionHD) = (9, 1, 1)
        fdc.resultBytes = [st0, st1, st2, 7, 1, 9, 1]
        fdc.terminalCount()
        #expect(fdc.interruptPending)
        #expect(rig.interrupts == 1)
        let late = reads.contains(command) && st0 == 0x44 && st1 == 0x80 && st2 & ~0x40 == 0
        #expect(
          rig.result() == (late ? [0x04, 0, st2, 8, 1, 1, 1] : [st0, st1, st2, 7, 1, 9, 1]),
          "\(command) \(st0) \(st1) \(st2)")
      }
    }
  }

  @Test("A terminal count between commands does nothing")
  func idleTerminalCount() {
    let rig = FDCRig()
    rig.fdc.terminalCount()
    #expect(rig.fdc.phase == .idle)
    rig.send(0x46)
    rig.fdc.terminalCount()
    #expect(rig.fdc.phase == .command)
    #expect(!rig.fdc.interruptPending)
    #expect(rig.interrupts == 0)
  }

  // MARK: - Reset and log

  private static func expectPowerOnState(_ fdc: UPD765A) {
    #expect((fdc.phase, fdc.command) == (.idle, .invalid))
    #expect((fdc.cmdBytes, fdc.cmdBytesExpected) == ([], 0))
    #expect((fdc.resultBytes, fdc.resultIndex) == ([], 0))
    #expect((fdc.dataBuffer, fdc.dataIndex) == ([], 0))
    #expect((fdc.readByteReady, fdc.readByteWaitClocks) == (false, 0))
    #expect((fdc.writeByteReady, fdc.writeByteWaitClocks) == (false, 0))
    #expect((fdc.st0, fdc.st1, fdc.st2, fdc.st3) == (0, 0, 0, 0))
    #expect(fdc.pcn == [0, 0, 0, 0])
    #expect(fdc.physicalCylinder == [0, 0, 0, 0])
    #expect(fdc.doubleStep == [false, false, false, false])
    #expect(fdc.seekState == [.stopped, .stopped, .stopped, .stopped])
    #expect(fdc.seekMoving == [false, false, false, false])
    #expect(fdc.seekAbnormal == [false, false, false, false])
    #expect(fdc.seekTarget == [0, 0, 0, 0])
    #expect(fdc.seekWait == [0, 0, 0, 0])
    #expect(fdc.diskExchanged == [false, false, false, false])
    #expect((fdc.tc, fdc.interruptPending) == (false, false))
    #expect(fdc.formatIDs.isEmpty)
    #expect(fdc.formatIDIndex == 0)
    #expect(fdc.commandLog.isEmpty)
    #expect(fdc.executionSectorSequence.isEmpty)
    #expect(!fdc.executionUsesLogicalSequence)
    #expect(fdc.executionReadSectors.isEmpty)
    #expect(fdc.executionWriteSectors.isEmpty)
    #expect(fdc.executionWriteTracks.isEmpty)
    #expect((fdc.executionCurrentSectorIndex, fdc.readGraceClocks) == (0, 0))
  }

  @Test("A new controller is idle, in non-DMA mode")
  func powerOn() {
    let fdc = UPD765A()
    Self.expectPowerOnState(fdc)
    #expect((fdc.sk, fdc.mf, fdc.mt, fdc.ndMode) == (false, false, false, true))
  }

  @Test("Reset returns the controller to its power-on state")
  func reset() {
    let sector = D88Disk.Sector(0, 0, 1)
    let fdc = UPD765A()
    (fdc.phase, fdc.command) = (.execution, .readData)
    (fdc.cmdBytes, fdc.cmdBytesExpected) = ([1], 8)
    (fdc.resultBytes, fdc.resultIndex) = ([1], 1)
    (fdc.dataBuffer, fdc.dataIndex) = ([1], 1)
    (fdc.readByteReady, fdc.readByteWaitClocks) = (true, 1)
    (fdc.writeByteReady, fdc.writeByteWaitClocks) = (true, 1)
    (fdc.st0, fdc.st1, fdc.st2, fdc.st3) = (1, 1, 1, 1)
    fdc.pcn = [1, 1, 1, 1]
    fdc.physicalCylinder = [1, 1, 1, 1]
    fdc.doubleStep = [true, true, true, true]
    fdc.seekState = [.moving, .moving, .moving, .moving]
    fdc.seekMoving = [true, true, true, true]
    fdc.seekAbnormal = [true, true, true, true]
    fdc.seekTarget = [1, 1, 1, 1]
    fdc.seekWait = [1, 1, 1, 1]
    fdc.diskExchanged = [true, true, true, true]
    (fdc.tc, fdc.interruptPending) = (true, true)
    (fdc.formatIDs, fdc.formatIDIndex) = ([(c: 1, h: 1, r: 1, n: 1)], 1)
    fdc.executionSectorSequence = [(h: 1, r: 1)]
    fdc.executionUsesLogicalSequence = true
    fdc.executionReadSectors = [sector]
    (fdc.executionWriteSectors, fdc.executionWriteTracks) = ([sector], [1])
    (fdc.executionCurrentSectorIndex, fdc.readGraceClocks) = (1, 1)

    fdc.reset()

    Self.expectPowerOnState(fdc)
  }

  @Test("The command log keeps the first entries, with their parameters")
  func commandLog() {
    let rig = FDCRig(nil, nil)
    rig.fdc.commandLogMax = 2
    rig.send(0x03, 0xDF, 0x02)
    rig.send(0x0F, 0x01, 4)
    rig.send(0x04, 0x00)
    #expect(rig.fdc.commandLog.map(\.command) == ["Specify", "Seek"])
    #expect(rig.fdc.commandLog.map(\.params) == [[0xDF, 0x02], [0x01, 4]])
    #expect(rig.fdc.commandLog.map(\.dataSize) == [0, 0])

    let sense = FDCRig(nil, nil)
    sense.send(0x04, 0x01)
    #expect(sense.fdc.commandLog.map(\.command) == ["SenseDriveStatus"])
  }
}
