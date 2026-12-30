import SwiftUI

struct StreamScreen: View {
    let session: StreamSession
    let close: () -> Void

    @Environment(HostStore.self) private var store
    @Environment(\.scenePhase) private var phase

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
            if state == .ended(nil) { close() }
        }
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
                Button("Close", action: close).buttonStyle(.borderedProminent).foregroundStyle(.black)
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

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).onTapGesture { session.isMenuShown = false }
            VStack(spacing: 10) {
                if let better = session.betterMode {
                    row("Switch to \(better.description)", icon: "sparkles.tv") { session.switchToBetterMode() }
                }
                row(session.isKeyboardShown ? "Hide keyboard" : "Keyboard", icon: "keyboard") {
                    session.isKeyboardShown.toggle()
                    session.isMenuShown = false
                }
                row(showsStats ? "Hide stats" : "Stats", icon: "chart.xyaxis.line") {
                    showsStats.toggle()
                    session.isMenuShown = false
                }
                row("Leave, keep game running", icon: "rectangle.portrait.and.arrow.right") { session.leave() }
                row("Close game on PC", icon: "xmark.circle", role: .destructive) { session.leave(quitGame: true) }
            }
            .padding(16)
            .frame(maxWidth: 340)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 24))
        }
    }

    private func row(_ title: String, icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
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
