import SwiftUI

@main
struct NearsideApp: App {
    @UIApplicationDelegateAdaptor(Rotation.self) private var rotation
    @State private var store = HostStore()
    @State private var network = NetworkWatcher()
    @State private var session: StreamSession?

    var body: some Scene {
        WindowGroup {
            HostsView(isPlaying: session != nil, play: play)
                .environment(store)
                .environment(network)
                .fullScreenCover(item: $session) { session in
                    StreamScreen(session: session) { self.session = nil }
                        .environment(store)
                }
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }

    private func play(_ app: HostApp, on host: SavedHost) {
        guard session == nil, let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen else { return }
        session = StreamSession(host: host, app: app, store: store, network: network, screen: screen)
    }
}

/// Turns the phone sideways while streaming.
@MainActor
final class Rotation: NSObject, UIApplicationDelegate {
    static func setStreaming(_ isStreaming: Bool) {
        allowed = isStreaming ? .landscape : normal
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: allowed))
        scene?.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    private static let normal: UIInterfaceOrientationMask = UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    private static var allowed = normal

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.allowed
    }
}

enum Theme {
    static let accent = Color(red: 0.96, green: 0.78, blue: 0.42)
    static let background = LinearGradient(
        colors: [Color(red: 0.07, green: 0.08, blue: 0.13), Color(red: 0.02, green: 0.02, blue: 0.04)],
        startPoint: .top, endPoint: .bottom)
    static let card = Color.white.opacity(0.07)
}
