import PC88Types
import Peripherals

/// A uPD765A with its drives, driven byte by byte the way the sub CPU does it,
/// that records everything the controller reports to the outside.
final class FDCRig {

  struct Step: Equatable {
    var drive: Int
    var track: UInt8
  }

  struct Write: Equatable {
    var drive: Int
    var track: Int
    var c, h, r: UInt8
    var data: [UInt8]
  }

  struct Format: Equatable {
    var drive: Int
    var track: Int
    var ids: [[UInt8]]
    var fillByte: UInt8
  }

  let fdc = UPD765A()
  var disks: [D88Disk?]
  /// What the disk side answers to a sector write or a format.
  var acceptsWrites = true

  private(set) var interrupts = 0
  private(set) var accesses: [Int] = []
  private(set) var steps: [Step] = []
  private(set) var writes: [Write] = []
  private(set) var formats: [Format] = []

  init(_ disks: D88Disk?...) {
    self.disks = disks
    fdc.drives = { [unowned self] in self.disks }
    fdc.onInterrupt = { [unowned self] in interrupts += 1 }
    fdc.onDiskAccess = { [unowned self] in accesses.append($0) }
    fdc.onSeekStep = { [unowned self] in steps.append(Step(drive: $0, track: $1)) }
    fdc.writeSector = { [unowned self] drive, track, c, h, r, data in
      writes.append(Write(drive: drive, track: track, c: c, h: h, r: r, data: data))
      return acceptsWrites
    }
    fdc.formatTrack = { [unowned self] drive, track, ids, fillByte in
      formats.append(Format(
        drive: drive, track: track, ids: ids.map { [$0.c, $0.h, $0.r, $0.n] }, fillByte: fillByte))
      return acceptsWrites
    }
  }

  // MARK: - Commands

  func send(_ bytes: UInt8...) {
    send(bytes)
  }

  func send(_ bytes: [UInt8]) {
    for byte in bytes { fdc.writeData(byte) }
  }

  /// Read Data (`code` 0x46) or another command with the same nine bytes.
  func transfer(
    _ code: UInt8 = 0x46, drive: UInt8 = 0, head: UInt8 = 0,
    c: UInt8 = 0, h: UInt8? = nil, r: UInt8 = 1, n: UInt8 = 0, eot: UInt8
  ) {
    send(code, drive | head << 2, c, h ?? head, r, n, eot, 0x1B, 0xFF)
  }

  /// Every byte left in the result phase.
  func result() -> [UInt8] {
    var bytes: [UInt8] = []
    while fdc.phase == .result { bytes.append(fdc.readData()) }
    return bytes
  }

  // MARK: - Data transfer

  /// Takes up to `limit` bytes, each as soon as it is ready. Without a limit
  /// it goes on until the controller has none left, which leaves it in the
  /// pause between the last byte and the result phase.
  func read(_ limit: Int = .max) -> [UInt8] {
    var bytes: [UInt8] = []
    while bytes.count < limit, fdc.phase == .execution, fdc.dataIndex < fdc.dataBuffer.count {
      if !fdc.readByteReady { fdc.tick(tStates: UPD765A.readByteClocks) }
      guard fdc.readByteReady else { break }
      bytes.append(fdc.readData())
    }
    return bytes
  }

  /// Hands over `bytes`, each as soon as the controller asks for it, and
  /// returns how many it asked for.
  @discardableResult
  func write(_ bytes: [UInt8]) -> Int {
    for (index, byte) in bytes.enumerated() {
      guard fdc.phase == .execution else { return index }
      if !fdc.writeByteReady { fdc.tick(tStates: UPD765A.readByteClocks) }
      guard fdc.writeByteReady else { return index }
      fdc.writeData(byte)
    }
    return bytes.count
  }

  /// Reads all there is, without a terminal count, and returns the data and
  /// the result bytes.
  func readToEnd() -> (data: [UInt8], result: [UInt8]) {
    let data = read()
    fdc.tick(tStates: UPD765A.readCompletionGraceClocks)
    return (data, result())
  }
}

// MARK: - Disks

extension D88Disk.Sector {
  /// A sector whose bytes are all `fill`, 128 << `n` of them unless `size`
  /// says otherwise.
  init(
    _ c: UInt8, _ h: UInt8, _ r: UInt8, n: UInt8 = 0, fill: UInt8 = 0, size: Int? = nil,
    deleted: Bool = false, status: UInt8 = 0
  ) {
    self.init()
    (self.c, self.h, self.r, self.n) = (c, h, r, n)
    (self.deleted, self.status) = (deleted, status)
    data = [UInt8](repeating: fill, count: size ?? 128 << Int(n))
  }
}

extension D88Disk {
  /// A disk with the given tracks (cylinder × 2 + head) and nothing else.
  init(_ tracks: [Int: [Sector]], type: DiskType = .twoD, writeProtected: Bool = false) {
    self.init()
    diskType = type
    self.writeProtected = writeProtected
    for (track, sectors) in tracks { self.tracks[track] = sectors }
  }
}

/// The fill byte of each 128-byte block, a short way to tell which sectors a
/// read returned.
func fills(_ data: [UInt8], every size: Int = 128) -> [UInt8] {
  stride(from: 0, to: data.count, by: size).map { data[$0] }
}
