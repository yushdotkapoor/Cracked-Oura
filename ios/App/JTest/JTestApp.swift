// The J test build's app (design v3 J; scheme "OuraRing (J test)"; docs/dev/ring-device-tests.md): one page that
// runs tests J1 to J4 on the ring once, disconnects, and shows a report to copy. Its RingCore is compiled into
// this target with RING_J_TEST (ios/project.yml), so PairingFlow, DrainEngine and every command outside the
// J set do not exist here; it has no key, no state, no server and no background work. Compiled only with
// Apple's SDK, and only by the J target.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit

@main
struct JTestApp: App {
    var body: some Scene {
        WindowGroup { JTestPage() }
    }
}

/// The page's state. One run at a time.
@MainActor
final class JTestModel: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var result: JTest.Result?
    @Published var copied = false

    func run() {
        guard !running else { return }
        running = true
        result = nil
        copied = false
        Task {
            let notes = JTest.Notes()
            let transport = BLECentral.shared.transport(peripheralId: nil, log: notes)
            let done = await JTest.run(transport: transport, clock: SystemClock(), digest: CryptoKitDigest(), notes: notes)
            self.result = done
            self.running = false
        }
    }
}

struct JTestPage: View {
    @StateObject private var model = JTestModel()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Put the ring on its charger next to this iPhone. The Oura app's Bluetooth access must be off. Keep this app open: the run takes about 20 seconds, then it disconnects.")
                    Button(model.running ? "Running…" : "Run J1 to J4") { model.run() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.running)
                    if let result = model.result {
                        if let serial = result.serial {
                            Text("The ring's serial, for `cli ring authorise`. It is not in the report; do not paste it anywhere public.")
                            Text(serial)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                        Button(model.copied ? "Copied" : "Copy the report") {
                            UIPasteboard.general.string = result.text
                            model.copied = true
                        }
                        .buttonStyle(.bordered)
                        Text(result.text)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Ring J test")
        }
    }
}
#endif
