//! Portable AURUM IV cryptography module:
//! - Matrix `vodozemac 0.12` Olm Double Ratchet (`aurum-iv/2`, Apache-2.0, zero hand-rolled ratchets).
//! - AES-256-GCM authenticated encryption for local storage & encrypted attachments.
//! - SHA-256 for safety numbers, key derivation, and attachment integrity digests.

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce};
use anyhow::{anyhow, bail, Context, Result};
use base64::engine::general_purpose::{STANDARD as B64, STANDARD_NO_PAD as B64_NOPAD};

fn b64_decode_any(s: &str) -> Result<Vec<u8>> {
    let trimmed = s.trim().trim_end_matches('=');
    B64_NOPAD.decode(trimmed).map_err(|e| anyhow!("invalid base64: {e}"))
}
use base64::Engine;
use sha2::{Digest, Sha256};
use vodozemac::olm::{
    Account, AccountPickle, InboundCreationResult, OlmMessage, Session, SessionConfig,
    SessionPickle,
};
use vodozemac::Curve25519PublicKey;

pub const PROTOCOL_OLM: &str = "aurum-iv/2";
pub const PROTOCOL_LEGACY: &str = "aurum-iv/1";

pub fn random_bytes<const N: usize>() -> Result<[u8; N]> {
    let mut buf = [0u8; N];
    getrandom::getrandom(&mut buf).map_err(|e| anyhow!("os rng failed: {e}"))?;
    Ok(buf)
}

pub fn derive_key_32(passphrase: &str, domain: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(domain);
    h.update(b"|");
    h.update(passphrase.as_bytes());
    let mut cur: [u8; 32] = h.finalize().into();
    // Strengthened key stretching (2048 iterated domain-separated SHA-256 rounds; portable & fast)
    for round in 0u32..2048 {
        let mut rh = Sha256::new();
        rh.update(cur);
        rh.update(domain);
        rh.update(round.to_le_bytes());
        cur = rh.finalize().into();
    }
    cur
}

pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

pub fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn hex_upper(bytes: &[u8]) -> String {
    hex_lower(bytes).to_ascii_uppercase()
}

pub fn aes_gcm_seal(key: &[u8; 32], plaintext: &[u8]) -> Result<Vec<u8>> {
    let nonce_bytes = random_bytes::<12>()?;
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("invalid aes key"))?;
    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce_bytes), plaintext)
        .map_err(|_| anyhow!("aes-256-gcm encrypt failed"))?;
    let mut out = Vec::with_capacity(4 + 12 + ct.len());
    out.extend_from_slice(b"AUG1");
    out.extend_from_slice(&nonce_bytes);
    out.extend_from_slice(&ct);
    Ok(out)
}

pub fn aes_gcm_open(key: &[u8; 32], blob: &[u8]) -> Result<Vec<u8>> {
    if blob.len() < 16 || &blob[..4] != b"AUG1" {
        bail!("invalid encrypted container magic");
    }
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("invalid aes key"))?;
    cipher
        .decrypt(Nonce::from_slice(&blob[4..16]), &blob[16..])
        .map_err(|_| anyhow!("aes-256-gcm authentication failed (wrong passphrase or tampered data)"))
}

pub fn compute_safety_number(a_ed_b64: &str, a_c25519_b64: &str, b_ed_b64: &str, b_c25519_b64: &str) -> String {
    let mut pair = [
        format!("{a_ed_b64}|{a_c25519_b64}"),
        format!("{b_ed_b64}|{b_c25519_b64}"),
    ];
    pair.sort();
    let digest = sha256_bytes(format!("AURUM-SAFETY-V2|{}|{}", pair[0], pair[1]).as_bytes());
    let hex = hex_upper(&digest[..15]);
    // Group into readable 5-char chunks
    hex.as_bytes()
        .chunks(5)
        .map(|c| std::str::from_utf8(c).unwrap_or(""))
        .collect::<Vec<_>>()
        .join("-")
}

pub fn create_olm_account(pickle_key: &[u8; 32], otks: usize) -> (String, String, String, Vec<(String, String)>) {
    let mut account = Account::new();
    account.generate_one_time_keys(otks.max(1));
    let keys = account.identity_keys();
    let ed_b64 = B64.encode(keys.ed25519.as_bytes());
    let curve_b64 = B64.encode(keys.curve25519.as_bytes());
    let otk_list: Vec<(String, String)> = account
        .one_time_keys()
        .into_iter()
        .map(|(k, pk)| (k.to_base64(), B64.encode(pk.as_bytes())))
        .collect();
    account.mark_keys_as_published();
    let pickle = account.pickle().encrypt(pickle_key);
    (pickle, ed_b64, curve_b64, otk_list)
}

