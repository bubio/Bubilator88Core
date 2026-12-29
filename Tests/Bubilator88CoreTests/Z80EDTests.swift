import Testing
@testable import Z80

/// Runs the ED-prefixed instructions and compares everything they can change:
/// all registers, the T-states, and the writes to memory and I/O.
///
/// A repeating instruction gets the flags of its single form on every
/// iteration, as in the emulators the core was audited against.
@Suite("Z80 ED instructions against a reference")
struct Z80EDTests {

  // MARK: - Harness

  struct Registers: Equatable {
    var a, f, i, r, im: UInt8
    var bc, de, hl, ix, iy, sp, pc, af2, bc2, de2, hl2: UInt16
    var iff1, iff2: Bool

    init(_ cpu: Z80) {
      (a, f, i, r, im) = (cpu.a, cpu.f, cpu.i, cpu.r, cpu.im)
      (bc, de, hl, ix, iy) = (cpu.bc, cpu.de, cpu.hl, cpu.ix, cpu.iy)
      (sp, pc) = (cpu.sp, cpu.pc)
      (af2, bc2, de2, hl2) = (cpu.af2, cpu.bc2, cpu.de2, cpu.hl2)
      (iff1, iff2) = (cpu.iff1, cpu.iff2)
    }
  }

  struct Write: Equatable {
    var address: UInt16
    var value: UInt8
  }

  /// One CPU, the state it should reach, and the differences found so far.
  final class Rig {
    static let origin: UInt16 = 0x4000

    let cpu = Z80()
    let bus = TestBus()
    private var opcode: UInt8 = 0
    private var operandCount: UInt16 = 0
    private(set) var differences: [String] = []

    /// Every register gets a value of its own, so that reading or writing the
    /// wrong one shows.
    func prepare(_ opcode: UInt8, _ operands: [UInt8] = [], f: UInt8 = 0) {
      cpu.af = 0x1200 | UInt16(f)
      (cpu.bc, cpu.de, cpu.hl) = (0x3456, 0x789A, 0x9CDE)
      (cpu.af2, cpu.bc2, cpu.de2, cpu.hl2) = (0x1122, 0x3344, 0x5566, 0x7788)
      (cpu.ix, cpu.iy, cpu.sp, cpu.pc) = (0xA1B2, 0xC3D4, 0x6E5F, Self.origin)
      (cpu.i, cpu.r, cpu.im) = (0xE7, 0x91, 1)
      (cpu.iff1, cpu.iff2) = (false, false)
      self.opcode = opcode
      operandCount = UInt16(operands.count)
      bus.load(at: Self.origin, data: [0xED, opcode] + operands)
      bus.clearLogs()
    }

    /// Runs the prepared instruction. `change` turns the registers before it
    /// into the ones expected after it; the opcode fetches are already in.
    func expect(
      tStates: Int, memory: [Write] = [], io: [Write] = [], _ change: (inout Registers) -> Void
    ) {
      var expected = Registers(cpu)
      expected.pc += 2 + operandCount
      expected.r = Z80EDTests.refreshed(expected.r)
      change(&expected)
      let start = Registers(cpu)

      let elapsed = cpu.step(bus: bus)

      let got = Registers(cpu)
      let memoryWrites = bus.memWriteLog.map { Write(address: $0.addr, value: $0.value) }
      let ioWrites = bus.ioWriteLog.map { Write(address: $0.port, value: $0.value) }
      if got != expected || elapsed != tStates || memoryWrites != memory || ioWrites != io {
        differences.append(
          """
          ED \(String(opcode, radix: 16)) from \(start):
          got \(got) in \(elapsed)T, memory \(memoryWrites), I/O \(ioWrites);
          expected \(expected) in \(tStates)T, memory \(memory), I/O \(io)
          """)
      }
    }

