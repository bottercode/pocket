import Foundation
import Testing
@testable import PocketKit

struct WebCompatibilityTests {
    struct Fixture: Decodable {
        let secret: String
        let room: String
        let frame: String
    }

    /// Made by test/support/make-swift-fixture.mjs from the web app's own crypto.
    let fixture = try! JSONDecoder().decode(
        Fixture.self,
        from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "web-fixture.json"))
    )

    @Test func derivesTheSameRoomAsTheWeb() throws {
        let pairing = try Pairing(relay: URL(string: "https://relay.example")!, secret: fixture.secret)
        #expect(pairing.room == fixture.room)
    }

    @Test func opensWhatTheWebSealed() throws {
        let pairing = try Pairing(relay: URL(string: "https://relay.example")!, secret: fixture.secret)
        let message = try pairing.unseal(fixture.frame)
        #expect(message["from"] == "phone")
        #expect(message["body"]?["text"] == "Héllo from the web ✓")
        #expect(message["at"]?.number == 1_800_000_000_000)
    }

    @Test func aDifferentSecretCantOpenIt() throws {
        let stranger = try Pairing(relay: URL(string: "https://relay.example")!, secret: Pairing.newSecret())
        #expect(throws: (any Error).self) { try stranger.unseal(fixture.frame) }
    }
}

struct PairingTests {
    @Test func readsTheLinkTheMacShows() throws {
        let secret = Pairing.newSecret()
        let pairing = try Pairing(link: "https://pocket.example.app/#k=\(secret)")
        #expect(pairing.relay.absoluteString == "https://pocket.example.app")
        #expect(pairing.secret == secret)
        #expect(pairing.link == "https://pocket.example.app/#k=\(secret)")
        #expect(pairing.socketURL(role: "mac")?.absoluteString == "wss://pocket.example.app/ws?room=\(pairing.room)&role=mac")
        let local = try Pairing(link: "http://127.0.0.1:8787/#k=\(secret)")
        #expect(local.socketURL(role: "phone")?.absoluteString.hasPrefix("ws://127.0.0.1:8787/ws?") == true)
    }

    @Test func refusesBrokenLinks() {
        #expect(throws: PairingError.notALink) { try Pairing(link: "caselink://pair?k=abc") }
        #expect(throws: PairingError.notALink) { try Pairing(link: "https://pocket.example.app/") }
        #expect(throws: PairingError.badSecret) { try Pairing(link: "https://pocket.example.app/#k=short") }
        #expect(throws: PairingError.badSecret) { try Pairing(link: "https://pocket.example.app/#k=\(String(repeating: "+", count: 43))") }
    }

    @Test func sealsAndOpensItsOwnMessages() throws {
        let pairing = try Pairing(relay: URL(string: "https://relay.example")!, secret: Pairing.newSecret())
        let body: Value = ["type": "toolResult", "id": "t1", "ok": true, "text": "Sent ✓", "count": 3]
        let frame = try pairing.seal(body)
        #expect(try pairing.unseal(frame) == body)
        #expect(try pairing.seal(body) != frame, "a new nonce each time")
    }
}

struct ReplayGuardTests {
    @Test func refusesEchoesRepeatsAndStaleMessages() {
        var replay = ReplayGuard(expectedFrom: "phone")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func message(from: String = "phone", id: String = UUID().uuidString, secondsAgo: Double = 0) -> Value {
            ["v": 1, "from": .string(from), "id": .string(id), "at": .number((now.timeIntervalSince1970 - secondsAgo) * 1000),
             "body": ["type": "ask"]]
        }
        let ask = message(id: "one")
        let answers = [
            replay.accept(ask, now: now),
            replay.accept(ask, now: now),
            replay.accept(message(from: "mac"), now: now),
            replay.accept(message(secondsAgo: 301), now: now),
            replay.accept(["v": 1, "from": "phone"], now: now),
        ]
        #expect(answers == [true, false, false, false, false])
    }
}

