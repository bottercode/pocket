import Foundation

public struct Step: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public var words: String
    public var done: Bool
}

public struct Approval: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public var title: String
    public var detail: String?
}

public struct Turn: Identifiable, Sendable, Equatable, Codable {
    public enum State: String, Sendable, Equatable, Codable {
        case running, done, failed
        /// The connection dropped while it ran and the Mac no longer has it.
        case lost
    }

    public let id: String
    public var question: String
    public var steps: [Step] = []
    public var reply = ""
    public var approvals: [Approval] = []
    public var state = State.running
    public var error: String?
}

/// What the phone shows. Applying a message twice changes nothing, so the replay after reconnecting is safe.
public struct Conversation: Sendable, Equatable, Codable {
    public private(set) var turns: [Turn] = []

    public init(turns: [Turn] = []) {
        self.turns = turns
    }

    public var running: Turn? { turns.last { $0.state == .running } }

    public mutating func asked(_ id: String, _ text: String) {
        if index(of: id) == nil { turns.append(Turn(id: id, question: text)) }
    }

    public mutating func apply(_ message: Value) {
        let ask = message["ask"]?.string ?? ""
        switch message["type"]?.string {
        case "welcome":
            for index in turns.indices where turns[index].state == .running { turns[index].state = .lost }
        case "cleared":
            turns = []
        case "started":
            if let index = index(of: ask) {
                if turns[index].state == .lost { turns[index].state = .running }
            } else {
                turns.append(Turn(id: ask, question: message["text"]?.string ?? ""))
            }
        case "step":
            guard let id = message["id"]?.string else { return }
            update(ask) { turn in
                let step = Step(id: id, words: message["words"]?.string ?? "", done: message["done"]?.bool ?? false)
                if let found = turn.steps.firstIndex(where: { $0.id == id }) { turn.steps[found] = step } else { turn.steps.append(step) }
            }
        case "reply":
            update(ask) { $0.reply = message["text"]?.string ?? "" }
        case "approval":
            guard let card = message["approval"], let id = card["id"]?.string else { return }
            update(ask) { turn in
                if !turn.approvals.contains(where: { $0.id == id }) {
                    turn.approvals.append(Approval(id: id, title: card["title"]?.string ?? "", detail: card["detail"]?.string))
                }
            }
        case "approvalClosed":
            let id = message["id"]?.string
            for index in turns.indices { turns[index].approvals.removeAll { $0.id == id } }
        case "finished":
            update(ask) { turn in
                turn.approvals = []
                turn.error = message["error"]?.string
                turn.state = turn.error == nil ? .done : .failed
                for step in turn.steps.indices { turn.steps[step].done = true }
            }
        default:
            return
        }
    }

    private func index(of id: String) -> Int? { turns.firstIndex { $0.id == id } }

    private mutating func update(_ ask: String, _ change: (inout Turn) -> Void) {
        guard let index = index(of: ask) else { return }
        if turns[index].state == .lost { turns[index].state = .running }
        change(&turns[index])
    }
}
