import AppKit
import Brain
import CaseCore
import Cleanup
import Connections
import Hands
import Input
import Knowledge
import Meetings
import Notes
import NotchUI
import Observation
import os
import PhoneLink
import Safety
import Setup
import Tools

final class Assistant {
    private static let hideAfter = Duration.seconds(30)
    private static let forgetAfter = Duration.seconds(20 * 60)
    nonisolated private static let log = Logger(subsystem: "com.manav.case", category: "assistant")

    private let model = NotchModel()
    let menu = MenuState()
    let window = WindowModel()
    var notchModel: NotchModel { model }
    private var chatID = UUID().uuidString
    private var continuing: ChatLog.Chat?
    // The answer being written now, so approvals and what came of its steps show in it and are logged in its turn.
    private var beingAnswered: (exchange: String, turn: ActivityLog.Turn)?
    // What the latest question could be a reply to: the quoted message, or else whatever came before it was asked.
    private var replyReach: (quoted: WhatsAppMessage?, askedAt: Date) = (nil, .distantPast)
    private let chats = ChatStore()
    private var memoryChanged = false
    private var installingParakeet = false
    private var holds: Task<Void, Never>?
    private var changeFades: Task<Void, Never>?
    private var toolConfig: String?
    private var restarting: Task<Void, Never>?
    private lazy var meetings = MeetingTaker(model: model)
    private lazy var noteKeeper = NotesKeeper(window: window)
    private var notes: NotesStore? { noteKeeper.store }
    private let confirmations = Confirmations()
    var approvals: Confirmations { confirmations }
    private lazy var memory = MemoryKeeper(window: window) { [weak self] in self?.notes }
    private lazy var connect = ConnectKeeper(window: window)
    private lazy var whatsAppCards = makeWhatsAppCards()
    private let keyboard = Keyboard()
    private let speech = SpeechInput()
    private lazy var panel = NotchPanel(model: model, confirmations: confirmations)
    private let cursor = CursorPanel()
    private var agent: ClaudeAgent?
    private var toolServer: ToolServer?
    private var answering: Task<Void, Never>?
    private let autoHide = AutoHide(after: hideAfter)
    private var modeBeforeInput = NotchModel.Mode.resting
    private var lastActive = ContinuousClock.now
    private var hiddenQuiet: Task<Void, Never>?
    private let setup = SetupFlow(system: .live())
    private lazy var onboarding = Onboarding(model: model, memory: SetupMemory(defaults: .standard), mac: Self.thisMac,
                                             keep: { [setup] in setup.keep($0) }, connect: Self.onboardingClaude)
    private lazy var notices = Notices(model: model) { [unowned self] in
        model.mode == .resting && model.meetingNotes == nil && confirmations.current == nil && model.messageCard == nil
    } isPointedAt: { [unowned self] in
        panel.frame.contains(NSEvent.mouseLocation)
    }
    private lazy var screenshots = ScreenshotCopier(notices: notices) { [unowned self] in
        setup.isReady && !model.isOnboarding
    }
    private var chosenScreen: CGDirectDisplayID?
    private var shownOn: CGDirectDisplayID?
    // Pocket: questions asked from the phone, keyed by the exchange answering them, and their steps' words.
    let phone = PhoneLink()
    private var phoneAsks: [String: String] = [:]
    private var phoneSteps: [String: String] = [:]

    func start() async {
        KnowsStore.moveOldFiles()
        placePanel()
        model.onSubmit = { [weak self] in self?.ask($0) }
        model.onOpenPage = { [weak self] page in
            self?.show(page)
            self?.openWindow?()
        }
        model.onClose = { [weak self] in self?.dismissChat(because: "closed") }
        startWindow()
        model.lookUpFile = Self.lookUpFile
        model.onOpenFile = Self.openFile
        keyboard.onHotkey = { [weak self] action, at in self?.hotkey(action, at: at) }
        keyboard.onEscape = { [weak self] in self?.escape() ?? false }
        keyboard.onUpArrow = { [weak self] in self?.hideChat() ?? false }
        keyboard.onReturn = { [weak self] in self?.confirmWithReturn() ?? false }
        claimKeysWhileNeeded()
        followWindow()
        speech.onText = { [weak self] settled, draft in
            self?.model.heard = settled
            self?.model.heardDraft = draft
        }
        speech.onLevel = { [weak self] in self?.model.level = $0 }
        setup.show = { [weak self] in self?.showSetup($0) }
        model.onSetup = { [weak self] in self?.setupButton($0) }
        model.onRetry = { [weak self] in self?.onboarding.retry() }
        onboarding.onAsked = { [weak self] in self?.onboardingAsked(first: $0) }
        onboarding.onProjects = { [weak self] names in
            guard let notes = self?.notes else { return }
            Task { for name in names { _ = try? await notes.createProject(name) } }
        }

        Task { await prepareSpeech() }
        Task { await followCursor() }
        setup.start()
        await setup.waitForAccessibility()
        keyboard.start()
        await setup.waitUntilReady()
        startMeetings()
        menu.phase = .starting
        refreshClaude(checkingCLI: false)
        await onboard()
        await startAgent()
        menu.phase = .ready
        refreshClaude(checkingCLI: false)
        if let held = setup.takeHeldQuestion() { ask(held) }
        noteKeeper.startEndOfDay()
        noteKeeper.startMeaningSearch()
        startLearning()
        screenshots.start()
        _ = whatsAppCards
        connect.start()
        startPhone()
    }

