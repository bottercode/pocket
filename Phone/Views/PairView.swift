import SwiftUI

struct PairView: View {
    @Environment(AppModel.self) private var model
    @State private var scanning = false
    @State private var pasting = false
    @State private var pasted = ""

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.tint)
            VStack(spacing: 10) {
                Text("Pair with your Mac")
                    .font(.largeTitle.bold())
                Text("Pocket thinks with Case on your Mac, using your Claude subscription, and does things on this iPhone. On your Mac, open Case's menu and choose Pair your phone.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let problem = model.pairingProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Spacer()
            VStack(spacing: 12) {
                if QRScanner.isAvailable {
                    Button {
                        scanning = true
                    } label: {
                        Label("Scan the code on your Mac", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                Button("Paste a pairing link") { pasting = true }
                    .controlSize(.large)
            }
        }
        .padding(28)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScanner { code in
                    scanning = false
                    model.pair(with: code)
                }
                .ignoresSafeArea()
                .navigationTitle("Scan the pairing code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } }
                }
            }
        }
        .alert("Paste the pairing link", isPresented: $pasting) {
            TextField("https://…/#k=…", text: $pasted)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Pair") {
                model.pair(with: pasted)
                pasted = ""
            }
            Button("Cancel", role: .cancel) { pasted = "" }
        } message: {
            Text("Choose Copy link under the code on your Mac.")
        }
    }
}
