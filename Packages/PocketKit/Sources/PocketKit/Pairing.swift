import CryptoKit
import Foundation

public enum PairingError: Error, Equatable {
    case notALink
    case badSecret
}

/// One Mac and its phones share a 32-byte secret, shown once as a QR code: `https://relay/#k=<secret>`.
/// From it come the relay room name and, separately, the key every message is sealed with.
public struct Pairing: Sendable {
    public static let secretBytes = 32

    public let relay: URL
    public let secret: String
    public let room: String
    let key: SymmetricKey

    public init(relay: URL, secret: String) throws(PairingError) {
        guard let bytes = Data(base64URL: secret), bytes.count == Self.secretBytes else { throw .badSecret }
        self.relay = relay
        self.secret = secret
        let material = SymmetricKey(data: bytes)
        room = Self.derive(material, "pocket room v1", bytes: 16).base64URL
        key = SymmetricKey(data: Self.derive(material, "pocket seal v1", bytes: 32))
    }

    /// Reads the link the Mac shows as a QR code.
    public init(link: String) throws(PairingError) {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["https", "http"].contains(parts.scheme), let host = parts.host, !host.isEmpty,
              let secret = parts.fragment.flatMap({ URLComponents(string: "?" + $0)?.queryItems?.first { $0.name == "k" }?.value })
        else { throw .notALink }
        var origin = URLComponents()
        origin.scheme = parts.scheme
        origin.host = host
        origin.port = parts.port
        guard let relay = origin.url else { throw .notALink }
        try self.init(relay: relay, secret: secret)
    }

    public static func newSecret() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64URL
    }

    public var link: String { relay.absoluteString.trimmingSuffix("/") + "/#k=" + secret }

    func socketURL(role: String) -> URL? {
        var parts = URLComponents(url: relay, resolvingAgainstBaseURL: false)
        parts?.scheme = relay.scheme == "https" ? "wss" : "ws"
        parts?.path = "/ws"
        parts?.queryItems = [URLQueryItem(name: "room", value: room), URLQueryItem(name: "role", value: role)]
        return parts?.url
    }

    /// HKDF-SHA256 with an empty salt, the same as Web Crypto's in web/shared/crypto.js.
    private static func derive(_ material: SymmetricKey, _ label: String, bytes: Int) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: Data(), info: Data(label.utf8), outputByteCount: bytes)
            .withUnsafeBytes { Data($0) }
    }

    // MARK: Sealing

    struct Sealed: Codable {
        let iv: String
        let ct: String
    }

    /// AES-GCM with a fresh 96-bit nonce. `ct` is the ciphertext followed by the 16-byte tag, as Web Crypto writes it.
    func seal(_ value: Value) throws -> String {
        let box = try AES.GCM.seal(try value.data(), using: key, nonce: AES.GCM.Nonce())
        let sealed = Sealed(iv: Data(box.nonce).base64URL, ct: (box.ciphertext + box.tag).base64URL)
        return String(decoding: try JSONEncoder().encode(sealed), as: UTF8.self)
    }

    /// Throws for anything not sealed with this pairing's key, or changed on the way.
    func unseal(_ frame: String) throws -> Value {
        let sealed = try JSONDecoder().decode(Sealed.self, from: Data(frame.utf8))
        guard let iv = Data(base64URL: sealed.iv), let both = Data(base64URL: sealed.ct), both.count >= 16 else {
            throw PairingError.badSecret
        }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: both.dropLast(16), tag: both.suffix(16))
        return try Value(data: try AES.GCM.open(box, using: key))
    }
}

extension Data {
    public var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public init?(base64URL: String) {
        guard base64URL.allSatisfy({ $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII || $0 == "-" || $0 == "_" }) else { return nil }
        var text = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        self.init(base64Encoded: text)
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
