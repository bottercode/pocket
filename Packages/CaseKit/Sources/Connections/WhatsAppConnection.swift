import CaseCore
import Foundation

// What Case's WhatsApp tools need, so they can be tested without WhatsApp.
public protocol WhatsAppAccess: Sendable {
    func status() async -> WhatsAppStatus
    func inbox() async -> WhatsAppInbox
    func contacts() async -> [WhatsAppContact]
    func send(_ text: String, to chat: String) async throws
}

public enum WhatsAppStatus: Equatable, Sendable {
    case notConnected
    case connected(number: String, since: Date)
}

public enum WhatsAppFailure: LocalizedError, Equatable {
    case notConnected
    case noAnswer
    case notSent(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: "WhatsApp isn't connected to Case."
        case .noAnswer: "WhatsApp didn't answer, so it may not have been sent."
        case .notSent("not on WhatsApp"): "That number isn't on WhatsApp."
        case .notSent("mention ambiguous"): "More than one group member matches that tag. Which full name or number should I use?"
        case .notSent("mention missing"): "I couldn't match a tag to a group member. What's their full name or number?"
        case .notSent("mention unavailable"): "I couldn't check the WhatsApp group members. Nothing was sent."
        case .notSent: "WhatsApp didn't send it."
        }
    }
}

// Runs the WhatsApp helper for as long as WhatsApp is linked: it says how linking goes, keeps new messages in memory,
// sends, and looks up contacts. A helper that quits by itself while linked is started again, a few times at most.
@MainActor
public final class WhatsAppConnection: WhatsAppAccess {
    public typealias Launch = @MainActor () throws -> WhatsAppHelper

    public var onEvent: (WhatsAppEvent) -> Void = { _ in }
    public var onStopped: () -> Void = {}
    // Each new message, for the notch's cards, and the moment WhatsApp is unlinked, when they go.
    public var onMessage: (WhatsAppMessage) -> Void = { _ in }
    public var onUnlinked: () -> Void = {}

    private(set) var number: String?
    private(set) var connectedSince: Date?
    private(set) var messages = WhatsAppInbox()

    private let launch: Launch
    private let hasSession: () -> Bool
    private let forgetSession: () -> Void
    private let now: () -> Date
    private let restartAfter: Duration
    private let answerWithin: Duration
    private var helper: WhatsAppHelper?
    private var startedAt: Date?
    private var restarts = 0
    private var sends: [String: CheckedContinuation<Void, any Error>] = [:]
    private var lookups: [String: CheckedContinuation<[WhatsAppContact], Never>] = [:]
    private var known: (contacts: [WhatsAppContact], at: Date)?

    static let mostRestarts = 3
    static let contactsLast: TimeInterval = 5 * 60
    // A helper that ran this long before quitting counts as working, so the restarts start over.
    static let healthyRun: TimeInterval = 10 * 60

    public init(launch: @escaping Launch = { try WhatsAppHelper() }, hasSession: @escaping () -> Bool = { WhatsAppHelper.hasSession },
                forgetSession: @escaping () -> Void = { WhatsAppHelper.forgetSession() }, now: @escaping () -> Date = { .now },
                restartAfter: Duration = .seconds(5), answerWithin: Duration = .seconds(40)) {
        self.launch = launch
        self.hasSession = hasSession
        self.forgetSession = forgetSession
        self.now = now
        self.restartAfter = restartAfter
        self.answerWithin = answerWithin
    }

    public var isConnected: Bool { number != nil }

    // MARK: Linking

    // Reconnects a WhatsApp linked before. With no saved session nothing starts until link().
    public func start() {
        if hasSession() { running() }
    }

    public func link() {
        restarts = 0
        running()?.send(.link)
    }

    // Stopping linking also stops the helper, unless WhatsApp was already linked.
    public func cancel() {
        helper?.send(.cancel)
        if !isConnected { stop() }
    }

    // The helper unlinks Case on the phone and deletes the login; if it can't start, the login is deleted here.
    public func logout() {
        if let helper = running() { helper.send(.logout) } else { forgetSession() }
        forget()
    }

    // MARK: WhatsAppAccess

