import Brain
import CaseCore
import Foundation
import Observation
import os
import PocketKit

/// Case's end of Pocket. Your phone sends questions here, sees each step and answers Case's approvals,
/// and does the phone tools' work. The phone and Case meet at a relay that only passes sealed messages along.
@Observable
public final class PhoneLink {
    /// Pocket's relay on Cloudflare (cloudflare/worker.js), used unless the pairing window names another.
    public static let hostedRelay = URL(string: "https://pocket-relay.gigsift.workers.dev")!

    /// Where the Mac and phone meet: the one set in the pairing window, else the hosted relay.
    public static var defaultRelay: URL {
        UserDefaults.standard.string(forKey: "PocketRelay").flatMap(URL.init(string:)) ?? hostedRelay
    }

    /// This Mac's address on the Wi-Fi, which the phone can reach when the relay runs here.
    public static var localAddress: String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }
    public static let approvalTimeout = Duration.seconds(120)
    /// A phone tool can wait on you, say to tap Send, so it gets longer than a Mac tool.
    public static let toolTimeout = Duration.seconds(180)
    static let replyEvery = Duration.milliseconds(200)

    public private(set) var pairing: Pairing?
    /// How many phones the relay says are connected.
    public private(set) var phones = 0
    public var isPhoneConnected: Bool { phones > 0 && channelOpen() }

    @ObservationIgnored public var onAsk: (_ id: String, _ text: String) -> Void = { _, _ in }
    @ObservationIgnored public var onStop: (_ ask: String) -> Void = { _ in }
    @ObservationIgnored public var onNewChat: () -> Void = {}

    @ObservationIgnored private(set) var snapshot = Snapshot()
    @ObservationIgnored private var channel: PocketChannel?
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let macName: String
    @ObservationIgnored private var decisions: [String: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var results: [String: CheckedContinuation<Tool.Result, Never>] = [:]
    /// Phone tool calls still waiting, sent again with the same id when a phone (re)connects:
    /// the phone runs each id once and answers a repeat with the result it already has.
    @ObservationIgnored private(set) var pendingCalls: [String: Value] = [:]
    @ObservationIgnored private var pendingReply: (ask: String, text: String)?
    @ObservationIgnored private var replyTimer: Task<Void, Never>?
    /// Sends to the phone. The channel in use; tests replace it.
    @ObservationIgnored var transmit: (Value) -> Bool
    @ObservationIgnored var channelOpen: () -> Bool = { false }

    private static let log = Logger(subsystem: "com.manav.case", category: "pocket")

    public init(file: URL = PhoneLink.defaultFile, macName: String = Host.current().localizedName ?? "Mac") {
        self.file = file
        self.macName = macName
        transmit = { _ in false }
        transmit = { [weak self] body in self?.channel?.send(body) ?? false }
        channelOpen = { [weak self] in self?.channel?.state == .open }
    }

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "Case/pocket.json")
    }

    // MARK: Pairing

    struct Saved: Codable {
        var relay: URL
        var secret: String
    }

    /// Connects with the saved pairing, if there is one.
    public func start() {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let pairing = try? Pairing(relay: saved.relay, secret: saved.secret)
        else { return }
        connect(pairing)
    }

    /// Makes a new pairing, replacing any before: phones paired earlier have to scan again.
    @discardableResult
    public func pairAgain(relay: URL = PhoneLink.defaultRelay) throws -> Pairing {
        let pairing = try Pairing(relay: relay, secret: Pairing.newSecret())
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Saved(relay: relay, secret: pairing.secret)).write(to: file, options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        connect(pairing)
        return pairing
    }

    public func unpair() {
        channel?.stop()
        channel = nil
        pairing = nil
        phones = 0
        try? FileManager.default.removeItem(at: file)
        failEverythingWaiting()
    }

    private func connect(_ pairing: Pairing) {
        channel?.stop()
        failEverythingWaiting()
        self.pairing = pairing
        let channel = PocketChannel(role: .mac, pairing: pairing)
        channel.onMessage = { [weak self] body in self?.receive(body) }
        channel.onRelayNote = { [weak self] note in
            if let count = note["phones"]?.number { self?.phones = Int(count) }
        }
        self.channel = channel
        channel.start()
    }

    // MARK: From the phone

    func receive(_ body: Value) {
        switch body["type"]?.string {
        case "hello":
            Self.log.info("A phone said hello")
            _ = transmit(["type": "welcome", "mac": .string(macName), "version": .number(Double(PocketProtocol.version))])
            snapshot.messages.forEach { _ = transmit($0) }
            pendingCalls.values.forEach { _ = transmit($0) }
        case "ask":
            guard let id = body["id"]?.string, let text = body["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return }
            onAsk(id, String(text.prefix(8000)))
        case "decide":
            guard let id = body["approval"]?.string else { return }
            decisions.removeValue(forKey: id)?.resume(returning: body["yes"]?.bool == true)
        case "stop":
            if let ask = body["ask"]?.string { onStop(ask) }
        case "newChat":
            onNewChat()
        case "toolResult":
            guard let id = body["id"]?.string else { return }
            let text = body["text"]?.string ?? ""
            results.removeValue(forKey: id)?.resume(returning: body["ok"]?.bool == true ? Tool.Result(text) : .error(text))
        default:
            return
        }
    }

    // MARK: To the phone

    /// Sends to every connected phone and keeps it for phones that come later.
    public func broadcast(_ body: Value) {
        snapshot.record(body)
        _ = transmit(body)
    }

    public func started(_ ask: String, question: String) {
        broadcast(["type": "started", "ask": .string(ask), "text": .string(question)])
    }

    public func step(_ ask: String, id: String, words: String, done: Bool) {
        broadcast(["type": "step", "ask": .string(ask), "id": .string(id), "words": .string(words), "done": .bool(done)])
    }

    /// The reply so far. Text arrives a few words at a time, so it's sent at most every 200 ms.
    public func reply(_ ask: String, text: String) {
        pendingReply = (ask, text)
        guard replyTimer == nil else { return }
        replyTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.replyEvery)
            self?.flushReply()
        }
    }

    public func finished(_ ask: String, error: String?) {
        flushReply()
        broadcast(["type": "finished", "ask": .string(ask), "error": error.map(Value.string) ?? .null])
    }

    public func cleared() {
        broadcast(["type": "cleared"])
    }

    private func flushReply() {
        replyTimer?.cancel()
        replyTimer = nil
        guard let (ask, text) = pendingReply else { return }
        pendingReply = nil
        broadcast(["type": "reply", "ask": .string(ask), "text": .string(text)])
    }

    /// Shows the approval on the phone and waits. No answer in two minutes counts as no.
    public func approve(_ confirmation: Confirmation, ask: String, timeout: Duration = PhoneLink.approvalTimeout) async -> Bool {
        let id = UUID().uuidString.lowercased()
        broadcast(["type": "approval", "ask": .string(ask),
                   "approval": ["id": .string(id), "title": .string(confirmation.title), "detail": confirmation.detail.map(Value.string) ?? .null]])
        let yes = await waitFor(keep: { [weak self] in self?.decisions[id] = $0 },
                                take: { [weak self] in self?.decisions.removeValue(forKey: id) }, timeout: timeout, otherwise: false)
        broadcast(["type": "approvalClosed", "id": .string(id)])
        return yes
    }

    /// Asks the phone to do one of the phone tools and waits for what happened.
    public func call(_ tool: String, _ input: Value, timeout: Duration = PhoneLink.toolTimeout) async -> Tool.Result {
        guard isPhoneConnected else {
            return .error("The phone isn't connected. Pocket has to be open on it for phone tools to work.")
        }
        let id = UUID().uuidString.lowercased()
        let request: Value = ["type": "toolCall", "id": .string(id), "tool": .string(tool), "input": input]
        guard transmit(request) else {
            return .error("Couldn't reach the phone.")
        }
        pendingCalls[id] = request
        defer { pendingCalls[id] = nil }
        return await waitFor(keep: { [weak self] in self?.results[id] = $0 },
                             take: { [weak self] in self?.results.removeValue(forKey: id) }, timeout: timeout,
                             otherwise: .error("The phone didn't answer in time."))
    }

    /// Waits until `take` hands back the continuation `keep` stored, or until the timeout or a cancel answers `otherwise`.
    private func waitFor<Answer: Sendable>(
        keep: @escaping @MainActor (CheckedContinuation<Answer, Never>) -> Void,
        take: @escaping @MainActor () -> CheckedContinuation<Answer, Never>?,
        timeout: Duration, otherwise: Answer
    ) async -> Answer {
        let timer = Task { @MainActor in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            take()?.resume(returning: otherwise)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { keep($0) }
        } onCancel: {
            Task { @MainActor in take()?.resume(returning: otherwise) }
        }
    }

    private func failEverythingWaiting() {
        decisions.values.forEach { $0.resume(returning: false) }
        decisions = [:]
        results.values.forEach { $0.resume(returning: .error("Pocket was unpaired.")) }
        results = [:]
        pendingCalls = [:]
    }
}

extension PhoneLink {
    /// Marks the relay as having a phone, for tests that drive the link without a network.
    func pretendPhones(_ count: Int) { phones = count }
}

extension Value {
    init(_ json: JSON) {
        self = (try? json.data()).flatMap { try? Value(data: $0) } ?? .null
    }
}
