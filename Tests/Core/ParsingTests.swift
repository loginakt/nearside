import XCTest
@testable import NearsideCore

/// Everything here handles bytes that arrive from the network, so it gets nonsense as well as valid input.
final class ParsingTests: XCTestCase {
    // MARK: Addresses

    func testAddresses() {
        XCTAssertEqual(HostAddress(" 192.168.1.5 "), HostAddress(host: "192.168.1.5"))
        XCTAssertEqual(HostAddress("my-pc:5000"), HostAddress(host: "my-pc", port: 5000))
        XCTAssertEqual(HostAddress("fd00::1"), HostAddress(host: "fd00::1"))
        XCTAssertEqual(HostAddress("[fd00::1]:5000"), HostAddress(host: "fd00::1", port: 5000))
        for bad in ["", " ", ":47989", "pc:0", "pc:70000", "pc:x", "[fd00::1", "[pc]:1", "[fd00::1]x", "a b", "pc/evil", "user@pc", "pc?x", "pc#x"] {
            XCTAssertNil(HostAddress(bad), bad)
        }
    }

    func testURLs() {
        let url = HostAddress(host: "fe80::1%en0").url(https: true, port: 47984, path: "/launch", query: "a=1&b=2")
        XCTAssertEqual(url?.absoluteString, "https://[fe80::1%25en0]:47984/launch?a=1&b=2")
        XCTAssertEqual(HostAddress("pc")?.url(https: false, port: 1, path: "/x", query: nil)?.absoluteString, "http://pc:1/x")
    }

    // MARK: Replies from the PC

    private let info = """
        <?xml version="1.0" encoding="utf-8"?><root status_code="200"><hostname>Den &amp; Attic</hostname>\
        <appversion>7.1.431.-1</appversion><HttpsPort>47984</HttpsPort><PairStatus>1</PairStatus>\
        <currentgame>12</currentgame><state>SUNSHINE_SERVER_BUSY</state><ServerCodecModeSupport>259</ServerCodecModeSupport></root>
        """
    private let apps = """
        <root status_code="200"><App><IsHdrSupported>1</IsHdrSupported><AppTitle>Desktop</AppTitle><ID>1</ID></App>\
        <App><AppTitle>No number</AppTitle></App><App><AppTitle>Two</AppTitle><ID>2</ID></App></root>
        """

    func testHostInfo() throws {
        let host = try HostInfo(HostReply(Data(info.utf8)))
        XCTAssertEqual(host.name, "Den & Attic")
        XCTAssertEqual(host.runningAppID, 12)
        XCTAssertEqual(host.codecSupport, 259)
        XCTAssertTrue(host.isPaired)
    }

    func testAppList() throws {
        XCTAssertEqual(try HostReply(Data(apps.utf8)).apps, [
            HostApp(id: 1, title: "Desktop", supportsHDR: true), HostApp(id: 2, title: "Two", supportsHDR: false),
        ])
    }

    func testRefusalKeepsThePCsMessage() {
        let reply = #"<root status_code="503" status_message="No display"/>"#
        XCTAssertThrowsError(try HostReply(Data(reply.utf8)).checked()) {
            XCTAssertEqual($0 as? HostReply.Problem, .refused(code: 503, message: "No display"))
        }
    }

