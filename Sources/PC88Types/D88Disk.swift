import Foundation

/// A floppy disk image in D88 format: parsed, editable, and serialisable back.
///
/// Mount one with `PC88.mountDisk(drive:disk:)`. A D88 file can hold several
/// disks back to back; `parseAll(data:)` returns them all.
///
/// D88 header: 688 bytes
///   0x00 (17B): Disk name
///   0x1A (1B): Write protect (0x00=none, 0x10=protected)
///   0x1B (1B): Disk type (0x00=2D, 0x10=2DD, 0x20=2HD)
///   0x1C (4B): Disk size (total image size)
///   0x20 (4x164B): Track offset table (164 entries)
///
/// Each sector: 16-byte header + data
public struct D88Disk: Sendable {

  // MARK: - Types

  /// The media type recorded in the header. The raw value is the header byte.
  public enum DiskType: UInt8, Sendable {
    /// 2D: 40 cylinders, 2 sides.
    case twoD  = 0x00
    /// 2DD: 80 cylinders, 2 sides.
    case twoDD = 0x10
    /// 2HD: 77 cylinders, 2 sides.
    case twoHD = 0x20
  }

  /// One sector: its ID field as the FDC sees it, and its data.
  public struct Sector: Sendable {
    /// Cylinder, from the ID field.
    public var c: UInt8
    /// Head, from the ID field.
    public var h: UInt8
    /// Record: the sector number.
    public var r: UInt8
    /// Size code: 0 = 128 bytes, 1 = 256, 2 = 512, 3 = 1024.
    public var n: UInt8
    /// Sectors on this track, as recorded in the image.
    public var sectorCount: UInt16
    /// 0x00 = double density (MFM), 0x40 = single density (FM).
    public var density: UInt8
    /// Written with a deleted data mark.
    public var deleted: Bool
    /// The FDC status reading this sector gives (0 = normal). Copy-protected
    /// images use it to reproduce deliberate errors.
    public var status: UInt8
    /// The sector's bytes. May differ in length from `dataSize` on
    /// copy-protected images.
    public var data: [UInt8]

    /// The size the size code `n` stands for, in bytes.
    public var dataSize: Int {
      128 << Int(n)
    }

    /// False if the ID has no data field after it. D88 marks that with a data
    /// size of zero, or with status F0h (no data address mark).
    package var hasDataField: Bool {
      !data.isEmpty && status != 0xF0
    }

    /// An empty sector: all ID fields zero, no data.
    public init() {
      c = 0; h = 0; r = 0; n = 0
      sectorCount = 0; density = 0
      deleted = false; status = 0; data = []
    }
  }

  // MARK: - Properties

  /// The disk name from the header (up to 16 bytes of Shift-JIS).
  public var name: String
  /// The header's write-protect flag. `PC88.setWriteProtect(drive:protected:)`
  /// changes it on a mounted disk.
  public var writeProtected: Bool
  /// The media type from the header.
  public var diskType: DiskType
  /// Sectors by track, in physical order. A track is cylinder × 2 + head;
  /// there are always `maxTracks` entries, empty for tracks not in the image.
  public var tracks: [[Sector]]
  /// Changed since it was mounted or last written back. The machine's
  /// bookkeeping; hosts see it through `PC88.takeDirtyDiskImage(drive:)`.
  package var dirty: Bool = false

  /// Track slots in a D88 image.
  public static let maxTracks = 164

  // MARK: - Init

  /// An unformatted 2D disk: no name, no sectors.
  public init() {
    name = ""
    writeProtected = false
    diskType = .twoD
    tracks = Array(repeating: [], count: Self.maxTracks)
  }

