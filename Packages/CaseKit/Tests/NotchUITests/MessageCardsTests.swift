import CaseCore
import Foundation
@testable import NotchUI
import Testing

@MainActor
final class MessageCardsWorld {
    let model = NotchModel()
    var free = true
    var fits = false
    var now = Date(timeIntervalSince1970: 1_765_500_000)

    lazy var cards: MessageCards = {
        var timing = MessageCards.Timing()
        timing.checkFreeEvery = .milliseconds(20)
        timing.retellAgeEvery = .milliseconds(30)
        let start = now
        return MessageCards(model: model, timing: timing, now: { [weak self] in self?.now ?? start }) { [weak self] in
            self?.free ?? false
        } fitsInChat: { [weak self] in
            self?.fits ?? false
        }
    }()

    func message(_ id: String, chat: String = "priya@s.whatsapp.net", text: String = "Reached?", mine: Bool = false) -> WhatsAppMessage {
        WhatsAppMessage(id: id, chat: chat, chatName: "Priya", sender: chat, senderName: "Priya", fromMe: mine, text: text, time: now - 5)
    }

    // The notch is open on a finished answer: not free for a card, but room for a line under the chat.
    func chatOpen() {
        free = false
        fits = true
    }

    // The user is typing, or Case is answering: neither a card nor a line.
    func busy() {
        free = false
        fits = false
    }

    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), sourceLocation: sourceLocation)
    }
}

@MainActor
struct MessageCardsTests {
    private let world = MessageCardsWorld()
    private var card: IncomingMessage? { world.model.messageCard }

    @Test func dismissOnlyRemovesTheDisplayedMessage() {
        world.cards.receive(world.message("1"))
        world.cards.receive(world.message("2", chat: "other"))
        world.cards.receive(world.message("3"))
        world.model.onDismissMessage("1")
        #expect(card?.id == "3")
        world.model.onDismissMessage("3")
        #expect(card?.id == "2")
        world.model.onDismissMessage("3")
        #expect(card?.id == "2")
    }

    @Test func dismissInlineLeavesChatOpenAndShowsNextMessage() {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        world.cards.receive(world.message("2", chat: "other"))
        world.model.onDismissMessage("1")
        #expect(world.model.messageInChat?.id == "2")
        world.model.onDismissMessage("2")
        #expect(world.model.messageInChat == nil && card == nil)
    }

    @Test func dismissDoesNothingToAHiddenCard() {
        world.cards.receive(world.message("1"))
        _ = world.cards.hide()
        world.model.onDismissMessage("1")
        #expect(world.cards.bringBack() && card?.id == "1")
    }

    @Test func aMessageShowsAHeadsUpCard() {
        world.cards.receive(world.message("1"))
        #expect(card?.sender == "Priya" && card?.text == "Reached?" && card?.app == "WhatsApp" && card?.time == "now")
    }

    @Test func aBusyNotchMakesTheCardWait() async {
        world.free = false
        world.cards.receive(world.message("1"))
        #expect(card == nil)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(card == nil, "still busy")
        world.free = true
        await world.until { card != nil }
    }

    @Test func aNewerMessageInTheSameChatTakesTheCard() {
        world.cards.receive(world.message("1"))
        world.now += 10
        world.cards.receive(world.message("2", text: "Also bring milk"))
        #expect(card?.text == "Also bring milk" && card?.waiting == 0)
    }

    @Test func aHiddenCardThatGoesAwayDoesntSwallowTheNextTap() {
        world.cards.receive(world.message("1"))
        _ = world.cards.hide()
        world.cards.receive(world.message("2", text: "answered on the phone", mine: true))
        #expect(!world.model.isMessageCardHidden && world.model.hiddenChat == nil)
        #expect(!world.cards.bringBack(), "⌥⌘ goes to the chat, not to a card that's gone")
    }

    @Test func theTimeMovesOnWhileTheCardShows() async {
        world.cards.receive(world.message("1"))
        #expect(card?.time == "now")
        world.now += 5 * 60
        await world.until { card?.time == "5 min" }
    }

    @Test func dismissingShowsTheNextCard() async {
        world.cards.receive(world.message("1", chat: "a"))
        world.cards.receive(world.message("2", chat: "b"))
        #expect(card?.id == "1" && card?.waiting == 1)
        world.cards.dismiss()
        #expect(card?.id == "2" && card?.waiting == 0)
        world.cards.dismiss()
        #expect(card == nil)
        world.cards.dismiss()
    }

