import AppKit
import CaseCore
import Observation

@Observable
public final class NotchModel {
    public enum Mode: Equatable {
        case resting
        case listening
        case typing
        case conversation
        case hint(String)
        case notice(Notice)
        case setup(Setup)

        public var isHint: Bool {
            if case .hint = self { true } else { false }
        }

        // A hint like "Didn't catch that" shows inside the chat when one is on screen, or is about to be again once
        // listening or typing ends; otherwise it shows on its own.
        public static func hintGoesInChat(now current: Mode, before previous: Mode, hasChat: Bool) -> Bool {
            guard hasChat else { return false }
            return switch current {
            case .conversation: true
            case .listening, .typing: previous == .conversation
            default: false
            }
        }

        public static func toComeBackTo(from current: Mode, before previous: Mode) -> Mode {
            switch current {
            case .typing, .listening, .hint: previous
            default: current
            }
        }
    }

    public var mode = Mode.resting
    // Shown in the chat in place of its keys for a moment.
    public var chatHint: ChatHint?
    public var heard = ""
    public var heardDraft = ""
    public var level = 0.0
    public var draft = ""
    public var exchanges: [Exchange] = [] {
        didSet { if exchanges.isEmpty { hidden = nil } }
    }
    public private(set) var hidden: Mode?
    public var recording: Recording?
    public var meetingLevel = 0.0
    public var offer: MeetingOffer?
    public var onOfferTake: () -> Void = {}
    public var onOfferDismiss: () -> Void = {}
    public var onMeetingPause: () -> Void = {}
    public var onMeetingResume: () -> Void = {}
    public var onMeetingStop: () -> Void = {}
    public var meetingNotes: MeetingNotesCard?
    public var onOpenMeetingNotes: (String) -> Void = { _ in }
    public var messageCard: IncomingMessage?
    public var onDismissMessage: (String) -> Void = { _ in }
    public var isMessageCardHidden = false
    // A message that came in while the notch is open on a chat, shown under the answer instead of as a card.
    public var messageInChat: IncomingMessage?
    // The message on the card the user was looking at when they started talking or typing: what they say next may be
    // their reply to it. It's shown as a quote above what they say, and handed to the chat once.
    public var replyingTo: WhatsAppMessage?
    // The Case window is in front showing the chat, so an approval in the chat shows there and the notch stays shut.
    public var windowShowsChat = false
    public var notchSize = CGSize(width: 180, height: 32)
    public var screenHeight: CGFloat = NSScreen.main?.frame.height ?? 900
    public var hasNotch = true

    public var isOnboarding = false

    public var onSubmit: (String) -> Void = { _ in }
    public var onRetry: () -> Void = {}
    public var onClose: () -> Void = {}
    public var onSetup: (SetupButton) -> Void = { _ in }
    public var lookUpFile: (String) -> FileLookup = { _ in .notAFile }
    public var onOpenFile: (URL) -> Void = { _ in }
    // A page of the window, like Reminders, from a card in an answer.
    public var onOpenPage: (WindowModel.Page) -> Void = { _ in }

    public init() {}

    // A hidden message card is told about first: it's waiting for the user, a chat only for a tap.
    public var hiddenChat: HiddenChat? {
        if isMessageCardHidden { return .message }
        guard hidden != nil else { return nil }
        return exchanges.last?.status == .working ? .answering : .ready
    }

    public func hide() {
        guard !exchanges.isEmpty, mode != .resting else { return }
        hidden = mode.isHint ? .conversation : mode
        mode = .resting
    }

    public func bringBack() -> Mode? {
        guard let shown = hidden else { return nil }
        hidden = nil
        mode = shown
        return shown
    }

    public func forgetHidden() {
        hidden = nil
    }
}

public enum HiddenChat: Equatable {
    case answering, ready, message

    var label: String {
        switch self {
        case .answering: "Case is still answering"
        case .ready: "Case's answer is ready. Tap Option Command to see it."
        case .message: "A message is waiting. Tap Option Command to see it."
        }
    }
}

public struct ChatHint: Equatable {
    public var text: String
    public var isError: Bool

    public init(_ text: String, isError: Bool) {
        self.text = text
        self.isError = isError
    }
}

// A question and Case's answer, live in the notch and the window: the answer is its parts in the order they happened.
public struct Exchange: Equatable, Identifiable {
    public enum Status: Equatable {
        case working, done, stopped
        case failed(String)
    }