  /// Create a formatted blank disk with empty sectors.
  ///
  /// - 2D:  40 cylinders × 2 sides, 16 sectors/track, 256 bytes/sector
  /// - 2DD: 80 cylinders × 2 sides, 16 sectors/track, 256 bytes/sector
  /// - 2HD: 77 cylinders × 2 sides, 26 sectors/track, 256 bytes/sector
  ///
  /// - Parameters:
  ///   - type: the media type, which sets the geometry.
  ///   - name: the disk name written to the header.
  ///   - initBasicFAT: when true, fill bytes are 0xFF and three
  ///     N88-BASIC FAT copies are written at C=18 H=1 R=14/15/16, matching
  ///     what `INIT "NAME",0,0` produces. When false (default), sectors are
  ///     filled with 0xE5 (FDC-erased state) and no FAT is laid down.
  public static func createFormatted(
    type: DiskType,
    name: String = "BLANK",
    initBasicFAT: Bool = false
  ) -> D88Disk {
    var disk = D88Disk()
    disk.name = name
    disk.diskType = type
    disk.writeProtected = false

    let cylinders: Int
    let sectorsPerTrack: Int
    let sizeCode: UInt8      // n: 0=128B, 1=256B, 2=512B
    let bytesPerSector: Int

    switch type {
    case .twoD:
      cylinders = 40; sectorsPerTrack = 16; sizeCode = 1; bytesPerSector = 256
    case .twoDD:
      cylinders = 80; sectorsPerTrack = 16; sizeCode = 1; bytesPerSector = 256
    case .twoHD:
      cylinders = 77; sectorsPerTrack = 26; sizeCode = 1; bytesPerSector = 256
    }

    let fillByte: UInt8 = initBasicFAT ? 0xFF : 0xE5

    for cyl in 0..<cylinders {
      for head in 0...1 {
        let trackIndex = cyl * 2 + head
        var sectors: [Sector] = []
        for sec in 1...sectorsPerTrack {
          var sector = Sector()
          sector.c = UInt8(cyl)
          sector.h = UInt8(head)
          sector.r = UInt8(sec)
          sector.n = sizeCode
          sector.sectorCount = UInt16(sectorsPerTrack)
          sector.density = 0x00
          sector.deleted = false
          sector.status = 0
          sector.data = Array(repeating: fillByte, count: bytesPerSector)
          sectors.append(sector)
        }
        disk.tracks[trackIndex] = sectors
      }
    }

    if initBasicFAT {
      // N88-BASIC `INIT` lays down four special sectors on the
      // directory track (C=18 H=1), all 256 bytes:
      //   R=13 — directory entries (16 × 16B), zero-filled = empty
      //   R=14/15/16 — three identical FAT copies
      // The patterns are independent of disk type (2D/2DD/2HD share
      // them). Captured from a real `INIT "X",0,0` run.
      let fat = n88BasicFATSector
      let emptyDir = [UInt8](repeating: 0x00, count: bytesPerSector)
      let dirTrackIndex = 18 * 2 + 1
      if let idx = disk.tracks[dirTrackIndex].firstIndex(where: { $0.r == 13 }) {
        disk.tracks[dirTrackIndex][idx].data = emptyDir
      }
      for r in 14...16 {
        if let idx = disk.tracks[dirTrackIndex].firstIndex(where: { $0.r == UInt8(r) }) {
          disk.tracks[dirTrackIndex][idx].data = fat
        }
      }
    }

    return disk
  }

  /// 256-byte FAT/cluster table N88-BASIC `INIT` lays down (×3 copies on
  /// the directory track). Bytes 0x4A/0x4B = 0xFE mark the directory
  /// cluster itself; 0xA0–0xFF = 0x00 is the unused tail beyond the
  /// largest supported FAT entry count.
  package static let n88BasicFATSector: [UInt8] = {
    var bytes = [UInt8](repeating: 0xFF, count: 256)
    bytes[0x4A] = 0xFE
    bytes[0x4B] = 0xFE
    for i in 0xA0..<256 {
      bytes[i] = 0x00
    }
    return bytes
  }()

  // MARK: - Parsing

  /// Parse the first disk image in `data`. Returns nil if it is too short to
  /// hold a D88 header.
  public static func parse(data: [UInt8]) -> D88Disk? {
    guard data.count >= 688 else { return nil }  // Minimum: header only

    var disk = D88Disk()

    // Disk name (17 bytes, null-terminated, Shift-JIS encoded)
    let nameBytes = Array(data[0..<17])
    let trimmedBytes = Data(nameBytes.prefix(while: { $0 != 0 }))
    // Names that are not valid Shift-JIS still get a lossy UTF-8 rendering
    // rather than none, so the failable initializer is not wanted here.
    disk.name = String(data: trimmedBytes, encoding: .shiftJIS)
      ?? String(decoding: trimmedBytes, as: UTF8.self)  // swiftlint:disable:this optional_data_string_conversion

    // Write protect
    disk.writeProtected = data[0x1A] == 0x10

    // Disk type
    disk.diskType = DiskType(rawValue: data[0x1B]) ?? .twoD

    // Disk size. Some real-world D88 images (e.g. PERSEUS.D88) have a
    // declared disk size that is larger than the actual file — BubiC
    // happily parses these, so we do too. Clamp to the actual file
    // length for bounds computations below; the per-sector bounds check
    // in the parsing loop prevents any out-of-range reads.
    let declaredSize = Int(readUInt32LE(data, offset: 0x1C))
    let diskSize = UInt32(min(declaredSize == 0 ? data.count : declaredSize, data.count))

    // Track offset table (164 entries, 4 bytes each)
    var trackOffsets: [UInt32] = []
    for i in 0..<maxTracks {
      let offset = readUInt32LE(data, offset: 0x20 + i * 4)
      trackOffsets.append(offset)
    }

    // Parse each track
    for trackIndex in 0..<maxTracks {
      let trackOffset = Int(trackOffsets[trackIndex])
      if trackOffset == 0 { continue }  // Empty track
      guard trackOffset < data.count else { continue }

      var sectors: [Sector] = []
      var pos = trackOffset

      // Read sectors until we hit next track or end of disk
      let nextTrackOffset = findNextTrackOffset(trackOffsets: trackOffsets,
                                                currentIndex: trackIndex,
                                                diskSize: Int(diskSize))

      while pos + 16 <= nextTrackOffset && pos + 16 <= data.count {
        var sector = Sector()
        sector.c = data[pos]
        sector.h = data[pos + 1]
        sector.r = data[pos + 2]
        sector.n = data[pos + 3]
        sector.sectorCount = readUInt16LE(data, offset: pos + 4)
        sector.density = data[pos + 6]
        sector.deleted = data[pos + 7] != 0
        sector.status = data[pos + 8]

        let sectorDataSize = Int(readUInt16LE(data, offset: pos + 14))
        pos += 16

        guard pos + sectorDataSize <= data.count else { break }
        sector.data = Array(data[pos..<(pos + sectorDataSize)])
        pos += sectorDataSize

        sectors.append(sector)

        // Safety: stop if we've read all sectors for this track
        if sectors.count >= Int(sector.sectorCount) && sector.sectorCount > 0 {
          break
        }
      }

      disk.tracks[trackIndex] = sectors
    }

    return disk
  }

