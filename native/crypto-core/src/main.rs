//! AURUM IV Aurelia crypto core — JSON CLI over Matrix `vodozemac` (Olm Double Ratchet).
//!
//! License: Apache-2.0 (this crate) + Apache-2.0 (vodozemac). Not AGPL.
//! This is a mature protocol implementation (Olm), not a hand-rolled ratchet.
//!
//! Wire: one JSON object per stdin line → one JSON object per stdout line.
//! Secrets never go to stderr. Pickles are encrypted with a caller-supplied 32-byte key.

use anyhow::{anyhow, bail, Context, Result};
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, BufRead, Write};
use vodozemac::olm::{Account, AccountPickle, InboundCreationResult, OlmMessage, Session, SessionConfig, SessionPickle};
use vodozemac::Curve25519PublicKey;

#[derive(Deserialize)]
struct Req {
    op: String,
    #[serde(default)]
    args: Value,
}

fn b64(data: &[u8]) -> String {
    B64.encode(data)
}

fn unb64(s: &str) -> Result<Vec<u8>> {
    B64.decode(s).context("invalid base64")
}

fn pickle_key(args: &Value) -> Result<[u8; 32]> {
    let s = args
        .get("pickle_key_b64")
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("pickle_key_b64 required (32 raw bytes, base64)"))?;
    let raw = unb64(s)?;
    if raw.len() != 32 {
        bail!("pickle_key must be exactly 32 bytes");
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(&raw);
    Ok(key)
}

fn load_account(args: &Value) -> Result<Account> {
    let key = pickle_key(args)?;
    let enc = args
        .get("account_pickle")
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("account_pickle required"))?;
    Ok(AccountPickle::from_encrypted(enc, &key)?.into())
}

fn save_account(account: Account, key: &[u8; 32]) -> String {
    account.pickle().encrypt(key)
}

fn load_session(args: &Value) -> Result<Session> {
    let key = pickle_key(args)?;
    let enc = args
        .get("session_pickle")
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("session_pickle required"))?;
    Ok(SessionPickle::from_encrypted(enc, &key)?.into())
}

fn save_session(session: Session, key: &[u8; 32]) -> String {
    session.pickle().encrypt(key)
}

fn curve_from_b64(s: &str) -> Result<Curve25519PublicKey> {
    let bytes = unb64(s)?;
    Curve25519PublicKey::from_slice(&bytes).map_err(|e| anyhow!("curve25519 key: {e}"))
}

fn identity_bundle(account: &Account) -> Value {
    let keys = account.identity_keys();
    json!({
        "ed25519_b64": b64(keys.ed25519.as_bytes()),
        "curve25519_b64": b64(keys.curve25519.as_bytes()),
    })
}

fn one_time_keys_json(account: &Account) -> Value {
    let map: HashMap<String, String> = account
        .one_time_keys()
        .into_iter()
        .map(|(id, pk)| (id.to_base64(), b64(pk.as_bytes())))
        .collect();
    json!(map)
}

