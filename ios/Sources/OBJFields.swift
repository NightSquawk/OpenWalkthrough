import Foundation

struct OBJFields {
    let bytes: UnsafeRawBufferPointer
    private var offset = 0

    init(bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
        advancePastBlankLines()
    }

    mutating func next() -> Slice<UnsafeRawBufferPointer>? {
        while offset < bytes.count && (bytes[offset] == 32 || bytes[offset] == 9) { offset += 1 }
        let start = offset
        while offset < bytes.count {
            let byte = bytes[offset]
            if byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 35 { break }
            offset += 1
        }
        return start == offset ? nil : bytes[start..<offset]
    }

    mutating func float() -> Float? {
        guard let field = next(), let value = Float(String(decoding: field, as: UTF8.self)),
              value.isFinite else { return nil }
        return value
    }

    mutating func index(vertexCount: Int) -> UInt32? {
        guard let field = next(),
              let number = Int(String(decoding: field.prefix(while: { $0 != 47 }), as: UTF8.self)),
              number != 0 else { return nil }
        let index = number > 0 ? number - 1 : vertexCount + number
        return UInt32(exactly: index)
    }

    mutating func advanceLine() {
        while offset < bytes.count && bytes[offset] != 10 && bytes[offset] != 13 { offset += 1 }
        advancePastBlankLines()
    }

    private mutating func advancePastBlankLines() {
        while offset < bytes.count {
            switch bytes[offset] {
            case 9, 10, 13, 32: offset += 1
            case 35:
                while offset < bytes.count && bytes[offset] != 10 && bytes[offset] != 13 { offset += 1 }
            default: return
            }
        }
    }
}
