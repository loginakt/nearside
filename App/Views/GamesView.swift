import GameController
import SwiftUI

struct GamesView: View {
    let hostID: SavedHost.ID
    /// True while a stream covers this screen, when the controller belongs to the game.
    let isPlaying: Bool
    let play: (HostApp, SavedHost) -> Void

    @Environment(HostStore.self) private var store
    @Environment(NetworkWatcher.self) private var network
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [HostApp] = []
    @State private var art: [Int: UIImage] = [:]
    @State private var runningID: Int?
    @State private var problem: String?
    @State private var isLoading = true
    @State private var selection: Int?
    @State private var navigator = MenuNavigator()
    @State private var toReplace: HostApp?

    private let columns = [GridItem(.adaptive(minimum: 130, maximum: 190), spacing: 16)]

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 20) {
                    ForEach(apps) { app in
                        Button { choose(app) } label: {
                            GameCard(app: app, art: art[app.id], isRunning: app.id == runningID, isSelected: app.id == selection)
                        }
                        .buttonStyle(.plain)
                        .id(app.id)
                        .accessibilityIdentifier("game-\(app.title)")
                    }
                }
                .padding(20)
            }
            .onChange(of: selection) { _, id in withAnimation { scroll.scrollTo(id, anchor: .center) } }
        }
        .background(Theme.background)
        .overlay {
            if let problem, apps.isEmpty {
                ContentUnavailableView {
                    Label("Can't reach this PC", systemImage: "wifi.exclamationmark")
                } description: { Text(problem) } actions: {
                    Button("Try again") { Task { await load() } }.buttonStyle(.borderedProminent).foregroundStyle(.black)
                }
            } else if isLoading, apps.isEmpty {
                ProgressView()
            }
        }
        .navigationTitle(store.host(hostID)?.name ?? "PC")
        .refreshable { await load() }
        .task(id: [network.changes, isPlaying ? 1 : 0]) { if !isPlaying { await load() } }
        .onChange(of: isPlaying, initial: true) { if isPlaying { navigator.stop() } else { navigator.start(handle) } }
        .onDisappear { navigator.stop() }
        .confirmationDialog(
            "Close the game that's running?", isPresented: .init(get: { toReplace != nil }, set: { if !$0 { toReplace = nil } }),
            titleVisibility: .visible, presenting: toReplace
        ) { app in
            Button("Close it and start \(app.title)", role: .destructive) { start(app) }
        } message: { _ in Text("Anything you haven't saved in it will be lost.") }
    }

    private func load() async {
        guard let host = store.host(hostID) else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let identity = try await ClientIdentity.load()
            let found = try await HostFinder.reach(host, identity: identity, usesVPN: network.usesVPN)
            let list = try await found.connection.apps()
            (apps, runningID, problem) = (list, found.info.runningAppID, nil)
            for app in list where art[app.id] == nil {
                guard !Task.isCancelled else { return }
                if let data = try? await found.connection.boxArt(appID: app.id), let image = UIImage(data: data) {
                    art[app.id] = await image.byPreparingThumbnail(ofSize: CGSize(width: 400, height: 534)) ?? image
                }
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    private func choose(_ app: HostApp) {
        if let runningID, runningID != app.id { toReplace = app } else { start(app) }
    }

    private func start(_ app: HostApp) {
        guard let host = store.host(hostID) else { return }
        play(app, host)
    }

    private func handle(_ move: MenuNavigator.Move) {
        // Closing a game can lose progress, so that answer has to be a deliberate touch.
        if toReplace != nil {
            if move == .back { toReplace = nil }
            return
        }
        if move == .back { return dismiss() }
        guard !apps.isEmpty else { return }
        let index = apps.firstIndex { $0.id == selection }
        switch move {
        case .next: selection = apps[min((index ?? -1) + 1, apps.count - 1)].id
        case .previous: selection = apps[max((index ?? 1) - 1, 0)].id
        case .choose: if let index { choose(apps[index]) }
        case .back: break
        }
    }
}

private struct GameCard: View {
    let app: HostApp
    let art: UIImage?
    let isRunning: Bool
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.aspectRatio(3 / 4, contentMode: .fit)
                .overlay {
                    if let art {
                        Image(uiImage: art).resizable().scaledToFill()
                    } else {
                        Theme.card.overlay { Text(app.title).font(.headline).multilineTextAlignment(.center).padding(8) }
                    }
                }
                .clipShape(.rect(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(isSelected ? Theme.accent : .white.opacity(0.08), lineWidth: isSelected ? 3 : 1) }
                .overlay(alignment: .topTrailing) {
                    if isRunning {
                        Text("Running").font(.caption.bold()).foregroundStyle(.black)
                            .padding(.horizontal, 8).padding(.vertical, 4).background(Theme.accent, in: .capsule).padding(8)
                    }
                }
            Text(app.title).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .scaleEffect(isSelected ? 1.04 : 1)
        .animation(.snappy(duration: 0.2), value: isSelected)
        .contentShape(.rect)
    }
}

/// Lets a controller work the app's own screens, since iPhone doesn't move focus with one by itself.
@MainActor
final class MenuNavigator {
    enum Move { case next, previous, choose, back }
    private var observer: NSObjectProtocol?
    private var handler: ((Move) -> Void)?

    func start(_ handler: @escaping (Move) -> Void) {
        stop()
        self.handler = handler
        GCController.controllers().forEach(listen)
        observer = NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { if let controller = note.object as? GCController { self?.listen(controller) } }
        }
    }

    func stop() {
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        handler = nil
        for pad in GCController.controllers().compactMap(\.extendedGamepad) {
            pad.dpad.valueChangedHandler = nil
            pad.buttonA.pressedChangedHandler = nil
            pad.buttonB.pressedChangedHandler = nil
        }
    }

    private func listen(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        controller.handlerQueue = .main
        pad.dpad.valueChangedHandler = { [weak self] _, x, y in
            let move: Move? = x > 0.5 || y < -0.5 ? .next : x < -0.5 || y > 0.5 ? .previous : nil
            if let move { Task { @MainActor in self?.handler?(move) } }
        }
        pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in self?.handler?(.choose) } }
        }
        pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in self?.handler?(.back) } }
        }
    }
}
