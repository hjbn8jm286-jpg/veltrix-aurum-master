//! Unified Portable AURUM IV Business Core (`AurumEngine`).
//!
//! Consolidates:
//! - Identity & Device management (`aurum-identity`)
//! - Strict 1:1 Unique Binding state machine (`aurum-binding`)
//! - AURUM DOMAIN high-entropy private domain & permanent retirement (`aurum-domain`)
//! - Matrix `vodozemac 0.12` Olm Double Ratchet encrypted messaging with anti-downgrade (`aurum-crypto`/`aurum-transport`)
//! - AES-256-GCM encrypted atomic file persistence (`aurum-storage`)
//! - V-Mail Private isolated personal letters (`aurum-letters`)
//! - MEMORIA private archive & always-unrestricted personal export (`aurum-memory`)
//! - LIBER MEMORIAE 1-year natural-year gate (`aurum-book`)
//! - Shared 1:1 Collab workspace (`aurum-collab`)
//! - RTC & Payment readiness honest metadata (`aurum-rtc` / `SIMULATED_TEST_ONLY`)

use crate::crypto::{
    aes_gcm_open, aes_gcm_seal, compute_safety_number, create_olm_account, derive_key_32,
    hex_lower, olm_create_inbound_and_decrypt, olm_create_outbound, olm_decrypt_existing,
    olm_encrypt, random_bytes, sha256_bytes, PROTOCOL_OLM,
};
use anyhow::{anyhow, bail, Context, Result};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use zeroize::Zeroize;

/// CIVITAS Chapter 12: Exact Gregorian natural calendar year anniversary rule.
/// Replaces the legacy fixed `365 * 24 * 3600` rule.
///
/// Rules:
/// - Ordinary year: exact +1 calendar year (365 days).
/// - Leap year spanning Feb 29: exact +1 calendar year (366 days).
/// - Bound on Feb 29 (leap day): unlocks on March 1 00:00:00 (local calendar) of the next year.
/// - Cross-timezone: evaluated in the binding's local calendar (`tz_offset_secs`) and converted back to UTC.
/// - Clock rollback protection: fail-closed whenever `now_utc < max_trusted_utc` or `now_utc < bound_utc`.
fn is_leap_year(y: i64) -> bool {
    (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = y - if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m64 = m as u64;
    let doy = (153 * (if m64 > 2 { m64 - 3 } else { m64 + 9 }) + 2) / 5 + (d as u64) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + (doe as i64) - 719468
}

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    (y + if m <= 2 { 1 } else { 0 }, m, d)
}