    // MARK: Pocket

    private func startPhone() {
        phone.onAsk = { [weak self] id, text in self?.askFromPhone(id, text) }
        phone.onStop = { [weak self] ask in
            guard let self, let answer = beingAnswered, phoneAsks[answer.exchange] == ask else { return }
            stopAnswering()
        }
        phone.onNewChat = { [weak self] in
            guard let self, beingAnswered == nil else { return }
            newChatFromWindow()
            phone.cleared()
        }
        phone.start()
    }

    private func askFromPhone(_ id: String, _ text: String) {
        guard agent != nil, setup.isReady, !onboarding.isRunning else {
            phone.started(id, question: text)
            return phone.finished(id, error: "Case is still getting ready on the Mac. Try again in a moment.")
        }
        answer(text, source: "phone", inNotch: false, phoneAsk: id)
    }

    private func mirrorToPhone(_ event: AgentEvent, in exchange: String) {
        guard let ask = phoneAsks[exchange] else { return }
        switch event {
        case .text:
            if let text = model.exchanges.first(where: { $0.id == exchange })?.answer { phone.reply(ask, text: text) }
        case .tool(let id, let name, let input, let parent):
            guard parent == nil else { return }
            let words = Toolbox.label(for: name, input: input)
            phoneSteps[id] = words
            phone.step(ask, id: id, words: words, done: false)
        case .toolFinished(let id, _, _):
            guard let words = phoneSteps.removeValue(forKey: id) else { return }
            phone.step(ask, id: id, words: words, done: true)
        }
    }

    func placePanel() {
        let screens = NSScreen.screens
        let chosen = screens.first { $0.displayID == chosenScreen }
        if let screen = chosen ?? screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main {
            show(on: screen)
        }
    }

    private func show(on screen: NSScreen) {
        shownOn = screen.displayID
        panel.show(on: screen)
    }

    @discardableResult
    private func comeToPointer() -> Bool {
        let screens = NSScreen.screens
        guard screens.count > 1, let index = ScreenChoice.index(under: NSEvent.mouseLocation, in: screens.map(\.frame)) else { return false }
        let screen = screens[index]
        chosenScreen = screen.displayID
        guard screen.displayID != shownOn else { return false }
        show(on: screen)
        return true
    }

    // MARK: WhatsApp cards

    // New WhatsApp messages show as heads-up cards when the notch is free, or under a finished answer while the chat is
    // open; the user replies from the chat.
    private func makeWhatsAppCards() -> MessageCards {
        let whatsApp = connect.whatsApp
        let cards = MessageCards(model: model) { [unowned self] in
            model.mode == .resting && confirmations.current == nil && model.meetingNotes == nil && model.recording == nil
                && model.offer == nil && !model.isOnboarding
        } fitsInChat: { [unowned self] in
            model.mode == .conversation && !model.isOnboarding && confirmations.current == nil && model.chatHint == nil
                && model.exchanges.last.map { $0.status != .working } == true
        }
        whatsApp.onMessage = { [weak cards] in cards?.receive($0) }
        whatsApp.onUnlinked = { [weak cards] in cards?.removeAll() }
        return cards
    }

    // MARK: Menu

    var status: String {
        if model.isOnboarding { return "Getting to know you" }
        switch menu.phase {
        case .starting: return "Case is starting"
        case .settingUp: return "Finishing setup"
        case .ready: return model.exchanges.last?.status == .working ? "Case is answering" : "Case is ready"
        }
    }

    func askFromMenu() {
        comeToPointer()
        openTyping()
    }

    func toggleSampleRecording() {
        model.recording = model.recording == nil ? .sample : nil
    }

    func toggleSampleOffer() {
        model.offer = model.offer == nil ? MeetingOffer(app: "Google Meet") : nil
    }

    // MARK: Meetings

    private func startMeetings() {
        meetings.onHint = { [weak self] text in
            guard let self, model.mode == .resting || model.mode.isHint else { return false }
            showHint(text, isError: false)
            return true
        }
        meetings.onChange = { [weak self] in
            guard let self else { return }
            menu.isTakingMeetingNotes = model.recording != nil
            refreshMeetings()
        }
        meetings.onNotesChange = { [weak self] in self?.refreshMeetings() }
        model.onOpenMeetingNotes = { [weak self] id in self?.openMeeting(id) }
        window.onTakeNotes = { [weak self] in self?.meetings.takeNotes() }
        window.onRetryMeetingNotes = { [weak self] id in self?.meetings.retryNotes(id) }
        window.onDeleteMeeting = { [weak self] id in self?.meetings.delete(id) }
        window.onRemindAction = { [weak self] meeting, action in self?.remind(action, of: meeting) }
        window.onChangeMeeting = { [weak self] meeting, request in self?.change(meeting, as: request) }
        meetings.start()
        refreshMeetings()
        #if DEBUG
        DistributedNotificationCenter.default().addObserver(forName: .init("com.manav.case.debug.meeting"), object: nil, queue: .main) { [weak self] note in
            let command = note.object as? String
            MainActor.assumeIsolated {
                switch command {
                case "take": self?.meetings.takeOffer()
                case "decline": self?.model.onOfferDismiss()
                case "stop": self?.meetings.stopByUser()
                case "room": self?.meetings.takeNotes()
                case "open": if let id = self?.meetings.store.all().first?.id { self?.openMeeting(id) }
                case "transcript": self?.window.showsTranscript.toggle()
                case let command? where command.hasPrefix("fix:"):
                    guard let self, let meeting = self.window.meetings.first(where: { $0.id == self.window.openMeeting }) else { return }
                    self.change(meeting, as: String(command.dropFirst(4)))
                default: break
                }
            }
        }
        #endif
    }