struct StateTests {
    @Test func snapshotKeepsWhatRebuildsTheCurrentQuestion() {
        var snapshot = Snapshot()
        snapshot.record(["type": "started", "ask": "old", "text": "old"])
        snapshot.record(["type": "started", "ask": "a", "text": "new"])
        snapshot.record(["type": "step", "ask": "a", "id": "s", "words": "Opening Notes", "done": false])
        snapshot.record(["type": "step", "ask": "a", "id": "s", "words": "Opened Notes", "done": true])
        snapshot.record(["type": "reply", "ask": "a", "text": "Hi"])
        snapshot.record(["type": "reply", "ask": "a", "text": "Hi there"])
        snapshot.record(["type": "approval", "ask": "a", "approval": ["id": "p", "title": "Send?"]])
        snapshot.record(["type": "reply", "ask": "old", "text": "late"])
        #expect(snapshot.messages.map { $0["type"]?.string } == ["started", "step", "reply", "approval"])
        #expect(snapshot.messages[2]["text"] == "Hi there")
        snapshot.record(["type": "approvalClosed", "id": "p"])
        #expect(snapshot.messages.count == 3)
    }

    @Test func conversationSurvivesAReplayAndMarksLostWork() {
        let messages: [Value] = [
            ["type": "started", "ask": "a", "text": "Text Sam"],
            ["type": "step", "ask": "a", "id": "s", "words": "Writing a message", "done": false],
            ["type": "approval", "ask": "a", "approval": ["id": "p", "title": "Send?"]],
        ]
        var once = Conversation()
        once.asked("a", "Text Sam")
        messages.forEach { once.apply($0) }
        var twice = once
        messages.forEach { twice.apply($0) }
        #expect(once == twice)
        #expect(once.running?.approvals.map(\.id) == ["p"])

        once.apply(["type": "welcome", "mac": "Mac"])
        #expect(once.turns[0].state == .lost)
        once.apply(["type": "started", "ask": "a", "text": "Text Sam"])
        #expect(once.turns[0].state == .running)
        once.apply(["type": "finished", "ask": "a", "error": nil])
        #expect(once.turns[0].state == .done)
        #expect(once.turns[0].steps.allSatisfy { $0.done })
    }

    @Test func backoffDoublesThenWaitsThirtySeconds() {
        #expect((1...7).map(PocketProtocol.retryDelay(afterAttempt:)) == [1, 2, 4, 8, 16, 30, 30])
    }
}

/// Runs only against a live relay: `POCKET_RELAY=http://127.0.0.1:8787 swift test`.
@MainActor
struct LiveRelayTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["POCKET_RELAY"] != nil))
    func macAndPhoneTalkThroughTheRelay() async throws {
        let relay = URL(string: ProcessInfo.processInfo.environment["POCKET_RELAY"]!)!
        let pairing = try Pairing(relay: relay, secret: Pairing.newSecret())
        let mac = PocketChannel(role: .mac, pairing: pairing)
        let phone = PocketChannel(role: .phone, pairing: pairing)
        var macHeard: [Value] = [], phoneHeard: [Value] = [], phonesSeen: [Double] = []
        mac.onMessage = { macHeard.append($0) }
        mac.onRelayNote = { if let count = $0["phones"]?.number { phonesSeen.append(count) } }
        phone.onMessage = { phoneHeard.append($0) }
        mac.start()
        phone.start()
        defer { mac.stop(); phone.stop() }

        func soon(_ check: () -> Bool) async -> Bool {
            for _ in 0..<100 where !check() { try? await Task.sleep(for: .milliseconds(50)) }
            return check()
        }
        #expect(await soon { mac.state == .open && phone.state == .open && phonesSeen.last == 1 })
        #expect(phone.send(["type": "ask", "id": "q", "text": "hi"]))
        #expect(await soon { macHeard.first?["text"] == "hi" })
        #expect(mac.send(["type": "toolCall", "id": "t", "tool": "phone_location", "input": [:]]))
        #expect(await soon { phoneHeard.first?["tool"] == "phone_location" })
    }
}
