import Foundation

/// Video arrives with a marker (00 00 01) before each piece. Apple's decoder wants each piece's length instead.
public enum AnnexB {
    /// Offsets just past each marker, and where the piece ends.
    static func pieces(in bytes: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        var i = 0
        let count = bytes.count
        while i + 2 < count {
            // The third byte decides how far it is safe to skip.
            if bytes[i + 2] > 1 {
                i += 3
            } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                if let start { result.append(start..<trimmed(bytes, from: start, to: i)) }
                start = i + 3
                i += 3
            } else {
                i += 1
            }
        }
        if let start { result.append(start..<trimmed(bytes, from: start, to: count)) }
        return result.filter { !$0.isEmpty }
    }

    /// Zero bytes before a marker are padding, or part of a four-byte marker.
    private static func trimmed(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int {
        var end = end
        while end > start, bytes[end - 1] == 0 { end -= 1 }
        return end
    }

    /// Returns memory from `malloc` that the caller must free, or nil when there is no video in the input.
    public static func lengthPrefixed(_ bytes: UnsafeBufferPointer<UInt8>) -> UnsafeMutableRawBufferPointer? {
        let pieces = pieces(in: bytes)
        guard !pieces.isEmpty, let source = bytes.baseAddress else { return nil }
        let size = pieces.reduce(0) { $0 + 4 + $1.count }
        guard let memory = malloc(size) else { return nil }
        var offset = 0
        for piece in pieces {
            let length = UInt32(piece.count).bigEndian
            withUnsafeBytes(of: length) { (memory + offset).copyMemory(from: $0.baseAddress!, byteCount: 4) }
            (memory + offset + 4).copyMemory(from: source + piece.lowerBound, byteCount: piece.count)
            offset += 4 + piece.count
        }
        return UnsafeMutableRawBufferPointer(start: memory, count: size)
    }

    /// Strips the marker from a single piece such as a parameter set.
    public static func body(of piece: Data) -> Data {
        piece.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let range = pieces(in: bytes).first else { return Data() }
            return Data(bytes[range])
        }
    }
}
