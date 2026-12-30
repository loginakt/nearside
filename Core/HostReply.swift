import Foundation

public struct HostApp: Hashable, Codable, Identifiable, Sendable {
    public let id: Int
    public let title: String
    public let supportsHDR: Bool

    public init(id: Int, title: String, supportsHDR: Bool) {
        self.id = id
        self.title = title
        self.supportsHDR = supportsHDR
    }
}

/// The small XML documents the PC answers with.
public struct HostReply: Sendable {
    public enum Problem: Error, Equatable {
        case unreadable
        case refused(code: Int, message: String)
    }

    public let statusCode: Int
    public let statusMessage: String
    public let fields: [String: String]
    public let apps: [HostApp]

    public init(_ data: Data) throws {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), let code = reader.statusCode else { throw Problem.unreadable }
        statusCode = code
        statusMessage = reader.statusMessage
        fields = reader.fields
        apps = reader.apps
    }

    /// Throws the PC's own explanation unless it said the request worked.
    public func checked() throws -> HostReply {
        guard statusCode == 200 else { throw Problem.refused(code: statusCode, message: statusMessage) }
        return self
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var statusCode: Int?
        var statusMessage = ""
        var fields: [String: String] = [:]
        var apps: [HostApp] = []
        private var path: [String] = []
        private var text = ""
        private var app: [String: String] = [:]

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if path.isEmpty {
                statusCode = attributes["status_code"].flatMap { Int($0) }
                statusMessage = attributes["status_message"] ?? ""
            }
            guard path.count < 8 else { return parser.abortParsing() }
            path.append(name)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            path.removeLast()
            if path.count == 2, path[1] == "App" {
                app[name] = value
            } else if path.count == 1, name == "App" {
                if let id = app["ID"].flatMap({ Int($0) }) {
                    apps.append(HostApp(id: id, title: app["AppTitle"] ?? "", supportsHDR: app["IsHdrSupported"] == "1"))
                }
                app = [:]
            } else if path.count == 1, fields[name] == nil {
                fields[name] = value
            }
            text = ""
        }
    }
}

/// What a PC says about itself.
public struct HostInfo: Equatable, Sendable {
    public let name: String
    public let appVersion: String
    public let gfeVersion: String?
    public let httpsPort: UInt16
    public let codecSupport: Int32
    public let isPaired: Bool
    /// The app being streamed right now, or nil when the PC is idle.
    public let runningAppID: Int?

    public init(_ reply: HostReply) throws {
        let fields = try reply.checked().fields
        guard let version = fields["appversion"], !version.isEmpty else { throw HostReply.Problem.unreadable }
        name = fields["hostname"].flatMap { $0.isEmpty ? nil : $0 } ?? "PC"
        appVersion = version
        gfeVersion = fields["GfeVersion"]
        httpsPort = fields["HttpsPort"].flatMap { UInt16($0) }.flatMap { $0 == 0 ? nil : $0 } ?? 47984
        codecSupport = fields["ServerCodecModeSupport"].flatMap { Int32($0) } ?? 0
        isPaired = fields["PairStatus"] == "1"
        let running = fields["currentgame"].flatMap { Int($0) } ?? 0
        let busy = fields["state"]?.hasSuffix("_SERVER_BUSY") ?? false
        runningAppID = busy && running != 0 ? running : nil
    }
}
