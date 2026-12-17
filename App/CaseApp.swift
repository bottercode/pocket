import AppKit
import CaseCore
import Input
import NotchUI
import PhoneLink
import SwiftUI

@main
struct CaseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            CaseMenu(assistant: appDelegate.assistant, menu: appDelegate.assistant.menu)
        } label: {
            MenuBarMark(assistant: appDelegate.assistant)
        }

        Window("Case", id: CaseMenu.window) {
            CaseWindowView(model: appDelegate.assistant.notchModel, window: appDelegate.assistant.window,
                           confirmations: appDelegate.assistant.approvals)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1180, height: 760)
        .defaultLaunchBehavior(.suppressed)

        Window("Pair your phone", id: CaseMenu.pairWindow) {
            PairPhoneView(phone: appDelegate.assistant.phone)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

private struct MenuBarMark: View {
    let assistant: Assistant
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: CaseMark.menuBarImage())
            .onAppear {
                assistant.openWindow = {
                    openWindow(id: CaseMenu.window)
                    NSApp.activate()
                }
            }
    }
}

private struct CaseMenu: View {
    static let window = "main"
    static let pairWindow = "pair-phone"
    let assistant: Assistant
    let menu: MenuState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(assistant.status)
        Divider()
        Button("Ask Case (tap ⌥⌘)") { assistant.askFromMenu() }
        Button("Open Case") { show(.chat) }
            .keyboardShortcut("o")
        Button("Today's Notes") {
            assistant.showTodaysNotes()
            openWindow(id: Self.window)
            NSApp.activate()
        }
        Button(menu.isTakingMeetingNotes ? "Stop Meeting Notes" : "Take Meeting Notes") { assistant.meetingNotes() }
        Button(assistant.phone.pairing == nil ? "Pair your phone…" : "Pocket (\(assistant.phone.phones > 0 ? "phone connected" : "paired"))…") {
            openWindow(id: Self.pairWindow)
            NSApp.activate()
        }
        Divider()
        #if DEBUG
        Menu("Debug") {
            Menu("Show sample") {
                Button("Meeting") { assistant.toggleSampleRecording() }
                Button("Meeting Offer") { assistant.toggleSampleOffer() }
                Button("Confirmation") {
                    Task { _ = await assistant.confirm(Confirmation(title: "Pay ₹1,499", detail: "Chrome · Checkout – Swiggy")) }
                }
            }
        }
        Divider()
        #endif
        Button("Quit Case") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func show(_ page: WindowModel.Page) {
        assistant.show(page)
        openWindow(id: Self.window)
        NSApp.activate()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let assistant = Assistant()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        Task { await assistant.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Parakeet.closeForQuit()
        OpenMicrophone.shared.stop()
    }

    @objc private func screensChanged() {
        assistant.placePanel()
    }
}
