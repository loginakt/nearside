import SwiftUI

struct PairView: View {
    let address: HostAddress
    let done: (SavedHost.ID) -> Void

    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var pin: String?
    @State private var name = "your PC"
    @State private var problem: String?
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let problem {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(Theme.accent)
                    Text(problem).multilineTextAlignment(.center)
                    Button("Try again") { attempt += 1 }.buttonStyle(.borderedProminent).foregroundStyle(.black)
                } else if let pin {
                    Text("Type this PIN on \(name)").font(.headline)
                    Text(pin)
                        .font(.system(size: 64, weight: .bold, design: .rounded)).monospacedDigit().tracking(8)
                        .foregroundStyle(Theme.accent)
                        .accessibilityIdentifier("pin")
                    Text("Open the streaming software's page on the PC and look for PIN pairing. Do this on a network you trust, such as at home. From then on, this phone only talks to this exact PC.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    ProgressView()
                } else {
                    ProgressView("Contacting \(address.description)")
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationTitle("Pair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task(id: attempt) { await pair() }
    }

    private func pair() async {
        (pin, problem) = (nil, nil)
        do {
            let identity = try await ClientIdentity.load()
            let info = try await HostConnection(address: address, httpsPort: 0, certificate: nil, identity: identity).info()
            name = info.name
            // A PC that is already paired needs no PIN at another address, such as its VPN one. Its certificate proves who it is.
            for host in store.hosts {
                guard let certificate = host.certificate else { continue }
                let connection = HostConnection(address: address, httpsPort: info.httpsPort, certificate: certificate, identity: identity)
                if (try? await connection.info())?.isPaired == true { return finish(host, info: info, certificate: certificate) }
            }
            guard let newPIN = Pairing.makePIN() else { throw Pairing.Problem.failed }
            pin = newPIN
            let certificate = try await Pairing.pair(address: address, info: info, pin: newPIN, identity: identity)
            try Task.checkCancellation()

            // Pairing again with a PC that is already here replaces it.
            finish(store.hosts.first { $0.certificate == certificate || $0.addresses.contains(address) }
                ?? SavedHost(id: UUID(), name: info.name, addresses: [], httpsPort: info.httpsPort), info: info, certificate: certificate)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            problem = error is URLError ? HostFinder.Problem.unreachable.localizedDescription : error.localizedDescription
        }
    }

    private func finish(_ host: SavedHost, info: HostInfo, certificate: Data) {
        var host = host
        host.name = info.name
        host.httpsPort = info.httpsPort
        host.certificate = certificate
        host.addresses.removeAll { $0 == address }
        host.addresses.insert(address, at: 0)
        store.update(host)
        dismiss()
        done(host.id)
    }
}
