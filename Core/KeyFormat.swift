import Foundation

/// Converts keys and certificates between the text form the pairing code uses and the raw form Apple uses.
public enum KeyFormat {
    public static func pem(_ der: Data, label: String) -> String {
        let body = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(body)\n-----END \(label)-----\n"
    }

    /// Reads the first block, whatever its label.
    public static func der(_ pem: String) -> Data? {
        let lines = pem.split(whereSeparator: \.isNewline)
        guard let begin = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") }),
              let end = lines[begin...].firstIndex(where: { $0.hasPrefix("-----END ") }) else { return nil }
        return Data(base64Encoded: lines[(begin + 1)..<end].joined())
    }

    /// Apple imports RSA keys only in their bare form. Unwraps the generic container (PKCS #8) if there is one.
    public static func bareRSAKey(_ der: Data) -> Data? {
        var outer = Reader(der)
        guard var key = outer.element(0x30).map(Reader.init), key.element(0x02) != nil else { return nil }
        if key.peek == 0x02 { return der }  // Already bare: the modulus follows the version.
        guard key.element(0x30) != nil else { return nil }
        return key.element(0x04)
    }

    private struct Reader {
        private let data: [UInt8]
        private var offset = 0
        init(_ data: Data) { self.data = [UInt8](data) }

        var peek: UInt8? { offset < data.count ? data[offset] : nil }

        mutating func element(_ tag: UInt8) -> Data? {
            guard peek == tag, offset + 1 < data.count else { return nil }
            var position = offset + 2
            var length = Int(data[offset + 1])
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard (1...4).contains(count), position + count <= data.count else { return nil }
                length = data[position..<(position + count)].reduce(0) { $0 << 8 | Int($1) }
                position += count
            }
            guard length <= data.count - position else { return nil }
            offset = position + length
            return Data(data[position..<offset])
        }
    }
}