    public let id: String
    public var question: String
    public var source: String?
    public var asked: Date
    public var ended: Date?
    // The message this question replied to, shown above it.
    public var repliesTo: QuotedMessage?
    public var parts: [AnswerPart] = []
    public var status = Status.working
    public var used: [ChatLog.Used] = []

    public init(question: String, id: String = UUID().uuidString, asked: Date = .now) {
        self.id = id
        self.question = question
        self.asked = asked
    }

    // Case's words, without its steps.
    public var answer: String { parts.text }

    // What Case is doing now, shown under the answer while it works: a helper's step running, or the step itself.
    public var step: String? {
        guard case .step(let step)? = parts.last, step.state == .running else { return nil }
        return step.inner?.last(where: { $0.state == .running })?.label ?? step.label
    }

    // Every step, helpers' steps after their helper's, in order.
    public var allSteps: [Step] { parts.steps.flatMap(\.withInner) }

    public var waitingApproval: Step? { allSteps.first { $0.approval?.decision == .waiting } }

    public mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        if case .text(let before)? = parts.last {
            parts[parts.count - 1] = .text(before + text)
        } else {
            parts.append(.text(text))
        }
    }

    // A step starts, in the answer or, with a parent, among that helper's steps. It may be there already, when its
    // approval or outcome got here before Claude's word of it.
    public mutating func start(_ step: Step, in parent: String? = nil) {
        let merge = { (known: inout Step) in
            known.name = step.name
            known.app = step.app
            known.label = step.label
            known.input = step.input
            known.summary = step.summary
            known.count = step.count
            known.card = step.card
            known.sites = known.sites ?? step.sites
            known.inner = known.inner ?? step.inner
        }
        guard !change(step.id, merge) else { return }
        if let parent, change(parent, { $0.inner = ($0.inner ?? []) + [step] }) { return }
        parts.append(.step(step))
    }

    public mutating func finish(_ id: String, failed: Bool, sites: [String] = []) {
        change(id) { step in
            if step.state == .running { step.state = failed ? .failed : .done }
            if !sites.isEmpty { step.sites = sites }
        }
    }

    // Case stopped to ask before a step; the step that's running when there's no id for it, or one made for it.
    @discardableResult
    public mutating func ask(_ confirmation: Confirmation, on id: String?) -> String {
        let id = id ?? allSteps.last(where: { $0.state == .running && $0.approval == nil && !$0.isHelper })?.id ?? "approval-" + UUID().uuidString
        if !change(id, { $0.approval = .init(confirmation) }) {
            parts.append(.step(Step(id: id, name: "approval", label: confirmation.title, approval: .init(confirmation))))
        }
        return id
    }

    public mutating func decide(_ id: String, allowed: Bool) {
        change(id) { step in
            guard step.approval?.decision == .waiting else { return }
            step.approval?.decision = allowed ? .allowed : .cancelled
        }
    }

    // What a tool said came of its step. Without an id it's the step running that hasn't said yet: a tool says it from
    // inside its own call.
    public mutating func record(_ outcome: StepOutcome, on id: String?) {
        let id = id ?? allSteps.last(where: { $0.state == .running && $0.outcome == nil && !$0.isHelper })?.id ?? "outcome-" + UUID().uuidString
        if !change(id, { step in
            step.outcome = outcome.words
            if outcome.failed { step.state = .failed }
        }) {
            parts.append(.step(Step(id: id, name: "", label: outcome.words, state: outcome.failed ? .failed : .done, outcome: outcome.words)))
        }
    }

    // The answer stopped or failed: steps that never heard back didn't finish, a helper's included.
    public mutating func stopSteps() {
        func stopped(_ step: Step) -> Step {
            var step = step
            if step.state == .running { step.state = .failed }
            step.inner = step.inner?.map(stopped)
            return step
        }
        parts = parts.map { part in
            guard case .step(let step) = part else { return part }
            return .step(stopped(step))
        }
    }

    // Changes the step with this id, wherever it is: in the answer or among a helper's steps.
    @discardableResult
    private mutating func change(_ id: String, _ update: (inout Step) -> Void) -> Bool {
        for index in parts.indices {
            guard case .step(var step) = parts[index], Self.change(id, in: &step, update) else { continue }
            parts[index] = .step(step)
            return true
        }
        return false
    }

    private static func change(_ id: String, in step: inout Step, _ update: (inout Step) -> Void) -> Bool {
        if step.id == id {
            update(&step)
            return true
        }
        guard var inner = step.inner else { return false }
        for index in inner.indices where change(id, in: &inner[index], update) {
            step.inner = inner
            return true
        }
        return false
    }
}