    @Test func answeringOnThePhoneClosesTheCard() {
        world.cards.receive(world.message("1"))
        world.cards.receive(world.message("2", text: "coming", mine: true))
        #expect(card == nil)
    }

    @Test func hidingTucksItBehindTheDotUntilBroughtBack() {
        world.cards.receive(world.message("1"))
        #expect(world.cards.hide())
        #expect(card == nil && world.model.isMessageCardHidden && world.model.hiddenChat == .message)
        world.cards.receive(world.message("2", chat: "other"))
        #expect(card == nil, "a new message doesn't pull it back out")
        #expect(world.cards.bringBack())
        #expect(card?.id == "1" && card?.waiting == 1 && !world.model.isMessageCardHidden)
        #expect(!world.cards.bringBack(), "nothing left hidden")
        #expect(world.cards.hide() && world.cards.hide() == false, "hiding twice")
    }

    @Test func steppingAsideForAChatHandsItTheMessageAndComesBackAfter() async {
        world.cards.receive(world.message("1", text: "Reached?"))
        world.free = false
        #expect(world.cards.stepAside()?.text == "Reached?", "the chat knows what a reply is to")
        #expect(card == nil)
        #expect(world.cards.stepAside() == nil, "only the card the user was looking at")
        world.free = true
        await world.until { card?.id == "1" }
    }

    @Test func aReplyFromTheChatClosesTheCardForGood() async {
        world.cards.receive(world.message("1"))
        world.free = false
        world.cards.stepAside()
        world.cards.receive(world.message("2", text: "Traffic mein phasa hoon", mine: true))
        world.free = true
        try? await Task.sleep(for: .milliseconds(80))
        #expect(card == nil && world.cards.cards.current == nil)
    }

    @Test func sendingFromTheChatAnswersThatChatsCardOnly() async {
        world.cards.receive(world.message("1", chat: "a"))
        world.cards.receive(world.message("2", chat: "b"))
        world.free = false
        world.cards.stepAside()
        world.cards.replied(in: "nope", upTo: world.now)
        world.cards.replied(in: "a", upTo: world.now)
        world.free = true
        await world.until { card?.id == "2" }
        #expect(card?.waiting == 0, "only b is left")
        world.cards.replied(in: "b", upTo: world.now)
        #expect(card == nil)
        world.cards.replied(in: "b", upTo: world.now)
    }

    @Test func aHiddenOrWaitingCardIsntHandedToTheChat() {
        world.cards.receive(world.message("1"))
        _ = world.cards.hide()
        #expect(world.cards.stepAside() == nil, "the user put it away")
        world.cards.removeAll()
        world.free = false
        world.cards.receive(world.message("2"))
        #expect(world.cards.stepAside() == nil, "the user hasn't seen it yet")
    }

    @Test func unlinkingClearsEverything() {
        world.cards.receive(world.message("1", chat: "a"))
        world.cards.receive(world.message("2", chat: "b"))
        _ = world.cards.hide()
        world.cards.removeAll()
        #expect(card == nil && !world.model.isMessageCardHidden && world.model.hiddenChat == nil)
    }

    // MARK: A message while the chat is open

    private var line: IncomingMessage? { world.model.messageInChat }

    @Test func aMessageWhileTheChatIsOpenShowsUnderIt() {
        world.chatOpen()
        world.cards.receive(world.message("1", text: "ok where are you"))
        #expect(line?.sender == "Priya" && line?.text == "ok where are you" && card == nil)
        #expect(!world.cards.isShown, "Esc closes the chat, not the line")
    }

    @Test func replyingBackAndForthFromTheOpenChat() throws {
        world.cards.receive(world.message("1", text: "Reached?"))
        world.busy()
        let first = try #require(world.cards.stepAside())
        #expect(first.id == "1")
        world.cards.replied(in: first.chat, upTo: first.time)
        world.chatOpen()
        world.now += 30
        world.cards.receive(world.message("2", text: "ok where are you"))
        #expect(line?.id == "2", "her answer shows under the chat, not behind it")
        world.busy()
        let second = try #require(world.cards.stepAside())
        #expect(second.id == "2" && line == nil, "⌥⌘ quotes the line like it quotes a card")
        world.cards.replied(in: second.chat, upTo: second.time)
        world.chatOpen()
        world.now += 30
        world.cards.receive(world.message("3", text: "ok"))
        #expect(world.cards.stepAside()?.id == "3", "and again")
    }

