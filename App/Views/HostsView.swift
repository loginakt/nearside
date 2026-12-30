import SwiftUI

struct HostsView: View {
    let isPlaying: Bool
    let play: (HostApp, SavedHost) -> Void

    @Environment(HostStore.self) private var store
    @State private var discovery = HostDiscovery()
    @State private var pairing: PairingTarget?
    @State private var isAdding = false
    @State private var showsSettings = false
    @State private var path: [SavedHost.ID] = []
    @State private var hasOpened = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !store.hosts.isEmpty {
                    Section("Your PCs") {
                        ForEach(store.hosts) { host in
                            NavigationLink(value: host.id) { HostRow(name: host.name, detail: host.addresses.first?.description ?? "") }
                                .swipeActions { Button("Remove", role: .destructive) { store.remove(host.id) } }
                        }
                    }
                    .listRowBackground(Theme.card)
                }
                if !newlyFound.isEmpty {
                    Section("Found on your network") {
                        ForEach(newlyFound, id: \.address) { found in
                            Button { pairing = PairingTarget(address: found.address) } label: {
                                HostRow(name: found.name, detail: "Tap to pair")
                            }
                        }
                    }
                    .listRowBackground(Theme.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .overlay { if store.hosts.isEmpty && newlyFound.isEmpty { emptyState } }
            .navigationTitle("Nearside")
            .navigationDestination(for: SavedHost.ID.self) { id in GamesView(hostID: id, isPlaying: isPlaying, play: play) }
            .toolbar {
                Button("Settings", systemImage: "gearshape") { showsSettings = true }
                Button("Add PC", systemImage: "plus") { isAdding = true }
            }
        }
        .sheet(isPresented: $showsSettings) { SettingsView() }
        .sheet(isPresented: $isAdding) { AddHostView { pairing = PairingTarget(address: $0) } }
        .sheet(item: $pairing) { target in PairView(address: target.address) { path = [$0] } }
        .onAppear {
            discovery.start()
            // Most people have one PC, so go straight to its games.
            if !hasOpened, store.hosts.count == 1 { path = [store.hosts[0].id] }
            hasOpened = true
        }
        .onDisappear { discovery.stop() }
    }

    private struct Found { let name: String; let address: HostAddress }

    private var newlyFound: [Found] {
        let known = Set(store.hosts.flatMap(\.addresses))
        return discovery.found.filter { !known.contains($0.value) }.map { Found(name: $0.key, address: $0.value) }
            .sorted { $0.name < $1.name }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No PCs yet", systemImage: "desktopcomputer")
        } description: {
            Text("PCs on this network that run Sunshine, Apollo or Vibepollo appear here. You can also add one by address.")
        } actions: {
            Button("Add by address") { isAdding = true }.buttonStyle(.borderedProminent).foregroundStyle(.black)
        }
    }
}

struct PairingTarget: Identifiable {
    let address: HostAddress
    var id: HostAddress { address }
}

private struct HostRow: View {
    let name: String
    let detail: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline).foregroundStyle(.primary)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct AddHostView: View {
    let done: (HostAddress) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("192.168.1.20 or my-pc", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityIdentifier("address")
                    .onSubmit(add)
                Section {} footer: {
                    Text("To play away from home, use your PC's VPN address, such as the one Tailscale shows.")
                }
            }
            .navigationTitle("Add a PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Next", action: add).disabled(HostAddress(text) == nil) }
            }
        }
        .presentationDetents([.medium])
    }

    private func add() {
        guard let address = HostAddress(text) else { return }
        dismiss()
        // One sheet has to close before the next can open.
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            done(address)
        }
    }
}