    public func status() async -> WhatsAppStatus {
        guard let number, let connectedSince else { return .notConnected }
        return .connected(number: number, since: connectedSince)
    }

    public func inbox() async -> WhatsAppInbox { messages }

    // The people and groups WhatsApp knows, asked again after a few minutes. If it doesn't answer, the last list is used.
    public func contacts() async -> [WhatsAppContact] {
        if let known, now().timeIntervalSince(known.at) < Self.contactsLast { return known.contacts }
        guard isConnected, let helper else { return known?.contacts ?? [] }
        let id = UUID().uuidString
        let contacts = await withCheckedContinuation { continuation in
            lookups[id] = continuation
            helper.send(.contacts(id: id))
            after(answerWithin) { $0.finishLookup(id, nil) }
        }
        return contacts
    }

    public func send(_ text: String, to chat: String) async throws {
        guard isConnected, let helper else { throw WhatsAppFailure.notConnected }
        let id = UUID().uuidString
        try await withCheckedThrowingContinuation { continuation in
            sends[id] = continuation
            helper.send(.send(id: id, chat: chat, text: text))
            after(answerWithin) { $0.finishSend(id, .failure(WhatsAppFailure.noAnswer)) }
        }
    }

    // MARK: The helper

    @discardableResult
    private func running() -> WhatsAppHelper? {
        if let helper, helper.isRunning { return helper }
        do {
            let started = try launch()
            helper = started
            startedAt = now()
            Task { [weak self] in
                for await update in started.updates { self?.handle(update, from: started) }
            }
            return started
        } catch {
            helper = nil
            onStopped()
            return nil
        }
    }

    func stop() {
        helper?.stop()
        helper = nil
    }

    var isHelperRunning: Bool { helper?.isRunning == true }

    func handle(_ update: WhatsAppHelper.Update, from source: WhatsAppHelper) {
        guard source === helper else { return }
        switch update {
        case .event(let event):
            handle(event)
            onEvent(event)
        case .stopped:
            if let startedAt, now().timeIntervalSince(startedAt) >= Self.healthyRun { restarts = 0 }
            helper = nil
            failEverythingWaiting()
            onStopped()
            restartIfStillLinked()
        }
    }

    private func handle(_ event: WhatsAppEvent) {
        switch event {
        case .connected(let number):
            self.number = number
            if connectedSince == nil { connectedSince = now() }
        case .loggedOut, .notLinked:
            forget()
        case .message(let message):
            guard isConnected else { return }
            messages.add(message)
            onMessage(message)
        case .sent(let id):
            finishSend(id, .success(()))
        case .sendFailed(let id, let reason):
            finishSend(id, .failure(WhatsAppFailure.notSent(reason)))
        case .contacts(let id, let contacts):
            known = (contacts, now())
            finishLookup(id, contacts)
        case .code, .linkFailed, .disconnected, .failed:
            break
        }
    }

    private func restartIfStillLinked() {
        guard isConnected, hasSession(), restarts < Self.mostRestarts else { return }
        restarts += 1
        after(restartAfter) { connection in
            if connection.isConnected, connection.helper == nil { connection.running() }
        }
    }

    // Unlinked: nothing about this account is kept.
    private func forget() {
        let wasConnected = isConnected
        number = nil
        connectedSince = nil
        known = nil
        messages.removeAll()
        failEverythingWaiting()
        if wasConnected { onUnlinked() }
    }

    private func finishSend(_ id: String, _ result: Result<Void, any Error>) {
        sends.removeValue(forKey: id)?.resume(with: result)
    }

    private func finishLookup(_ id: String, _ contacts: [WhatsAppContact]?) {
        lookups.removeValue(forKey: id)?.resume(returning: contacts ?? known?.contacts ?? [])
    }

    private func failEverythingWaiting() {
        for id in Array(sends.keys) { finishSend(id, .failure(WhatsAppFailure.noAnswer)) }
        for id in Array(lookups.keys) { finishLookup(id, nil) }
    }

    private func after(_ delay: Duration, _ work: @escaping @MainActor (WhatsAppConnection) -> Void) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            if let self { work(self) }
        }
    }
}
