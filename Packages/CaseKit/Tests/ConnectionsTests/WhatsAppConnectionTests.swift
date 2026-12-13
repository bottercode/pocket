import CaseCore
import Foundation
@testable import Connections
import Testing

// A fake helper that acts like the real one: it links at once, sends unless the text says "fail", answers contacts,
// sends a message when asked, and quits on "logout".
private let helper = """
    echo '{"event":"connected","number":"+919845012345"}'
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -n 's/.*"id":"\\([^"]*\\)".*/\\1/p')
      case "$line" in
        *'"logout"'*) echo '{"event":"loggedOut"}'; exit 0 ;;
        *'"text":"fail'*) echo "{\\"event\\":\\"sendFailed\\",\\"id\\":\\"$id\\",\\"reason\\":\\"not on WhatsApp\\"}" ;;
        *'"text":"hang'*) ;;
        *'"text":"die'*) exit 4 ;;
        *'"text":"incoming'*) echo '{"event":"message","message":{"id":"in1","chat":"priya@s.whatsapp.net","chatName":"Priya","sender":"priya@s.whatsapp.net","senderName":"Priya","kind":"text","text":"Reached?","time":1765450000}}'; echo "{\\"event\\":\\"sent\\",\\"id\\":\\"$id\\"}" ;;
        *'"send"'*) echo "{\\"event\\":\\"sent\\",\\"id\\":\\"$id\\"}" ;;
        *'"contacts"'*) echo "{\\"event\\":\\"contacts\\",\\"id\\":\\"$id\\",\\"contacts\\":[{\\"chat\\":\\"priya@s.whatsapp.net\\",\\"name\\":\\"Priya Sharma\\",\\"number\\":\\"+9198\\"}]}" ;;
      esac
    done
    """

@MainActor
struct WhatsAppConnectionTests {
    private let fake: FakeWhatsAppHelper
    private var clock = Date(timeIntervalSince1970: 1_765_450_000)

    init() throws { fake = try FakeWhatsAppHelper(helper) }

    private func connection(session: Bool = true, answerWithin: Duration = .seconds(5), now: @escaping () -> Date = { .now },
                            forgetSession: @escaping () -> Void = {}) -> WhatsAppConnection {
        WhatsAppConnection(launch: { [fake] in try fake.start() }, hasSession: { session }, forgetSession: forgetSession, now: now,
                           restartAfter: .milliseconds(50), answerWithin: answerWithin)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func nothingStartsWithoutASession() async {
        let whatsApp = connection(session: false)
        whatsApp.start()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await whatsApp.status() == .notConnected)
    }

    @Test func aSavedSessionConnectsAndSaysSince() async {
        let whatsApp = connection(now: { Date(timeIntervalSince1970: 100) })
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        #expect(await whatsApp.status() == .connected(number: "+919845012345", since: Date(timeIntervalSince1970: 100)))
    }

    @Test func sendingWaitsForWhatsAppsAnswer() async throws {
        let whatsApp = connection()
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        try await whatsApp.send("Reaching by 8", to: "priya@s.whatsapp.net")
        await #expect(throws: WhatsAppFailure.notSent("not on WhatsApp")) { try await whatsApp.send("fail please", to: "x@s.whatsapp.net") }
        #expect(WhatsAppFailure.notSent("not on WhatsApp").localizedDescription == "That number isn't on WhatsApp.")
    }

    @Test func sendFailureReasonsReadPlainly() {
        func words(_ reason: String) -> String { WhatsAppFailure.notSent(reason).localizedDescription }
        #expect(words("mention ambiguous").hasPrefix("More than one group member matches"))
        #expect(words("mention missing").hasPrefix("I couldn't match a tag"))
        #expect(words("mention unavailable").hasSuffix("Nothing was sent."))
        #expect(words("timed out") == "WhatsApp didn't send it.")
        #expect(words("") == "WhatsApp didn't send it.")
    }

    @Test func manySendsAtOnceEachGetTheirOwnAnswer() async {
        let whatsApp = connection()
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        var sends: [Task<Bool, Never>] = []
        for i in 0..<30 {
            let text = i % 3 == 0 ? "fail \(i)" : "ok \(i)"
            sends.append(Task { @MainActor in (try? await whatsApp.send(text, to: "c@s.whatsapp.net")) != nil })
        }
        var sent = 0
        for send in sends where await send.value { sent += 1 }
        #expect(sent == 20)
    }

    @Test func noAnswerMeansMaybeNotSent() async {
        let whatsApp = connection(answerWithin: .milliseconds(300))
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        await #expect(throws: WhatsAppFailure.noAnswer) { try await whatsApp.send("hang on", to: "c@s.whatsapp.net") }
    }

    @Test func aHelperThatDiesMidSendFailsTheSendAndComesBack() async {
        let whatsApp = connection()
        var stops = 0
        whatsApp.onStopped = { stops += 1 }
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        await #expect(throws: WhatsAppFailure.noAnswer) { try await whatsApp.send("die now", to: "c@s.whatsapp.net") }
        #expect(stops == 1)
        try? await Task.sleep(for: .milliseconds(300))
        await #expect(throws: Never.self) { try await whatsApp.send("after restart", to: "c@s.whatsapp.net") }
    }

