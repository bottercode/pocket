import Foundation
import Observation
import PocketKit
import UIKit

@MainActor
@Observable
final class AppModel {
    private(set) var pairing: Pairing?
    private(set) var channel: PocketChannel?
    private(set) var conversation = Conversation()
    private(set) var macOnline = false
    private(set) var macName: String?
    var pairingProblem: String?

    @ObservationIgnored private let actions = PhoneActions()
    /// Each phone tool call by id: nil while it runs, then its result. A repeat of the id (the Mac sends calls again
    /// after a reconnect) gets the kept result instead of running twice: texting someone twice is worse than not at all.
    @ObservationIgnored private var toolsRun: [String: PhoneActions.Result?] = [:]

    init() {
        if let link = PairingStore.load(), let saved = try? Pairing(link: link) {
            pairing = saved
            connect(saved)
        }
        #if DEBUG
        tryFromLaunchArguments()
        #endif
    }

    #if DEBUG
    /// For trying the app from a script: `-pair <link>` pairs, `-ask <text>` asks once connected.
    private func tryFromLaunchArguments() {
        let arguments = UserDefaults.standard
        if let link = arguments.string(forKey: "pair") { pair(with: link) }
        guard let question = arguments.string(forKey: "ask") else { return }
        Task {
            for _ in 0..<150 where !isConnected { try? await Task.sleep(for: .milliseconds(100)) }
            _ = ask(question)
        }
    }
    #endif

    var isConnected: Bool { channel?.state == .open && macOnline }

    func pair(with text: String) {
        do {
            let pairing = try Pairing(link: text)
            try PairingStore.save(pairing.link)
            pairingProblem = nil
            conversation = Conversation()
            self.pairing = pairing
            connect(pairing)
        } catch let problem as PairingError {
            pairingProblem = switch problem {
            case .notALink: "That isn't a Pocket pairing code."
            case .badSecret: "This pairing code is damaged. Make a new one on your Mac."
            }
        } catch {
            pairingProblem = "Couldn't save the pairing on this iPhone."
        }
    }

    func forget() {
        channel?.stop()
        channel = nil
        PairingStore.delete()
        pairing = nil
        macOnline = false
        macName = nil
        conversation = Conversation()
    }

    /// Returns false when the Mac isn't there, so the question stays in the box.
    func ask(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID().uuidString.lowercased()
        guard !text.isEmpty, isConnected, let channel, channel.send(["type": "ask", "id": .string(id), "text": .string(text)]) else {
            return false
        }
        conversation.asked(id, text)
        return true
    }

    func decide(_ approval: Approval, yes: Bool) {
        channel?.send(["type": "decide", "approval": .string(approval.id), "yes": .bool(yes)])
    }

    func stop(_ turn: Turn) {
        channel?.send(["type": "stop", "ask": .string(turn.id)])
    }

    func newChat() {
        if channel?.send(["type": "newChat"]) != true { conversation = Conversation() }
    }

    func wake() {
        channel?.reconnectNow()
    }

    /// Links back into Pocket, such as Shortcuts saying a run finished.
    func opened(_ url: URL) {
        if url.scheme == "https" || url.absoluteString.contains("#k=") {
            pair(with: url.absoluteString)
        } else {
            actions.opened(url)
        }
    }

    private func connect(_ pairing: Pairing) {
        channel?.stop()
        let channel = PocketChannel(role: .phone, pairing: pairing)
        channel.onRelayNote = { [weak self] note in
            guard let self, let online = note["mac"]?.bool else { return }
            macOnline = online
            if online { channel.send(["type": "hello", "device": .string(UIDevice.current.name)]) }
        }
        channel.onMessage = { [weak self] body in self?.receive(body) }
        channel.start()
        self.channel = channel
    }

    private func answer(_ id: String, _ result: PhoneActions.Result) {
        channel?.send(["type": "toolResult", "id": .string(id), "ok": .bool(result.ok), "text": .string(result.text)])
    }

    private func receive(_ body: Value) {
        switch body["type"]?.string {
        case "welcome":
            macName = body["mac"]?.string
            conversation.apply(body)
        case "toolCall":
            guard let id = body["id"]?.string, let tool = body["tool"]?.string else { return }
            if let seen = toolsRun[id] {
                if let result = seen { answer(id, result) }
                return
            }
            toolsRun[id] = .some(nil)
            Task {
                let result = await actions.run(tool, input: body["input"] ?? [:])
                toolsRun[id] = result
                answer(id, result)
            }
        default:
            conversation.apply(body)
        }
    }
}
