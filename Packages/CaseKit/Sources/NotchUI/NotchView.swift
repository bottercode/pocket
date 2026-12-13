import SwiftUI

struct NotchView: View {
    @Bindable var model: NotchModel
    let confirmations: Confirmations
    var onSize: (CGSize) -> Void

    @State private var pointing = false

    init(model: NotchModel, confirmations: Confirmations, pointing: Bool = false, onSize: @escaping (CGSize) -> Void) {
        self.model = model
        self.confirmations = confirmations
        self.onSize = onSize
        _pointing = State(initialValue: pointing)
    }
    @State private var leaving: Task<Void, Never>?

    private var isResting: Bool {
        model.mode == .resting && (confirmations.current == nil || chatShowsApproval) && model.meetingNotes == nil && model.messageCard == nil
    }
    private var showsWings: Bool { isResting && model.recording != nil && !pointing }
    private var showsOffer: Bool { isResting && model.offer != nil && model.recording == nil }
    private var opensRecording: Bool { isResting && model.recording != nil && pointing }
    private var showsHiddenChat: Bool { isResting && model.hiddenChat != nil && model.recording == nil && model.offer == nil }
    private var isHidden: Bool { isResting && model.recording == nil && model.offer == nil && model.hiddenChat == nil && !model.hasNotch }

    // An approval shows in the chat it belongs to, in the notch or in the window; on its own only when neither shows it.
    private var chatShowsApproval: Bool {
        guard model.exchanges.last?.waitingApproval != nil else { return false }
        return switch model.mode {
        case .listening, .typing, .conversation: true
        default: model.windowShowsChat
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsWings, let recording = model.recording {
                RecordingWings(recording: recording, level: model.meetingLevel, notch: model.notchSize, hiddenChat: model.hiddenChat)
                    .transition(.opacity)
            } else if showsOffer, let offer = model.offer {
                MeetingOfferWings(offer: offer, notch: model.notchSize, onTake: model.onOfferTake, onDismiss: model.onOfferDismiss)
                    .transition(.opacity)
            } else if showsHiddenChat, let hiddenChat = model.hiddenChat {
                HiddenChatWing(chat: hiddenChat, notch: model.notchSize)
                    .transition(.opacity)
            } else {
                Color.clear.frame(height: model.notchSize.height)
            }
            if opensRecording, let recording = model.recording {
                RecordingPanel(recording: recording, level: model.meetingLevel, onPause: model.onMeetingPause, onResume: model.onMeetingResume,
                               onStop: model.onMeetingStop)
                    .padding([.horizontal, .bottom], Theme.padding)
                    .padding(.top, Theme.contentTop)
                    .frame(width: Self.recordingWidth)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            } else if !isResting {
                content
                    .padding([.horizontal, .bottom], Theme.padding)
                    .padding(.top, Theme.contentTop)
                    .frame(width: Theme.width, alignment: .leading)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .frame(minWidth: model.notchSize.width)
        .contentShape(Rectangle())
        .onHover(perform: point)
        .background(isHidden ? .clear : Theme.surface, in: UnevenRoundedRectangle(
            bottomLeadingRadius: isResting && !opensRecording ? Theme.restingCorner : Theme.corner,
            bottomTrailingRadius: isResting && !opensRecording ? Theme.restingCorner : Theme.corner))
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size, action: onSize)
        .animation(Theme.motion, value: model.mode)
        .animation(Theme.motion, value: confirmations.current)
        .animation(Theme.motion, value: model.recording)
        .animation(Theme.motion, value: pointing)
        .animation(Theme.motion, value: model.offer)
        .animation(Theme.motion, value: model.meetingNotes)
        .animation(Theme.motion, value: model.hidden)
        .animation(Theme.motion, value: model.messageCard?.id)
        .animation(Theme.motion, value: model.isMessageCardHidden)
        .animation(Theme.motion, value: model.messageInChat?.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    static let recordingWidth: CGFloat = 340

    private func point(_ inside: Bool) {
        leaving?.cancel()
        if inside {
            pointing = model.recording != nil
        } else {
            leaving = Task {
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { pointing = false }
            }
        }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let recording = model.recording {
                RecordingRow(recording: recording, level: model.meetingLevel, onPause: model.onMeetingPause, onResume: model.onMeetingResume,
                             onStop: model.onMeetingStop)
                Divider().overlay(Theme.line)
            } else if let offer = model.offer {
                OfferRow(offer: offer, onTake: model.onOfferTake, onDismiss: model.onOfferDismiss)
                Divider().overlay(Theme.line)
            }
            if let message = model.messageCard {
                MessageCard(message: message, dismiss: { model.onDismissMessage(message.id) })
                if model.mode != .resting || confirmations.current != nil || model.meetingNotes != nil { Divider().overlay(Theme.line) }
            }
            if let card = model.meetingNotes {
                MeetingNotesCardView(card: card, onOpen: model.onOpenMeetingNotes)
                if model.mode != .resting || confirmations.current != nil { Divider().overlay(Theme.line) }
            }
            switch model.mode {
            case .resting: EmptyView()
            case .listening, .typing, .conversation: ChatCard(model: model, confirmations: confirmations)
            case .hint(let text): HintView(text: text)
            case .notice(let notice): NoticeView(notice: notice)
            case .setup(let setup): SetupView(setup: setup, onButton: model.onSetup)
            }
            // An approval shows in the chat it belongs to; on its own only when that chat isn't on screen.
            if let confirmation = confirmations.current, !chatShowsApproval {
                ConfirmView(confirmation: confirmation, acceptsReturn: confirmations.acceptsReturn, onAnswer: confirmations.answer)
            }
        }
    }
}

struct HiddenChatWing: View {
    var chat: HiddenChat
    var notch: CGSize

    static let wing: CGFloat = 28

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: Self.wing)
            Color.clear.frame(width: notch.width)
            HiddenChatDot(chat: chat)
                .frame(width: Self.wing)
        }
        .frame(height: notch.height)
        .accessibilityElement()
        .accessibilityLabel(chat.label)
    }
}

struct HiddenChatDot: View {
    var chat: HiddenChat

    var body: some View {
        StatusDot(color: chat == .answering ? Theme.muted : Theme.accent, pulsing: chat != .ready)
    }
}

