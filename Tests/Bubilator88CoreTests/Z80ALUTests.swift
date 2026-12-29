import Testing
@testable import Z80

/// Compares the ALU with a reference over every operand.
///
/// The reference works from what each flag means (a sum above 255, a signed
/// result outside -128...127) and not from the bit expressions the ALU uses,
/// so the two cannot share a mistake. DAA has its own test in `Z80Tests`.
@Suite("Z80 ALU against a reference")
struct Z80ALUTests {

  // MARK: - Reference

  struct Outcome: Equatable, CustomStringConvertible {
    var value: Int
    var f: UInt8

    var description: String {
      "\(String(value, radix: 16)) F=\(String(f, radix: 16))"
    }
  }

  /// F from the meaning of each flag. `copied` is the byte that bits 5 and 3
  /// come from.
  static func flags(
    sign: Bool, zero: Bool, half: Bool, parityOrOverflow: Bool, subtract: Bool, carry: Bool,
    copied: Int
  ) -> UInt8 {
    var f = 0
    if sign { f += 0x80 }
    if zero { f += 0x40 }
    if copied / 0x20 % 2 == 1 { f += 0x20 }
    if half { f += 0x10 }
    if copied / 0x08 % 2 == 1 { f += 0x08 }
    if parityOrOverflow { f += 0x04 }
    if subtract { f += 0x02 }
    if carry { f += 0x01 }
    return UInt8(f)
  }

  static func signed(_ byte: Int) -> Int { byte < 0x80 ? byte : byte - 0x100 }

  static func overflows(_ result: Int) -> Bool { result < -128 || result > 127 }

  static func added(_ a: Int, _ value: Int, carry: Int) -> Outcome {
    let result = (a + value + carry) % 0x100
    return Outcome(
      value: result,
      f: flags(
        sign: result >= 0x80, zero: result == 0, half: a % 16 + value % 16 + carry >= 16,
        parityOrOverflow: overflows(signed(a) + signed(value) + carry), subtract: false,
        carry: a + value + carry >= 0x100, copied: result))
  }

  static func subtracted(_ a: Int, _ value: Int, carry: Int, copied: Int? = nil) -> Outcome {
    let result = (a - value - carry + 0x200) % 0x100
    return Outcome(
      value: result,
      f: flags(
        sign: result >= 0x80, zero: result == 0, half: a % 16 < value % 16 + carry,
        parityOrOverflow: overflows(signed(a) - signed(value) - carry), subtract: true,
        carry: a < value + carry, copied: copied ?? result))
  }

  static func logical(_ result: Int, half: Bool) -> Outcome {
    let ones = String(result, radix: 2).filter { $0 == "1" }.count
    return Outcome(
      value: result,
      f: flags(
        sign: result >= 0x80, zero: result == 0, half: half, parityOrOverflow: ones % 2 == 0,
        subtract: false, carry: false, copied: result))
  }

  // MARK: - 8-bit operations with an operand

  enum Operation: CaseIterable {
    case add, adc, sub, sbc, and, xor, or, cp

    func run(_ cpu: Z80, _ value: UInt8) {
      switch self {
      case .add: cpu.add8(value)
      case .adc: cpu.adc8(value)
      case .sub: cpu.sub8(value)
      case .sbc: cpu.sbc8(value)
      case .and: cpu.and8(value)
      case .xor: cpu.xor8(value)
      case .or: cpu.or8(value)
      case .cp: cpu.cp8(value)
      }
    }

    func reference(_ a: Int, _ value: Int, carry: Int) -> Outcome {
      switch self {
      case .add: return added(a, value, carry: 0)
      case .adc: return added(a, value, carry: carry)
      case .sub: return subtracted(a, value, carry: 0)
      case .sbc: return subtracted(a, value, carry: carry)
      case .and: return logical(a & value, half: true)
      case .xor: return logical(a ^ value, half: false)
      case .or: return logical(a | value, half: false)
      case .cp:
        // A is kept, and bits 5 and 3 come from the operand.
        return Outcome(value: a, f: subtracted(a, value, carry: 0, copied: value).f)
      }
    }
  }

  @Test("Every A and operand, from F clear and F full", arguments: Operation.allCases)
  func operandOperations(operation: Operation) {
    let cpu = Z80()
    var mismatches: [String] = []
    for f in [UInt8(0x00), 0xFF] {
      for a in 0..<0x100 {
        for value in 0..<0x100 {
          cpu.a = UInt8(a)
          cpu.f = f
          operation.run(cpu, UInt8(value))
          let got = Outcome(value: Int(cpu.a), f: cpu.f)
          let expected = operation.reference(a, value, carry: f == 0 ? 0 : 1)
          if got != expected {
            mismatches.append("A=\(a) operand=\(value) F=\(f): got \(got), expected \(expected)")
          }
        }
      }
    }
    #expect(mismatches.isEmpty, "\(mismatches.count) mismatches, first: \(mismatches.first ?? "")")
  }

