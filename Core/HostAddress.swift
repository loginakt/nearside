import Foundation

/// Where to reach a PC: a name or IP address, plus the port of its plain HTTP service.
public struct HostAddress: Hashable, Codable, Sendable, CustomStringConvertible {
    public static let defaultPort: UInt16 = 47989

    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16 = HostAddress.defaultPort) {
        self.host = host
        self.port = port
    }

    /// Accepts `192.168.1.5`, `my-pc:47989`, `fd00::1` and `[fd00::1]:47989`.
    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = text
        var port = HostAddress.defaultPort

        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            guard host.contains(":") else { return nil }
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let parsed = UInt16(rest.dropFirst()), parsed > 0 else { return nil }
                port = parsed
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            guard let parsed = UInt16(text[text.index(after: colon)...]), parsed > 0 else { return nil }
            host = String(text[..<colon])
            port = parsed
        }

        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:%")
        guard !host.isEmpty, host.count <= 253, host.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        self.init(host: host, port: port)
    }

    var isIPv6: Bool { host.contains(":") }

    public var description: String {
        let shown = isIPv6 ? "[\(host)]" : host
        return port == HostAddress.defaultPort ? shown : "\(shown):\(port)"
    }

    /// Builds a request URL. `query` must already be percent-encoded.
    public func url(https: Bool, port: UInt16, path: String, query: String?) -> URL? {
        var parts = URLComponents()
        parts.scheme = https ? "https" : "http"
        parts.encodedHost = isIPv6 ? "[\(host.replacingOccurrences(of: "%", with: "%25"))]" : host
        parts.port = Int(port)
        parts.path = path
        if let query, !query.isEmpty { parts.percentEncodedQuery = query }
        return parts.url
    }
}
