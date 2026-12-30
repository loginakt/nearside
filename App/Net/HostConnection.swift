import Foundation
import Security

/// Requests to one PC, over HTTPS with certificates checked on both ends.
///
/// Plain HTTP is used for exactly two things: asking an unpaired PC what it is, and the first steps of
/// pairing, which is how the PC's certificate is learned in the first place.
final class HostConnection: Sendable {
    enum Problem: LocalizedError {
        case badAddress
        case wrongCertificate
        case tooLarge
        case notPaired
        case http(Int)
        case unexpectedReply

        var errorDescription: String? {
            switch self {
            case .badAddress: "That address isn't valid."
            case .wrongCertificate: "This PC's security certificate has changed. If you reinstalled its streaming software, remove the PC here and pair again. Otherwise something else may be answering in its place."
            case .tooLarge: "The PC sent more data than expected."
            case .notPaired: "This phone isn't paired with the PC."
            case .http(let code): "The PC answered with error \(code)."
            case .unexpectedReply: "The PC sent a reply this app doesn't understand."
            }
        }
    }

    let address: HostAddress
    let httpsPort: UInt16
    private let certificate: Data?
    private let identity: ClientIdentity
    private let fetcher: Fetcher

    /// Any value works. The PC tells phones apart by certificate, so this says nothing about the phone.
    static let deviceID = "0123456789ABCDEF"

    init(address: HostAddress, httpsPort: UInt16, certificate: Data?, identity: ClientIdentity) {
        self.address = address
        self.httpsPort = httpsPort
        self.certificate = certificate
        self.identity = identity
        fetcher = Fetcher(certificate: certificate, identity: identity)
    }

    deinit { fetcher.close() }

    func info(timeout: TimeInterval = 5) async throws -> HostInfo {
        let secure = certificate != nil
        let query = secure ? "uniqueid=\(Self.deviceID)" : nil
        return try HostInfo(try await request("/serverinfo", query: query, https: secure, timeout: timeout))
    }

    func apps() async throws -> [HostApp] {
        try await request("/applist", query: "uniqueid=\(Self.deviceID)", limit: 4 << 20).checked().apps
    }

    func boxArt(appID: Int) async throws -> Data {
        let query = "uniqueid=\(Self.deviceID)&appid=\(appID)&AssetType=2&AssetIdx=0"
        return try await fetch("/appasset", query: query, https: true, timeout: 10, limit: 16 << 20)
    }

    /// Starts an app, or rejoins the one that is running. Returns where to connect for the stream.
    func open(_ launch: LaunchRequest, resume: Bool) async throws -> String? {
        let query = launch.query(deviceID: Self.deviceID, extra: String(cString: LiGetLaunchUrlQueryParameters()))
        let fields = try await request(resume ? "/resume" : "/launch", query: query, timeout: 60).checked().fields
        guard let accepted = fields[resume ? "resume" : "gamesession"], accepted != "0" else { throw Problem.unexpectedReply }
        return fields["sessionUrl0"]
    }

    func quitApp() async throws {
        _ = try await request("/cancel", query: "uniqueid=\(Self.deviceID)", timeout: 30).checked()
    }

    /// Changes the bitrate of a running stream. Only some streaming software supports this.
    func setBitrate(_ kbps: Int) async throws {
        _ = try await request("/bitrate", query: "bitrate=\(kbps)", timeout: 4).checked()
    }

    private func request(_ path: String, query: String?, https: Bool = true, timeout: TimeInterval = 8,
                         limit: Int = 256 << 10) async throws -> HostReply {
        try HostReply(try await fetch(path, query: query, https: https, timeout: timeout, limit: limit))
    }

    func fetch(_ path: String, query: String?, https: Bool, timeout: TimeInterval, limit: Int) async throws -> Data {
        guard let url = address.url(https: https, port: https ? httpsPort : address.port, path: path, query: query) else {
            throw Problem.badAddress
        }
        return try await fetcher.fetch(URLRequest(url: url, timeoutInterval: timeout), limit: limit)
    }
}

/// Fetches with a pinned certificate, a size limit and no redirects, cookies or cache.
private final class Fetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Pending {
        var data = Data()
        let limit: Int
        let continuation: CheckedContinuation<Data, Error>
        var problem: Error?
    }

    private let certificate: Data?
    private let identity: ClientIdentity
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var session: URLSession!

    init(certificate: Data?, identity: ClientIdentity) {
        self.certificate = certificate
        self.identity = identity
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func close() { session.finishTasksAndInvalidate() }

    func fetch(_ request: URLRequest, limit: Int) async throws -> Data {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { pending[task.taskIdentifier] = Pending(limit: limit, continuation: continuation) }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func fail(_ task: URLSessionTask, _ problem: Error) {
        lock.withLock { if pending[task.taskIdentifier]?.problem == nil { pending[task.taskIdentifier]?.problem = problem } }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async
        -> URLSession.ResponseDisposition {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            fail(dataTask, HostConnection.Problem.notPaired)
            return .cancel
        }
        guard (200..<300).contains(status) else {
            fail(dataTask, HostConnection.Problem.http(status))
            return .cancel
        }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooLarge = lock.withLock { () -> Bool in
            guard var entry = pending[dataTask.taskIdentifier] else { return false }
            guard entry.data.count + data.count <= entry.limit else { return true }
            // Emptied first so appending does not copy everything received so far.
            pending[dataTask.taskIdentifier] = nil
            entry.data.append(data)
            pending[dataTask.taskIdentifier] = entry
            return false
        }
        if tooLarge {
            fail(dataTask, HostConnection.Problem.tooLarge)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let problem = entry.problem ?? error {
            entry.continuation.resume(throwing: problem)
        } else {
            entry.continuation.resume(returning: entry.data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            // The PC signs its own certificate, so the usual chain of authorities does not apply.
            // It must be exactly the certificate it showed when it was paired.
            guard let certificate, let trust = challenge.protectionSpace.serverTrust,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let first = chain.first,
                  SecCertificateCopyData(first) as Data == certificate else {
                fail(task, HostConnection.Problem.wrongCertificate)
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            return (.useCredential, URLCredential(identity: identity.identity, certificates: nil, persistence: .none))
        default:
            return (.cancelAuthenticationChallenge, nil)
        }
    }
}
