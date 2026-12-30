import Foundation
import Observation

/// A PC this phone knows about.
struct SavedHost: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    /// Every address that has worked, most recent first. All are tried at once, so the same PC
    /// works at home and away.
    var addresses: [HostAddress]
    var httpsPort: UInt16
    /// The certificate the PC showed when it was paired. It is public, not a secret.
    var certificate: Data?
    /// The last bitrate that ran well, per kind of connection, so streams start at the right quality.
    var goodKbps: [String: Int] = [:]

    var isPaired: Bool { certificate != nil }
}

struct Settings: Codable, Equatable {
    /// Megabits per second. Automatic quality stays below this.
    var maxMbps = 80
    var maxMbpsOnMobile = 30
    var picksQuality = true
    /// Used only when `picksQuality` is off.
    var manualMbps = 20
    var manualMode: StreamMode?
    var evensOutMotion = true
    var hdr = false
    var playSoundOnPC = false
    var showsStats = false
}

/// Saved PCs and settings, in one file inside the app.
@MainActor @Observable
final class HostStore {
    private(set) var hosts: [SavedHost] = []
    var settings = Settings() { didSet { if settings != oldValue { save() } } }

    private struct File: Codable {
        var hosts: [SavedHost]
        var settings: Settings

        init(hosts: [SavedHost], settings: Settings) {
            self.hosts = hosts
            self.settings = settings
        }

        /// Settings written by another version of the app may not fit this one. That must not cost anyone their paired PCs.
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            hosts = try values.decode([SavedHost].self, forKey: .hosts)
            settings = (try? values.decode(Settings.self, forKey: .settings)) ?? Settings()
        }
    }

    private let url: URL

    init(url: URL = URL.applicationSupportDirectory.appending(path: "nearside.json")) {
        self.url = url
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else { return }
        hosts = file.hosts
        settings = file.settings
    }

    func host(_ id: SavedHost.ID) -> SavedHost? { hosts.first { $0.id == id } }

    func update(_ host: SavedHost) {
        if let index = hosts.firstIndex(where: { $0.id == host.id }) { hosts[index] = host } else { hosts.append(host) }
        save()
    }

    func change(_ id: SavedHost.ID, _ body: (inout SavedHost) -> Void) {
        guard var host = host(id) else { return }
        body(&host)
        update(host)
    }

    func remove(_ id: SavedHost.ID) {
        hosts.removeAll { $0.id == id }
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(File(hosts: hosts, settings: settings))
                .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            assertionFailure("Couldn't save: \(error)")
        }
    }
}
