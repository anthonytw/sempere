import SwiftUI
import SempereAppCore

/// "Copy Nearby Log" and a share link for the nearby join's event log (`NearbyLog`), on the join and Add Device screens: the
/// way to get what the link did off a device without Xcode. The log holds no note content, key, word or vault secret.
struct NearbyLogButtons: View {
    let idPrefix: String
    @State private var copied = false

    private static var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }

    private static var platform: String {
        #if targetEnvironment(macCatalyst)
        "Mac Catalyst"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        #endif
    }

    private func text() -> String { NearbyLog.shared.export(appVersion: Self.version, platform: Self.platform) }

    var body: some View {
        HStack {
            Button(copied ? LocalizedStringKey("Log Copied") : LocalizedStringKey("Copy Nearby Log"), systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = text()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            .help("Copy what the nearby link did, to send to the developer")
            .accessibilityIdentifier("\(idPrefix).copyNearbyLog")
            ShareLink(item: text(), subject: Text("Sempere nearby log")) { Label("Share", systemImage: "square.and.arrow.up") }
                .labelStyle(.iconOnly)
                .help("Share the nearby log")
                .accessibilityIdentifier("\(idPrefix).shareNearbyLog")
        }
        .font(.footnote)
    }
}