extension Exchange {
    public init(_ turn: ChatLog.Turn) {
        self.init(question: turn.question, id: turn.id, asked: turn.asked)
        source = turn.source
        ended = turn.ended
        repliesTo = turn.repliesTo
        // A saved turn is never live: nothing in it is still running or waiting for an answer.
        func settled(_ step: Step) -> Step {
            var step = step
            if step.approval?.decision == .waiting { step.approval?.decision = .cancelled }
            step.inner = step.inner?.map(settled)
            return step
        }
        parts = turn.parts.map { part in
            guard case .step(let step) = part else { return part }
            return .step(settled(step))
        }
        stopSteps()
        used = turn.used
        status = switch turn.status {
        case .done: .done
        case .stopped, .unfinished: .stopped
        case .failed(let message): .failed(message)
        }
    }
}

extension ChatLog.Turn {
    public init(_ exchange: Exchange) {
        let status: Status = switch exchange.status {
        case .working: .unfinished
        case .done: .done
        case .stopped: .stopped
        case .failed(let message): .failed(message)
        }
        self.init(id: exchange.id, question: exchange.question, source: exchange.source, asked: exchange.asked, repliesTo: exchange.repliesTo,
                  parts: exchange.parts, used: exchange.used, status: status, ended: exchange.ended)
    }
}

public enum FileLookup: Equatable {
    case found(FileRef)
    case missing(String)
    case notAFile
}

public struct FileRef: Equatable, Hashable {
    public var url: URL
    public var folder: String

    public init(url: URL, folder: String) {
        self.url = url
        self.folder = folder
    }
}

public struct Notice: Equatable {
    public enum Style: Equatable {
        case copied
        case recorded
    }

    public var style: Style
    public var title: String
    public var detail: String
    public var picture: NSImage?

    public init(_ style: Style, title: String, detail: String = "", picture: NSImage? = nil) {
        self.style = style
        self.title = title
        self.detail = detail
        self.picture = picture
    }
}

public struct Recording: Equatable {
    public var name: String
    public var started: Date
    public var pausedFor: TimeInterval = 0
    public var pausedAt: Date?
    public var level: Double

    public init(name: String, started: Date, pausedFor: TimeInterval = 0, pausedAt: Date? = nil, level: Double = 0) {
        self.name = name
        self.started = started
        self.pausedFor = pausedFor
        self.pausedAt = pausedAt
        self.level = level
    }

    public var isPaused: Bool { pausedAt != nil }

    public var place: String { Self.place(name) }

    public static let room = "Meeting"
    public static let inPerson = "In person"

    public static func place(_ name: String) -> String {
        switch name {
        case "FaceTime", "WhatsApp": "On a \(call(name))"
        default: "In a \(call(name))"
        }
    }

    public static func call(_ name: String) -> String {
        switch name {
        case room: "meeting"
        case "Google Meet": "Google Meet"
        case "Microsoft Teams": "Teams call"
        case "Slack": "Slack huddle"
        case "": "call"
        default: "\(name) call"
        }
    }

    public var timerStart: Date { started + pausedFor }

    public func elapsed(at now: Date) -> TimeInterval {
        max(0, (pausedAt ?? now).timeIntervalSince(started) - pausedFor)
    }

    public static var sample: Recording {
        Recording(name: "Google Meet", started: .now - 724, level: 0.7)
    }
}

public enum Setup: Equatable {
    case checklist([SetupRow])
    case held(question: String, detail: String)
    case ready
}

public struct SetupRow: Equatable, Identifiable {
    public enum State: Equatable {
        case later
        case current(action: String)
        case waiting(action: String, sends: SetupButton, isWatched: Bool)
        case done(String)
    }

    public var id: String
    public var title: String
    public var why: String
    public var state: State

    public init(id: String, title: String, why: String, state: State) {
        self.id = id
        self.title = title
        self.why = why
        self.state = state
    }

    public var isDone: Bool {
        if case .done = state { true } else { false }
    }
}

public enum SetupButton: Sendable {
    case primary, reopen
}