    func check(sourceLocation: SourceLocation = #_sourceLocation) {
      #expect(
        differences.isEmpty, "\(differences.count) differences, first: \(differences.first ?? "")",
        sourceLocation: sourceLocation)
    }
  }

  static let clearAndFull: [UInt8] = [0x00, 0xFF]

  /// R after the two opcode fetches: it counts in its low seven bits only.
  static func refreshed(_ r: UInt8) -> UInt8 { r / 0x80 * 0x80 + (r % 0x80 + 2) % 0x80 }

  static func carry(_ f: UInt8) -> Bool { f % 2 == 1 }

  /// S, Z, P/V, F5 and F3 of a value, with H and N clear and C as it was.
  static func logicalKeepingCarry(_ value: UInt8, _ f: UInt8) -> UInt8 {
    Z80Reference.logical(Int(value), half: false).f + (carry(f) ? 1 : 0)
  }

  // MARK: - IN r,(C) and OUT (C),r

  @Test("IN r,(C) reads port BC into the register and sets the flags")
  func inputFromC() {
    let targets: [(UInt8, (inout Registers, UInt8) -> Void)] = [
      (0x40, { $0.bc = $0.bc % 0x100 + UInt16($1) * 0x100 }),
      (0x48, { $0.bc = $0.bc / 0x100 * 0x100 + UInt16($1) }),
      (0x50, { $0.de = $0.de % 0x100 + UInt16($1) * 0x100 }),
      (0x58, { $0.de = $0.de / 0x100 * 0x100 + UInt16($1) }),
      (0x60, { $0.hl = $0.hl % 0x100 + UInt16($1) * 0x100 }),
      (0x68, { $0.hl = $0.hl / 0x100 * 0x100 + UInt16($1) }),
      (0x70, { _, _ in }),
      (0x78, { $0.a = $1 }),
    ]
    let rig = Rig()
    for (opcode, assign) in targets {
      for f in Self.clearAndFull {
        for value in UInt8.min...UInt8.max {
          rig.prepare(opcode, f: f)
          rig.bus.ioPorts[0x56] = value
          rig.expect(tStates: 12) {
            assign(&$0, value)
            $0.f = Self.logicalKeepingCarry(value, f)
          }
          #expect(rig.bus.ioReadLog.map(\.port) == [0x3456])
        }
      }
    }
    rig.check()
  }

  @Test("OUT (C),r writes the register to port BC and changes nothing else")
  func outputToC() {
    let sources: [(UInt8, UInt8)] = [
      (0x41, 0x34), (0x49, 0x56), (0x51, 0x78), (0x59, 0x9A), (0x61, 0x9C), (0x69, 0xDE),
      (0x71, 0x00), (0x79, 0x12),
    ]
    let rig = Rig()
    for (opcode, value) in sources {
      rig.prepare(opcode, f: 0xFF)
      rig.expect(tStates: 12, io: [Write(address: 0x3456, value: value)]) { _ in }
    }
    rig.check()
  }

  // MARK: - 16-bit arithmetic

  static func signed(_ word: Int) -> Int { word < 0x8000 ? word : word - 0x10000 }

  static func hlFlags(
    _ result: Int, half: Bool, signedResult: Int, subtract: Bool, carry: Bool
  ) -> UInt8 {
    Z80Reference.flags(
      sign: result >= 0x8000, zero: result == 0, half: half,
      parityOrOverflow: signedResult < -0x8000 || signedResult > 0x7FFF, subtract: subtract,
      carry: carry, copied: result / 0x100)
  }

  static func adc(_ hl: Int, _ value: Int, _ carry: Int) -> Z80Reference.Outcome {
    let sum = hl + value + carry
    let result = sum % 0x10000
    return Z80Reference.Outcome(
      value: result,
      f: hlFlags(
        result, half: hl % 0x1000 + value % 0x1000 + carry >= 0x1000,
        signedResult: signed(hl) + signed(value) + carry, subtract: false, carry: sum >= 0x10000))
  }

  static func sbc(_ hl: Int, _ value: Int, _ carry: Int) -> Z80Reference.Outcome {
    let difference = hl - value - carry
    let result = (difference + 0x20000) % 0x10000
    return Z80Reference.Outcome(
      value: result,
      f: hlFlags(
        result, half: hl % 0x1000 < value % 0x1000 + carry,
        signedResult: signed(hl) - signed(value) - carry, subtract: true, carry: difference < 0))
  }

  /// Every pair of high bytes, with low bytes that do and do not carry or
  /// borrow, and that stop one short of it.
  @Test("ADC HL and SBC HL over every pair of high bytes")
  func wordArithmetic() {
    let cpu = Z80()
    var differences: [String] = []
    for f in Self.clearAndFull {
      let carry = Self.carry(f) ? 1 : 0
      for (hlLow, valueLow) in [(0x00, 0x00), (0xFF, 0x00), (0xFF, 0x01), (0x00, 0x01)] {
        for hlHigh in 0..<0x100 {
          for valueHigh in 0..<0x100 {
            let hl = hlHigh * 0x100 + hlLow
            let value = valueHigh * 0x100 + valueLow
            for subtract in [false, true] {
              cpu.hl = UInt16(hl)
              cpu.f = f
              if subtract { cpu.sbcHL(UInt16(value)) } else { cpu.adcHL(UInt16(value)) }
              let got = Z80Reference.Outcome(value: Int(cpu.hl), f: cpu.f)
              let expected = subtract ? Self.sbc(hl, value, carry) : Self.adc(hl, value, carry)
              if got != expected {
                differences.append(
                  "HL=\(hl) value=\(value) carry=\(carry) subtract=\(subtract): "
                    + "got \(got), expected \(expected)")
              }
            }
          }
        }
      }
    }
    #expect(
      differences.isEmpty, "\(differences.count) differences, first: \(differences.first ?? "")")
  }

  @Test("Each ADC HL,rr and SBC HL,rr takes its own register pair")
  func wordArithmeticOperands() {
    let operands: [(adc: UInt8, sbc: UInt8, value: Int)] = [
      (0x4A, 0x42, 0x3456), (0x5A, 0x52, 0x789A), (0x6A, 0x62, 0x9CDE), (0x7A, 0x72, 0x6E5F),
    ]
    let rig = Rig()
    for (adcOpcode, sbcOpcode, value) in operands {
      for f in Self.clearAndFull {
        let carry = Self.carry(f) ? 1 : 0
        for (opcode, outcome) in [
          (adcOpcode, Self.adc(0x9CDE, value, carry)), (sbcOpcode, Self.sbc(0x9CDE, value, carry)),
        ] {
          rig.prepare(opcode, f: f)
          rig.expect(tStates: 15) {
            $0.hl = UInt16(outcome.value)
            $0.f = outcome.f
          }
        }
      }
    }
    rig.check()
  }

  // MARK: - 16-bit loads

  @Test("LD (nn),rr stores the low byte first", arguments: [UInt16(0x8000), 0xFFFF])
  func storeWord(address: UInt16) {
    let rig = Rig()
    for (opcode, low, high) in [
      (UInt8(0x43), UInt8(0x56), UInt8(0x34)), (0x53, 0x9A, 0x78), (0x63, 0xDE, 0x9C),
      (0x73, 0x5F, 0x6E),
    ] {
      rig.prepare(opcode, [UInt8(address % 0x100), UInt8(address / 0x100)], f: 0xFF)
      rig.expect(
        tStates: 20,
        memory: [Write(address: address, value: low), Write(address: address &+ 1, value: high)]
      ) { _ in }
    }
    rig.check()
  }

  @Test("LD rr,(nn) loads the low byte first", arguments: [UInt16(0x8000), 0xFFFF])
  func loadWord(address: UInt16) {
    let targets: [(UInt8, WritableKeyPath<Registers, UInt16>)] = [
      (0x4B, \.bc), (0x5B, \.de), (0x6B, \.hl), (0x7B, \.sp),
    ]
    let rig = Rig()
    rig.bus.memory[Int(address)] = 0xC5
    rig.bus.memory[Int(address &+ 1)] = 0x2B
    for (opcode, target) in targets {
      rig.prepare(opcode, [UInt8(address % 0x100), UInt8(address / 0x100)], f: 0xFF)
      rig.expect(tStates: 20) { $0[keyPath: target] = 0x2BC5 }
    }
    rig.check()
  }

  // MARK: - NEG, returns, interrupt modes, I and R

  @Test("NEG subtracts A from zero, through all its opcodes")
  func negate() {
    let rig = Rig()
    for opcode: UInt8 in [0x44, 0x4C, 0x54, 0x5C, 0x64, 0x6C, 0x74, 0x7C] {
      for a in UInt8.min...UInt8.max {
        rig.prepare(opcode, f: a % 2 == 0 ? 0xFF : 0x00)
        rig.cpu.a = a
        let outcome = Z80Reference.subtracted(0, Int(a), carry: 0)
        rig.expect(tStates: 8) {
          $0.a = UInt8(outcome.value)
          $0.f = outcome.f
        }
      }
    }
    rig.check()
  }

  @Test("RETN and RETI pop PC and copy IFF2 to IFF1", arguments: [false, true])
  func returnFromInterrupt(iff2: Bool) {
    let rig = Rig()
    rig.bus.memory[0x6E5F] = 0x21
    rig.bus.memory[0x6E60] = 0x43
    for opcode: UInt8 in [0x45, 0x55, 0x65, 0x75, 0x4D, 0x5D, 0x6D, 0x7D] {
      rig.prepare(opcode, f: 0xFF)
      (rig.cpu.iff1, rig.cpu.iff2) = (!iff2, iff2)
      rig.expect(tStates: 14) {
        $0.pc = 0x4321
        $0.sp = 0x6E61
        $0.iff1 = iff2
      }
    }
    rig.check()
  }

  @Test("IM selects the interrupt mode, through all its opcodes")
  func interruptMode() {
    let modes: [(UInt8, UInt8)] = [
      (0x46, 0), (0x4E, 0), (0x66, 0), (0x6E, 0), (0x56, 1), (0x76, 1), (0x5E, 2), (0x7E, 2),
    ]
    let rig = Rig()
    for (opcode, mode) in modes {
      rig.prepare(opcode, f: 0xFF)
      rig.cpu.im = mode == 0 ? 2 : 0
      rig.expect(tStates: 8) { $0.im = mode }
    }
    rig.check()
  }

  @Test("LD I,A, LD R,A, LD A,I and LD A,R")
  func interruptAndRefreshRegisters() {
    let rig = Rig()
    for value in UInt8.min...UInt8.max {
      for f in Self.clearAndFull {
        rig.prepare(0x47, f: f)
        rig.cpu.a = value
        rig.expect(tStates: 9) { $0.i = value }

        rig.prepare(0x4F, f: f)
        rig.cpu.a = value
        rig.expect(tStates: 9) { $0.r = value }

        for iff2 in [false, true] {
          // P/V is IFF2 here, not parity.
          func loaded(_ value: UInt8) -> UInt8 {
            Z80Reference.flags(
              sign: value >= 0x80, zero: value == 0, half: false, parityOrOverflow: iff2,
              subtract: false, carry: Self.carry(f), copied: Int(value))
          }

          rig.prepare(0x57, f: f)
          rig.cpu.i = value
          rig.cpu.iff2 = iff2
          rig.expect(tStates: 9) {
            $0.a = value
            $0.f = loaded(value)
          }

          // R has counted both opcode fetches by the time it is read.
          rig.prepare(0x5F, f: f)
          rig.cpu.r = value
          rig.cpu.iff2 = iff2
          rig.expect(tStates: 9) {
            $0.a = Self.refreshed(value)
            $0.f = loaded(Self.refreshed(value))
          }
        }
      }
    }
    rig.check()
  }

  // MARK: - RRD and RLD

  @Test("RRD and RLD rotate the digits of A and (HL)")
  func digitRotates() {
    let rig = Rig()
    for a in UInt8.min...UInt8.max {
      for memory in stride(from: UInt8(0), through: 0xFF, by: 5) {
        let f: UInt8 = memory % 2 == 0 ? 0xFF : 0x00
        let (aHigh, aLow) = (a / 16 * 16, a % 16)
        let (memoryHigh, memoryLow) = (memory / 16, memory % 16)
        for (opcode, newA, newMemory) in [
          (UInt8(0x67), aHigh + memoryLow, aLow * 16 + memoryHigh),
          (0x6F, aHigh + memoryHigh, memoryLow * 16 + aLow),
        ] {
          rig.prepare(opcode, f: f)
          rig.cpu.a = a
          rig.bus.memory[0x9CDE] = memory
          rig.expect(tStates: 18, memory: [Write(address: 0x9CDE, value: newMemory)]) {
            $0.a = newA
            $0.f = Self.logicalKeepingCarry(newA, f)
          }
        }
      }
    }
    rig.check()
  }

  // MARK: - Block instructions

  struct BlockForm {
    var opcode: UInt8
    var step: Int
    var repeats: Bool

    func moved(_ address: UInt16) -> UInt16 {
      UInt16((Int(address) + step + 0x10000) % 0x10000)
    }
  }

  static func forms(increment: UInt8, decrement: UInt8) -> [BlockForm] {
    [
      BlockForm(opcode: increment, step: 1, repeats: false),
      BlockForm(opcode: increment + 0x10, step: 1, repeats: true),
      BlockForm(opcode: decrement, step: -1, repeats: false),
      BlockForm(opcode: decrement + 0x10, step: -1, repeats: true),
    ]
  }

  /// Counters that end now, end next time, borrow from the high byte, and wrap.
  static let counters: [UInt16] = [0x0001, 0x0002, 0x0100, 0x0000]

  /// Bit 1 of the byte goes to F5 and bit 3 to F3 in the block transfers and
  /// searches, unlike everywhere else.
  static func copiedFromBlock(_ byte: Int) -> Int {
    byte / 2 % 2 * 0x20 + byte / 8 % 2 * 0x08
  }

  @Test("LDI, LDIR, LDD and LDDR")
  func blockTransfers() {
    let rig = Rig()
    for form in Self.forms(increment: 0xA0, decrement: 0xA8) {
      for (a, f) in [(UInt8(0x00), UInt8(0x00)), (0x93, 0xFF)] {
        for counter in Self.counters {
          for value in UInt8.min...UInt8.max {
            rig.prepare(form.opcode, f: f)
            rig.cpu.a = a
            rig.cpu.bc = counter
            rig.bus.memory[0x9CDE] = value
            let again = form.repeats && counter != 1
            rig.expect(
              tStates: again ? 21 : 16, memory: [Write(address: 0x789A, value: value)]
            ) {
              $0.hl = form.moved($0.hl)
              $0.de = form.moved($0.de)
              $0.bc = counter &- 1
              if again { $0.pc = Rig.origin }
              $0.f = Z80Reference.flags(
                sign: f != 0, zero: f != 0, half: false, parityOrOverflow: counter != 1,
                subtract: false, carry: f != 0,
                copied: Self.copiedFromBlock((Int(a) + Int(value)) % 0x100))
            }
          }
        }
      }
    }
    rig.check()
  }

  @Test("CPI, CPIR, CPD and CPDR")
  func blockSearches() {
    let rig = Rig()
    for form in Self.forms(increment: 0xA1, decrement: 0xA9) {
      for (a, f) in [(UInt8(0x00), UInt8(0x00)), (0x0F, 0xFF), (0x35, 0x00), (0x80, 0xFF)] {
        for counter in Self.counters {
          for value in UInt8.min...UInt8.max {
            rig.prepare(form.opcode, f: f)
            rig.cpu.a = a
            rig.cpu.bc = counter
            rig.bus.memory[0x9CDE] = value
            let result = (Int(a) - Int(value) + 0x100) % 0x100
            let half = a % 16 < value % 16
            let again = form.repeats && counter != 1 && a != value
            rig.expect(tStates: again ? 21 : 16) {
              $0.hl = form.moved($0.hl)
              $0.bc = counter &- 1
              if again { $0.pc = Rig.origin }
              $0.f = Z80Reference.flags(
                sign: result >= 0x80, zero: result == 0, half: half,
                parityOrOverflow: counter != 1, subtract: true, carry: f != 0,
                copied: Self.copiedFromBlock((result - (half ? 1 : 0) + 0x100) % 0x100))
            }
          }
        }
      }
    }
    rig.check()
  }

  /// The flags of the block I/O instructions: S, Z, F5 and F3 from B, N from
  /// bit 7 of the byte, and the rest from the byte added to C or L.
  static func blockIOFlags(b: Int, value: UInt8, addend: Int) -> UInt8 {
    let sum = Int(value) + addend
    let parity = Z80Reference.logical((sum % 8) ^ b, half: false).f / 0x04 % 2 == 1
    return Z80Reference.flags(
      sign: b >= 0x80, zero: b == 0, half: sum >= 0x100, parityOrOverflow: parity,
      subtract: value >= 0x80, carry: sum >= 0x100, copied: b)
  }

  static let blockIOCounts: [Int] = [0x01, 0x02, 0x00, 0x2A, 0x81]

  @Test("INI, INIR, IND and INDR")
  func blockInputs() {
    let rig = Rig()
    for form in Self.forms(increment: 0xA2, decrement: 0xAA) {
      for count in Self.blockIOCounts {
        for port in [0x00, 0x01, 0x7E, 0xFF] {
          for value in UInt8.min...UInt8.max {
            rig.prepare(form.opcode, f: value % 2 == 0 ? 0xFF : 0x00)
            let bc = UInt16(count * 0x100 + port)
            rig.cpu.bc = bc
            rig.bus.ioPorts[port] = value
            let left = (count + 0xFF) % 0x100
            let again = form.repeats && left != 0
            rig.expect(
              tStates: again ? 21 : 16, memory: [Write(address: 0x9CDE, value: value)]
            ) {
              $0.hl = form.moved($0.hl)
              $0.bc = UInt16(left * 0x100 + port)
              if again { $0.pc = Rig.origin }
              $0.f = Self.blockIOFlags(
                b: left, value: value, addend: (port + form.step + 0x100) % 0x100)
            }
            #expect(rig.bus.ioReadLog.map(\.port) == [bc])
          }
        }
      }
    }
    rig.check()
  }

  @Test("OUTI, OTIR, OUTD and OTDR write to the port with B already counted down")
  func blockOutputs() {
    let rig = Rig()
    for form in Self.forms(increment: 0xA3, decrement: 0xAB) {
      for count in Self.blockIOCounts {
        for address in [UInt16(0x9C00), 0x9C01, 0x9C7E, 0x9CFF] {
          for value in UInt8.min...UInt8.max {
            rig.prepare(form.opcode, f: value % 2 == 0 ? 0xFF : 0x00)
            rig.cpu.bc = UInt16(count * 0x100 + 0x56)
            rig.cpu.hl = address
            rig.bus.memory[Int(address)] = value
            let left = (count + 0xFF) % 0x100
            let bc = UInt16(left * 0x100 + 0x56)
            let again = form.repeats && left != 0
            rig.expect(tStates: again ? 21 : 16, io: [Write(address: bc, value: value)]) {
              $0.hl = form.moved(address)
              $0.bc = bc
              if again { $0.pc = Rig.origin }
              $0.f = Self.blockIOFlags(
                b: left, value: value, addend: Int(form.moved(address)) % 0x100)
            }
          }
        }
      }
    }
    rig.check()
  }

  // MARK: - Undefined opcodes

  @Test("ED 08 is EX AF,AF', and the other undefined opcodes do nothing")
  func undefinedOpcodes() {
    let rig = Rig()
    rig.prepare(0x08, f: 0xFF)
    rig.expect(tStates: 8) {
      ($0.a, $0.f) = (0x11, 0x22)
      $0.af2 = 0x12FF
    }
    let block: Set<UInt8> = [
      0xA0, 0xA1, 0xA2, 0xA3, 0xA8, 0xA9, 0xAA, 0xAB, 0xB0, 0xB1, 0xB2, 0xB3, 0xB8, 0xB9, 0xBA, 0xBB,
    ]
    for opcode in UInt8.min...UInt8.max {
      let defined = (0x40...0x7F).contains(opcode) && opcode != 0x77 && opcode != 0x7F
      if defined || block.contains(opcode) || opcode == 0x08 { continue }
      rig.prepare(opcode, f: 0xFF)
      rig.expect(tStates: 8) { _ in }
    }
    rig.check()
  }
}
