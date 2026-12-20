import Foundation
import CoreGraphics

// MARK: - US ANSI 硬件键码映射表（完整覆盖全部 95 个可打印 ASCII 字符 0x20...0x7E）

public struct KeyStrokeSpec: Equatable, Hashable {
    public let keyCode: CGKeyCode
    public let needsShift: Bool

    public init(keyCode: CGKeyCode, needsShift: Bool) {
        self.keyCode = keyCode
        self.needsShift = needsShift
    }
}

public enum KeyCodeMapper {
    /// 常用控制键硬件码
    public static let keyCodeShiftLeft: CGKeyCode = 0x38
    public static let keyCodeReturn: CGKeyCode = 0x24
    public static let keyCodeEscape: CGKeyCode = 0x35
    public static let keyCodeBackspace: CGKeyCode = 0x33

    /// 完整 95 个可打印 ASCII 字符到 US ANSI macOS CGKeyCode + needsShift 精确映射
    private static let asciiTable: [UInt8: KeyStrokeSpec] = [
        // 空格
        0x20: KeyStrokeSpec(keyCode: 0x31, needsShift: false), // ' '

        // 数字行（非 Shift）
        0x31: KeyStrokeSpec(keyCode: 0x12, needsShift: false), // '1'
        0x32: KeyStrokeSpec(keyCode: 0x13, needsShift: false), // '2'
        0x33: KeyStrokeSpec(keyCode: 0x14, needsShift: false), // '3'
        0x34: KeyStrokeSpec(keyCode: 0x15, needsShift: false), // '4'
        0x35: KeyStrokeSpec(keyCode: 0x17, needsShift: false), // '5'
        0x36: KeyStrokeSpec(keyCode: 0x16, needsShift: false), // '6'
        0x37: KeyStrokeSpec(keyCode: 0x1A, needsShift: false), // '7'
        0x38: KeyStrokeSpec(keyCode: 0x1C, needsShift: false), // '8'
        0x39: KeyStrokeSpec(keyCode: 0x19, needsShift: false), // '9'
        0x30: KeyStrokeSpec(keyCode: 0x1D, needsShift: false), // '0'

        // 数字行（Shift 符号）
        0x21: KeyStrokeSpec(keyCode: 0x12, needsShift: true),  // '!'
        0x40: KeyStrokeSpec(keyCode: 0x13, needsShift: true),  // '@'
        0x23: KeyStrokeSpec(keyCode: 0x14, needsShift: true),  // '#'
        0x24: KeyStrokeSpec(keyCode: 0x15, needsShift: true),  // '$'
        0x25: KeyStrokeSpec(keyCode: 0x17, needsShift: true),  // '%'
        0x5E: KeyStrokeSpec(keyCode: 0x16, needsShift: true),  // '^'
        0x26: KeyStrokeSpec(keyCode: 0x1A, needsShift: true),  // '&'
        0x2A: KeyStrokeSpec(keyCode: 0x1C, needsShift: true),  // '*'
        0x28: KeyStrokeSpec(keyCode: 0x19, needsShift: true),  // '('
        0x29: KeyStrokeSpec(keyCode: 0x1D, needsShift: true),  // ')'

        // 小写字母 a-z
        0x61: KeyStrokeSpec(keyCode: 0x00, needsShift: false), // 'a'
        0x62: KeyStrokeSpec(keyCode: 0x0B, needsShift: false), // 'b'
        0x63: KeyStrokeSpec(keyCode: 0x08, needsShift: false), // 'c'
        0x64: KeyStrokeSpec(keyCode: 0x02, needsShift: false), // 'd'
        0x65: KeyStrokeSpec(keyCode: 0x0E, needsShift: false), // 'e'
        0x66: KeyStrokeSpec(keyCode: 0x03, needsShift: false), // 'f'
        0x67: KeyStrokeSpec(keyCode: 0x05, needsShift: false), // 'g'
        0x68: KeyStrokeSpec(keyCode: 0x04, needsShift: false), // 'h'
        0x69: KeyStrokeSpec(keyCode: 0x22, needsShift: false), // 'i'
        0x6A: KeyStrokeSpec(keyCode: 0x26, needsShift: false), // 'j'
        0x6B: KeyStrokeSpec(keyCode: 0x28, needsShift: false), // 'k'
        0x6C: KeyStrokeSpec(keyCode: 0x25, needsShift: false), // 'l'
        0x6D: KeyStrokeSpec(keyCode: 0x2E, needsShift: false), // 'm'
        0x6E: KeyStrokeSpec(keyCode: 0x2D, needsShift: false), // 'n'
        0x6F: KeyStrokeSpec(keyCode: 0x1F, needsShift: false), // 'o'
        0x70: KeyStrokeSpec(keyCode: 0x23, needsShift: false), // 'p'
        0x71: KeyStrokeSpec(keyCode: 0x0C, needsShift: false), // 'q'
        0x72: KeyStrokeSpec(keyCode: 0x0F, needsShift: false), // 'r'
        0x73: KeyStrokeSpec(keyCode: 0x01, needsShift: false), // 's'
        0x74: KeyStrokeSpec(keyCode: 0x11, needsShift: false), // 't'
        0x75: KeyStrokeSpec(keyCode: 0x20, needsShift: false), // 'u'
        0x76: KeyStrokeSpec(keyCode: 0x09, needsShift: false), // 'v'
        0x77: KeyStrokeSpec(keyCode: 0x0D, needsShift: false), // 'w'
        0x78: KeyStrokeSpec(keyCode: 0x07, needsShift: false), // 'x'
        0x79: KeyStrokeSpec(keyCode: 0x10, needsShift: false), // 'y'
        0x7A: KeyStrokeSpec(keyCode: 0x06, needsShift: false), // 'z'

        // 大写字母 A-Z
        0x41: KeyStrokeSpec(keyCode: 0x00, needsShift: true),  // 'A'
        0x42: KeyStrokeSpec(keyCode: 0x0B, needsShift: true),  // 'B'
        0x43: KeyStrokeSpec(keyCode: 0x08, needsShift: true),  // 'C'
        0x44: KeyStrokeSpec(keyCode: 0x02, needsShift: true),  // 'D'
        0x45: KeyStrokeSpec(keyCode: 0x0E, needsShift: true),  // 'E'
        0x46: KeyStrokeSpec(keyCode: 0x03, needsShift: true),  // 'F'
        0x47: KeyStrokeSpec(keyCode: 0x05, needsShift: true),  // 'G'
        0x48: KeyStrokeSpec(keyCode: 0x04, needsShift: true),  // 'H'
        0x49: KeyStrokeSpec(keyCode: 0x22, needsShift: true),  // 'I'
        0x4A: KeyStrokeSpec(keyCode: 0x26, needsShift: true),  // 'J'
        0x4B: KeyStrokeSpec(keyCode: 0x28, needsShift: true),  // 'K'
        0x4C: KeyStrokeSpec(keyCode: 0x25, needsShift: true),  // 'L'
        0x4D: KeyStrokeSpec(keyCode: 0x2E, needsShift: true),  // 'M'
        0x4E: KeyStrokeSpec(keyCode: 0x2D, needsShift: true),  // 'N'
        0x4F: KeyStrokeSpec(keyCode: 0x1F, needsShift: true),  // 'O'
        0x50: KeyStrokeSpec(keyCode: 0x23, needsShift: true),  // 'P'
        0x51: KeyStrokeSpec(keyCode: 0x0C, needsShift: true),  // 'Q'
        0x52: KeyStrokeSpec(keyCode: 0x0F, needsShift: true),  // 'R'
        0x53: KeyStrokeSpec(keyCode: 0x01, needsShift: true),  // 'S'
        0x54: KeyStrokeSpec(keyCode: 0x11, needsShift: true),  // 'T'
        0x55: KeyStrokeSpec(keyCode: 0x20, needsShift: true),  // 'U'
        0x56: KeyStrokeSpec(keyCode: 0x09, needsShift: true),  // 'V'
        0x57: KeyStrokeSpec(keyCode: 0x0D, needsShift: true),  // 'W'
        0x58: KeyStrokeSpec(keyCode: 0x07, needsShift: true),  // 'X'
        0x59: KeyStrokeSpec(keyCode: 0x10, needsShift: true),  // 'Y'
        0x5A: KeyStrokeSpec(keyCode: 0x06, needsShift: true),  // 'Z'

        // 标点符号（非 Shift）
        0x60: KeyStrokeSpec(keyCode: 0x32, needsShift: false), // '`'
        0x2D: KeyStrokeSpec(keyCode: 0x1B, needsShift: false), // '-'
        0x3D: KeyStrokeSpec(keyCode: 0x18, needsShift: false), // '='
        0x5B: KeyStrokeSpec(keyCode: 0x21, needsShift: false), // '['
        0x5D: KeyStrokeSpec(keyCode: 0x1E, needsShift: false), // ']'
        0x5C: KeyStrokeSpec(keyCode: 0x2A, needsShift: false), // '\'
        0x3B: KeyStrokeSpec(keyCode: 0x29, needsShift: false), // ';'
        0x27: KeyStrokeSpec(keyCode: 0x27, needsShift: false), // '\''
        0x2C: KeyStrokeSpec(keyCode: 0x2B, needsShift: false), // ','
        0x2E: KeyStrokeSpec(keyCode: 0x2F, needsShift: false), // '.'
        0x2F: KeyStrokeSpec(keyCode: 0x2C, needsShift: false), // '/'

        // 标点符号（Shift）
        0x7E: KeyStrokeSpec(keyCode: 0x32, needsShift: true),  // '~'
        0x5F: KeyStrokeSpec(keyCode: 0x1B, needsShift: true),  // '_'
        0x2B: KeyStrokeSpec(keyCode: 0x18, needsShift: true),  // '+'
        0x7B: KeyStrokeSpec(keyCode: 0x21, needsShift: true),  // '{'
        0x7D: KeyStrokeSpec(keyCode: 0x1E, needsShift: true),  // '}'
        0x7C: KeyStrokeSpec(keyCode: 0x2A, needsShift: true),  // '|'
        0x3A: KeyStrokeSpec(keyCode: 0x29, needsShift: true),  // ':'
        0x22: KeyStrokeSpec(keyCode: 0x27, needsShift: true),  // '"'
        0x3C: KeyStrokeSpec(keyCode: 0x2B, needsShift: true),  // '<'
        0x3E: KeyStrokeSpec(keyCode: 0x2F, needsShift: true),  // '>'
        0x3F: KeyStrokeSpec(keyCode: 0x2C, needsShift: true)   // '?'
    ]

