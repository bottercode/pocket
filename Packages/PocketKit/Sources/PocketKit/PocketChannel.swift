import Foundation
import Observation
import os

/// One end of the link through the relay: seals what it sends, opens and checks what it gets,
/// and reconnects on its own. The Mac and the phone each run one.
@MainActor
@Observable
public final class PocketChannel {
    public enum Role: String, Sendable {
        case mac, phone

        var other: Role { self == .mac ? .phone : .mac }
    }

    public enum State: Equatable, Sendable {
        case off
        case connecting
        case open
    }

    public private(set) var state: State = .off

    @ObservationIgnored public var onMessage: (Value) -> Void = { _ in }
    /// The relay's own notes, unsealed: `{mac: Bool}` to phones, `{phones: Int}` to the Mac.
    @ObservationIgnored public var onRelayNote: (Value) -> Void = { _ in }
    @ObservationIgnored public var onOpen: () -> Void = {}

    @ObservationIgnored public let pairing: Pairing
    @ObservationIgnored let role: Role
    @ObservationIgnored private var replay: ReplayGuard
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var running = false
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var pinging: Task<Void, Never>?
    @ObservationIgnored private let session = URLSession(configuration: .ephemeral)

    private static let log = Logger(subsystem: "pocket", category: "channel")

    public init(role: Role, pairing: Pairing) {
        self.role = role
        self.pairing = pairing
        replay = ReplayGuard(expectedFrom: role.other.rawValue)
    }

    public func start() {
        guard !running else { return }
        running = true
        connect()
    }

    public func stop() {
        running = false
        retry?.cancel()
        pinging?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        state = .off
    }

    /// Tries now instead of waiting out the backoff, such as when the phone app comes back on screen.
    public func reconnectNow() {
        guard running, state != .open else { return }
        retry?.cancel()
        attempts = 0
        connect()
    }

    /// Sends now or not at all: nothing waits while the other end is away.
    @discardableResult
    public func send(_ body: Value) -> Bool {
        guard state == .open, let socket, let frame = try? pairing.seal(PocketProtocol.envelope(from: role.rawValue, body: body)) else {
            return false
        }
        socket.send(.string(frame)) { error in
            if let error { Self.log.error("Send failed: \(error.localizedDescription, privacy: .public)") }
        }
        return true
    }

    private func connect() {
        socket?.cancel(with: .goingAway, reason: nil)
        guard let url = pairing.socketURL(role: role.rawValue) else { return }
        generation += 1
        let current = generation
        state = .connecting
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 1 << 18
        self.socket = socket
        socket.resume()
        Task { await self.listen(socket, generation: current) }
    }

    private func listen(_ socket: URLSessionWebSocketTask, generation current: Int) async {
        while current == generation {
            do {
                let message = try await socket.receive()
                guard current == generation else { return }
                if state != .open {
                    state = .open
                    attempts = 0
                    keepAlive(socket, generation: current)
                    onOpen()
                }
                if case .string(let frame) = message { receive(frame) }
            } catch {
                guard current == generation else { return }
                lost()
                return
            }
        }
    }

    private func receive(_ frame: String) {
        guard let parsed = try? Value(data: Data(frame.utf8)) else { return }
        if let note = parsed["relay"] {
            onRelayNote(note)
            return
        }
        // Not sealed with our key, changed on the way, or an old copy: dropped without a word.
        guard let message = try? pairing.unseal(frame), replay.accept(message), let body = message["body"] else { return }
        onMessage(body)
    }

    /// Proxies close quiet connections; a ping every 20 seconds keeps it open and notices when it's gone.
    private func keepAlive(_ socket: URLSessionWebSocketTask, generation current: Int) {
        pinging?.cancel()
        pinging = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, current == self.generation, !Task.isCancelled else { return }
                socket.sendPing { error in
                    guard error != nil else { return }
                    Task { @MainActor [weak self] in
                        guard let self, current == self.generation else { return }
                        self.lost()
                    }
                }
            }
        }
    }

    private func lost() {
        pinging?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        generation += 1
        guard running else {
            state = .off
            return
        }
        state = .connecting
        attempts += 1
        let wait = PocketProtocol.retryDelay(afterAttempt: attempts)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, self.running else { return }
            self.connect()
        }
    }
}
