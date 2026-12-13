import CaseCore
import SwiftUI

struct ChatCard: View {
    @Bindable var model: NotchModel
    var confirmations: Confirmations
    @FocusState private var focused: Bool
    @State private var questionHeight = Theme.lineHeight
    @State private var inputHeight = Theme.lineHeight

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.inputGap) {
            if let latest = model.exchanges.last {
                VStack(alignment: .leading, spacing: Theme.questionGap) {
                    header(latest)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { questionHeight = $0 }
                    AnswerScroll(exchange: latest, model: model, approvalPrompt: approvalPrompt(for: latest),
                                 room: Theme.longestAnswer(screenHeight: model.screenHeight, notchHeight: model.notchSize.height,
                                                           besides: questionHeight + inputHeight))
                        .id(latest.id)
                    if model.isOnboarding, case .failed = latest.status {
                        HStack {
                            Spacer()
                            Button("Try again", action: model.onRetry).buttonStyle(.primary)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                if let message = model.replyingTo, model.mode == .typing || model.mode == .listening {
                    ReplyQuote(quote: QuotedMessage(message))
                }
                input
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { inputHeight = $0 }
        }
    }

    @ViewBuilder private func header(_ latest: Exchange) -> some View {
        let working = latest.status == .working
        VStack(alignment: .leading, spacing: Theme.questionGap) {
            if model.isOnboarding {
                Line(dot: Theme.accent, pulsing: working) {
                    Text("Getting to know you").font(Theme.title).foregroundStyle(Theme.ink)
                } trailing: {
                    EmptyView()
                }
            }
            if let quote = latest.repliesTo {
                ReplyQuote(quote: quote)
            }
            if !latest.question.isEmpty {
                // The question's dot stays grey: what's happening now pulses in the answer instead.
                Line(dot: Theme.muted) {
                    Text(latest.question)
                        .font(Theme.reading)
                        .tracking(Theme.readingTracking)
                        .foregroundStyle(Theme.questionInk)
                        .lineLimit(3)
                } trailing: {
                    if !model.isOnboarding { closeButton }
                }
            }
        }
    }

    // An approval waiting in the latest answer is answered right there; the chat's key line says how.
    private func approvalPrompt(for exchange: Exchange) -> ApprovalPrompt? {
        guard confirmations.current != nil, exchange.waitingApproval != nil else { return nil }
        return ApprovalPrompt(acceptsReturn: confirmations.acceptsReturn, onAnswer: confirmations.answer)
    }

    private var input: some View {
        inputLine.frame(minHeight: Theme.lineHeight, alignment: .leading)
    }

    @ViewBuilder private var inputLine: some View {
        switch model.mode {
        case .typing:
            Line(dot: Theme.ink) {
                TextField(placeholder, text: $model.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .focused($focused)
                    .onSubmit(submit)
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.contains(.shift) else { return .ignored }
                        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
                        return .handled
                    }
                    .onAppear { focused = true }
            } trailing: {
                CardIcon(name: "return")
            }
        case .listening:
            Line(dot: Theme.danger, pulsing: true) {
                if model.heard.isEmpty, model.heardDraft.isEmpty {
                    NewestLines(text: "Listening", limit: 4)
                        .foregroundStyle(Theme.muted)
                } else {
                    NewestLines(text: model.heard, draft: model.heardDraft, limit: 4)
                        .foregroundStyle(Theme.ink)
                }
            } trailing: {
                SoundBars(level: model.level, color: Theme.danger)
            }
        default:
            if model.isOnboarding {
                if model.exchanges.last?.status == .done {
                    HStack(spacing: 5) {
                        Text("Tap")
                        Kbd("⌥⌘")
                        Text("to answer · hold to talk")
                    }
                    .font(Theme.detail)
                    .foregroundStyle(Theme.faint)
                    .padding(.leading, Theme.dot + 10)
                }
            } else if let last = model.exchanges.last, let prompt = approvalPrompt(for: last) {
                HStack(spacing: 5) {
                    Kbd("↩")
                    Text("to allow ·")
                    Kbd("esc")
                    Text("to cancel")
                }
                .font(Theme.detail)
                .foregroundStyle(Theme.faint)
                .opacity(prompt.acceptsReturn ? 1 : 0.6)
                .padding(.leading, Theme.dot + 10)
            } else if let hint = model.chatHint {
                Text(hint.text)
                    .font(Theme.detail)
                    .foregroundStyle(hint.isError ? Theme.danger : Theme.muted)
                    .lineLimit(2)
                    .padding(.leading, Theme.dot + 10)
            } else if let message = model.messageInChat {
                MessageInChat(message: message, dismiss: { model.onDismissMessage(message.id) })
            } else if let last = model.exchanges.last {
                HStack(spacing: 5) {
                    if last.status == .working {
                        Kbd("esc")
                        Text("to stop ·")
                    } else {
                        Text("Tap or hold")
                        Kbd("⌥⌘")
                        Text("to follow up ·")
                    }
                    Kbd("↑")
                    Text("to hide")
                }
                .font(Theme.detail)
                .foregroundStyle(Theme.faint)
                .padding(.leading, Theme.dot + 10)
            }
        }
    }

    private var placeholder: String {
        model.isOnboarding ? "Type your answer" : model.exchanges.isEmpty ? "Ask Case" : "Ask a follow-up"
    }

    private var closeButton: some View {
        Button(action: model.onClose) {
            CardIcon(name: "xmark")
        }
        .buttonStyle(.plain)
    }

    private func submit() {
        let text = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.draft = ""
        model.onSubmit(text)
    }
}

struct AnswerView: View {
    var exchange: Exchange
    var lookUpFile: (String) -> FileLookup
    var onOpenFile: (URL) -> Void
    var onOpenPage: (WindowModel.Page) -> Void = { _ in }
    var approvalPrompt: ApprovalPrompt?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(AnswerItem.items(of: exchange.parts, working: exchange.status == .working)) { item in
                switch item {
                case .words(let text, _): AnswerWords(text: text, lookUpFile: lookUpFile, onOpenFile: onOpenFile)
                case .group(let group): StepGroupLine(group: group)
                case .helper(let step): HelperLine(step: step, working: exchange.status == .working)
                case .working(let step): WorkingLine(step: step)
                case .approval(let step): approval(step)
                case .card(let step): if let card = step.card { StepCardView(card: card) { onOpenPage(card.kind == .reminder ? .reminders : .notes) } }
                }
            }
            status
        }
        .animation(.easeOut(duration: 0.25), value: exchange.step)
        .animation(Theme.motion, value: exchange.parts.steps)
    }

    @ViewBuilder private func approval(_ step: Step) -> some View {
        if let approval = step.approval {
            switch approval.decision {
            case .waiting:
                if let prompt = Self.prompt(approvalPrompt, for: step, in: exchange) {
                    ApprovalCard(confirmation: approval.confirmation, onAnswer: prompt.onAnswer)
                }
            case .allowed, .cancelled:
                ApprovalLine(confirmation: approval.confirmation, allowed: approval.decision == .allowed)
            }
        }
    }

    // Approvals are answered in the order they were asked, so only the first one waiting has buttons.
    static func prompt(_ prompt: ApprovalPrompt?, for step: Step, in exchange: Exchange) -> ApprovalPrompt? {
        step.id == exchange.waitingApproval?.id ? prompt : nil
    }

    @ViewBuilder private var status: some View {
        switch exchange.status {
        case .working where exchange.waitingApproval == nil && exchange.step == nil && exchange.answer.isEmpty:
            StepLine(mark: .running, app: nil, words: "Thinking")
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .identity))
        case .stopped:
            Text("Stopped").font(Theme.detail).foregroundStyle(Theme.muted)
        case .failed(let message):
            Text(message).font(Theme.detail).foregroundStyle(Theme.danger)
        case .working, .done:
            EmptyView()
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        let spaced = Self.spaced(text)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: spaced, options: options)) ?? AttributedString(spaced)
    }

    static func spaced(_ text: String) -> String {
        text.replacing(/\n[ \t]*(?:\n[ \t]*)+\n/, with: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// Some of Case's words in an answer, with the files they name as cards under them.
private struct AnswerWords: View {
    var text: String
    var lookUpFile: (String) -> FileLookup
    var onOpenFile: (URL) -> Void
    @State private var showsAllFiles = false
    private let cardLimit = 3

    var body: some View {
        let mentions = FileMentions(text, lookUp: lookUpFile)
        let spaced = AnswerView.spaced(mentions.text)
        if !spaced.isEmpty {
            AnswerText(text: spaced)
        }
        let shown = showsAllFiles ? mentions.files : Array(mentions.files.prefix(cardLimit))
        ForEach(shown, id: \.self) { file in
            FileCard(file: file, onOpen: onOpenFile)
        }
        if mentions.files.count > shown.count {
            MoreFilesButton(count: mentions.files.count - shown.count) { showsAllFiles = true }
        }
    }
}

private struct AnswerScroll: View {
    var exchange: Exchange
    var model: NotchModel
    var approvalPrompt: ApprovalPrompt?
    var room: CGFloat
    @State private var hidden = EdgeFade.Edges()

    var body: some View {
        ScrollView {
            AnswerView(exchange: exchange, lookUpFile: model.lookUpFile, onOpenFile: model.onOpenFile, onOpenPage: model.onOpenPage,
                       approvalPrompt: approvalPrompt)
                .padding(.leading, Theme.dot + 10)
                .padding(.trailing, 18)
                .padding(.vertical, hidden.scrolls ? EdgeFade.inset : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onScrollGeometryChange(for: EdgeFade.Edges.self, of: EdgeFade.Edges.init) { _, edges in hidden = edges }
        .edgeFade(hidden)
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .frame(maxHeight: room)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct NewestLines: View {
    var text: String
    var draft = ""
    var limit: Int
    @State private var fullHeight: CGFloat = 0
    @State private var shownHeight: CGFloat = 0

    var body: some View {
        shown
            .lineLimit(limit)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { shownHeight = $0 }
            .overlay(alignment: .bottomLeading) {
                shown
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { fullHeight = $0 }
            }
            .clipped()
            .edgeFade(EdgeFade.Edges(top: fullHeight > shownHeight + 1 ? 0.5 : 0))
    }

    private var shown: Text {
        guard !draft.isEmpty else { return Text(text) }
        let space = text.isEmpty || text.last?.isWhitespace == true || draft.first?.isWhitespace == true ? "" : " "
        return Text(text) + Text(space + draft).foregroundStyle(Theme.muted)
    }
}

private struct Line<Content: View, Trailing: View>: View {
    var dot: Color
    var pulsing = false
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(color: dot, pulsing: pulsing)
            content.frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .font(Theme.body)
        .foregroundStyle(Theme.ink)
    }
}

struct CardIcon: View {
    var name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.faint)
            .frame(width: 12)
    }
}

struct HintView: View {
    var text: String

    var body: some View {
        Line(dot: Theme.muted) {
            Text(text).foregroundStyle(Theme.muted)
        } trailing: {
            EmptyView()
        }
    }
}
