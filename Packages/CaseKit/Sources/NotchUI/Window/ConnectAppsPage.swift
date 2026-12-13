import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct ConnectAppsPage: View {
    let window: WindowModel

    var body: some View {
        if window.whatsApp.showsCode {
            LinkWhatsApp(window: window)
        } else {
            VStack(spacing: 0) {
                PageHeader(title: "Connect apps", detail: "Apps Case uses for you. What it knows about each one is in Memory.") { EmptyView() }
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionTitle(title: "Built in")
                            VStack(spacing: 0) {
                                ForEach(window.builtInApps) { app in
                                    AppLine(id: app.id, name: app.name, use: app.use) {
                                        if app.isAllowed {
                                            Text("On").font(WindowStyle.label).foregroundStyle(Theme.faint)
                                        } else {
                                            LinkText(title: "Allow ↗", color: Theme.accent) { window.onAllowApp(app.id) }
                                                .font(WindowStyle.label)
                                        }
                                    }
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            SectionTitle(title: "Connect")
                            AppLine(id: "whatsapp", name: "WhatsApp", use: whatsAppLine) { whatsAppAction }
                        }
                    }
                    .frame(maxWidth: WindowStyle.column + 40, alignment: .leading)
                    .padding(.horizontal, 48)
                    .padding(.vertical, 28)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var whatsAppLine: String {
        if case .connected(let number) = window.whatsApp { return "Connected · \(number)" }
        return "New messages show in the notch, and Case writes the reply you mean"
    }

    @ViewBuilder private var whatsAppAction: some View {
        switch window.whatsApp {
        case .connected:
            Button("Disconnect", action: window.onDisconnectWhatsApp).buttonStyle(.danger)
        case .notConnected, .linking, .failed:
            Button("Connect", action: window.onConnectWhatsApp).buttonStyle(.primary)
        }
    }
}

private struct AppLine<Trailing: View>: View {
    var id: String
    var name: String
    var use: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ConnectionIcon(id: id)
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.ink)
                Text(use).font(.system(size: 13)).foregroundStyle(Theme.faint).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            trailing.fixedSize()
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Separator() }
    }
}

// The app's own icon when it's installed, otherwise a plain symbol: WhatsApp links without its desktop app.
private struct ConnectionIcon: View {
    let id: String

    private static let apps: [String: (bundle: String, symbol: String)] = [
        "messages": ("com.apple.MobileSMS", "message.fill"),
        "contacts": ("com.apple.AddressBook", "person.crop.rectangle"),
        "reminders": ("com.apple.reminders", "checklist"),
        "chrome": ("com.google.Chrome", "globe"),
        "whatsapp": ("net.whatsapp.WhatsApp", "bubble.left.fill"),
    ]

    var body: some View {
        let app = Self.apps[id]
        if let bundle = app?.bundle, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: app?.symbol ?? "app")
                .font(.system(size: 21))
                .foregroundStyle(Theme.muted)
        }
    }
}

private struct LinkWhatsApp: View {
    let window: WindowModel

    private static let steps = ["Open WhatsApp on your phone", "Tap Settings, then Linked devices", "Tap Link a device",
                                "Point your phone at this code"]

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Connect WhatsApp", detail: "Case links as a device, like WhatsApp on a computer.",
                       back: ("Connect apps", window.onCancelWhatsApp)) { EmptyView() }
            ScrollView {
                HStack(alignment: .top, spacing: 36) {
                    code
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(Array(Self.steps.enumerated()), id: \.offset) { index, step in
                            HStack(spacing: 12) {
                                Text("\(index + 1)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.onAccent)
                                    .frame(width: 22, height: 22)
                                    .background(Theme.accent, in: Circle())
                                Text(step).font(.system(size: 14)).foregroundStyle(Theme.ink)
                            }
                        }
                        status.padding(.top, 10)
                    }
                    .padding(.top, 6)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: WindowStyle.column + 40, alignment: .leading)
                .padding(.horizontal, 48)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var code: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Group {
            if case .linking(let text?) = window.whatsApp, let image = QRCode.image(text) {
                Image(decorative: image, scale: 1).interpolation(.none).resizable().padding(14).background(.white, in: shape)
            } else {
                shape.fill(WindowStyle.card).overlay {
                    if case .linking = window.whatsApp {
                        VStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Getting a code").font(WindowStyle.small).foregroundStyle(Theme.faint)
                        }
                    }
                }
            }
        }
        .frame(width: 220, height: 220)
        .accessibilityLabel("Code to scan with WhatsApp")
    }

    @ViewBuilder private var status: some View {
        switch window.whatsApp {
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Text(message).font(WindowStyle.label).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
                Button("Try again", action: window.onConnectWhatsApp).buttonStyle(.ghost)
            }
        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StatusDot(color: Theme.muted, pulsing: true)
                    Text("Waiting for your phone").font(WindowStyle.label).foregroundStyle(Theme.muted)
                }
                Text("A new code every 20 seconds").font(Theme.detail).foregroundStyle(Theme.faint)
            }
        }
    }
}

enum QRCode {
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
