import Foundation
import Network

enum HostFinder {
    struct Found: Sendable {
        let connection: HostConnection
        let info: HostInfo
    }

    enum Problem: LocalizedError {
        case unreachable
        var errorDescription: String? {
            "Couldn't reach the PC. Check that it's awake, and that your VPN is on if you're away from home."
        }
    }

    /// Asks every known address at once and takes the first answer that has the right certificate.
    ///
    /// With a VPN on, the PC's name is tried too. Tailscale understands names, so a PC paired at home works away from
    /// home without typing another address.
    ///
    /// `patience` is how many seconds to keep starting new tries. After a lost connection that is long, so the stream
    /// is back as soon as the PC can be reached instead of at the next retry.
    static func reach(_ host: SavedHost, identity: ClientIdentity, network: NetworkWatcher, patience: Double = 3) async throws -> Found {
        var tries = host.addresses.map { (address: $0, needsVPN: false) }
        if let first = host.addresses.first, let named = HostAddress(host.name) {
            let guess = HostAddress(host: named.host, port: first.port)
            if !host.addresses.contains(guess) { tries.append((guess, true)) }
        }
        // One lost packet can hold a connection up for seconds, so fresh tries follow until one gets through.
        let starts: [Double] = [0, 0.7, 1.5] + Array(stride(from: 3, through: max(3, patience), by: 1.5))
        return try await withThrowingTaskGroup(of: Found.self) { group in
            for start in starts {
                for (address, needsVPN) in tries {
                    group.addTask {
                        try await Task.sleep(for: .seconds(start))
                        // Asked late, because the VPN may still be starting.
                        let hasVPN = await network.usesVPN
                        if needsVPN, !hasVPN { throw Problem.unreachable }
                        let connection = HostConnection(
                            address: address, httpsPort: host.httpsPort, certificate: host.certificate, identity: identity)
                        return Found(connection: connection, info: try await connection.info())
                    }
                }
            }
            var refusal: Error?
            while let result = await group.nextResult() {
                switch result {
                case .success(let found):
                    group.cancelAll()
                    return found
                case .failure(is WaitedLongEnough):
                    group.cancelAll()
                    throw refusal ?? Problem.unreachable
                case .failure(let error):
                    // A PC that answered and said no is more useful to report than a timeout elsewhere. Another address
                    // may still work, for example when something on this network answers in the PC's place.
                    guard refusal == nil, error is HostConnection.Problem || error is HostReply.Problem else { continue }
                    refusal = error
                    group.addTask {
                        try await Task.sleep(for: .seconds(4))
                        throw WaitedLongEnough()
                    }
                }
            }
            throw refusal ?? Problem.unreachable
        }
    }

    private struct WaitedLongEnough: Error {}
}

/// Finds PCs that announce themselves on the local network.
@MainActor @Observable
final class HostDiscovery {
    private(set) var found: [String: HostAddress] = [:]
    private var browser: NWBrowser?
    private var lookups: [NWEndpoint: NWConnection] = [:]

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_nvstream._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { results.forEach { self?.resolve($0.endpoint) } }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        lookups.values.forEach { $0.cancel() }
        lookups = [:]
    }

    /// Connecting is the supported way to turn an announced name into an address.
    private func resolve(_ endpoint: NWEndpoint) {
        guard case .service(let name, _, _, _) = endpoint, lookups[endpoint] == nil else { return }
        let connection = NWConnection(to: endpoint, using: .tcp)
        lookups[endpoint] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                switch state {
                case .ready:
                    if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                        // Drop the interface suffix that some addresses carry, such as %en0.
                        let text = "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)"
                        self.found[name] = HostAddress(host: text, port: port.rawValue)
                    }
                    connection.cancel()
                case .failed, .cancelled:
                    self.lookups[endpoint] = nil
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }
}

/// What kind of connection the phone is on right now.
@MainActor @Observable
final class NetworkWatcher {
    enum Kind: String { case wifi, mobile, other }

    private(set) var kind = Kind.other
    private(set) var usesVPN = false
    /// Goes up whenever the phone moves to a different network.
    private(set) var changes = 0

    private let monitor = NWPathMonitor()
    private var lastInterfaces: [String]?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated { self?.update(path) }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }

    private func update(_ path: NWPath) {
        let interfaces = path.availableInterfaces
        kind = if interfaces.contains(where: { $0.type == .wifi || $0.type == .wiredEthernet }) { .wifi }
            else if interfaces.contains(where: { $0.type == .cellular }) { .mobile }
            else { .other }
        usesVPN = interfaces.contains { $0.name.hasPrefix("utun") || $0.name.hasPrefix("ipsec") }
        let names = interfaces.map(\.name)
        if let lastInterfaces, lastInterfaces != names { changes += 1 }
        lastInterfaces = names
    }
}