    private func refreshMeetings() {
        window.meetings = meetings.rows()
        if let open = window.openMeeting, !window.meetings.contains(where: { $0.id == open }) { window.openMeeting = nil }
    }

    private func openMeeting(_ id: String) {
        meetings.dismissPreview()
        refreshMeetings()
        window.page = .meetings
        window.openMeeting = id
        window.showsTranscript = false
        Self.log.info("Opening a meeting's notes; the window can\(self.openWindow == nil ? "'t" : "", privacy: .public) be opened")
        openWindow?()
    }

    private func remind(_ action: MeetingRow.Action, of meeting: MeetingRow) {
        Task {
            do {
                try await meetings.remind(meeting.id, action: action.id)
            } catch {
                Self.log.error("Couldn't add a meeting's action to Reminders: \(error.localizedDescription, privacy: .public)")
                showHint("Couldn't add that to Reminders: \(error.localizedDescription)")
            }
        }
    }

    private func change(_ meeting: MeetingRow, as request: String) {
        guard window.meetingChange != .working else { return }
        changeFades?.cancel()
        window.meetingChangeID = meeting.id
        window.meetingChange = .working
        window.meetingUpdated = []
        Task {
            do {
                switch try await meetings.change(meeting.id, as: request) {
                case .changed(_, let said):
                    let after = window.meetings.first { $0.id == meeting.id }
                    window.meetingUpdated = after?.newlyWritten(since: meeting) ?? []
                    window.meetingChange = .changed(said)
                    Self.log.info("Changed a meeting's notes, \(self.window.meetingUpdated.count) parts lit")
                    window.meetingDraft = ""
                    changeFades = Task {
                        try? await Task.sleep(for: .seconds(6))
                        guard !Task.isCancelled else { return }
                        window.meetingUpdated = []
                        window.meetingChange = .idle
                        Self.log.info("A meeting's changed notes are lit no more")
                    }
                case .answered(let answer):
                    window.meetingChange = .answered(answer)
                    Self.log.info("Answered about a meeting, its notes unchanged")
                    window.meetingDraft = ""
                }
            } catch {
                window.meetingChange = .failed(error.localizedDescription)
                Self.log.error("Couldn't change a meeting's notes: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func meetingNotes() {
        if model.recording != nil {
            meetings.stopByUser()
        } else if meetings.isOffering {
            meetings.takeOffer()
        } else {
            meetings.takeNotes()
        }
    }

    // The approval shows on its step in the answer being written, in the notch or in the window, and stays there once
    // answered; with no answer to show it in, it shows on its own in the notch.
    func confirm(_ confirmation: Confirmation) async -> Bool {
        // Asked from the phone, so the person is there and not at the Mac: the approval goes to the phone.
        if let answer = beingAnswered, let ask = phoneAsks[answer.exchange] {
            let allowed = await phone.approve(confirmation, ask: ask)
            ActivityLog.record("approval", ["title": .string(Redaction.hidingAll(in: confirmation.title)), "allowed": .bool(allowed),
                                            "on": "phone"], in: answer.turn)
            return allowed
        }
        guard let answer = beingAnswered, model.exchanges.contains(where: { $0.id == answer.exchange }) else {
            return await withNotchKeyboard { await confirmations.ask(confirmation) }
        }
        let step = ToolCallContext.stepID
        let asking = { await self.confirmations.ask(confirmation, inAnswer: answer.exchange, step: step, of: self.model) }
        let allowed: Bool, kept: Bool
        if model.windowShowsChat {
            (allowed, kept) = await asking()
        } else {
            if model.hidden != nil { _ = model.bringBack() }
            (allowed, kept) = await withNotchKeyboard(asking)
        }
        if kept {
            ActivityLog.record("approval", ["title": .string(Redaction.hidingAll(in: confirmation.title)), "allowed": .bool(allowed)], in: answer.turn)
            saveChat()
        }
        return allowed
    }

    // Return and Esc answer an approval in the notch, so the notch has the keyboard while it waits.
    private func withNotchKeyboard<Answer>(_ asking: () async -> Answer) async -> Answer {
        let hadKeyboard = panel.isKeyWindow
        panel.takeKeyboard()
        defer { if !hadKeyboard, confirmations.current == nil, model.mode != .typing { panel.releaseKeyboard() } }
        return await asking()
    }

    // What came of a step shows on it, like "WhatsApp · sent to Mom". A reply sent answers that chat's card, but not a
    // message that came in after what the user was replying to.
    private func show(_ outcome: StepOutcome, on step: String?) {
        if let chat = outcome.answeredChat {
            let quoted = replyReach.quoted.flatMap { $0.chat == chat ? $0.time : nil }
            whatsAppCards.replied(in: chat, upTo: quoted ?? replyReach.askedAt)
        }
        guard let answer = beingAnswered else { return }
        update(answer.exchange) { $0.record(outcome, on: step) }
        saveChat()
    }

    // The chat on screen, as it is now, in its own file.
    private func saveChat() {
        guard !model.isOnboarding else { return }
        chats.save(ChatLog.Chat(id: chatID, turns: model.exchanges.map(ChatLog.Turn.init)))
    }

    // MARK: Window

    private func startWindow() {
        window.name = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        window.onAsk = { [weak self] in self?.ask($0, source: "window, typed", inNotch: false) }
        window.onStop = { [weak self] in self?.stopAnswering() }
        window.onNewChat = { [weak self] in self?.newChatFromWindow() }
        window.onOpenChat = { [weak self] in self?.open($0) }
        window.onDeleteChat = { [weak self] in self?.delete($0) }
        memory.onChanged = { [weak self] in
            self?.memoryChanged = true
            if self?.model.exchanges.isEmpty == true { self?.restartClaude() }
        }
        memory.onNotesChanged = { [weak self] in
            if self?.window.page == .notes { self?.noteKeeper.refreshNotes() }
        }
        window.onShow = { [weak self] page in self?.refreshWindow(page) }
        window.onChangeVocabulary = { [weak self] in self?.saveVocabulary($0) }
        window.onRetrySpeechModel = { [weak self] in Task { await self?.installParakeet() } }
        window.vocabulary = Vocabulary.saved
        refreshChats()
    }

    func refreshWindow(_ page: WindowModel.Page? = nil) {
        refreshChats()
        noteKeeper.refreshReminders()
        refreshClaude()
        let page = page ?? window.page
        if page != .connect { connect.leftPage() }
        switch page {
        case .chat: noteKeeper.refreshIdeas()
        case .notes: noteKeeper.refreshNotes()
        case .meetings: refreshMeetings()
        case .reminders: break
        case .memory: memory.refresh()
        case .connect: connect.refresh()
        }
    }

    var openWindow: (() -> Void)?

    func show(_ page: WindowModel.Page) {
        window.page = page
        window.showsVocabulary = false
        refreshWindow(page)
    }

    func showTodaysNotes() {
        window.notesProject = nil
        show(.notes)
    }

    private func refreshChats() {
        Task.detached { [window, chats] in
            chats.bringOverFromDiary {
                ActivityLog.flush()
                return ChatLog.fromDiary()
            }
            let saved = chats.load()
            await MainActor.run { window.chats = saved }
        }
    }

    private func newChatFromWindow() {
        guard !model.isOnboarding else { return }
        endChat(because: "new chat")
        if model.mode == .conversation { model.mode = .resting }
    }

    private func open(_ chat: ChatLog.Chat) {
        guard !model.isOnboarding, chat.id != chatID || model.exchanges.isEmpty else { return }
        endChat(because: "opened another chat")
        chatID = chat.id
        continuing = chat
        model.exchanges = chat.turns.map(Exchange.init).map(Self.filled)
        window.currentChatID = chat.id
        lastActive = .now
    }

    private func delete(_ chat: ChatLog.Chat) {
        if chat.id == chatID, !model.exchanges.isEmpty {
            endChat(because: nil)
            if model.mode == .conversation { model.mode = .resting }
        }
        window.chats.removeAll { $0.id == chat.id }
        Task.detached { [weak self, chats] in
            chats.delete(chat.id)
            ActivityLog.flush()
            do {
                try ChatLog.delete(chat)
            } catch {
                Self.log.error("Couldn't delete a chat: \(error.localizedDescription, privacy: .public)")
            }
            await self?.refreshChats()
        }
    }

    private func saveVocabulary(_ entries: [VocabularyEntry]) {
        do {
            try Vocabulary.apply(entries)
        } catch {
            Self.log.error("The vocabulary wasn't saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func refreshClaude(checkingCLI: Bool = true) {
        let phase: ClaudeStatus.State = switch menu.phase {
        case .starting: .starting
        case .settingUp: .settingUp
        case .ready: .ready
        }
        let problem = window.claude.state == .signedOut || window.claude.state == .notInstalled
        if !problem || checkingCLI == false { window.claude.state = phase }
        guard checkingCLI else { return }
        Task {
            switch await ClaudeCLI.status() {
            case .ready: window.claude.state = phase
            case .signedOut: window.claude.state = .signedOut
            case .notInstalled: window.claude.state = .notInstalled
            }
            if window.claude.version == nil { window.claude.version = await ClaudeCLI.version() }
        }
    }

    // MARK: Setup

    private func checkClaude() async {
        guard await ClaudeCLI.status() != .ready else { return }
        dismissChat(because: "claude unavailable")
        setup.recheck()
        await setup.waitUntilReady()
        menu.phase = .ready
        refreshClaude(checkingCLI: false)
        if let held = setup.takeHeldQuestion() { ask(held) }
    }

    private func showSetup(_ setup: Setup?) {
        if model.mode == .typing || model.mode == .listening {
            modeBeforeInput = SetupFlow.mode(showing: setup, over: modeBeforeInput, isReady: self.setup.isReady)
            return
        }
        if setup != nil, !self.setup.isReady {
            menu.phase = .settingUp
            refreshClaude(checkingCLI: false)
        }
        let shown = SetupFlow.mode(showing: setup, over: model.mode, isReady: self.setup.isReady)
        if model.mode != shown { model.mode = shown }
    }

    private func setupButton(_ button: SetupButton) {
        if case .setup(.held) = model.mode {
            model.mode = .resting
            return setup.present()
        }
        setup.press(button)
    }

    private func prepareSpeech() async {
        do {
            try await speech.prepare()
        } catch {
            Self.log.error("Speech isn't ready: \(error.localizedDescription, privacy: .public)")
        }
        await installParakeet()
    }

    private func installParakeet() async {
        guard !Parakeet.isInstalled, !installingParakeet else { return }
        installingParakeet = true
        defer { installingParakeet = false }
        let total = Parakeet.downloadBytes
        window.speechModelDownload = SpeechModelDownload(received: 0, total: total)
        Self.log.info("Downloading Parakeet")
        do {
            try await Parakeet.install { fraction in
                let received = Int64(fraction * Double(total))
                Task { @MainActor [weak self] in
                    guard let self, let shown = window.speechModelDownload, !shown.failed,
                          received / 1_000_000 != shown.received / 1_000_000 else { return }
                    window.speechModelDownload = SpeechModelDownload(received: received, total: total)
                }
            }
            window.speechModelDownload = nil
            Self.log.info("Parakeet is ready")
        } catch {
            let received = window.speechModelDownload?.received ?? 0
            window.speechModelDownload = SpeechModelDownload(received: received, total: total, failed: true)
            Self.log.error("Parakeet didn't download: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startAgent() async {
        let tools = Toolbox.tools(notes: notes, meetings: meetings.store, whatsApp: connect.whatsApp) { [weak self] outcome in
            let step = ToolCallContext.stepID
            await self?.show(outcome, on: step)
        } confirm: { [weak self] confirmation in
            await self?.confirm(confirmation) ?? false
        }
        let phoneTools = PhoneTools.all(link: phone) { [weak self] confirmation in
            await self?.confirm(confirmation) ?? false
        }
        let server = try? ToolServer(tools: tools + phoneTools)
        let config = try? await server?.start()
        toolServer = server
        toolConfig = config
        let agent = ClaudeAgent(Self.setup(toolServer: config))
        self.agent = agent
        try? await agent.start()
    }

    // MARK: Onboarding

    private func onboard() async {
        guard !onboarding.isDone else { return }
        setup.postponeReady()
        model.mode = .conversation
        await onboarding.run()
        if model.mode == .typing || model.mode == .listening { speech.cancel() }
        model.mode = .resting
        modeBeforeInput = .resting
        if confirmations.current == nil { panel.releaseKeyboard() }
        setup.announceReady()
    }

    private func onboardingAsked(first: Bool) {
        guard model.mode == .conversation else { return }
        if first || panel.isKeyWindow { startTyping() }
    }

    private static var thisMac: Onboarding.Mac {
        let folders = ["/Applications", NSHomeDirectory() + "/Applications"]
        let apps = folders.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
        let names = Set(apps.filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }).sorted()
        return Onboarding.Mac(accountName: NSFullUserName(), apps: Array(names.prefix(200))) { await ClaudeCLI.status() }
    }

    private static func onboardingClaude(_ tools: [Tool]) async throws -> Onboarding.Session {
        let server = try ToolServer(tools: tools)
        let config = try await server.start()
        let agent = ClaudeAgent(.init(instructions: Onboarding.instructions, builtInTools: [], toolServer: config))
        try? await agent.start()
        return Onboarding.Session(agent: agent) {
            await agent.shutDown()
            server.stop()
        }
    }

    // MARK: Hotkey

    private func hotkey(_ action: HotkeyGesture.Action, at time: Double) {
        let moved = (action == .tap || action == .holdBegan) && comeToPointer()
        switch action {
        case .tap:
            if bringBackChat() { return }
            model.mode == .typing && !moved ? endInput() : openTyping()
        case .holdBegan, .holdEnded, .holdCancelled:
            let previous = holds
            holds = Task {
                await previous?.value
                switch action {
                case .holdBegan: startListening(pressedAt: time)
                case .holdEnded: await finishListening(releasedAt: time)
                default: cancelListening()
                }
            }
        }
    }

    private func beginInput(_ mode: NotchModel.Mode) {
        model.forgetHidden()
        forgetIfQuiet()
        notices.stepAside()
        if let message = whatsAppCards.stepAside() { model.replyingTo = message }
        model.chatHint = nil
        modeBeforeInput = NotchModel.Mode.toComeBackTo(from: model.mode, before: modeBeforeInput)
        model.mode = mode
        if !model.isOnboarding, let last = model.exchanges.last, last.status != .working { hideLater(last.id) }
    }

    private func endInput() {
        model.replyingTo = nil
        model.mode = modeBeforeInput
        if modeBeforeInput == .resting, confirmations.current == nil { panel.releaseKeyboard() }
    }

    private func openTyping() {
        model.mode == .typing ? panel.takeKeyboard() : startTyping()
    }

    private func startTyping() {
        beginInput(.typing)
        panel.takeKeyboard()
    }

    private func startListening(pressedAt: Double) {
        model.heard = ""
        model.heardDraft = ""
        beginInput(.listening)
        meetings.asideBegan()
        speech.start(pressedAt: pressedAt)
        readScreenWords()
    }

    private func readScreenWords() {
        guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return }
        let terms = speech.screenTerms
        let generation = terms.generation
        Task.detached {
            let started = ContinuousClock.now
            guard let page = try? await WindowText.read(app) else { return }
            let documents = [page.document.flatMap(ScreenWords.documentName)].compactMap { $0 }
            let words = ScreenWords.terms(documents: documents, text: page.text, saved: Vocabulary.saved)
            terms.set(words, for: generation)
            let took = Int((ContinuousClock.now - started) / .milliseconds(1))
            Self.log.info("Read \(words.count, privacy: .public) words on screen in \(took, privacy: .public) ms")
        }
    }

    private func finishListening(releasedAt: Double) async {
        guard model.mode == .listening else { return }
        defer { meetings.asideEnded() }
        do {
            let answering = confirmations.current != nil
            let heard = try await speech.stop(releasedAt: releasedAt, cleaningUp: !answering)
            if answering {
                confirmations.answer(spoken: heard)
                endInput()
            } else if heard.isEmpty {
                Self.log.info("Heard nothing")
                showHint("Didn't catch that. Hold ⌥⌘ while you speak.")
            } else {
                ask(heard, source: "notch, spoken")
            }
        } catch {
            Self.log.error("Listening failed: \(error.localizedDescription, privacy: .public)")
            showHint(error.localizedDescription)
        }
    }

    private func cancelListening() {
        guard model.mode == .listening else { return }
        speech.cancel()
        meetings.asideEnded()
        endInput()
    }

    // MARK: Keys

    private var keyState: NotchKeyState {
        NotchKeyState(mode: model.mode, isOnboarding: model.isOnboarding, windowIsKey: window.isKey,
                        isConfirming: confirmations.current != nil, hasChat: !model.exchanges.isEmpty,
                        isAnswering: model.exchanges.last?.status == .working, showsMessageCard: whatsAppCards.isShown)
    }

    private func escape() -> Bool {
        switch EscapeKey.action(in: keyState) {
        case .leave: return false
        case .answerNo: confirmations.answer(false)
        case .closeNotice: if !notices.escape() { model.mode = .resting }
        case .cancelListening: cancelListening()
        case .closeTyping: endInput()
        case .stopAnswer: stopAnswering()
        case .dismissChat: dismissChat(because: "esc")
        case .backToConversation: model.mode = .conversation
        case .dismissMessage: whatsAppCards.dismiss()
        }
        return true
    }

    // Whether the window is in front on the chat, so an approval there shows in the window and not the notch.
    private func followWindow() {
        let showsChat = withObservationTracking {
            window.isKey && window.page == .chat
        } onChange: {
            Task { @MainActor [weak self] in self?.followWindow() }
        }
        if model.windowShowsChat != showsChat { model.windowShowsChat = showsChat }
    }

    private func claimKeysWhileNeeded() {
        let (escape, upArrow) = withObservationTracking {
            (EscapeKey.isTaken(in: keyState), UpArrowKey.hides(in: keyState, draft: model.draft))
        } onChange: {
            Task { @MainActor [weak self] in self?.claimKeysWhileNeeded() }
        }
        keyboard.claimsEscape = escape
        keyboard.claimsUpArrow = upArrow
    }

    private func hideChat() -> Bool {
        guard UpArrowKey.hides(in: keyState, draft: model.draft) else { return false }
        if whatsAppCards.hide() { return true }
        autoHide.cancel()
        model.hide()
        if confirmations.current == nil { panel.releaseKeyboard() }
        endHiddenChatWhenQuiet()
        return true
    }

    private func endHiddenChatWhenQuiet() {
        hiddenQuiet?.cancel()
        hiddenQuiet = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, self.model.hidden != nil else { return }
                self.forgetIfQuiet()
            }
        }
    }

    // A hidden card comes back first; a message hidden together with the chat comes back with it, under the answer.
    private func bringBackChat() -> Bool {
        let wasHidden = model.hidden != nil
        if !wasHidden, whatsAppCards.bringBack() { return true }
        forgetIfQuiet()
        guard let shown = model.bringBack() else { return whatsAppCards.bringBack() || wasHidden }
        _ = whatsAppCards.bringBack()
        lastActive = .now
        if shown == .typing { panel.takeKeyboard() }
        if let last = model.exchanges.last, last.status != .working { hideLater(last.id) }
        return true
    }

    private func confirmWithReturn() -> Bool {
        guard panel.isKeyWindow, confirmations.current != nil, confirmations.acceptsReturn else { return false }
        confirmations.answer(true)
        return true
    }

    // MARK: Conversation

    private func ask(_ question: String, source: String = "notch, typed", inNotch: Bool = true) {
        if onboarding.isRunning {
            model.mode = .conversation
            return onboarding.answer(question)
        }
        guard setup.isReady else { return hold(question) }
        Task {
            guard await setup.isStillReady() else {
                hold(question)
                await setup.waitUntilReady()
                if let held = setup.takeHeldQuestion() { answer(held, source: source, inNotch: true) }
                return
            }
            answer(question, source: source, inNotch: inNotch)
        }
    }

    private func hold(_ question: String) {
        if model.mode == .typing || model.mode == .listening { panel.releaseKeyboard() }
        model.mode = .setup(setup.hold(question))
    }

    private func answer(_ question: String, source: String, inNotch: Bool, phoneAsk: String? = nil) {
        guard agent != nil else { return showHint("Case is still starting. Try again in a moment.", isError: false) }
        autoHide.cancel()
        confirmations.denyAll()
        forgetIfQuiet()
        lastActive = .now
        Control.resume()
        let replyingTo = inNotch ? model.replyingTo : nil
        model.replyingTo = nil
        replyReach = (replyingTo, .now)
        var asked = Exchange(question: question)
        asked.source = source
        asked.repliesTo = replyingTo.map(QuotedMessage.init)
        let exchange = asked
        let turn = ActivityLog.Turn(chat: chatID, turn: exchange.id)
        let earlierQuestion = model.exchanges.last?.question
        let reply = replyingTo.map(WhatsAppTools.replyContext)
        model.chatHint = nil
        model.exchanges.append(exchange)
        beingAnswered = (exchange.id, turn)
        if let phoneAsk {
            phoneAsks[exchange.id] = phoneAsk
            phone.started(phoneAsk, question: question)
        }
        if inNotch { model.mode = .conversation }
        saveChat()
        window.currentChatID = chatID
        ActivityLog.record("asked", ["question": .string(Redaction.hidingAll(in: question)), "source": .string(source)], in: turn)
        ActivityLog.beginTurn(turn)
        let stamped = (phoneAsk == nil ? "" : "[From the phone] ") + Self.stamped(question)
        var context: String?
        if let earlier = continuing {
            continuing = nil
            context = ChatLog.context(of: earlier)
        }
        refreshChats()

        answering = Task {
            defer {
                if beingAnswered?.exchange == exchange.id { beingAnswered = nil }
                if ActivityLog.currentTurn == turn { ActivityLog.endTurn() }
                refreshChats()
            }
            do {
                let notes = self.notes
                async let lookingUp = Lookup.before(question, earlier: earlierQuestion, knows: KnowsStore().load(), notes: notes)
                await restarting?.value
                let looked = await lookingUp
                if !looked.isEmpty {
                    let used = looked.used(calendar: .current)
                    update(exchange.id) { $0.used = used }
                    ActivityLog.record("looked up", ["used": .array(used.map(\.json))], in: turn)
                }
                let message = [context, reply, looked.message(calendar: .current), stamped].compactMap(\.self).joined(separator: "\n\n")
                guard let agent = self.agent else { throw AgentError.cancelled }
                for try await event in agent.send(message) {
                    defer { mirrorToPhone(event, in: exchange.id) }
                    switch event {
                    case .text(let piece):
                        update(exchange.id) { $0.append(piece) }
                    case .tool(let id, let name, let input, let parent):
                        let front = NSWorkspace.shared.frontmostApplication?.localizedName
                        let step = Step(id: id, name: name, app: Toolbox.app(for: name, input: input, frontApp: front),
                                        label: Toolbox.label(for: name, input: input),
                                        input: Toolbox.kept(input), summary: Toolbox.summary(for: name, input: input),
                                        count: Toolbox.count(for: name), sites: Toolbox.sites(for: name, input: input),
                                        card: Toolbox.card(for: name, input: input), inner: name == "Agent" ? [] : nil)
                        update(exchange.id) { $0.start(step, in: parent) }
                        saveChat()
                    case .toolFinished(let id, let failed, let sites):
                        update(exchange.id) { $0.finish(id, failed: failed, sites: sites) }
                        saveChat()
                    }
                }
                end(exchange.id, .done, turn, "answered")
                refreshNotesPages()
                if panel.isKeyWindow, model.mode == .conversation { beginInput(.typing) }
                hideLater(exchange.id)
            } catch AgentError.cancelled {
                end(exchange.id, .stopped, turn, "stopped")
                hideLater(exchange.id)
            } catch {
                end(exchange.id, .failed(error.localizedDescription), turn, "failed", error: error.localizedDescription)
                hideLater(exchange.id)
                await checkClaude()
            }
            Control.hideCursor()
            await Control.switchBack()
            lastActive = .now
        }
    }

    private func followCursor() async {
        for await move in Control.cursorMoves() {
            switch move {
            case .to(let point): cursor.move(to: point, glide: Control.cursorGlide)
            case .away: cursor.hide()
            }
        }
    }

    private static func stamped(_ question: String) -> String {
        "[\(Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide).year().hour().minute()))]\n\(question)"
    }

    private func startLearning() {
        Task {
            try? await Task.sleep(for: .seconds(90))
            memory.learn(besides: chatID, quietFor: 60)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.memory.learn(besides: self.chatID, quietFor: 60)
            }
        }
    }

    // MARK: Files in answers

    private static func lookUpFile(_ path: String) -> FileLookup {
        guard ["~/", "/", "iCloud Drive/"].contains(where: path.hasPrefix) else { return .notAFile }
        let policy = FilePolicy.standard
        let url = policy.resolve(path)
        guard policy.check(url) == .allowed else { return .notAFile }
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing(url.lastPathComponent) }
        let folder = policy.shortPath(url.deletingLastPathComponent())
        let trail = folder.hasPrefix("~/") ? String(folder.dropFirst(2)) : folder == "~" ? "Home" : folder
        return .found(FileRef(url: url, folder: trail.split(separator: "/").joined(separator: " › ")))
    }

    private static func openFile(_ url: URL) {
        ActivityLog.record("clicked", ["path": .string(FilePolicy.standard.shortPath(url))])
        guard Files.openVerdict(for: url) == .open else {
            return NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        Task { try? await Files.open(url) }
    }

    // The answer is done, one way or another: it's saved with the chat, and the diary notes how it went.
    private func end(_ id: String, _ status: Exchange.Status, _ turn: ActivityLog.Turn, _ event: String, error: String? = nil) {
        if let ask = phoneAsks.removeValue(forKey: id) {
            let problem: String? = switch status {
            case .stopped: "Stopped."
            case .failed(let reason): reason
            default: nil
            }
            phone.finished(ask, error: problem)
        }
        update(id) {
            if status != .done { $0.stopSteps() }
            $0.status = status
            $0.ended = .now
        }
        saveChat()
        guard let exchange = model.exchanges.first(where: { $0.id == id }) else { return }
        var details: [String: JSON] = ["answer": .string(Redaction.hidingAll(in: exchange.answer)),
                                       "steps": .array(exchange.parts.steps.map { .string($0.label) })]
        if let error { details["error"] = .string(error) }
        ActivityLog.record(event, details, in: turn)
    }

    // Steps from older chats get the words and app they were saved without.
    private static func filled(_ exchange: Exchange) -> Exchange {
        var exchange = exchange
        exchange.parts = exchange.parts.map { part in
            guard case .step(let step) = part else { return part }
            return .step(Toolbox.filled(step))
        }
        return exchange
    }

    private func update(_ id: String, _ change: (inout Exchange) -> Void) {
        guard let index = model.exchanges.firstIndex(where: { $0.id == id }) else { return }
        change(&model.exchanges[index])
    }

    // In the chat when one is on screen, so it stays in view; on its own otherwise. Only errors are red.
    private func showHint(_ text: String, isError: Bool = true) {
        model.replyingTo = nil
        if !model.isOnboarding, NotchModel.Mode.hintGoesInChat(now: model.mode, before: modeBeforeInput, hasChat: !model.exchanges.isEmpty) {
            if model.mode != .conversation { model.mode = .conversation }
            let hint = ChatHint(text, isError: isError)
            model.chatHint = hint
            Task {
                try? await Task.sleep(for: .seconds(4))
                if model.chatHint == hint { model.chatHint = nil }
            }
            return
        }
        let back = modeBeforeInput
        model.mode = .hint(text)
        Task {
            try? await Task.sleep(for: .seconds(3))
            if model.mode == .hint(text) { model.mode = back }
        }
    }

    // Claude may have saved, moved or finished notes and reminders, so pages showing them catch up.
    private func refreshNotesPages() {
        switch window.page {
        case .notes: noteKeeper.refreshNotes()
        case .reminders: noteKeeper.refreshReminders()
        default: break
        }
    }

    private func dismissChat(because reason: String) {
        guard !model.isOnboarding else { return }
        autoHide.cancel()
        endChat(because: reason)
        model.mode = .resting
        if confirmations.current == nil { panel.releaseKeyboard() }
    }

    private func forgetIfQuiet() {
        guard !model.isOnboarding, !model.exchanges.isEmpty, model.exchanges.last?.status != .working,
              ContinuousClock.now - lastActive > Self.forgetAfter else { return }
        endChat(because: "quiet")
    }

    private func stopAnswering() {
        guard model.exchanges.last?.status == .working else { return }
        Control.stop()
        Task { await agent?.interrupt() }
    }

    private func endChat(because reason: String?) {
        stopAnswering()
        let hadChat = !model.exchanges.isEmpty
        if let reason, hadChat {
            ActivityLog.record("chat ended", ["reason": .string(reason)], in: ActivityLog.Turn(chat: chatID, turn: ""))
        }
        defer { if reason != nil, hadChat { memory.learn(besides: chatID, quietFor: 0) } }
        saveChat()
        model.exchanges = []
        model.chatHint = nil
        continuing = nil
        model.replyingTo = nil
        chatID = UUID().uuidString
        window.currentChatID = nil
        restartClaude()
        refreshChats()
    }

    private func restartClaude() {
        let previous = restarting
        restarting = Task {
            await previous?.value
            await freshClaude()
        }
    }

    private func freshClaude() async {
        guard memoryChanged, let old = agent else {
            await agent?.reset()
            return
        }
        memoryChanged = false
        let fresh = ClaudeAgent(Self.setup(toolServer: toolConfig))
        agent = fresh
        await old.shutDown()
        try? await fresh.start()
    }

    private static var instructions: String {
        Instructions.main + "\n\n" + PhoneTools.instructions + Instructions.knowing(KnowsStore().load())
    }

    // Case's Claude, with the helpers it hands research and work in apps to, and the built-in tools they use.
    private static func setup(toolServer: String?) -> ClaudeAgent.Setup {
        ClaudeAgent.Setup(instructions: instructions, builtInTools: ["WebSearch", "WebFetch"], toolServer: toolServer, helpers: Toolbox.helpers)
    }

    private func hideLater(_ id: String) {
        autoHide.start { [weak self] in
            guard let self else { return false }
            return model.isQuiet(showing: id) && !panel.frame.contains(NSEvent.mouseLocation)
        } hide: { [weak self] in
            guard let self else { return }
            model.mode = .resting
            if confirmations.current == nil { panel.releaseKeyboard() }
        }
    }
}

@Observable
final class MenuState {
    enum Phase {
        case starting, settingUp, ready
    }

    var phase = Phase.starting
    var isTakingMeetingNotes = false
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