    @Test func aLineWaitsWhileCaseAnswersOrTheUserTypes() async {
        world.busy()
        world.cards.receive(world.message("1"))
        #expect(line == nil && card == nil)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(line == nil && card == nil, "nothing jumps in mid-answer")
        world.fits = true
        await world.until { line?.id == "1" }
        world.fits = false
        await world.until { line == nil }
        #expect(card == nil)
    }

    @Test func aLineNotRepliedToComesBackAfterAnUnrelatedQuestion() async {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        world.busy()
        #expect(world.cards.stepAside()?.id == "1")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(line == nil)
        world.fits = true
        await world.until { line?.id == "1" }
    }

    @Test func closingTheChatTurnsTheLineIntoACard() async {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        #expect(line != nil)
        world.fits = false
        world.free = true
        await world.until { card?.id == "1" }
        #expect(line == nil, "never both")
    }

    @Test func aLineHiddenWithTheChatComesBackUnderIt() {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        #expect(!world.cards.hide())
        #expect(world.cards.bringBack(), "the chat came back first, so the line goes under it")
        #expect(line?.id == "1" && card == nil)
    }

    @Test func upTucksTheLineAwayWithTheChat() async {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        #expect(!world.cards.hide(), "↑ still hides the chat too")
        #expect(line == nil && world.model.isMessageCardHidden && world.model.hiddenChat == .message)
        world.fits = false
        world.free = true
        try? await Task.sleep(for: .milliseconds(80))
        #expect(card == nil, "it doesn't pop back out once the chat is hidden")
        #expect(world.cards.bringBack())
        #expect(card?.id == "1")
    }

    @Test func aMessageThatCameWhileReplyingIsntSwallowedByTheReply() async throws {
        world.cards.receive(world.message("1", text: "Reached?"))
        world.busy()
        let quoted = try #require(world.cards.stepAside())
        world.now += 20
        world.cards.receive(world.message("2", text: "Also bring milk"))
        world.cards.replied(in: quoted.chat, upTo: quoted.time)
        world.chatOpen()
        await world.until { line?.id == "2" }
    }

    @Test func otherChatsWaitingShowOnTheLine() {
        world.chatOpen()
        world.cards.receive(world.message("1", chat: "a"))
        world.cards.receive(world.message("2", chat: "b"))
        #expect(line?.id == "1" && line?.waiting == 1 && line?.context.hasSuffix("1 more") == true)
        world.cards.replied(in: "a", upTo: world.now)
        #expect(line?.id == "2" && line?.waiting == 0)
    }

    @Test func aReplyFromThePhoneOrUnlinkingClearsTheLine() {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        world.cards.receive(world.message("2", text: "coming", mine: true))
        #expect(line == nil)
        world.cards.receive(world.message("3", chat: "a"))
        world.cards.removeAll()
        #expect(line == nil && card == nil)
    }

    @Test func theLinesTimeMovesOnToo() async {
        world.chatOpen()
        world.cards.receive(world.message("1"))
        world.now += 3 * 60
        await world.until { line?.time == "3 min" }
    }

    @Test func noCardMeansNoKeys() {
        #expect(!world.cards.isShown)
        world.cards.receive(world.message("1"))
        #expect(world.cards.isShown)
    }
}

struct IncomingMessageTextTests {
    private let now = Date(timeIntervalSince1970: 1_765_500_000)

    private func message(_ kind: WhatsAppMessage.Kind, _ text: String = "") -> WhatsAppMessage {
        WhatsAppMessage(id: "1", chat: "c", sender: "s", kind: kind, text: text, time: now)
    }

    @Test func photosAndVoiceNotesSayWhatTheyAre() {
        #expect(IncomingMessage.text(of: message(.text, "Hi")) == "Hi")
        #expect(IncomingMessage.text(of: message(.photo)) == "Photo")
        #expect(IncomingMessage.text(of: message(.photo, "Look!")) == "Photo · Look!")
        #expect(IncomingMessage.text(of: message(.voice)) == "Voice message")
        #expect(IncomingMessage.text(of: message(.document, "ticket.pdf")) == "File · ticket.pdf")
        #expect(IncomingMessage.text(of: message(.sticker)) == "Sticker")
    }

    @Test func theTimeSaysNowOrMinutes() {
        #expect(IncomingMessage.age(of: now, now: now) == "now")
        #expect(IncomingMessage.age(of: now - 59, now: now) == "now")
        #expect(IncomingMessage.age(of: now - 60, now: now) == "1 min")
        #expect(IncomingMessage.age(of: now - 299, now: now) == "4 min")
        #expect(IncomingMessage.age(of: now + 30, now: now) == "now", "a clock a little ahead")
    }

