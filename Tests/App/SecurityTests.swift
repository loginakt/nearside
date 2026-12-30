import Network
import XCTest
@testable import Nearside

/// Checks the promises the app makes about who it talks to, using a small server inside the test.
final class SecurityTests: XCTestCase {
    private var server: TinyServer!
    private var identity: ClientIdentity!

    override func setUp() async throws {
        identity = try await ClientIdentity.load()
        server = try await TinyServer(identity: identity.identity)
    }

    override func tearDown() { server?.stop() }

    private var rightCertificate: Data { SecCertificateCopyData(identity.certificate) as Data }

    private func fetch(_ certificate: Data?, path: String = "/ok") async throws -> Data {
        let connection = HostConnection(
            address: HostAddress(host: "127.0.0.1"), httpsPort: server.port, certificate: certificate, identity: identity)
        return try await connection.fetch(path, query: nil, https: true, timeout: 5, limit: 1000)
    }

    func testIdentityIsKeptAndLocked() async throws {
        let again = try await ClientIdentity.load()
        XCTAssertEqual(again.certificatePEM, identity.certificatePEM)
        var found: CFTypeRef?
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrApplicationTag: Data("nearside.client.key".utf8), kSecReturnAttributes: true,
        ]
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &found), errSecSuccess)
        let attributes = try XCTUnwrap(found as? [String: Any])
        // "This device only" keeps the key out of backups and iCloud.
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(attributes[kSecAttrKeySizeInBits as String] as? Int, 4096)
    }

    func testAcceptsOnlyThePairedCertificate() async throws {
        let body = try await fetch(rightCertificate)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "hello")

        var other = rightCertificate
        other[other.count - 1] ^= 1
        for certificate in [nil, Data(), other] {
            do {
                _ = try await fetch(certificate, path: "/secret")
                XCTFail("Connected to a PC with the wrong certificate")
            } catch HostConnection.Problem.wrongCertificate {}
        }
        XCTAssertEqual(server.requests, ["/ok"], "Nothing may be sent before the certificate is checked")
    }

    func testRefusesRedirectsAndHugeReplies() async throws {
        do {
            _ = try await fetch(rightCertificate, path: "/redirect")
            XCTFail("Followed a redirect")
        } catch HostConnection.Problem.http(302) {}
        do {
            _ = try await fetch(rightCertificate, path: "/huge")
            XCTFail("Accepted too much data")
        } catch HostConnection.Problem.tooLarge {}
        XCTAssertFalse(server.requests.contains("/ok"))
    }

    /// Sunshine answers "200 OK" to requests it doesn't know, with the 404 only in the text, and then a second reply.
    func testUnderstandsSunshineSayingNo() async throws {
        let connection = HostConnection(
            address: HostAddress(host: "127.0.0.1"), httpsPort: server.port, certificate: rightCertificate, identity: identity)
        do {
            try await connection.setBitrate(5_000)
            XCTFail("Took a refusal for a yes")
        } catch HostReply.Problem.refused(code: 404, _) {}
    }

    @MainActor func testSavedFile() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HostStore(url: url)
        store.update(SavedHost(id: UUID(), name: "PC", addresses: [HostAddress(host: "10.0.0.2")], httpsPort: 47984, certificate: Data([1])))
        XCTAssertEqual(HostStore(url: url).hosts, store.hosts)

        // Settings from another version of the app must not lose the paired PCs.
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        file["settings"] = ["fromAnotherVersion": true]
        try JSONSerialization.data(withJSONObject: file).write(to: url)
        XCTAssertEqual(HostStore(url: url).hosts, store.hosts)

        // A damaged file loses the list but not the app.
        try Data("{ not json".utf8).write(to: url)
        XCTAssertTrue(HostStore(url: url).hosts.isEmpty)
    }
}

/// Answers a few fixed HTTPS requests on this device.
private final class TinyServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var seen: [String] = []
    var requests: [String] { lock.withLock { seen } }
    var port: UInt16 { listener.port!.rawValue }

    init(identity: SecIdentity) async throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity)!)
        listener = try NWListener(using: NWParameters(tls: tls))
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                guard let self, let data, let path = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first else {
                    return connection.cancel()
                }
                self.lock.withLock { self.seen.append(String(path)) }
                connection.send(content: Self.reply(to: String(path)), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { continuation.resume() } }
            listener.start(queue: .global())
        }
    }

    func stop() { listener.cancel() }

    private static let notFound = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<root status_code=\"404\"/>"

    private static func reply(to path: String) -> Data {
        switch path {
        case "/redirect": Data("HTTP/1.1 302 Found\r\nLocation: /ok\r\nContent-Length: 0\r\n\r\n".utf8)
        case "/huge": Data("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n".utf8) + Data(count: 100_000)
        case "/bitrate?bitrate=5000":
            Data("HTTP/1.1 200 OK\r\nContent-Length: \(notFound.utf8.count)\r\n\r\n\(notFound)HTTP/1.1 404 NOT FOUND\r\n\(notFound)".utf8)
        default: Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        }
    }
}
