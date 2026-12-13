import CaseCore
import SwiftUI

// A message that arrived in another app, shown in the notch as a heads-up. The user replies from the chat.
public struct IncomingMessage: Equatable, Identifiable {
    public var id: String
    public var app: String
    public var sender: String
    public var group: String?
    public var text: String
    public var time: String
    public var waiting: Int

    public init(id: String, app: String, sender: String, group: String? = nil, text: String, time: String, waiting: Int = 0) {
        self.id = id
        self.app = app
        self.sender = sender
        self.group = group
        self.text = text
        self.time = time
        self.waiting = waiting
    }

    var context: String {
        let more = waiting > 0 ? "\(waiting) more" : nil
        return [app, group.map { "in \($0)" }, time, more].compactMap(\.self).joined(separator: " · ")
    }
}

struct MessageCard: View {
    var message: IncomingMessage
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusDot(color: Theme.accent)
                Text(message.sender).font(Theme.title).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer(minLength: 12)
                Text(message.context).font(Theme.detail).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Group {
                Text(message.text)
                    .font(Theme.reading)
                    .foregroundStyle(Theme.readingInk)
                    .lineSpacing(3)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                ReplyKeys(dismiss: dismiss)
            }
            .padding(.leading, Theme.dot + 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(message.app) message from \(message.sender)")
    }
}

// A message that came in while the chat is open, under the answer in place of the chat's keys.
struct MessageInChat: View {
    var message: IncomingMessage
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(Theme.line).padding(.bottom, 2)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusDot(color: Theme.accent)
                Text(message.sender).font(Theme.reading).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer(minLength: 12)
                Text(message.context).font(Theme.detail).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Text(message.text)
                .font(Theme.reading)
                .foregroundStyle(Theme.readingInk)
                .lineSpacing(3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Theme.dot + 10)
            ReplyKeys(dismiss: dismiss)
                .padding(.leading, Theme.dot + 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(message.app) message from \(message.sender)")
    }
}

// How to answer a message that's showing.
private struct ReplyKeys: View {
    var dismiss: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text("Tap or hold")
            Kbd("⌥⌘")
            Text("to reply ·")
            Kbd("↑")
            Text("to hide")
            Spacer(minLength: 4)
            Button("Dismiss", action: dismiss)
                .buttonStyle(.plain)
                .foregroundStyle(Theme.ink)
                .padding(.vertical, 3)
                .padding(.horizontal, 8)
                .background(Theme.line, in: Capsule())
                .fixedSize()
                .help("Clears it from Case. It stays unread in WhatsApp.")
        }
        .font(Theme.detail)
        .foregroundStyle(Theme.faint)
        .lineLimit(1)
    }
}

// Which message the user is replying to, above what they say, like a quoted reply in WhatsApp.
struct ReplyQuote: View {
    var quote: QuotedMessage

    private var who: String { quote.group.map { "\(quote.sender) in \($0)" } ?? quote.sender }

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1).fill(Theme.accent).frame(width: 2, height: 16)
            Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 9)).foregroundStyle(Theme.accent)
            (Text(who).foregroundStyle(Theme.ink) + Text("  " + quote.text).foregroundStyle(Theme.muted))
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, Theme.dot + 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Replying to \(who): \(quote.text)")
    }
}

extension QuotedMessage {
    // A WhatsApp message as a quote: who sent it, the group if it was in one, and its words on one line.
    public init(_ message: WhatsAppMessage) {
        let sender = message.senderName ?? message.chatName ?? "Someone"
        let group = message.isGroup ? message.chatName.flatMap { $0 == sender ? nil : $0 } : nil
        self.init(app: "WhatsApp", chat: message.chat, sender: sender, group: group,
                  text: IncomingMessage.text(of: message).split(whereSeparator: \.isNewline).joined(separator: " "))
    }
}
