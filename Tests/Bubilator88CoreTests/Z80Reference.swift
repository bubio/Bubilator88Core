/// What an instruction should do to a value and to F, for the Z80 tests.
///
/// It works from what each flag means (a sum above 255, a signed result
/// outside -128...127) and not from the bit expressions the CPU uses, so the
/// two cannot share a mistake.
enum Z80Reference {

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
}
