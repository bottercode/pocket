import Brain
import CaseCore
import Foundation
import PocketKit
import Testing
@testable import PhoneLink

/// The link without a network: what it would send is collected, and the phone's messages are handed straight to it.
@MainActor
struct PhoneLinkTests {
    final class Sent {
        var messages: [Value] = []
        var types: [String] { messages.compactMap { $0["type"]?.string } }
    }

    func makeLink(connected: Bool = true) -> (PhoneLink, Sent) {
        let link = PhoneLink(file: URL.temporaryDirectory.appending(path: UUID().uuidString), macName: "Test Mac")
        let sent = Sent()
        link.transmit = { sent.messages.append($0); return true }
        link.channelOpen = { connected }
        link.pretendPhones(connected ? 1 : 0)
        return (link, sent)
    }

    func soon(_ check: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return check()
    }

    @Test func helloGetsAWelcomeAndTheCurrentQuestion() {
        let (link, sent) = makeLink()
        link.started("a", question: "Text Sam")
        link.step("a", id: "s1", words: "Opening Messages", done: false)
        sent.messages = []
        link.receive(["type": "hello", "device": "iPhone"])
        #expect(sent.types == ["welcome", "started", "step"])
        #expect(sent.messages[0]["mac"] == "Test Mac")
    }

    @Test func aQuestionFromThePhoneReachesCase() {
        let (link, _) = makeLink()
        var asked: [String] = []
        link.onAsk = { id, text in asked.append("\(id): \(text)") }
        link.receive(["type": "ask", "id": "q1", "text": "  What's on my calendar?  "])
        link.receive(["type": "ask", "id": "q2", "text": "   "])
        #expect(asked == ["q1: What's on my calendar?"])
    }

    @Test func approvalsWaitForThePhone() async {
        let (link, sent) = makeLink()
        let answer = Task { await link.approve(Confirmation(title: "Send it?", detail: "to Sam"), ask: "a") }
        #expect(await soon { sent.types.contains("approval") })
        let card = sent.messages.first { $0["type"] == "approval" }?["approval"]
        #expect(card?["title"] == "Send it?")
        link.receive(["type": "decide", "approval": card?["id"] ?? .null, "yes": true])
        #expect(await answer.value)
        #expect(sent.types.last == "approvalClosed")
    }

    @Test func noAnswerMeansNo() async {
        let (link, _) = makeLink()
        let yes = await link.approve(Confirmation(title: "Pay?"), ask: "a", timeout: .milliseconds(50))
        #expect(!yes)
    }

    @Test func phoneToolsGoToThePhoneAndBringBackWhatHappened() async {
        let (link, sent) = makeLink()
        let result = Task { await link.call("phone_location", [:]) }
        #expect(await soon { sent.types.contains("toolCall") })
        let call = sent.messages.first { $0["type"] == "toolCall" }
        #expect(call?["tool"] == "phone_location")
        link.receive(["type": "toolResult", "id": call?["id"] ?? .null, "ok": true, "text": "Near Indiranagar, Bengaluru"])
        #expect(await result.value == Tool.Result("Near Indiranagar, Bengaluru"))
    }

    @Test func aPhoneThatReconnectsGetsTheWaitingCallAgainWithTheSameID() async {
        let (link, sent) = makeLink()
        let result = Task { await link.call("phone_message", ["to": "Sam", "text": "Late"]) }
        #expect(await soon { sent.types.contains("toolCall") })
        let id = sent.messages.first { $0["type"] == "toolCall" }?["id"]
        sent.messages = []
        link.receive(["type": "hello", "device": "iPhone"])
        #expect(sent.types == ["welcome", "toolCall"])
        #expect(sent.messages[1]["id"] == id)
        link.receive(["type": "toolResult", "id": id ?? .null, "ok": true, "text": "Sent."])
        link.receive(["type": "toolResult", "id": id ?? .null, "ok": true, "text": "Sent."])
        #expect(await result.value == Tool.Result("Sent."))
        sent.messages = []
        link.receive(["type": "hello", "device": "iPhone"])
        #expect(sent.types == ["welcome"], "an answered call isn't sent again")
    }

    @Test func aFailedPhoneToolIsAnError() async {
        let (link, sent) = makeLink()
        let result = Task { await link.call("phone_contacts", ["query": "Sam"]) }
        #expect(await soon { sent.types.contains("toolCall") })
        let id = sent.messages.first { $0["type"] == "toolCall" }?["id"] ?? .null
        link.receive(["type": "toolResult", "id": id, "ok": false, "text": "Pocket can't see your contacts."])
        #expect(await result.value == .error("Pocket can't see your contacts."))
    }

    @Test func phoneToolsSayWhenThePhoneIsAway() async {
        let (link, sent) = makeLink(connected: false)
        let result = await link.call("phone_location", [:])
        #expect(result.isError)
        #expect(result.text.contains("Pocket has to be open"))
        #expect(sent.messages.isEmpty)
    }

    @Test func theReplyIsSentInBatchesAndFlushedAtTheEnd() async {
        let (link, sent) = makeLink()
        link.started("a", question: "Hi")
        for text in ["H", "He", "Hel", "Hello"] { link.reply("a", text: text) }
        link.finished("a", error: nil)
        #expect(sent.types == ["started", "reply", "finished"])
        #expect(sent.messages[1]["text"] == "Hello")
        #expect(sent.messages[2]["error"] == .null)
    }

    @Test func pairingIsSavedPrivatelyAndCanBeReplaced() throws {
        let file = URL.temporaryDirectory.appending(path: "pocket-\(UUID().uuidString).json")
        let link = PhoneLink(file: file, macName: "Mac")
        let first = try link.pairAgain(relay: URL(string: "http://127.0.0.1:9")!)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let second = try link.pairAgain(relay: URL(string: "http://127.0.0.1:9")!)
        #expect(first.secret != second.secret)
        link.unpair()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func toolsAreNamedForThePhone() {
        let (link, _) = makeLink()
        let tools = PhoneTools.all(link: link) { _ in true }
        #expect(tools.map(\.name) == PhoneTools.names)
    }
}