  /// Parse every disk image in a D88 file, which may hold several back to
  /// back. A single-image file gives a one-element array; data that is not
  /// D88 gives an empty one.
  public static func parseAll(data: [UInt8]) -> [D88Disk] {
    var disks: [D88Disk] = []
    var offset = 0
    while offset + 688 <= data.count {
      // Some files carry non-D88 bytes after the last image (ザナドゥSR has
      // about 240 KB of item-name text after disk E). Only the first image is
      // parsed leniently; anything after it must have a well-formed header.
      if offset > 0 && !hasPlausibleHeader(data, at: offset) { break }
      let slice = Array(data[offset...])
      guard let disk = parse(data: slice) else { break }
      disks.append(disk)
      let diskSize = Int(readUInt32LE(data, offset: offset + 0x1C))
      if diskSize == 0 || diskSize > data.count - offset { break }
      offset += diskSize
    }
    return disks
  }

  // MARK: - Sector Access

  /// The first sector on `track` whose ID field matches C/H/R.
  public func findSector(track: Int, c: UInt8, h: UInt8, r: UInt8) -> Sector? {
    guard track >= 0 && track < tracks.count else { return nil }
    return tracks[track].first { $0.c == c && $0.h == h && $0.r == r }
  }

  /// The sector on `track` matching C/H/R/N, falling back to C/H/R alone.
  /// For tracks that repeat an R with different sizes, e.g. mixed 256- and
  /// 512-byte sectors on track 0.
  public func findSector(track: Int, c: UInt8, h: UInt8, r: UInt8, n: UInt8) -> Sector? {
    guard track >= 0 && track < tracks.count else { return nil }
    // Prefer exact N match; fall back to C/H/R-only if no N match exists
    if let exact = tracks[track].first(where: { $0.c == c && $0.h == h && $0.r == r && $0.n == n }) {
      return exact
    }
    return tracks[track].first { $0.c == c && $0.h == h && $0.r == r }
  }

  /// The data of the first sector on `track` matching C/H/R.
  public func readSector(track: Int, c: UInt8, h: UInt8, r: UInt8) -> [UInt8]? {
    return findSector(track: track, c: c, h: h, r: r)?.data
  }

  /// Replace the data of the first sector on `track` matching C/H/R. Returns
  /// false if the disk is write-protected or there is no such sector.
  ///
  /// A sector without a data field gets one, which clears the status that
  /// recorded why it could not be read.
  public mutating func writeSector(track: Int, c: UInt8, h: UInt8, r: UInt8, data: [UInt8]) -> Bool {
    guard !writeProtected else { return false }
    guard track >= 0 && track < tracks.count else { return false }

    if let idx = tracks[track].firstIndex(where: { $0.c == c && $0.h == h && $0.r == r }) {
      if !tracks[track][idx].hasDataField && !data.isEmpty {
        tracks[track][idx].status = 0
      }
      tracks[track][idx].data = data
      dirty = true
      return true
    }
    return false
  }

