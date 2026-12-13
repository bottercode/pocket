import CaseCore
import Foundation

// Shows new messages one at a time: as a heads-up card when the notch is free, or as a line under the chat when the notch is
// open on a finished answer. The user replies from the chat: tapping or holding ⌥⌘ while either shows hands its message to
// the chat. A message stays until the user dismisses it (Esc or its Dismiss button) or replies; ↑ tucks the card behind a dot until
// ⌥⌘ is tapped. When the chat closes, a line not replied to becomes a card.
@MainActor
public final class MessageCards {
    public struct Timing {
        public var checkFreeEvery = Duration.seconds(1)
        public var retellAgeEvery = Duration.seconds(60)

        public init() {}
    }

    private let model: NotchModel
    private let timing: Timing
    private let isFree: () -> Bool
    private let fitsInChat: () -> Bool
    private let now: () -> Date
    private(set) var cards = WhatsAppCards()
    private var isHidden = false
    private var waiting: Task<Void, Never>?
    private var ageing: Task<Void, Never>?

    public init(model: NotchModel, timing: Timing = Timing(), now: @escaping () -> Date = { .now }, isFree: @escaping () -> Bool,
                fitsInChat: @escaping () -> Bool = { false }) {
        self.model = model
        self.timing = timing
        self.now = now
        self.isFree = isFree
        self.fitsInChat = fitsInChat
        model.onDismissMessage = { [weak self] id in
            guard let self, self.isShown || self.isInChat, self.cards.current?.message.id == id else { return }
            self.dismiss()
        }
    }

    // MARK: Messages

    public func receive(_ message: WhatsAppMessage) {
        guard cards.receive(message, at: now()) else { return }
        refresh()
    }

    // The account was unlinked: every card goes.
    public func removeAll() {
        cards.removeAll()
        isHidden = false
        refresh()
    }

    // MARK: Keys

    public var isShown: Bool { model.messageCard != nil }
    var isInChat: Bool { model.messageInChat != nil }

    public func dismiss() {
        guard let card = cards.current else { return }
        cards.dismiss(card.id)
        refresh()
    }

    // ↑: the message waits behind a dot. Returns whether that's all ↑ does: a line under the chat goes with the chat.
    public func hide() -> Bool {
        guard isShown || isInChat else { return false }
        let wasCard = isShown
        isHidden = true
        refresh()
        return wasCard
    }

    // ⌥⌘ tap: a hidden card comes back first.
    public func bringBack() -> Bool {
        guard isHidden else { return false }
        isHidden = false
        refresh()
        return true
    }

    // The user started talking or typing: the message they were looking at makes way, and comes back once the notch is
    // free again unless they replied. Returns it, so the chat knows what a reply is to.
    @discardableResult
    public func stepAside() -> WhatsAppMessage? {
        guard isShown || isInChat, let card = cards.current else { return nil }
        show(nil)
        watch()
        return card.message
    }

    // Case sent a reply in that chat: its message is answered, unless a newer one came in meanwhile.
    public func replied(in chat: String, upTo time: Date) {
        guard cards.answered(chat, upTo: time) else { return }
        refresh()
    }

    // MARK: Showing

    private enum Place: Equatable {
        case card, chat
    }

    private func refresh() {
        if cards.current == nil { isHidden = false }
        model.isMessageCardHidden = isHidden
        guard let card = cards.current, !isHidden else { return show(nil) }
        let place: Place? = isShown || isFree() ? .card : fitsInChat() ? .chat : nil
        let message = IncomingMessage(card, waiting: cards.waitingBehind, now: now())
        show(place.map { ($0, message) })
        if place != .card { watch() }
        if place != nil { retellAgeWhileShown() }
    }

    private func show(_ shown: (place: Place, message: IncomingMessage)?) {
        let card = shown?.place == .card ? shown?.message : nil
        let line = shown?.place == .chat ? shown?.message : nil
        if model.messageCard != card { model.messageCard = card }
        if model.messageInChat != line { model.messageInChat = line }
    }

    // "now" becomes "5 min" on a message left showing.
    private func retellAgeWhileShown() {
        guard ageing == nil else { return }
        ageing = Task { [weak self, timing] in
            while let self, !Task.isCancelled, self.isShown || self.isInChat {
                try? await Task.sleep(for: timing.retellAgeEvery)
                guard let card = self.cards.current else { continue }
                let time = IncomingMessage.age(of: card.message.time, now: self.now())
                if self.model.messageCard?.id == card.message.id { self.model.messageCard?.time = time }
                if self.model.messageInChat?.id == card.message.id { self.model.messageInChat?.time = time }
            }
            self?.ageing = nil
        }
    }

    // A message not on a card keeps checking for its place: a card once the notch is free, a line while the chat has room.
    private func watch() {
        guard waiting == nil else { return }
        waiting = Task { [weak self, timing] in
            while let self, !Task.isCancelled, !self.isShown, self.cards.current != nil, !self.isHidden {
                try? await Task.sleep(for: timing.checkFreeEvery)
                if self.isFree() || self.fitsInChat() != self.isInChat { self.refresh() }
            }
            self?.waiting = nil
        }
    }
}

// MARK: What the card shows

extension IncomingMessage {
    init(_ card: WhatsAppCards.Card, waiting: Int, now: Date) {
        let message = card.message
        self.init(id: message.id, app: "WhatsApp", sender: message.senderName ?? message.chatName ?? "Someone",
                  group: message.isGroup ? message.chatName : nil, text: Self.text(of: message), time: Self.age(of: message.time, now: now),
                  waiting: waiting)
    }

    static func text(of message: WhatsAppMessage) -> String {
        let label = switch message.kind {
        case .text: ""
        case .photo: "Photo"
        case .voice: "Voice message"
        case .audio: "Audio"
        case .video: "Video"
        case .document: "File"
        case .sticker: "Sticker"
        case .location: "Location"
        case .contact: "Contact"
        }
        if label.isEmpty { return message.text }
        return message.text.isEmpty ? label : "\(label) · \(message.text)"
    }

    static func age(of time: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(time) / 60)
        return minutes < 1 ? "now" : "\(minutes) min"
    }
}
