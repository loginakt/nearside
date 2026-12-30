import SwiftUI

struct SettingsView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Form {
                Section {
                    Toggle("Automatic quality", isOn: $store.settings.picksQuality)
                    if store.settings.picksQuality {
                        limit("Limit on Wi-Fi", value: $store.settings.maxMbps, in: 10...150)
                        limit("Limit on mobile data", value: $store.settings.maxMbpsOnMobile, in: 2...100)
                    } else {
                        limit("Bitrate", value: $store.settings.manualMbps, in: 1...150)
                        Picker("Picture", selection: $store.settings.manualMode) {
                            Text("Full resolution").tag(StreamMode?.none)
                            ForEach(modes, id: \.self) { Text($0.description).tag(StreamMode?.some($0)) }
                        }
                    }
                } header: { Text("Picture") } footer: {
                    Text(store.settings.picksQuality
                        ? "Adjusts to your connection while you play. An hour at 30 Mbps uses about 13 GB."
                        : "Stays at this bitrate even if the connection can't keep up.")
                }
                Section {
                    Toggle("Even out motion", isOn: $store.settings.evensOutMotion)
                    Toggle("HDR", isOn: $store.settings.hdr)
                } footer: {
                    Text("Evening out motion holds frames for a few milliseconds when the connection is uneven. Turn it off for the least possible lag.")
                }
                Section("Extras") {
                    Toggle("Also play sound on the PC", isOn: $store.settings.playSoundOnPC)
                    Toggle("Show stats while playing", isOn: $store.settings.showsStats)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private var modes: [StreamMode] {
        let size = UIScreen.main.nativeBounds.size
        return StreamMode.choices(screenWidth: Int(size.width), screenHeight: Int(size.height),
                                  maxFPS: max(60, UIScreen.main.maximumFramesPerSecond))
    }

    private func limit(_ title: String, value: Binding<Int>, in range: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: "\(value.wrappedValue) Mbps")
            Slider(value: .init(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0) }),
                   in: Double(range.lowerBound)...Double(range.upperBound)) { Text(title) }
        }
    }
}
