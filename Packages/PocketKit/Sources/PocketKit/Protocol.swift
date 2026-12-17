import Foundation

/// What the phone and the Mac say inside the sealed envelope. The same as web/shared/protocol.js.
///
/// Phone to Mac: hello {device} · ask {id, text} · decide {approval, yes} · stop {ask} · newChat {}
///               toolResult {id, ok, text}
/// Mac to phone: welcome {mac, version} · started {ask, text} · step {ask, id, words, done} · reply {ask, text}
///               approval {ask, approval: {id, title, detail}} · approvalClosed {id} · finished {ask, error} · cleared {}
///               toolCall {id, tool, input}
public enum PocketProtocol {
    public static let version = 1
    /// How far apart the clocks may be, and how long a message stays valid.
    public static let freshFor: TimeInterval = 5 * 60

    static func envelope(from role: String, body: Value) -> Value {
        ["v": .number(Double(version)), "from": .string(role), "id": .string(UUID().uuidString.lowercased()),
         "at": .number((Date.now.timeIntervalSince1970 * 1000).rounded()), "body": body]
    }

    /// Waits 1, 2, 4, 8, 16, then 30 seconds between tries.
    public static func retryDelay(afterAttempt attempt: Int) -> Double {
        min(30, pow(2, Double(max(0, attempt - 1))))
    }
}

/// Refuses what a relay could do without the key: bounce a message back to its sender,
/// send an old one again, or repeat one. Sealing stops forgery; this stops replay.
public struct ReplayGuard: Sendable {
    let expectedFrom: String
    private var seen: [String: Double] = [:]

    public init(expectedFrom: String) {
        self.expectedFrom = expectedFrom
    }

    public mutating func accept(_ message: Value, now: Date = .now) -> Bool {
        guard message["v"]?.number == Double(PocketProtocol.version), message["from"]?.string == expectedFrom,
              let id = message["id"]?.string, let at = message["at"]?.number, message["body"]?["type"]?.string != nil
        else { return false }
        let nowMS = now.timeIntervalSince1970 * 1000
        let window = PocketProtocol.freshFor * 1000
        guard abs(nowMS - at) <= window, seen[id] == nil else { return false }
        seen = seen.filter { nowMS - $0.value <= window }
        seen[id] = at
        return true
    }
}

/// The Mac's record of the question it's on, as the fewest messages that rebuild it,
/// sent to a phone that connects or comes back so it's up to date.
public struct Snapshot: Sendable {
    public private(set) var messages: [Value] = []

    public init() {}

    var current: String? {
        messages.first?["type"]?.string == "started" ? messages.first?["ask"]?.string : nil
    }

    public mutating func record(_ message: Value) {
        switch message["type"]?.string {
        case "started":
            messages = [message]
        case "cleared":
            messages = []
        case "approvalClosed":
            let id = message["id"]?.string
            messages.removeAll { $0["type"]?.string == "approval" && $0["approval"]?["id"]?.string == id }
        case "step", "reply", "approval", "finished":
            guard let ask = message["ask"]?.string, ask == current else { return }
            if let index = messages.firstIndex(where: { replaces($0, with: message) }) {
                messages[index] = message
            } else {
                messages.append(message)
            }
        default:
            return
        }
    }

    private func replaces(_ old: Value, with new: Value) -> Bool {
        switch new["type"]?.string {
        case "step": old["type"]?.string == "step" && old["id"] == new["id"]
        case "reply", "finished": old["type"] == new["type"]
        default: false
        }
    }
}
