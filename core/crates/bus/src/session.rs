//! The background line joins the interactive line's session with an HMAC proof.

use base64::Engine;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use sha2::Sha256;

const INFO: &[u8] = b"agentboard bus session";

/// HKDF-SHA256 of the channel key (no salt), info "agentboard bus session".
pub fn session_key(channel_key: &[u8]) -> [u8; 32] {
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(None, channel_key).expand(INFO, &mut key).expect("32 bytes is a valid HKDF length");
    key
}

fn mac(key: &[u8; 32], session_id: &str) -> Hmac<Sha256> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes any key length");
    mac.update(session_id.as_bytes());
    mac
}

/// Base64 (standard, padded) HMAC-SHA256(session key, session id).
pub fn join_proof(key: &[u8; 32], session_id: &str) -> String {
    base64::engine::general_purpose::STANDARD.encode(mac(key, session_id).finalize().into_bytes())
}

/// Constant-time check of a background line's proof.
pub fn verify_join_proof(key: &[u8; 32], session_id: &str, proof: &str) -> bool {
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(proof) else { return false };
    mac(key, session_id).verify_slice(&bytes).is_ok()
}

pub fn session_message(session_id: &str, resume: Option<u64>) -> serde_json::Value {
    serde_json::json!({"session": {"id": session_id, "resume": resume}})
}

pub fn join_message(session_id: &str, proof: &str) -> serde_json::Value {
    serde_json::json!({"join": {"session": session_id, "proof": proof}})
}