fn handle(req: Req) -> Result<Value> {
    match req.op.as_str() {
        "ping" => Ok(json!({
            "ok": true,
            "impl": "vodozemac",
            "vodozemac_protocol": "olm",
            "license": "Apache-2.0",
            "version": env!("CARGO_PKG_VERSION"),
        })),
        "account_create" => {
            let key = pickle_key(&req.args)?;
            let mut account = Account::new();
            let n = req.args.get("otk_count").and_then(|v| v.as_u64()).unwrap_or(20) as usize;
            account.generate_one_time_keys(n);
            account.generate_fallback_key();
            // Capture unpublished OTKs for the relay bundle, then mark published so they are not re-listed.
            let otks = one_time_keys_json(&account);
            let identity = identity_bundle(&account);
            account.mark_keys_as_published();
            Ok(json!({
                "ok": true,
                "identity": identity,
                "one_time_keys": otks,
                "account_pickle": save_account(account, &key),
            }))
        }
        "account_publish_keys" => {
            let key = pickle_key(&req.args)?;
            let mut account = load_account(&req.args)?;
            let otks = one_time_keys_json(&account);
            let identity = identity_bundle(&account);
            account.mark_keys_as_published();
            Ok(json!({
                "ok": true,
                "identity": identity,
                "one_time_keys": otks,
                "account_pickle": save_account(account, &key),
            }))
        }
        "account_replenish_otk" => {
            let key = pickle_key(&req.args)?;
            let mut account = load_account(&req.args)?;
            let n = req.args.get("otk_count").and_then(|v| v.as_u64()).unwrap_or(20) as usize;
            account.generate_one_time_keys(n);
            let otks = one_time_keys_json(&account);
            account.mark_keys_as_published();
            Ok(json!({
                "ok": true,
                "one_time_keys": otks,
                "account_pickle": save_account(account, &key),
            }))
        }
        "session_outbound" => {
            let key = pickle_key(&req.args)?;
            let account = load_account(&req.args)?;
            let their_ik = curve_from_b64(
                req.args
                    .get("their_curve25519_b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| anyhow!("their_curve25519_b64 required"))?,
            )?;
            let their_otk = curve_from_b64(
                req.args
                    .get("their_one_time_key_b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| anyhow!("their_one_time_key_b64 required"))?,
            )?;
            let session = account.create_outbound_session(SessionConfig::version_1(), their_ik, their_otk)?;
            Ok(json!({
                "ok": true,
                "session_id": session.session_id(),
                "session_pickle": save_session(session, &key),
                "account_pickle": save_account(account, &key),
            }))
        }
        "encrypt" => {
            let key = pickle_key(&req.args)?;
            let mut session = load_session(&req.args)?;
            let plaintext = unb64(
                req.args
                    .get("plaintext_b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| anyhow!("plaintext_b64 required"))?,
            )?;
            let msg = session.encrypt(&plaintext)?;
            let (message_type, ciphertext) = msg.to_parts();
            Ok(json!({
                "ok": true,
                "session_id": session.session_id(),
                "message_type": message_type,
                "message_b64": b64(&ciphertext),
                "session_pickle": save_session(session, &key),
            }))
        }
        "session_inbound" => {
            let key = pickle_key(&req.args)?;
            let mut account = load_account(&req.args)?;
            let their_ik = curve_from_b64(
                req.args
                    .get("their_curve25519_b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| anyhow!("their_curve25519_b64 required"))?,
            )?;
            let msg_type = req
                .args
                .get("message_type")
                .and_then(|v| v.as_u64())
                .unwrap_or(0) as usize;
            let msg_bytes = unb64(
                req.args
                    .get("message_b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| anyhow!("message_b64 required"))?,
            )?;
            let olm = OlmMessage::from_parts(msg_type, &msg_bytes).map_err(|e| anyhow!("olm message decode: {e}"))?;
            let prekey = match olm {
                OlmMessage::PreKey(m) => m,
                OlmMessage::Normal(_) => bail!("session_inbound requires a prekey message (type 0)"),
            };
            let InboundCreationResult { session, plaintext } =
                account.create_inbound_session(SessionConfig::version_1(), their_ik, &prekey)?;
            Ok(json!({
                "ok": true,
                "session_id": session.session_id(),
                "plaintext_b64": b64(&plaintext),
                "session_pickle": save_session(session, &key),
                "account_pickle": save_account(account, &key),
            }))
        }
        "decrypt" => {
            let key = pickle_key(&req.args)?;
            let mut session = load_session(&req.args)?;
            let msg_type = req
                .args
                .get("message_type")
                .and_then(|v| v.as_u64())
                .ok_or_else(|| anyhow!("message_type required (0=prekey, 1=normal)"))? as usize;
            let msg_bytes = unb64(
                req.args
                    .get("message_b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| anyhow!("message_b64 required"))?,
            )?;
            let olm = OlmMessage::from_parts(msg_type, &msg_bytes).map_err(|e| anyhow!("olm message decode: {e}"))?;
            let plaintext = session.decrypt(&olm)?;
            Ok(json!({
                "ok": true,
                "session_id": session.session_id(),
                "plaintext_b64": b64(&plaintext),
                "session_pickle": save_session(session, &key),
            }))
        }
        other => bail!("unknown op: {other}"),
    }
}

fn main() {
    let stdin = io::stdin();
    let mut stdout = io::stdout();
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(l) => l,
            Err(e) => {
                let _ = writeln!(stdout, "{}", json!({"ok": false, "error": format!("stdin: {e}")}));
                let _ = stdout.flush();
                continue;
            }
        };
        if line.trim().is_empty() {
            continue;
        }
        let resp = match serde_json::from_str::<Req>(&line) {
            Ok(req) => match handle(req) {
                Ok(v) => v,
                Err(e) => json!({"ok": false, "error": format!("{e:#}")}),
            },
            Err(e) => json!({"ok": false, "error": format!("bad request json: {e}")}),
        };
        let _ = writeln!(stdout, "{resp}");
        let _ = stdout.flush();
    }
}
