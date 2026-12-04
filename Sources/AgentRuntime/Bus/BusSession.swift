import CryptoKit
import Foundation

/// The session the interactive line opens and the background line joins (docs/bus.md "Session").
public enum BusSession {
    /// HKDF-SHA256 of the channel key, no salt, info "agentboard bus session", 32 bytes.
    public static func key(channelKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: channelKey, info: Data("agentboard bus session".utf8), outputByteCount: 32)
    }

    /// Base64 HMAC-SHA256(session key, UTF-8 session id): the `proof` of `{"join":…}`.
    public static func proof(sessionKey: SymmetricKey, session: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(session.utf8), using: sessionKey)).base64EncodedString()
    }

    /// Whether a background line's `proof` was made with this session's key (constant time).
    public static func verify(proof: String, sessionKey: SymmetricKey, session: String) -> Bool {
        guard let code = Data(base64Encoded: proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(session.utf8), using: sessionKey)
    }

    /// `{"join":{"session":…,"proof":…}}`, the background line's first control message.
    public static func joinMessage(sessionKey: SymmetricKey, session: String) -> Data {
        let join = ["session": session, "proof": proof(sessionKey: sessionKey, session: session)]
        return try! JSONSerialization.data(withJSONObject: ["join": join], options: .sortedKeys)
    }
}