/// Publish a fresh key on unbind, including for vaults created by older clients.
/// A consumed first entry must not be advertised to the next contact.
pub(crate) fn renew_invitation(pickle: &str, key: &[u8; 32]) -> Result<(String, (String, String))> {
    let mut account: Account = AccountPickle::from_encrypted(pickle, key)?.into();
    account.generate_one_time_keys(1);
    let (id, public) = account.one_time_keys().into_iter().next()
        .ok_or_else(|| anyhow!("MISSING_INVITATION_KEY"))?;
    account.mark_keys_as_published();
    Ok((account.pickle().encrypt(key), (id.to_base64(), B64.encode(public.as_bytes()))))
}

pub fn olm_create_outbound(
    account_pickle: &str,
    pickle_key: &[u8; 32],
    peer_curve_b64: &str,
    peer_otk_b64: &str,
) -> Result<(String, String)> {
    let account: Account = AccountPickle::from_encrypted(account_pickle, pickle_key)
        .context("decrypt account pickle")?
        .into();
    let peer_curve = Curve25519PublicKey::from_slice(&b64_decode_any(peer_curve_b64)?)
        .map_err(|e| anyhow!("invalid peer curve25519: {e}"))?;
    let peer_otk = Curve25519PublicKey::from_slice(&b64_decode_any(peer_otk_b64)?)
        .map_err(|e| anyhow!("invalid peer otk: {e}"))?;
    let session = account
        .create_outbound_session(SessionConfig::version_1(), peer_curve, peer_otk)
        .map_err(|e| anyhow!("olm create outbound session: {e}"))?;
    let sid = session.session_id();
    let spickle = session.pickle().encrypt(pickle_key);
    Ok((sid, spickle))
}

pub fn olm_encrypt(
    session_pickle: &str,
    pickle_key: &[u8; 32],
    plaintext: &[u8],
) -> Result<(String, u8, String)> {
    let mut session: Session = SessionPickle::from_encrypted(session_pickle, pickle_key)
        .context("decrypt session pickle")?
        .into();
    let msg = session
        .encrypt(plaintext)
        .map_err(|e| anyhow!("olm encrypt failed: {e}"))?;
    let (msg_type, ct_b64) = match msg {
        OlmMessage::PreKey(m) => (0u8, m.to_base64()),
        OlmMessage::Normal(m) => (1u8, m.to_base64()),
    };
    let updated_pickle = session.pickle().encrypt(pickle_key);
    Ok((updated_pickle, msg_type, ct_b64))
}

pub fn olm_decrypt_existing(
    session_pickle: &str,
    pickle_key: &[u8; 32],
    msg_type: u8,
    ct_b64: &str,
) -> Result<(String, Vec<u8>)> {
    let mut session: Session = SessionPickle::from_encrypted(session_pickle, pickle_key)
        .context("decrypt session pickle")?
        .into();
    let msg = OlmMessage::from_parts(msg_type as usize, &b64_decode_any(ct_b64)?)
        .map_err(|e| anyhow!("invalid olm message parts: {e}"))?;
    let pt = session
        .decrypt(&msg)
        .map_err(|e| anyhow!("olm decrypt failed: {e}"))?;
    let updated = session.pickle().encrypt(pickle_key);
    Ok((updated, pt))
}

pub fn olm_create_inbound_and_decrypt(
    account_pickle: &str,
    pickle_key: &[u8; 32],
    peer_curve_b64: &str,
    prekey_ct_b64: &str,
) -> Result<(String, String, String, Vec<u8>)> {
    let mut account: Account = AccountPickle::from_encrypted(account_pickle, pickle_key)
        .context("decrypt account pickle")?
        .into();
    let peer_curve = Curve25519PublicKey::from_slice(&b64_decode_any(peer_curve_b64)?)
        .map_err(|e| anyhow!("invalid peer curve25519: {e}"))?;
    let msg = OlmMessage::from_parts(0, &b64_decode_any(prekey_ct_b64)?)
        .map_err(|e| anyhow!("invalid prekey message: {e}"))?;
    let OlmMessage::PreKey(prekey) = msg else {
        bail!("expected Olm PreKey message (type 0)");
    };
    let InboundCreationResult { session, plaintext } = account
        .create_inbound_session(SessionConfig::version_1(), peer_curve, &prekey)
        .map_err(|e| anyhow!("olm inbound creation failed: {e}"))?;
    let sid = session.session_id();
    let updated_account = account.pickle().encrypt(pickle_key);
    let session_pickle = session.pickle().encrypt(pickle_key);
    Ok((updated_account, sid, session_pickle, plaintext))
}