    @Test func aGroupMessageNamesTheGroupAndThePerson() {
        let message = WhatsAppMessage(id: "1", chat: "g@g.us", chatName: "Goa trip", sender: "r", senderName: "Rahul", isGroup: true,
                                      mentionsMe: true, text: "@you hotel?", time: now)
        let shown = IncomingMessage(WhatsAppCards.Card(message: message), waiting: 2, now: now)
        #expect(shown.sender == "Rahul" && shown.group == "Goa trip" && shown.waiting == 2)
        #expect(shown.context == "WhatsApp · in Goa trip · now · 2 more")
    }
}

struct ReplyQuoteTests {
    private let now = Date(timeIntervalSince1970: 1_765_500_000)

    private func message(_ text: String, sender: String? = "Mom", chat: String? = "Mom", group: Bool = false,
                         kind: WhatsAppMessage.Kind = .text) -> WhatsAppMessage {
        WhatsAppMessage(id: "1", chat: "c", chatName: chat, sender: "s", senderName: sender, isGroup: group, kind: kind, text: text, time: now)
    }

    @Test func aPersonIsNamedAndAGroupSaysWhichGroup() {
        #expect(QuotedMessage(message("Reached?")) == QuotedMessage(app: "WhatsApp", chat: "c", sender: "Mom", text: "Reached?"))
        let group = QuotedMessage(message("hotel?", sender: "Rahul Verma", chat: "Hampi trip", group: true))
        #expect(group.sender == "Rahul Verma" && group.group == "Hampi trip")
        let noSender = QuotedMessage(message("hi", sender: nil, chat: "Hampi trip", group: true))
        #expect(noSender.sender == "Hampi trip" && noSender.group == nil, "no sender, just the group, said once")
        #expect(QuotedMessage(message("hi", sender: nil, chat: nil)).sender == "Someone")
        let unnamedGroup = QuotedMessage(message("hi", sender: "Rahul", chat: nil, group: true))
        #expect(unnamedGroup.sender == "Rahul" && unnamedGroup.group == nil, "a group with no name yet")
        #expect(QuotedMessage(message("hi", group: false)).group == nil, "a person's chat name isn't a group")
    }

    @Test func theWordsAreOneLineAndSayWhatAPhotoIs() {
        #expect(QuotedMessage(message("Reached?\nWhen will you be home\n\nCall me")).text == "Reached? When will you be home Call me")
        #expect(QuotedMessage(message("", kind: .photo)).text == "Photo")
        #expect(QuotedMessage(message("Look!", kind: .photo)).text == "Photo · Look!")
        #expect(QuotedMessage(message("", kind: .voice)).text == "Voice message")
    }
}

struct MessageCardKeysTests {
    @Test func escapeDismissesTheCard() {
        #expect(EscapeKey.action(in: NotchKeyState(mode: .resting, showsMessageCard: true)) == .dismissMessage)
        #expect(EscapeKey.isTaken(in: NotchKeyState(mode: .resting, showsMessageCard: true)), "Esc is caught while a card shows")
        #expect(EscapeKey.action(in: NotchKeyState(mode: .resting, isConfirming: true, showsMessageCard: true)) == .answerNo, "an approval card comes first")
        #expect(EscapeKey.action(in: NotchKeyState(mode: .resting, windowIsKey: true, showsMessageCard: true)) == .leave, "the window keeps its Esc")
    }

    @Test func upHidesACard() {
        #expect(UpArrowKey.hides(in: NotchKeyState(mode: .resting, showsMessageCard: true), draft: ""))
        #expect(!UpArrowKey.hides(in: NotchKeyState(mode: .resting, isConfirming: true, showsMessageCard: true), draft: ""))
        #expect(!UpArrowKey.hides(in: NotchKeyState(mode: .resting), draft: ""), "nothing to hide")
    }

    @MainActor @Test func aHiddenCardIsToldAboutBeforeAHiddenChat() {
        let model = NotchModel()
        model.exchanges = [Exchange(question: "hi")]
        model.mode = .conversation
        model.hide()
        #expect(model.hiddenChat == .answering)
        model.isMessageCardHidden = true
        #expect(model.hiddenChat == .message)
        #expect(HiddenChat.message.label.contains("message is waiting"))
    }
}