    func testEntitiesAreNotFetchedOrExpandedWithoutEnd() {
        let file = #"<!DOCTYPE r [<!ENTITY x SYSTEM "file:///etc/hosts">]><r status_code="200"><hostname>&x;</hostname></r>"#
        XCTAssertFalse((try? HostReply(Data(file.utf8)))?.fields["hostname"]?.contains("localhost") ?? false)

        var bomb = "<!DOCTYPE r [<!ENTITY a0 \"aaaaaaaaaa\">"
        for level in 1...9 { bomb += "<!ENTITY a\(level) \"" + String(repeating: "&a\(level - 1);", count: 10) + "\">" }
        bomb += #"]><r status_code="200"><hostname>&a9;</hostname></r>"#
        let start = Date()
        let size = (try? HostReply(Data(bomb.utf8)))?.fields["hostname"]?.count ?? 0
        XCTAssertLessThan(size, 20_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testDamagedRepliesNeverCrash() {
        var random = Seeded(1)
        for source in [info, apps] {
            for _ in 0..<20_000 { _ = try? HostInfo(HostReply(Data(damaged(Array(source.utf8), &random)))) }
        }
    }

    // MARK: Video

    func testVideoPieces() {
        XCTAssertEqual(converted([0, 0, 0, 1, 9, 8, 0, 0, 1, 7]), [0, 0, 0, 2, 9, 8, 0, 0, 0, 1, 7])
        XCTAssertNil(converted([]))
        XCTAssertNil(converted([1, 2, 3, 4, 5]))
        XCTAssertNil(converted([0, 0, 1]))
        XCTAssertEqual(AnnexB.body(of: Data([0, 0, 0, 1, 0x42, 1])), Data([0x42, 1]))
        XCTAssertEqual(AnnexB.body(of: Data()), Data())
    }

    /// Compares the quick scanner with a slow one that is obviously right.
    func testVideoMatchesSlowVersion() {
        var random = Seeded(2)
        let choices: [UInt8] = [0, 0, 0, 1, 1, 2, 3, 255]
        for _ in 0..<200_000 {
            let bytes = (0..<Int.random(in: 0...40, using: &random)).map { _ in choices.randomElement(using: &random)! }
            XCTAssertEqual(converted(bytes), slowlyConverted(bytes), "\(bytes)")
        }
    }

    func testVideoConversionSpeed() {
        var random = Seeded(3)
        var bytes: [UInt8] = [0, 0, 0, 1]
        bytes += (0..<100_000).map { _ in UInt8.random(in: 0...255, using: &random) }
        let start = Date()
        for _ in 0..<200 {
            let result = bytes.withUnsafeBufferPointer { AnnexB.lengthPrefixed($0) }
            XCTAssertNotNil(result)
            free(result?.baseAddress)
        }
        print(String(format: "RESULT video conversion: %.3f ms for a 100 KB frame", Date().timeIntervalSince(start) * 1000 / 200))
    }

    private func converted(_ bytes: [UInt8]) -> [UInt8]? {
        bytes.withUnsafeBufferPointer { buffer in
            guard let result = AnnexB.lengthPrefixed(buffer) else { return nil }
            defer { free(result.baseAddress) }
            return Array(result)
        }
    }

    private func slowlyConverted(_ bytes: [UInt8]) -> [UInt8]? {
        var pieces: [[UInt8]] = []
        var i = 0
        while i < bytes.count {
            if i + 2 < bytes.count, bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                pieces.append([])
                i += 3
            } else {
                if !pieces.isEmpty { pieces[pieces.count - 1].append(bytes[i]) }
                i += 1
            }
        }
        var result: [UInt8] = []
        for var piece in pieces {
            while piece.last == 0 { piece.removeLast() }
            if !piece.isEmpty { result += [0, 0, UInt8(piece.count >> 8), UInt8(piece.count & 255)] + piece }
        }
        return result.isEmpty ? nil : result
    }

    // MARK: Keys

    func testKeyFormats() {
        let bare = Data([0x30, 6, 2, 1, 0, 2, 1, 5])
        let wrapped = Data([0x30, 15, 2, 1, 0, 0x30, 0, 4, 8]) + bare
        XCTAssertEqual(KeyFormat.bareRSAKey(bare), bare)
        XCTAssertEqual(KeyFormat.bareRSAKey(wrapped), bare)
        XCTAssertEqual(KeyFormat.der(KeyFormat.pem(wrapped, label: "PRIVATE KEY")), wrapped)
        XCTAssertNil(KeyFormat.der("-----END X-----\n-----BEGIN X-----"))
        var random = Seeded(4)
        for _ in 0..<100_000 { _ = KeyFormat.bareRSAKey(Data(damaged(Array(wrapped), &random))) }
    }

    // MARK: Requests

    func testLaunchQuery() {
        let launch = LaunchRequest(
            appID: 7, mode: StreamMode(width: 1920, height: 1080, fps: 60), hdr: false, playSoundOnPC: false,
            sessionKey: [0, 15, 255], sessionKeyID: 9, controllerMask: 1, surroundInfo: 196_610)
        let query = launch.query(deviceID: "AB", extra: "&corever=1")
        for part in ["uniqueid=AB&", "appid=7&", "mode=1920x1080x60&", "rikey=000fff&", "rikeyid=9&", "&gcmap=1&", "&corever=1"] {
            XCTAssertTrue(query.contains(part), part)
        }
        XCTAssertFalse(query.contains("hdrMode"))
    }
}

/// Repeatable randomness, so a failure can be reproduced.
struct Seeded: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Flips, removes, repeats and cuts bytes.
func damaged(_ bytes: [UInt8], _ random: inout Seeded) -> [UInt8] {
    var bytes = bytes
    for _ in 0..<Int.random(in: 1...6, using: &random) where !bytes.isEmpty {
        let i = Int.random(in: 0..<bytes.count, using: &random)
        switch Int.random(in: 0..<4, using: &random) {
        case 0: bytes[i] = UInt8.random(in: 0...255, using: &random)
        case 1: bytes.remove(at: i)
        case 2: bytes.insert(contentsOf: bytes[i..<min(i + 20, bytes.count)], at: i)
        default: bytes.removeSubrange(i...)
        }
    }
    return bytes
}