  /// Replace a track with freshly formatted sectors, each filled with
  /// `fillByte`. Returns false if the disk is write-protected or `track` is
  /// outside the track table.
  public mutating func formatTrack(
    track: Int,
    sectorIDs: [(c: UInt8, h: UInt8, r: UInt8, n: UInt8)],
    fillByte: UInt8
  ) -> Bool {
    guard !writeProtected else { return false }
    guard track >= 0 && track < tracks.count else { return false }

    let sectorCount = UInt16(min(sectorIDs.count, Int(UInt16.max)))
    tracks[track] = sectorIDs.map { id in
      var sector = Sector()
      sector.c = id.c
      sector.h = id.h
      sector.r = id.r
      sector.n = id.n
      sector.sectorCount = sectorCount
      sector.density = 0x00
      sector.deleted = false
      sector.status = 0
      let sizeCode = min(Int(id.n), 7)
      sector.data = Array(repeating: fillByte, count: 128 << sizeCode)
      return sector
    }
    dirty = true
    return true
  }

  // MARK: - Serialization

  /// The disk as a D88 file image. Never nil at present; the optional leaves
  /// room for images that cannot be written back.
  public func serialize() -> [UInt8]? {
    var output: [UInt8] = []

    // Header: name (17 bytes, Shift-JIS)
    var nameBytes = Array((name.data(using: .shiftJIS) ?? Data(name.utf8)).prefix(16))
    while nameBytes.count < 17 { nameBytes.append(0) }
    output.append(contentsOf: nameBytes)

    // Reserved (9 bytes)
    output.append(contentsOf: Array(repeating: UInt8(0), count: 9))

    // Write protect
    output.append(writeProtected ? 0x10 : 0x00)

    // Disk type
    output.append(diskType.rawValue)

    // Disk size placeholder (4 bytes) — will be filled later
    let diskSizeOffset = output.count
    output.append(contentsOf: [0, 0, 0, 0])

    // Track offset table (164 x 4 bytes)
    let trackTableOffset = output.count
    output.append(contentsOf: Array(repeating: UInt8(0), count: Self.maxTracks * 4))

    // Write track data
    for trackIndex in 0..<Self.maxTracks {
      if tracks[trackIndex].isEmpty {
        continue
      }

      // Record track offset
      let currentOffset = UInt32(output.count)
      writeUInt32LE(&output, offset: trackTableOffset + trackIndex * 4, value: currentOffset)

      // Write sectors
      for sector in tracks[trackIndex] {
        output.append(sector.c)
        output.append(sector.h)
        output.append(sector.r)
        output.append(sector.n)
        appendUInt16LE(&output, value: sector.sectorCount)
        output.append(sector.density)
        output.append(sector.deleted ? 0x10 : 0x00)
        output.append(sector.status)
        // Reserved (5 bytes)
        output.append(contentsOf: Array(repeating: UInt8(0), count: 5))
        appendUInt16LE(&output, value: UInt16(sector.data.count))
        output.append(contentsOf: sector.data)
      }
    }

    // Fill disk size
    writeUInt32LE(&output, offset: diskSizeOffset, value: UInt32(output.count))

    return output
  }

  // MARK: - Helpers

  /// Whether the 688-byte header at `offset` looks like a D88 header: the
  /// media type is one the format defines (2D, 2DD, 2HD, 1D, 1DD) and the
  /// declared size covers at least the header. The write-protect byte is not
  /// checked: real images carry values other than 0x00 and 0x10 there
  /// (銀河英雄伝説２ has 0x01).
  private static func hasPlausibleHeader(_ data: [UInt8], at offset: Int) -> Bool {
    let mediaType = data[offset + 0x1B]
    let declaredSize = readUInt32LE(data, offset: offset + 0x1C)
    return [0x00, 0x10, 0x20, 0x30, 0x40].contains(mediaType)
      && declaredSize >= 688
  }

  private static func readUInt16LE(_ data: [UInt8], offset: Int) -> UInt16 {
    return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
  }

  private static func readUInt32LE(_ data: [UInt8], offset: Int) -> UInt32 {
    return UInt32(data[offset])
      | (UInt32(data[offset + 1]) << 8)
      | (UInt32(data[offset + 2]) << 16)
      | (UInt32(data[offset + 3]) << 24)
  }

  private func appendUInt16LE(_ data: inout [UInt8], value: UInt16) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8(value >> 8))
  }

  private func writeUInt32LE(_ data: inout [UInt8], offset: Int, value: UInt32) {
    data[offset]     = UInt8(value & 0xFF)
    data[offset + 1] = UInt8((value >> 8) & 0xFF)
    data[offset + 2] = UInt8((value >> 16) & 0xFF)
    data[offset + 3] = UInt8((value >> 24) & 0xFF)
  }

  private static func findNextTrackOffset(trackOffsets: [UInt32], currentIndex: Int, diskSize: Int) -> Int {
    var minNext = diskSize
    let currentOffset = Int(trackOffsets[currentIndex])
    for i in 0..<trackOffsets.count {
      let off = Int(trackOffsets[i])
      if off > currentOffset && off < minNext {
        minNext = off
      }
    }
    return minNext
  }
}