pub fn calendar_anniversary_eval(
    bound_utc: u64,
    now_utc: u64,
    max_trusted_utc: u64,
    tz_offset_secs: i32,
) -> (bool, u64, u64, bool) {
    if bound_utc == 0 {
        return (false, 0, 0, false);
    }
    let tz = tz_offset_secs as i64;
    let local_bound = (bound_utc as i64) + tz;
    let bound_days = local_bound.div_euclid(86400);
    let tod = local_bound.rem_euclid(86400);
    let (y, m, d) = civil_from_days(bound_days);
    let (target_y, target_m, target_d, target_tod) = if m == 2 && d == 29 && !is_leap_year(y + 1) {
        (y + 1, 3, 1, 0)
    } else {
        (y + 1, m, d, tod)
    };
    let target_local = days_from_civil(target_y, target_m, target_d) * 86400 + target_tod;
    let unlock_utc = (target_local - tz).max(0) as u64;

    if now_utc < max_trusted_utc || now_utc < bound_utc {
        let rem = unlock_utc.saturating_sub(max_trusted_utc.max(bound_utc));
        return (false, unlock_utc, rem, true);
    }
    if now_utc >= unlock_utc {
        (true, unlock_utc, 0, false)
    } else {
        (false, unlock_utc, unlock_utc - now_utc, false)
    }
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceRecord {
    pub device_id: String,
    pub label: String,
    pub active: bool,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PeerBinding {
    pub relationship_id: String,
    pub peer_vid: String,
    pub peer_name: String,
    pub peer_ed25519_b64: String,
    pub peer_curve25519_b64: String,
    pub domain_id: String,
    pub domain_alias: Option<String>,
    pub bound_at: u64,
    pub safety_number: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatMessage {
    pub msg_id: String,
    pub direction: String, // "out" | "in"
    pub sender_vid: String,
    pub body: String,
    pub protocol: String,
    pub timestamp: u64,
    pub starred: bool,
    pub recalled: bool,
    pub edited: bool,
    pub reply_to: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PrivateLetter {
    pub letter_id: String,
    pub direction: String,
    pub from_addr: String,
    pub to_addr: String,
    pub subject: String,
    pub body: String,
    pub created_at: u64,
    pub deliver_at: Option<u64>,
    pub starred: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryEntry {
    pub entry_id: String,
    pub title: String,
    pub body: String,
    pub category: String,
    pub created_at: u64,
    pub starred: bool,
    pub comments: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CollabNote {
    pub note_id: String,
    pub title: String,
    pub content: String,
    pub updated_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CollabEvent {
    pub event_id: String,
    pub title: String,
    pub date_iso: String,
    pub notes: String,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CollabTodo {
    pub todo_id: String,
    pub title: String,
    pub done: bool,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedState {
    pub schema_version: u32,
    pub v_id: String,
    pub display_name: String,
    pub ed25519_b64: String,
    pub curve25519_b64: String,
    pub olm_account_pickle: String,
    pub published_otks: Vec<(String, String)>,
    pub olm_session_id: Option<String>,
    pub olm_session_pickle: Option<String>,
    pub devices: Vec<DeviceRecord>,
    pub binding: Option<PeerBinding>,
    pub retired_domains: HashSet<String>,
    pub messages: Vec<ChatMessage>,
    pub letters: Vec<PrivateLetter>,
    pub memories: Vec<MemoryEntry>,
    pub notes: Vec<CollabNote>,
    #[serde(default)]
    pub events: Vec<CollabEvent>,
    #[serde(default)]
    pub todos: Vec<CollabTodo>,
    pub quiet_mode: bool,
    pub read_receipts: bool,
    pub theme: String,
    #[serde(default)]
    pub max_trusted_utc_secs: u64,
}

pub struct AurumEngine {
    state_path: PathBuf,
    storage_key: [u8; 32],
    pickle_key: [u8; 32],
    state: PersistedState,
}

impl Drop for AurumEngine {
    fn drop(&mut self) {
        self.storage_key.zeroize();
        self.pickle_key.zeroize();
    }
}

impl AurumEngine {
    pub fn open(
        state_path: impl AsRef<Path>,
        passphrase: &str,
        display_name: &str,
        device_label: &str,
    ) -> Result<Self> {
        if passphrase.trim().is_empty() {
            bail!("passphrase cannot be empty");
        }
        let path = state_path.as_ref().to_path_buf();
        let storage_key = derive_key_32(passphrase, b"aurum-iv/unificatio/storage-key/v1");
        let pickle_key = derive_key_32(passphrase, b"aurum-iv/unificatio/olm-pickle-key/v1");

        let state = if path.exists() {
            let blob = fs::read(&path).with_context(|| format!("read {}", path.display()))?;
            let plain = aes_gcm_open(&storage_key, &blob)?;
            serde_json::from_slice::<PersistedState>(&plain).context("parse persisted state")?
        } else {
            let (acct_pickle, ed_b64, curve_b64, otks) = create_olm_account(&pickle_key, 10);
            let id_seed = sha256_bytes(ed_b64.as_bytes());
            let v_id = format!("vid:aurum:{}", hex_lower(&id_seed[..8]));
            let dev_rand = random_bytes::<6>()?;
            let dev_id = format!("dev_{}", hex_lower(&dev_rand));
            let s = PersistedState {
                schema_version: 1,
                v_id,
                display_name: if display_name.trim().is_empty() {
                    "AURUM User".to_string()
                } else {
                    display_name.trim().to_string()
                },
                ed25519_b64: ed_b64,
                curve25519_b64: curve_b64,
                olm_account_pickle: acct_pickle,
                published_otks: otks,
                olm_session_id: None,
                olm_session_pickle: None,
                devices: vec![DeviceRecord {
                    device_id: dev_id,
                    label: if device_label.trim().is_empty() {
                        "Apple Device".to_string()
                    } else {
                        device_label.trim().to_string()
                    },
                    active: true,
                    created_at: now_secs(),
                }],
                binding: None,
                retired_domains: HashSet::new(),
                messages: Vec::new(),
                letters: Vec::new(),
                memories: Vec::new(),
                notes: Vec::new(),
                events: Vec::new(),
                todos: Vec::new(),
                quiet_mode: true,
                read_receipts: false,
                theme: "obsidian".to_string(),
                max_trusted_utc_secs: now_secs(),
            };
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent)?;
            }
            let eng = Self {
                state_path: path,
                storage_key,
                pickle_key,
                state: s,
            };
            eng.persist()?;
            return Ok(eng);
        };

        let mut state = state;
        let cur = now_secs();
        if cur > state.max_trusted_utc_secs {
            state.max_trusted_utc_secs = cur;
        }
        Ok(Self {
            state_path: path,
            storage_key,
            pickle_key,
            state,
        })
    }

    fn persist(&self) -> Result<()> {
        let mut snap = self.state.clone();
        let cur = now_secs();
        if cur > snap.max_trusted_utc_secs {
            snap.max_trusted_utc_secs = cur;
        }
        let json_bytes = serde_json::to_vec(&snap)?;
        let sealed = aes_gcm_seal(&self.storage_key, &json_bytes)?;
        let tmp = self.state_path.with_extension("tmp");
        fs::write(&tmp, &sealed)?;
        fs::rename(&tmp, &self.state_path)?;
        Ok(())
    }

    pub fn private_address(&self, who: &str) -> String {
        let Some(ref b) = self.state.binding else {
            return String::new();
        };
        let clean: String = who
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .take(24)
            .collect::<String>()
            .to_ascii_lowercase();
        let handle = if clean.is_empty() {
            "member".to_string()
        } else {
            clean
        };
        format!("{handle}@{}.aurum.private", b.domain_id)
    }

    pub fn public_bundle(&self) -> Value {
        let otk = self
            .state
            .published_otks
            .first()
            .map(|(k, v)| json!({ "key_id": k, "curve25519_b64": v }))
            .unwrap_or(Value::Null);
        json!({
            "v_id": self.state.v_id,
            "display_name": self.state.display_name,
            "ed25519_b64": self.state.ed25519_b64,
            "curve25519_b64": self.state.curve25519_b64,
            "one_time_key": otk,
            "protocol": PROTOCOL_OLM,
        })
    }

    pub fn bind_unique(
        &mut self,
        peer_vid: &str,
        peer_name: &str,
        peer_ed_b64: &str,
        peer_curve_b64: &str,
        peer_otk_b64: Option<&str>,
        explicit_domain: Option<&str>,
    ) -> Result<Value> {
        if self.state.binding.is_some() {
            bail!("UNIQUE_BINDING_CONFLICT: already bound to one peer; unbind first");
        }
        if peer_vid.trim().is_empty() || peer_vid == self.state.v_id {
            bail!("invalid peer_vid");
        }
        let domain_id = match explicit_domain.filter(|s| !s.trim().is_empty()) {
            Some(d) => {
                if self.state.retired_domains.contains(d) {
                    bail!("RETIRED_DOMAIN_FORBIDDEN: domain {d} is permanently retired");
                }
                d.trim().to_string()
            }
            None => hex_lower(&random_bytes::<16>()?),
        };
        let rel_id = format!("rel_{}", hex_lower(&random_bytes::<12>()?));
        let safety = compute_safety_number(
            &self.state.ed25519_b64,
            &self.state.curve25519_b64,
            peer_ed_b64,
            peer_curve_b64,
        );

        // If peer one-time key is supplied, establish real vodozemac 0.12 Olm outbound session now.
        if let Some(otk_b64) = peer_otk_b64.filter(|s| !s.trim().is_empty()) {
            let (sid, spickle) = olm_create_outbound(
                &self.state.olm_account_pickle,
                &self.pickle_key,
                peer_curve_b64,
                otk_b64,
            )?;
            self.state.olm_session_id = Some(sid);
            self.state.olm_session_pickle = Some(spickle);
        }

        self.state.binding = Some(PeerBinding {
            relationship_id: rel_id,
            peer_vid: peer_vid.trim().to_string(),
            peer_name: peer_name.trim().to_string(),
            peer_ed25519_b64: peer_ed_b64.trim().to_string(),
            peer_curve25519_b64: peer_curve_b64.trim().to_string(),
            domain_id: domain_id.clone(),
            domain_alias: None,
            bound_at: now_secs(),
            safety_number: safety.clone(),
        });
        self.persist()?;

        Ok(json!({
            "bound": true,
            "domain_id": domain_id,
            "aurum_domain_uri": format!("aurum://{domain_id}"),
            "safety_number": safety,
            "self_private_email": self.private_address(&self.state.display_name),
            "peer_private_email": self.private_address(peer_name),
            "olm_session_id": self.state.olm_session_id,
        }))
    }

    pub fn unbind(&mut self) -> Result<Value> {
        let Some(old) = self.state.binding.take() else {
            bail!("not currently bound");
        };
        self.state.retired_domains.insert(old.domain_id.clone());
        self.state.olm_session_id = None;
        self.state.olm_session_pickle = None;
        self.persist()?;
        Ok(json!({
            "unbound": true,
            "retired_domain": old.domain_id,
        }))
    }

    pub fn seal_olm_envelope(&mut self, kind: &str, plaintext: &str) -> Result<Value> {
        let binding = self
            .state
            .binding
            .as_ref()
            .ok_or_else(|| anyhow!("not bound"))?
            .clone();
        let spickle = self
            .state
            .olm_session_pickle
            .as_ref()
            .ok_or_else(|| anyhow!("no active Olm session — bind with peer one-time key or receive PreKey first"))?
            .clone();

        let payload_json = serde_json::to_vec(&json!({
            "kind": kind,
            "body": plaintext,
            "domain_id": binding.domain_id,
            "sender_vid": self.state.v_id,
            "timestamp": now_secs(),
        }))?;
        let (updated_pickle, msg_type, ct_b64) =
            olm_encrypt(&spickle, &self.pickle_key, &payload_json)?;
        self.state.olm_session_pickle = Some(updated_pickle);

        let msg_id = format!("msg_{}", hex_lower(&random_bytes::<8>()?));
        if kind == "chat" {
            self.state.messages.push(ChatMessage {
                msg_id: msg_id.clone(),
                direction: "out".to_string(),
                sender_vid: self.state.v_id.clone(),
                body: plaintext.to_string(),
                protocol: PROTOCOL_OLM.to_string(),
                timestamp: now_secs(),
                starred: false,
                recalled: false,
                edited: false,
                reply_to: None,
            });
        } else if kind == "letter" {
            let (subj, body) = plaintext.split_once("\n\n").unwrap_or(("私人书信", plaintext));
            self.state.letters.push(PrivateLetter {
                letter_id: msg_id.clone(),
                direction: "out".to_string(),
                from_addr: self.private_address(&self.state.display_name),
                to_addr: self.private_address(&binding.peer_name),
                subject: subj.to_string(),
                body: body.to_string(),
                created_at: now_secs(),
                deliver_at: None,
                starred: false,
            });
        }
        self.persist()?;

        Ok(json!({
            "msg_id": msg_id,
            "protocol": PROTOCOL_OLM,
            "domain_id": binding.domain_id,
            "sender_vid": self.state.v_id,
            "sender_curve25519_b64": self.state.curve25519_b64,
            "olm_msg_type": msg_type,
            "ciphertext_b64": ct_b64,
        }))
    }

    pub fn open_olm_envelope(&mut self, envelope: &Value) -> Result<Value> {
        let binding = self
            .state
            .binding
            .as_ref()
            .ok_or_else(|| anyhow!("not bound"))?
            .clone();
        let proto = envelope
            .get("protocol")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if proto != PROTOCOL_OLM {
            bail!("PROTOCOL_DOWNGRADE_BLOCKED: expected {PROTOCOL_OLM}, got '{proto}'");
        }
        let domain_id = envelope
            .get("domain_id")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let sender_vid = envelope
            .get("sender_vid")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if domain_id != binding.domain_id || sender_vid != binding.peer_vid {
            bail!("DOMAIN_OR_PEER_MISMATCH: unauthorized sender or domain rejected");
        }
        let msg_type = envelope
            .get("olm_msg_type")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| anyhow!("missing olm_msg_type"))? as u8;
        let ct_b64 = envelope
            .get("ciphertext_b64")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("missing ciphertext_b64"))?;

        let pt_bytes = if let Some(ref spickle) = self.state.olm_session_pickle {
            let (updated, pt) = olm_decrypt_existing(spickle, &self.pickle_key, msg_type, ct_b64)?;
            self.state.olm_session_pickle = Some(updated);
            pt
        } else {
            if msg_type != 0 {
                bail!("no existing session and incoming message is not a PreKey (type 0)");
            }
            let (updated_acct, sid, spickle, pt) = olm_create_inbound_and_decrypt(
                &self.state.olm_account_pickle,
                &self.pickle_key,
                &binding.peer_curve25519_b64,
                ct_b64,
            )?;
            self.state.olm_account_pickle = updated_acct;
            self.state.olm_session_id = Some(sid);
            self.state.olm_session_pickle = Some(spickle);
            pt
        };

        let inner: Value = serde_json::from_slice(&pt_bytes)?;
        let kind = inner.get("kind").and_then(|v| v.as_str()).unwrap_or("chat");
        let body = inner.get("body").and_then(|v| v.as_str()).unwrap_or("");
        let msg_id = envelope
            .get("msg_id")
            .and_then(|v| v.as_str())
            .map(ToString::to_string)
            .unwrap_or_else(|| format!("msg_{}", hex_lower(&random_bytes::<8>().unwrap_or([0; 8]))));

        if kind == "letter" {
            let (subj, text) = body.split_once("\n\n").unwrap_or(("私人书信", body));
            self.state.letters.push(PrivateLetter {
                letter_id: msg_id.clone(),
                direction: "in".to_string(),
                from_addr: self.private_address(&binding.peer_name),
                to_addr: self.private_address(&self.state.display_name),
                subject: subj.to_string(),
                body: text.to_string(),
                created_at: now_secs(),
                deliver_at: None,
                starred: false,
            });
        } else {
            self.state.messages.push(ChatMessage {
                msg_id: msg_id.clone(),
                direction: "in".to_string(),
                sender_vid: sender_vid.to_string(),
                body: body.to_string(),
                protocol: PROTOCOL_OLM.to_string(),
                timestamp: now_secs(),
                starred: false,
                recalled: false,
                edited: false,
                reply_to: None,
            });
        }
        self.persist()?;

        Ok(json!({
            "msg_id": msg_id,
            "kind": kind,
            "sender_vid": sender_vid,
            "body": body,
            "protocol": PROTOCOL_OLM,
        }))
    }

    pub fn encrypt_attachment(&self, data_b64: &str) -> Result<Value> {
        let raw = B64.decode(data_b64)?;
        let file_key = random_bytes::<32>()?;
        let sealed = aes_gcm_seal(&file_key, &raw)?;
        let sha = hex_lower(&sha256_bytes(&raw));
        Ok(json!({
            "cipher_b64": B64.encode(&sealed),
            "file_key_b64": B64.encode(file_key),
            "sha256": sha,
            "plaintext_bytes": raw.len(),
            "cipher_bytes": sealed.len(),
        }))
    }

    pub fn decrypt_attachment(&self, cipher_b64: &str, file_key_b64: &str, expected_sha256: &str) -> Result<Value> {
        let key_vec = B64.decode(file_key_b64)?;
        if key_vec.len() != 32 {
            bail!("invalid attachment key length");
        }
        let mut key = [0u8; 32];
        key.copy_from_slice(&key_vec);
        let raw = aes_gcm_open(&key, &B64.decode(cipher_b64)?)?;
        let actual_sha = hex_lower(&sha256_bytes(&raw));
        if !expected_sha256.is_empty() && actual_sha != expected_sha256 {
            bail!("attachment SHA-256 integrity mismatch");
        }
        Ok(json!({
            "data_b64": B64.encode(&raw),
            "sha256": actual_sha,
            "bytes": raw.len(),
        }))
    }

    pub fn book_unlock_status(
        &self,
        trusted_now_override: Option<u64>,
        tz_offset_secs: i32,
    ) -> Value {
        let Some(ref b) = self.state.binding else {
            return json!({
                "status": "unbound",
                "rule": "natural_calendar_year",
                "unlocked": false,
                "personal_export_allowed": true,
                "remaining_seconds": 0,
                "clock_rollback_detected": false,
            });
        };
        let now = trusted_now_override.unwrap_or_else(now_secs);
        let max_trusted = self.state.max_trusted_utc_secs.max(b.bound_at);
        let (unlocked, unlock_utc, remaining, rollback) =
            calendar_anniversary_eval(b.bound_at, now, max_trusted, tz_offset_secs);
        let elapsed = now.saturating_sub(b.bound_at);
        let status = if rollback {
            "locked_clock_rollback"
        } else if unlocked {
            "unlocked"
        } else {
            "locked_natural_year_gate"
        };
        json!({
            "status": status,
            "rule": "natural_calendar_year",
            "unlocked": unlocked,
            "bound_at_utc": b.bound_at,
            "evaluated_now_utc": now,
            "max_trusted_utc": max_trusted,
            "tz_offset_secs": tz_offset_secs,
            "unlock_utc": unlock_utc,
            "elapsed_seconds": elapsed,
            "remaining_seconds": remaining,
            "clock_rollback_detected": rollback,
            "personal_export_allowed": true,
            "memory_count": self.state.memories.len(),
            "letter_count": self.state.letters.len(),
        })
    }

    pub fn snapshot(&self) -> Value {
        let binding_val = match &self.state.binding {
            Some(b) => json!({
                "bound": true,
                "relationship_id": b.relationship_id,
                "peer_vid": b.peer_vid,
                "peer_name": b.peer_name,
                "domain_id": b.domain_id,
                "aurum_domain_uri": format!("aurum://{}", b.domain_id),
                "domain_alias": b.domain_alias,
                "safety_number": b.safety_number,
                "bound_at": b.bound_at,
                "self_private_email": self.private_address(&self.state.display_name),
                "peer_private_email": self.private_address(&b.peer_name),
            }),
            None => json!({ "bound": false }),
        };
        json!({
            "core_version": "0.9.0-civitas",
            "core_impl": "rust-unified-vodozemac-0.12",
            "production_clearance": false,
            "payment_mode": "SIMULATED_TEST_ONLY",
            "rtc_e2ee_sframe_suite": "RFC-9605-0x0005-AES_256_GCM_SHA512_128",
            "identity": {
                "v_id": self.state.v_id,
                "display_name": self.state.display_name,
                "ed25519_b64": self.state.ed25519_b64,
                "curve25519_b64": self.state.curve25519_b64,
                "olm_session_active": self.state.olm_session_id.is_some(),
            },
            "binding": binding_val,
            "devices": self.state.devices,
            "messages": self.state.messages,
            "letters": self.state.letters,
            "memories": self.state.memories,
            "notes": self.state.notes,
            "book": self.book_unlock_status(None, 0),
            "settings": {
                "quiet_mode": self.state.quiet_mode,
                "read_receipts": self.state.read_receipts,
                "theme": self.state.theme,
            }
        })
    }

    pub fn invoke(&mut self, op: &str, args: &Value) -> Result<Value> {
        match op {
            "core.snapshot" => Ok(self.snapshot()),
            "identity.bundle" => Ok(self.public_bundle()),
            "binding.bind" => self.bind_unique(
                args.get("peer_vid").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("peer_name").and_then(|v| v.as_str()).unwrap_or("Partner"),
                args.get("peer_ed25519_b64").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("peer_curve25519_b64").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("peer_otk_b64").and_then(|v| v.as_str()),
                args.get("domain_id").and_then(|v| v.as_str()),
            ),
            "binding.unbind" => self.unbind(),
            "domain.set_alias" => {
                let alias = args.get("alias").and_then(|v| v.as_str()).unwrap_or("").trim();
                if alias.is_empty() {
                    bail!("alias cannot be empty");
                }
                let b = self.state.binding.as_mut().ok_or_else(|| anyhow!("not bound"))?;
                b.domain_alias = Some(alias.to_string());
                self.persist()?;
                Ok(json!({ "domain_alias": alias }))
            }
            "message.seal" => {
                let kind = args.get("kind").and_then(|v| v.as_str()).unwrap_or("chat");
                let text = args.get("body").and_then(|v| v.as_str()).unwrap_or("");
                self.seal_olm_envelope(kind, text)
            }
            "message.open" => self.open_olm_envelope(args),
            "message.local_send" => {
                let text = args.get("body").and_then(|v| v.as_str()).unwrap_or("").trim();
                if text.is_empty() {
                    bail!("empty message");
                }
                let msg_id = format!("msg_{}", hex_lower(&random_bytes::<8>()?));
                let item = ChatMessage {
                    msg_id: msg_id.clone(),
                    direction: "out".to_string(),
                    sender_vid: self.state.v_id.clone(),
                    body: text.to_string(),
                    protocol: PROTOCOL_OLM.to_string(),
                    timestamp: now_secs(),
                    starred: false,
                    recalled: false,
                    edited: false,
                    reply_to: args.get("reply_to").and_then(|v| v.as_str()).map(ToString::to_string),
                };
                self.state.messages.push(item.clone());
                self.persist()?;
                Ok(serde_json::to_value(item)?)
            }
            "attachment.encrypt" => self.encrypt_attachment(
                args.get("data_b64").and_then(|v| v.as_str()).unwrap_or(""),
            ),
            "attachment.decrypt" => self.decrypt_attachment(
                args.get("cipher_b64").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("file_key_b64").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("sha256").and_then(|v| v.as_str()).unwrap_or(""),
            ),
            "letter.send_local" => {
                let subject = args.get("subject").and_then(|v| v.as_str()).unwrap_or("私人书信").trim();
                let body = args.get("body").and_then(|v| v.as_str()).unwrap_or("").trim();
                if body.is_empty() {
                    bail!("letter body cannot be empty");
                }
                if args.get("cc").is_some() || args.get("bcc").is_some() {
                    bail!("V_MAIL_PRIVATE_ISOLATION: CC/BCC and multi-recipient forwarding are forbidden");
                }
                let peer_name = self
                    .state
                    .binding
                    .as_ref()
                    .map(|b| b.peer_name.clone())
                    .unwrap_or_else(|| "partner".to_string());
                let letter = PrivateLetter {
                    letter_id: format!("ltr_{}", hex_lower(&random_bytes::<8>()?)),
                    direction: "out".to_string(),
                    from_addr: self.private_address(&self.state.display_name),
                    to_addr: self.private_address(&peer_name),
                    subject: subject.to_string(),
                    body: body.to_string(),
                    created_at: now_secs(),
                    deliver_at: args.get("deliver_at").and_then(|v| v.as_u64()),
                    starred: false,
                };
                self.state.letters.push(letter.clone());
                self.persist()?;
                Ok(serde_json::to_value(letter)?)
            }
            "memory.publish" => {
                let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("回忆").trim();
                let body = args.get("body").and_then(|v| v.as_str()).unwrap_or("").trim();
                let cat = args.get("category").and_then(|v| v.as_str()).unwrap_or("text");
                if body.is_empty() {
                    bail!("memory body cannot be empty");
                }
                let entry = MemoryEntry {
                    entry_id: format!("mem_{}", hex_lower(&random_bytes::<8>()?)),
                    title: title.to_string(),
                    body: body.to_string(),
                    category: cat.to_string(),
                    created_at: now_secs(),
                    starred: false,
                    comments: Vec::new(),
                };
                self.state.memories.push(entry.clone());
                self.persist()?;
                Ok(serde_json::to_value(entry)?)
            }
            "memory.export" => Ok(json!({
                "unrestricted_personal_export": true,
                "memories": self.state.memories,
                "letters": self.state.letters,
                "exported_at": now_secs(),
            })),
            "book.status" => Ok(self.book_unlock_status(
                args.get("trusted_now").and_then(|v| v.as_u64()),
                args.get("tz_offset_secs").and_then(|v| v.as_i64()).unwrap_or(0) as i32,
            )),
            "device.revoke" => {
                let target = args.get("device_id").and_then(|v| v.as_str()).unwrap_or("");
                let mut found = false;
                for d in &mut self.state.devices {
                    if d.device_id == target {
                        d.active = false;
                        found = true;
                    }
                }
                if !found {
                    bail!("device not found: {target}");
                }
                self.persist()?;
                Ok(json!({ "revoked": target }))
            }
            "settings.update" => {
                if let Some(q) = args.get("quiet_mode").and_then(|v| v.as_bool()) {
                    self.state.quiet_mode = q;
                }
                if let Some(r) = args.get("read_receipts").and_then(|v| v.as_bool()) {
                    self.state.read_receipts = r;
                }
                if let Some(t) = args.get("theme").and_then(|v| v.as_str()) {
                    self.state.theme = t.to_string();
                }
                self.persist()?;
                Ok(json!({
                    "quiet_mode": self.state.quiet_mode,
                    "read_receipts": self.state.read_receipts,
                    "theme": self.state.theme,
                }))
            }
            // ---- Chapter 6: Cross-OS Raw Matrix vodozemac 0.12 Olm Interop (VOS <-> macOS/iOS) ----
            "olm.raw_establish" => {
                let peer_curve = args.get("peer_curve25519_b64").and_then(|v| v.as_str()).unwrap_or("");
                let peer_otk = args.get("peer_otk_b64").and_then(|v| v.as_str()).unwrap_or("");
                if peer_curve.is_empty() || peer_otk.is_empty() {
                    bail!("peer_curve25519_b64 and peer_otk_b64 required");
                }
                let (sid, spickle) = olm_create_outbound(
                    &self.state.olm_account_pickle,
                    &self.pickle_key,
                    peer_curve,
                    peer_otk,
                )?;
                self.state.olm_session_id = Some(sid.clone());
                self.state.olm_session_pickle = Some(spickle);
                self.persist()?;
                Ok(json!({ "session_id": sid, "protocol": PROTOCOL_OLM }))
            }
            "olm.raw_encrypt" => {
                let pt = args.get("plaintext").and_then(|v| v.as_str()).unwrap_or("");
                let sp = self
                    .state
                    .olm_session_pickle
                    .as_deref()
                    .ok_or_else(|| anyhow!("no active Olm session"))?;
                let (new_sp, msg_type, ct_b64) = olm_encrypt(sp, &self.pickle_key, pt.as_bytes())?;
                self.state.olm_session_pickle = Some(new_sp);
                self.persist()?;
                Ok(json!({
                    "msg_type": msg_type,
                    "ciphertext_b64": ct_b64,
                    "sender_curve25519_b64": self.state.curve25519_b64,
                    "protocol": PROTOCOL_OLM,
                }))
            }
            "olm.raw_decrypt" => {
                let peer_curve = args.get("sender_curve25519_b64").and_then(|v| v.as_str()).unwrap_or("");
                let msg_type = args.get("msg_type").and_then(|v| v.as_u64()).unwrap_or(0) as u8;
                let ct_b64 = args.get("ciphertext_b64").and_then(|v| v.as_str()).unwrap_or("");
                let (plain, sid) = if let Some(sp) = self.state.olm_session_pickle.clone() {
                    match olm_decrypt_existing(&sp, &self.pickle_key, msg_type, ct_b64) {
                        Ok((new_sp, pt)) => {
                            self.state.olm_session_pickle = Some(new_sp);
                            (pt, self.state.olm_session_id.clone().unwrap_or_default())
                        }
                        Err(e) => {
                            if msg_type == 0 {
                                let (new_acct, sid, new_sp, pt) = olm_create_inbound_and_decrypt(
                                    &self.state.olm_account_pickle,
                                    &self.pickle_key,
                                    peer_curve,
                                    ct_b64,
                                )?;
                                self.state.olm_account_pickle = new_acct;
                                self.state.olm_session_id = Some(sid.clone());
                                self.state.olm_session_pickle = Some(new_sp);
                                (pt, sid)
                            } else {
                                return Err(e);
                            }
                        }
                    }
                } else {
                    if msg_type != 0 {
                        bail!("inbound session requires PreKey msg_type=0");
                    }
                    let (new_acct, sid, new_sp, pt) = olm_create_inbound_and_decrypt(
                        &self.state.olm_account_pickle,
                        &self.pickle_key,
                        peer_curve,
                        ct_b64,
                    )?;
                    self.state.olm_account_pickle = new_acct;
                    self.state.olm_session_id = Some(sid.clone());
                    self.state.olm_session_pickle = Some(new_sp);
                    (pt, sid)
                };
                self.persist()?;
                Ok(json!({
                    "session_id": sid,
                    "plaintext": String::from_utf8_lossy(&plain),
                }))
            }
            // ---- Chapter 8: Zero-Python Rust Parity (EXIF strip, Collab, PDF/EPUB, Backup, Legacy Import) ----
            "media.strip_exif" => {
                let b64 = args.get("data_b64").and_then(|v| v.as_str()).unwrap_or("");
                let raw = B64.decode(b64.trim()).context("decode input image base64")?;
                let report = crate::parity::strip_image_metadata(&raw)?;
                Ok(json!({
                    "format": report.format,
                    "original_bytes": raw.len(),
                    "cleaned_bytes": report.cleaned.len(),
                    "removed_segments": report.removed_segments,
                    "cleaned_b64": B64.encode(&report.cleaned),
                }))
            }
            "collab.note_upsert" => {
                let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("Untitled").trim();
                let content = args.get("content").and_then(|v| v.as_str()).unwrap_or("").trim();
                let note_id = args
                    .get("note_id")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .unwrap_or_else(|| {
                        let r = random_bytes::<6>().unwrap_or([0u8; 6]);
                        format!("note_{}", hex_lower(&r))
                    });
                let note = CollabNote {
                    note_id: note_id.clone(),
                    title: title.to_string(),
                    content: content.to_string(),
                    updated_at: now_secs(),
                };
                if let Some(existing) = self.state.notes.iter_mut().find(|n| n.note_id == note_id) {
                    *existing = note.clone();
                } else {
                    self.state.notes.push(note.clone());
                }
                self.persist()?;
                Ok(serde_json::to_value(note)?)
            }
            "collab.event_upsert" => {
                let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
                let date_iso = args.get("date_iso").and_then(|v| v.as_str()).unwrap_or("").trim();
                let notes = args.get("notes").and_then(|v| v.as_str()).unwrap_or("").trim();
                if title.is_empty() || date_iso.is_empty() {
                    bail!("event title and date_iso required");
                }
                let r = random_bytes::<6>().unwrap_or([0u8; 6]);
                let ev = CollabEvent {
                    event_id: format!("ev_{}", hex_lower(&r)),
                    title: title.to_string(),
                    date_iso: date_iso.to_string(),
                    notes: notes.to_string(),
                    created_at: now_secs(),
                };
                self.state.events.push(ev.clone());
                self.persist()?;
                Ok(serde_json::to_value(ev)?)
            }
            "collab.todo_upsert" => {
                let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
                if title.is_empty() {
                    bail!("todo title required");
                }
                let r = random_bytes::<6>().unwrap_or([0u8; 6]);
                let td = CollabTodo {
                    todo_id: format!("todo_{}", hex_lower(&r)),
                    title: title.to_string(),
                    done: false,
                    created_at: now_secs(),
                };
                self.state.todos.push(td.clone());
                self.persist()?;
                Ok(serde_json::to_value(td)?)
            }
            "collab.todo_toggle" => {
                let id = args.get("todo_id").and_then(|v| v.as_str()).unwrap_or("");
                let td = self
                    .state
                    .todos
                    .iter_mut()
                    .find(|t| t.todo_id == id)
                    .ok_or_else(|| anyhow!("todo not found: {id}"))?;
                td.done = !td.done;
                let val = serde_json::to_value(td.clone())?;
                self.persist()?;
                Ok(val)
            }
            "collab.list" => Ok(json!({
                "notes": self.state.notes,
                "events": self.state.events,
                "todos": self.state.todos,
            })),
            "book.export_pdf" => {
                let trusted_now = args.get("trusted_now").and_then(|v| v.as_u64());
                let tz_offset = args.get("tz_offset_secs").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
                let preview = args.get("personal_preview").and_then(|v| v.as_bool()).unwrap_or(false);
                let gate = self.book_unlock_status(trusted_now, tz_offset);
                let unlocked = gate.get("unlocked").and_then(|v| v.as_bool()).unwrap_or(false);
                if !unlocked && !preview {
                    bail!("LIBER MEMORIAE print edition is locked until 1 natural calendar year after binding");
                }
                let title = args
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("LIBER MEMORIAE");
                let (couple, dom) = match &self.state.binding {
                    Some(b) => (
                        format!("{} & {}", self.state.display_name, b.peer_name),
                        b.domain_id.clone(),
                    ),
                    None => (self.state.display_name.clone(), "personal-archive".to_string()),
                };
                let (pdf_bytes, preflight) = crate::parity::generate_liber_memoriae_pdf(
                    title,
                    &couple,
                    &dom,
                    &self.state.memories,
                    &self.state.letters,
                );
                if let Some(out_path) = args.get("output_path").and_then(|v| v.as_str()) {
                    fs::write(out_path, &pdf_bytes)?;
                }
                Ok(json!({
                    "unlocked": unlocked,
                    "personal_preview": preview,
                    "gate": gate,
                    "preflight": preflight,
                    "pdf_b64": B64.encode(&pdf_bytes),
                }))
            }
            "book.preflight" => {
                let title = args
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("LIBER MEMORIAE");
                let (couple, dom) = match &self.state.binding {
                    Some(b) => (
                        format!("{} & {}", self.state.display_name, b.peer_name),
                        b.domain_id.clone(),
                    ),
                    None => (self.state.display_name.clone(), "personal-archive".to_string()),
                };
                let (pdf_bytes, _) = crate::parity::generate_liber_memoriae_pdf(
                    title,
                    &couple,
                    &dom,
                    &self.state.memories,
                    &self.state.letters,
                );
                let image_specs: Vec<(u32, u32, f64, f64)> = args
                    .get("images")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|item| {
                                Some((
                                    item.get("width_px")?.as_u64()? as u32,
                                    item.get("height_px")?.as_u64()? as u32,
                                    item.get("print_width_mm")?.as_f64()?,
                                    item.get("print_height_mm")?.as_f64()?,
                                ))
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                Ok(crate::parity::preflight_liber_memoriae_pdf(
                    &pdf_bytes,
                    title,
                    &couple,
                    &self.state.memories,
                    &self.state.letters,
                    &image_specs,
                ))
            }
            "book.export_epub" => {
                let title = args
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("LIBER MEMORIAE");
                let (couple, dom) = match &self.state.binding {
                    Some(b) => (
                        format!("{} & {}", self.state.display_name, b.peer_name),
                        b.domain_id.clone(),
                    ),
                    None => (self.state.display_name.clone(), "personal-archive".to_string()),
                };
                let (epub_bytes, meta) = crate::parity::generate_liber_memoriae_epub(
                    title,
                    &couple,
                    &dom,
                    &self.state.memories,
                    &self.state.letters,
                );
                if let Some(out_path) = args.get("output_path").and_then(|v| v.as_str()) {
                    fs::write(out_path, &epub_bytes)?;
                }
                Ok(json!({
                    "meta": meta,
                    "epub_b64": B64.encode(&epub_bytes),
                }))
            }
            "backup.export" => {
                let pw = args.get("backup_passphrase").and_then(|v| v.as_str()).unwrap_or("");
                let json_bytes = serde_json::to_vec(&self.state)?;
                crate::parity::seal_encrypted_backup(&json_bytes, pw)
            }
            "backup.restore" => {
                let b64 = args.get("backup_b64").and_then(|v| v.as_str()).unwrap_or("");
                let pw = args.get("backup_passphrase").and_then(|v| v.as_str()).unwrap_or("");
                let plain = crate::parity::open_encrypted_backup(b64, pw)?;
                let restored: PersistedState = serde_json::from_slice(&plain)?;
                self.state = restored;
                self.persist()?;
                Ok(json!({
                    "restored": true,
                    "v_id": self.state.v_id,
                    "messages": self.state.messages.len(),
                    "memories": self.state.memories.len(),
                    "letters": self.state.letters.len(),
                }))
            }
            "storage.import_legacy_json" => {
                let mut imported = 0usize;
                if let Some(arr) = args.get("memories").and_then(|v| v.as_array()) {
                    for m in arr {
                        let title = m.get("title").and_then(|v| v.as_str()).unwrap_or("Imported");
                        let body = m.get("body").and_then(|v| v.as_str()).unwrap_or("");
                        if !body.is_empty() {
                            let r = random_bytes::<6>().unwrap_or([0u8; 6]);
                            self.state.memories.push(MemoryEntry {
                                entry_id: format!("mem_mig_{}", hex_lower(&r)),
                                title: title.to_string(),
                                body: body.to_string(),
                                category: "migrated".to_string(),
                                created_at: now_secs(),
                                starred: false,
                                comments: Vec::new(),
                            });
                            imported += 1;
                        }
                    }
                }
                self.persist()?;
                Ok(json!({ "imported_records": imported }))
            }
            _ => bail!("unknown op: {op}"),
        }
    }
}