    @Test func itStopsRestartingAfterAFewQuickCrashes() async {
        let whatsApp = connection(now: { Date(timeIntervalSince1970: 0) })
        var stops = 0
        whatsApp.onStopped = { stops += 1 }
        whatsApp.start()
        for _ in 0..<6 {
            await waitUntil { whatsApp.isHelperRunning && whatsApp.isConnected }
            try? await whatsApp.send("die", to: "c@s.whatsapp.net")
            try? await Task.sleep(for: .milliseconds(200))
        }
        #expect(stops == WhatsAppConnection.mostRestarts + 1, "it came back 3 times, then stayed down; stopped \(stops)")
        #expect(!whatsApp.isHelperRunning)
    }

    @Test func aHelperThatRanForAWhileGetsItsRestartsBack() async {
        var now = Date(timeIntervalSince1970: 0)
        let whatsApp = connection(now: { now })
        var stops = 0
        whatsApp.onStopped = { stops += 1 }
        whatsApp.start()
        for _ in 0..<6 {
            await waitUntil { whatsApp.isHelperRunning && whatsApp.isConnected }
            now += WhatsAppConnection.healthyRun
            try? await whatsApp.send("die", to: "c@s.whatsapp.net")
            try? await Task.sleep(for: .milliseconds(200))
        }
        #expect(stops == 6, "each crash came after a long healthy run; stopped \(stops)")
        #expect(whatsApp.isHelperRunning)
    }

    @Test func sendingWhileNotConnectedFailsAtOnce() async {
        let whatsApp = connection(session: false)
        await #expect(throws: WhatsAppFailure.notConnected) { try await whatsApp.send("hi", to: "c@s.whatsapp.net") }
        #expect(await whatsApp.contacts().isEmpty)
    }

    @Test func incomingMessagesLandInTheInbox() async throws {
        let whatsApp = connection()
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        try await whatsApp.send("incoming please", to: "c@s.whatsapp.net")
        await waitUntil { !whatsApp.messages.isEmpty }
        let inbox = await whatsApp.inbox()
        #expect(inbox.conversations().first?.name == "Priya")
        #expect(inbox.messages(in: "priya@s.whatsapp.net", last: 5).map(\.text) == ["Reached?"])
    }

    @Test func contactsAreAskedOnceThenRemembered() async {
        var now = Date(timeIntervalSince1970: 0)
        let whatsApp = connection(now: { now })
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        #expect(await whatsApp.contacts() == [WhatsAppContact(chat: "priya@s.whatsapp.net", name: "Priya Sharma", number: "+9198")])
        whatsApp.stop()
        #expect(await whatsApp.contacts().count == 1, "the list from a minute ago is used")
        now += 10 * 60
        #expect(await whatsApp.contacts().count == 1, "and kept when it can't ask again")
    }

    @Test func disconnectingForgetsEverything() async throws {
        let whatsApp = connection()
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        try await whatsApp.send("incoming please", to: "c@s.whatsapp.net")
        await waitUntil { !whatsApp.messages.isEmpty }
        _ = await whatsApp.contacts()
        whatsApp.logout()
        #expect(await whatsApp.status() == .notConnected)
        #expect(await whatsApp.inbox().isEmpty)
        #expect(await whatsApp.contacts().isEmpty)
    }

    @Test func cancellingBeforeLinkingStopsTheHelperEvenIfASessionFileIsThere() async throws {
        let unlinked = try FakeWhatsAppHelper(#"echo '{"event":"notLinked"}'; while read -r line; do :; done"#)
        let whatsApp = WhatsAppConnection(launch: { try unlinked.start() }, hasSession: { true })
        whatsApp.link()
        await waitUntil { whatsApp.isHelperRunning }
        whatsApp.cancel()
        await waitUntil { !whatsApp.isHelperRunning }
        #expect(!whatsApp.isHelperRunning, "a session file left by an unscanned code doesn't keep it running")
    }

    @Test func cancellingWhileLinkedKeepsItRunning() async {
        let whatsApp = connection()
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        whatsApp.cancel()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(whatsApp.isHelperRunning && whatsApp.isConnected)
    }

    @Test func disconnectingWhenTheHelperCantStartStillDeletesTheLogin() async {
        var forgot = 0
        let whatsApp = WhatsAppConnection(launch: { throw CocoaError(.fileNoSuchFile) }, hasSession: { true }, forgetSession: { forgot += 1 })
        whatsApp.logout()
        #expect(forgot == 1)
        #expect(await whatsApp.status() == .notConnected)
    }

    @Test func disconnectingLeavesDeletingToTheHelperWhenItRuns() async {
        var forgot = 0
        let whatsApp = connection(forgetSession: { forgot += 1 })
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        whatsApp.logout()
        await waitUntil { !whatsApp.isHelperRunning }
        #expect(forgot == 0, "the helper unlinks on the phone first, then deletes it")
        #expect(!whatsApp.isHelperRunning, "and quits")
    }

    @Test func newMessagesAndUnlinkingArePassedOn() async throws {
        let whatsApp = connection()
        var messages: [String] = [], unlinked = 0
        whatsApp.onMessage = { messages.append($0.id) }
        whatsApp.onUnlinked = { unlinked += 1 }
        whatsApp.start()
        await waitUntil { whatsApp.isConnected }
        try await whatsApp.send("incoming please", to: "c@s.whatsapp.net")
        await waitUntil { !messages.isEmpty }
        #expect(messages == ["in1"])
        whatsApp.logout()
        whatsApp.logout()
        #expect(unlinked == 1, "once, and only when it was linked")
    }
}