  // MARK: - INC, DEC and the accumulator rotates

  enum UnaryOperation: CaseIterable {
    case inc, dec, rlca, rrca, rla, rra

    func run(_ cpu: Z80) {
      switch self {
      case .inc: cpu.a = cpu.inc8(cpu.a)
      case .dec: cpu.a = cpu.dec8(cpu.a)
      case .rlca: cpu.rlca()
      case .rrca: cpu.rrca()
      case .rla: cpu.rla()
      case .rra: cpu.rra()
      }
    }

    func reference(_ a: Int, f: UInt8) -> Outcome {
      let carry = Int(f) % 2
      switch self {
      case .inc: return keepingCarry(added(a, 1, carry: 0), carry)
      case .dec: return keepingCarry(subtracted(a, 1, carry: 0), carry)
      case .rlca: return rotated(a * 2 % 0x100 + a / 0x80, out: a / 0x80, f: f)
      case .rrca: return rotated(a / 2 + a % 2 * 0x80, out: a % 2, f: f)
      case .rla: return rotated(a * 2 % 0x100 + carry, out: a / 0x80, f: f)
      case .rra: return rotated(a / 2 + carry * 0x80, out: a % 2, f: f)
      }
    }

    /// INC and DEC leave C as it was.
    private func keepingCarry(_ outcome: Outcome, _ carry: Int) -> Outcome {
      Outcome(value: outcome.value, f: outcome.f / 2 * 2 + UInt8(carry))
    }

    /// The accumulator rotates keep S, Z and P/V and clear H and N.
    private func rotated(_ result: Int, out: Int, f: UInt8) -> Outcome {
      Outcome(
        value: result,
        f: flags(
          sign: f / 0x80 % 2 == 1, zero: f / 0x40 % 2 == 1, half: false,
          parityOrOverflow: f / 0x04 % 2 == 1, subtract: false, carry: out == 1, copied: result))
    }
  }

  @Test("Every A and F", arguments: UnaryOperation.allCases)
  func unaryOperations(operation: UnaryOperation) {
    let cpu = Z80()
    var mismatches: [String] = []
    for f in 0..<0x100 {
      for a in 0..<0x100 {
        cpu.a = UInt8(a)
        cpu.f = UInt8(f)
        operation.run(cpu)
        let got = Outcome(value: Int(cpu.a), f: cpu.f)
        let expected = operation.reference(a, f: UInt8(f))
        if got != expected {
          mismatches.append("A=\(a) F=\(f): got \(got), expected \(expected)")
        }
      }
    }
    #expect(mismatches.isEmpty, "\(mismatches.count) mismatches, first: \(mismatches.first ?? "")")
  }

  // MARK: - ADD HL

  /// Every pair of high bytes, with the low bytes that do and do not carry
  /// into them. Sums of exactly 0x0FFF and 0xFFFF, one short of a carry, are
  /// among them.
  @Test("ADD HL keeps S, Z and P/V and takes the rest from the high byte")
  func addHL() {
    let cpu = Z80()
    var mismatches: [String] = []
    for f in [UInt8(0x00), 0xFF] {
      for (hlLow, valueLow) in [(0x00, 0x00), (0xFF, 0x00), (0xFF, 0x01)] {
        for hlHigh in 0..<0x100 {
          for valueHigh in 0..<0x100 {
            let hl = hlHigh * 0x100 + hlLow
            let value = valueHigh * 0x100 + valueLow
            cpu.hl = UInt16(hl)
            cpu.f = f
            cpu.addHL(UInt16(value))
            let got = Outcome(value: Int(cpu.hl), f: cpu.f)
            let result = (hl + value) % 0x10000
            let expected = Outcome(
              value: result,
              f: Self.flags(
                sign: f != 0, zero: f != 0, half: hl % 0x1000 + value % 0x1000 >= 0x1000,
                parityOrOverflow: f != 0, subtract: false, carry: hl + value >= 0x10000,
                copied: result / 0x100))
            if got != expected {
              mismatches.append("HL=\(hl) value=\(value) F=\(f): got \(got), expected \(expected)")
            }
          }
        }
      }
    }
    #expect(mismatches.isEmpty, "\(mismatches.count) mismatches, first: \(mismatches.first ?? "")")
  }
}
