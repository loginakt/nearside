import SwiftUI

struct StreamScreen: View {
    let session: StreamSession
    let close: () -> Void

    @Environment(HostStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @State private var navigator = MenuNavigator()

    var body: some View {
        ZStack {
            Color.black
            StreamSurface(session: session)
            status
            if store.settings.showsStats { StatsView(stats: session.stats) }
            if session.isMenuShown { StreamMenu(session: session, showsStats: showsStats) } else { menuHandle }
        }
        .ignoresSafeArea()
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .onAppear {
            Rotation.setStreaming(true)
            session.start()
        }
        .onDisappear { Rotation.setStreaming(false) }
        .onChange(of: phase) { _, phase in
            switch phase {
            case .background: session.enteredBackground()
            case .active: session.enteredForeground()
            default: break
            }
        }
        .onChange(of: session.state) { _, state in
            switch state {
            case .ended(nil): close()
            case .ended: navigator.start { if $0 == .choose || $0 == .back { finish() } }
            default: break
            }
        }
    }

    /// Stops listening first, because the games list listens to the same controller next.
    private func finish() {
        navigator.stop()
        close()
    }

    private var showsStats: Binding<Bool> {
        .init(get: { store.settings.showsStats }, set: { store.settings.showsStats = $0 })
    }

    @ViewBuilder private var status: some View {
        switch session.state {
        case .connecting(let step):
            VStack(spacing: 16) {
                ProgressView().controlSize(.large)
                Text(step).foregroundStyle(.secondary)
                Button("Cancel") { session.leave() }.buttonStyle(.bordered)
            }
        case .reconnecting:
            // The last picture stays on screen behind this.
            VStack(spacing: 14) {
                Label("Reconnecting", systemImage: "wifi.exclamationmark").font(.headline)
                    .accessibilityIdentifier("reconnecting")
                Button("Leave") { session.leave() }.buttonStyle(.bordered)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 20))
        case .ended(let message?):
            VStack(spacing: 16) {
                Text(message).multilineTextAlignment(.center).frame(maxWidth: 420).accessibilityIdentifier("ended")
                Button("Close", action: finish).buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 20))
        case .streaming, .ended(nil):
            EmptyView()
        }
    }

    private var menuHandle: some View {
        VStack {
            Button { session.isMenuShown = true } label: {
                // Lights up when there is a suggestion in the menu.
                Capsule().fill(session.betterMode == nil ? .white.opacity(0.28) : Theme.accent).frame(width: 44, height: 5).padding(.horizontal, 30).padding(.vertical, 12)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Stream menu")
            Spacer()
        }
    }
}

private struct StreamMenu: View {
    let session: StreamSession
    @Binding var showsStats: Bool
    /// The row a controller is on.
    @State private var selection: Int? = Gamepads.connectedMask == 0 ? nil : 0

    private struct Row {
        let title: String
        let icon: String
        var role: ButtonRole?
        let action: () -> Void
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).onTapGesture { session.isMenuShown = false }
            VStack(spacing: 10) {
                ForEach(Array(rows.enumerated()), id: \.element.title) { index, row in
                    Button(role: row.role, action: row.action) {
                        Label(row.title, systemImage: row.icon).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .overlay { if index == selection { Capsule().strokeBorder(Theme.accent, lineWidth: 2) } }
                }
            }
            .padding(16)
            .frame(maxWidth: 340)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 24))
        }
        .onAppear { session.onMenuMove = handle }
        .onDisappear { session.onMenuMove = nil }
    }

    private var rows: [Row] {
        var rows = [
            Row(title: session.isKeyboardShown ? "Hide keyboard" : "Keyboard", icon: "keyboard") {
                session.isKeyboardShown.toggle()
                session.isMenuShown = false
            },
            Row(title: showsStats ? "Hide stats" : "Stats", icon: "chart.xyaxis.line") {
                showsStats.toggle()
                session.isMenuShown = false
            },
            Row(title: "Leave, keep game running", icon: "rectangle.portrait.and.arrow.right") { session.leave() },
            Row(title: "Close game on PC", icon: "xmark.circle", role: .destructive) { session.leave(quitGame: true) },
        ]
        if let better = session.betterMode {
            rows.insert(Row(title: "Switch to \(better.description)", icon: "sparkles.tv") { session.switchToBetterMode() }, at: 0)
        }
        return rows
    }

    private func handle(_ move: MenuNavigator.Move) {
        let rows = rows
        switch move {
        case .next: selection = min((selection ?? -1) + 1, rows.count - 1)
        case .previous: selection = max((selection ?? 1) - 1, 0)
        case .choose: if let selection, rows.indices.contains(selection) { rows[selection].action() }
        case .back: session.isMenuShown = false
        }
    }
}

private struct StatsView: View {
    let stats: StreamSession.Stats

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(stats.mode.description), showing \(stats.fps)")
            Text("Using \(mbps(stats.receivedKbps)) of \(mbps(stats.targetKbps)) Mbps")
            Text("Network \(stats.roundTripMs.map(String.init) ?? "–") ms with \(ms(stats.networkQueueMs)) ms of queue, PC \(ms(stats.hostMs)) ms, hold \(ms(stats.holdMs)) ms")
            Text("Queue \(ms(stats.queueMs)) ms, worst \(ms(stats.worstQueueMs)) ms, longest gap \(ms(stats.longestGapMs)) ms")
            Text("Decoding \(ms(stats.decodeMs)) ms, skipped ahead \(stats.skips)×")
            Text("Lost \(stats.totalLost) of \(stats.totalFrames + stats.totalLost) frames, sound gaps \(stats.soundGaps)")
            Text("Started in \(stats.startMs) ms, reconnected \(stats.reconnects)×, last took \(stats.lastRecoveryMs) ms")
        }
        .font(.caption2.monospacedDigit())
        .padding(8)
        .background(.black.opacity(0.55), in: .rect(cornerRadius: 8))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .padding(.leading, 60).padding(.bottom, 16)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("stats")
    }

    private func mbps(_ kbps: Int) -> String { String(format: "%.1f", Double(kbps) / 1000) }
    private func ms(_ value: Double) -> String { String(format: "%.1f", value) }
}
