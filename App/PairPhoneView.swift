import CoreImage.CIFilterBuiltins
import PhoneLink
import SwiftUI

/// The window that pairs a phone: a QR code to scan with the iPhone's camera or the Pocket app.
struct PairPhoneView: View {
    let phone: PhoneLink
    @State private var problem: String?
    @State private var copied = false
    @State private var relay = PhoneLink.defaultRelay.absoluteString

    var body: some View {
        VStack(spacing: 18) {
            Text("Pair your phone")
                .font(.title2.weight(.semibold))
            if let link = phone.pairing?.link {
                Image(nsImage: Self.qr(link))
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 240, height: 240)
                    .padding(12)
                    .background(.white, in: .rect(cornerRadius: 14))
                Text(phone.phones > 0 ? "\(phone.phones) phone\(phone.phones == 1 ? "" : "s") connected"
                                      : "Scan it in Pocket on your iPhone, or with the Camera to use Pocket in Safari.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack {
                    Button(copied ? "Copied" : "Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link, forType: .string)
                        copied = true
                    }
                    Button("New code") { pair() }
                        .help("Makes a new code. Phones paired before have to scan again.")
                    Button("Unpair", role: .destructive) { phone.unpair() }
                }
                Text("Anyone with this code can ask Case for you. Keep it to yourself.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                Text("Pocket lets you ask Case from your iPhone, and lets Case act on the phone: texts, calls, maps, Shortcuts.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Make a pairing code") { pair() }
                    .buttonStyle(.borderedProminent)
            }
            DisclosureGroup("Relay") {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("https://your-relay.example", text: $relay)
                        .textFieldStyle(.roundedBorder)
                    Text("Where your Mac and phone meet; it passes sealed messages it can't read. To keep it on your Wi-Fi instead, run `npm start` in the Pocket folder and use http://\(PhoneLink.localAddress ?? "this-mac"):8787. Changing it makes a new code.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
            .font(.callout)
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red)
            }
        }
        .padding(28)
        .frame(width: 380)
    }

    private func pair() {
        guard let url = URL(string: relay.trimmingCharacters(in: .whitespaces)), ["http", "https"].contains(url.scheme), url.host != nil else {
            problem = "The relay has to be an http or https address."
            return
        }
        UserDefaults.standard.set(url.absoluteString, forKey: "PocketRelay")
        do {
            try phone.pairAgain(relay: url)
            problem = nil
            copied = false
        } catch {
            problem = "Couldn't save the pairing: \(error.localizedDescription)"
        }
    }

    static func qr(_ text: String) -> NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent)
        else { return NSImage() }
        return NSImage(cgImage: image, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
