/// Intel 8253 programmable interval timer, as the PCG-8800 uses it: three
/// counters whose outputs drive the speaker.
///
/// Nothing in the PC-8801 reads the PCG's counters back (ports 0x0C-0x0E
/// read the keyboard), so this model only tracks each output's level. It is
/// clocked by the caller: `advance(channel:ticks:)` runs a counter for that
/// many input clocks and returns how many of them its output was high, which
/// is what an audio sample needs.
///
/// Modes follow the Intel 8253 data sheet. Modes 1 and 5 start on a GATE
/// rising edge; how the PCG-8800 wires GATE is not documented, so those modes
/// never trigger here.
/// TODO: confirm the PCG-8800's GATE wiring and model modes 1 and 5.
package final class I8253 {

  private struct Counter {
    /// Mode 0-5. Modes 6 and 7 alias 2 and 3 on the control word.
    var mode: UInt8 = 0
    /// RL1-RL0: 1 = LSB only, 2 = MSB only, 3 = LSB then MSB.
    var access: UInt8 = 3
    var bcd = false
    /// With `access` 3, the next write is the MSB.
    var expectMSB = false
    var lsb: UInt8 = 0

    /// The count in use, in clocks (a written 0 means 65536, or 10000 in BCD).
    var count = 0x10000
    /// A count written while a periodic mode runs: it takes effect at the
    /// next output transition.
    var pendingCount: Int?

    var output = false
    /// Counting toward the next output transition.
    var running = false
    /// Clocks until that transition.
    var remaining = 0
  }

  private var counters = [Counter](repeating: Counter(), count: 3)

  package init() {}

  /// Power-on state: every counter idle with its output low.
  package func reset() {
    counters = [Counter](repeating: Counter(), count: 3)
  }

  // MARK: - Writes

  /// A write to the control word port (SC1-0, RL1-0, M2-0, BCD).
  package func writeControl(_ value: UInt8) {
    let channel = Int(value >> 6)
    guard channel < 3 else { return }  // SC = 11 is illegal on the 8253
    let access = (value >> 4) & 0x03
    // RL = 00 latches the count for a read; nothing reads it here.
    guard access != 0 else { return }
    var c = Counter()
    c.access = access
    c.mode = (value >> 1) & 0x07
    if c.mode >= 6 { c.mode -= 4 }
    c.bcd = (value & 0x01) != 0
    // Setting a mode puts mode 0's output low and every other mode's high,
    // and stops the counter until a count is written.
    c.output = c.mode != 0
    counters[channel] = c
  }

  /// A write to counter `channel`'s data port.
  package func writeCounter(_ channel: Int, _ value: UInt8) {
    guard channel < 3 else { return }
    var c = counters[channel]
    let raw: Int
    switch c.access {
    case 1:
      raw = Int(value)
    case 2:
      raw = Int(value) << 8
    default:
      guard c.expectMSB else {
        c.lsb = value
        c.expectMSB = true
        // Mode 0: writing the first byte stops the count in progress.
        if c.mode == 0 { c.running = false }
        counters[channel] = c
        return
      }
      c.expectMSB = false
      raw = Int(c.lsb) | (Int(value) << 8)
    }
    load(&c, count: Self.clocks(raw, bcd: c.bcd))
    counters[channel] = c
  }

  private static func clocks(_ raw: Int, bcd: Bool) -> Int {
    guard bcd else { return raw == 0 ? 0x10000 : raw }
    let decimal = (raw >> 12 & 0xF) * 1000 + (raw >> 8 & 0xF) * 100
      + (raw >> 4 & 0xF) * 10 + (raw & 0xF)
    return decimal == 0 ? 10000 : decimal
  }

  private func load(_ c: inout Counter, count: Int) {
    switch c.mode {
    case 0:
      // Output low; it goes high N+1 clocks after the count is written.
      c.count = count
      c.output = false
      c.running = true
      c.remaining = count + 1
    case 4:
      // Output high; it strobes low for a clock N+1 clocks after the write.
      c.count = count
      c.output = true
      c.running = true
      c.remaining = count + 1
    case 2, 3:
      if c.running {
        c.pendingCount = count
      } else {
        c.count = count
        c.output = true
        c.running = true
        c.remaining = highClocks(c)
      }
    default:
      // Modes 1 and 5 wait for a GATE trigger that never comes (see above).
      c.count = count
    }
  }

  // MARK: - Clocking

  /// Clocks the output stays high at the start of a period in a periodic mode.
  private func highClocks(_ c: Counter) -> Int {
    // Mode 3: (N+1)/2 high and (N-1)/2 low, so an odd count is high one
    // clock longer. Mode 2: high for N-1, low for one. Counts of 1 are
    // illegal in both; keep every phase at least a clock long.
    c.mode == 3 ? max(1, (c.count + 1) / 2) : max(1, c.count - 1)
  }

  private func lowClocks(_ c: Counter) -> Int {
    c.mode == 3 ? max(1, c.count / 2) : 1
  }

  /// Run counter `channel` for `ticks` input clocks. Returns how many of
  /// those clocks its output was high.
  package func advance(channel: Int, ticks: Int) -> Int {
    var c = counters[channel]
    var left = ticks
    var high = 0
    while left > 0 {
      guard c.running else {
        if c.output { high += left }
        break
      }
      let step = min(left, c.remaining)
      if c.output { high += step }
      c.remaining -= step
      left -= step
      if c.remaining == 0 { transition(&c) }
    }
    counters[channel] = c
    return high
  }

  private func transition(_ c: inout Counter) {
    switch c.mode {
    case 0:
      c.output = true
      c.running = false
    case 4:
      if c.output {
        c.output = false
        c.remaining = 1
      } else {
        c.output = true
        c.running = false
      }
    default:  // 2, 3
      if let next = c.pendingCount {
        c.count = next
        c.pendingCount = nil
      }
      c.output.toggle()
      c.remaining = c.output ? highClocks(c) : lowClocks(c)
    }
  }

  // MARK: - Save State

  package func serializeState() -> [UInt8] {
    var buf: [UInt8] = [1]  // layout version
    for c in counters {
      buf.append(c.mode)
      buf.append(c.access)
      buf.append(c.bcd ? 1 : 0)
      buf.append(c.expectMSB ? 1 : 0)
      buf.append(c.lsb)
      Self.appendU32(&buf, UInt32(c.count))
      Self.appendU32(&buf, c.pendingCount.map { UInt32($0) } ?? UInt32.max)
      buf.append(c.output ? 1 : 0)
      buf.append(c.running ? 1 : 0)
      Self.appendU32(&buf, UInt32(c.remaining))
    }
    return buf
  }

  /// Restore a `serializeState()` blob. Returns false, changing nothing, if
  /// it is not one.
  package func deserializeState(_ data: [UInt8]) -> Bool {
    let perCounter = 5 + 4 + 4 + 2 + 4
    guard data.count == 1 + 3 * perCounter, data[0] == 1 else { return false }
    var restored: [Counter] = []
    var p = 1
    for _ in 0..<3 {
      var c = Counter()
      c.mode = data[p] % 6
      c.access = data[p + 1] & 0x03
      c.bcd = data[p + 2] != 0
      c.expectMSB = data[p + 3] != 0
      c.lsb = data[p + 4]
      p += 5
      c.count = max(1, Int(Self.readU32(data, &p)))
      let pending = Self.readU32(data, &p)
      c.pendingCount = pending == UInt32.max ? nil : max(1, Int(pending))
      c.output = data[p] != 0
      c.running = data[p + 1] != 0
      p += 2
      c.remaining = max(1, Int(Self.readU32(data, &p)))
      restored.append(c)
    }
    counters = restored
    return true
  }

  private static func appendU32(_ buf: inout [UInt8], _ v: UInt32) {
    for i in 0..<4 { buf.append(UInt8(truncatingIfNeeded: v >> (i * 8))) }
  }

  private static func readU32(_ data: [UInt8], _ p: inout Int) -> UInt32 {
    var v: UInt32 = 0
    for i in 0..<4 { v |= UInt32(data[p + i]) << (i * 8) }
    p += 4
    return v
  }
}