    /// 将单个可打印 ASCII 字符转换为硬件键码与 Shift 标志（非可打印 ASCII 返回 nil）
    public static func mapASCIIByte(_ byte: UInt8) -> KeyStrokeSpec? {
        asciiTable[byte]
    }

    public static func mapCharacter(_ ch: Character) -> KeyStrokeSpec? {
        guard let ascii = ch.asciiValue else { return nil }
        return asciiTable[ascii]
    }

    /// 将整串密码转换为硬件按键序列；若存在任何不支持字符则返回 nil
    public static func mapString(_ text: String) -> [KeyStrokeSpec]? {
        guard !text.isEmpty else { return [] }
        var result: [KeyStrokeSpec] = []
        result.reserveCapacity(text.utf8.count)
        for ch in text {
            guard let spec = mapCharacter(ch) else {
                return nil
            }
            result.append(spec)
        }
        return result
    }

    /// 全 95 个可打印 ASCII 字符（0x20...0x7E）完整性与零冲突自测
    public static func runUnitTests() -> (passed: Int, failed: Int, errors: [String]) {
        var passed = 0
        var failed = 0
        var errors: [String] = []
        var seenSpecs: [KeyStrokeSpec: UInt8] = [:]

        func assertTrue(_ cond: Bool, _ msg: String) {
            if cond {
                passed += 1
            } else {
                failed += 1
                errors.append("FAIL: \(msg)")
            }
        }

        // 1) 覆盖 0x20...0x7E 全部 95 个可打印 ASCII 字符且无重复 (keyCode, needsShift) 冲突
        for byte in UInt8(0x20)...UInt8(0x7E) {
            let scalar = UnicodeScalar(byte)
            let ch = Character(scalar)
            let spec = mapCharacter(ch)
            assertTrue(spec != nil, "ASCII 0x\(String(byte, radix: 16)) 必须存在映射")
            if let spec {
                if let prev = seenSpecs[spec] {
                    assertTrue(false, "键码冲突：0x\(String(byte, radix: 16)) 与 0x\(String(prev, radix: 16)) 共用 keyCode=\(spec.keyCode) shift=\(spec.needsShift)")
                } else {
                    seenSpecs[spec] = byte
                    passed += 1
                }
            }
        }
        assertTrue(seenSpecs.count == 95, "唯一 (keyCode, needsShift) 映射数必须正好为 95，实际为 \(seenSpecs.count)")

        // 2) 关键大小写配对校验（a/A 共享 keyCode，仅 needsShift 不同）
        for offset in UInt8(0)..<UInt8(26) {
            let lower = mapASCIIByte(0x61 + offset)
            let upper = mapASCIIByte(0x41 + offset)
            assertTrue(lower != nil && upper != nil && lower?.keyCode == upper?.keyCode && lower?.needsShift == false && upper?.needsShift == true,
                       "字母 offset=\(offset) 大小写键码与 Shift 状态必须配对")
        }

        // 3) 全部 32 个美式键盘符号完整字符串映射校验
        let allSymbols = "`~!@#$%^&*()-_=+[{]}\\|;:'\",<.>/?"
        let mappedSymbols = mapString(allSymbols)
        assertTrue(mappedSymbols?.count == allSymbols.count, "全部 US ANSI 符号必须完整映射")

        // 4) 非法字符/控制字符拦截校验
        assertTrue(mapASCIIByte(0x00) == nil, "NUL 不应有可打印映射")
        assertTrue(mapASCIIByte(0x0A) == nil, "换行符不应有密码字符映射")
        assertTrue(mapASCIIByte(0x7F) == nil, "DEL 不应有可打印映射")
        assertTrue(mapString("abc中文") == nil, "包含非 ASCII 字符时 mapString 必须返回 nil")

        return (passed, failed, errors)
    }
}
