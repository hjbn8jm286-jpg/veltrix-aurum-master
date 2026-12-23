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
    aes_gcm_open_with_aad, aes_gcm_seal_with_aad, b64_decode_std, b64_encode_std,
    canonical_b64, derive_carta_letter_outer_key, ed25519_sign, ed25519_verify,
    CARTA_PAIR_ROOT_DOMAIN, PROTOCOL_CARTA_LETTER,
    aes_gcm_open, aes_gcm_seal, compute_safety_number, create_olm_account, derive_key_32,
    hex_lower, olm_create_inbound_and_decrypt, olm_create_outbound, olm_decrypt_existing,
    olm_encrypt, random_bytes, sha256_bytes, PROTOCOL_OLM,
};
use anyhow::{anyhow, bail, Context, Result};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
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
    // Local provenance only. Never trust an attachment's own claim about its conversation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attachment_domain: Option<String>,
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
    /// Local + peer reactions keyed by actor VID. Older vaults deserialize as empty.
    #[serde(default)]
    pub reactions: BTreeMap<String, String>,
    /// Optional encrypted attachment descriptor (keys travel inside Olm; blob on relay).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attachment: Option<Value>,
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

fn default_quiet_start() -> String {
    "22:00".to_string()
}

fn default_quiet_end() -> String {
    "08:00".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QuietHours {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_quiet_start")]
    pub start: String,
    #[serde(default = "default_quiet_end")]
    pub end: String,
}

impl Default for QuietHours {
    fn default() -> Self {
        Self {
            enabled: false,
            start: default_quiet_start(),
            end: default_quiet_end(),
        }
    }
}

// A portable history has no device credential, account pickle or live session.
#[derive(Deserialize)]
struct History {
    messages: Vec<ChatMessage>,
    letters: Vec<PrivateLetter>,
    memories: Vec<MemoryEntry>,
    notes: Vec<CollabNote>,
    #[serde(default)]
    events: Vec<CollabEvent>,
    #[serde(default)]
    todos: Vec<CollabTodo>,
    #[serde(default)]
    delivery: BTreeMap<String,String>,
    #[serde(default)]
    outbox: Vec<Value>,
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
    pub quiet_hours: QuietHours,
    #[serde(default)]
    pub max_trusted_utc_secs: u64,
    #[serde(default)]
    outbox: Vec<Value>,
    #[serde(default)]
    imported_media: HashSet<String>,
    #[serde(default)]
    mirror: device_sync::Index,
    #[serde(default)]
    delivery: BTreeMap<String, String>,
    #[serde(default)]
    received: BTreeMap<String, String>,
    #[serde(default)]
    read_sent: HashSet<String>,
    #[serde(default)]
    seen_letter_envelopes: HashSet<String>,
}

#[path = "device_sync.rs"]
mod device_sync;

pub struct AurumEngine {
    state_path: PathBuf,
    staging: bool,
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
                quiet_hours: QuietHours::default(),
                max_trusted_utc_secs: now_secs(),
                outbox: Vec::new(),
                imported_media: HashSet::new(),
                mirror: device_sync::Index::default(),
                delivery: BTreeMap::new(),
                received: BTreeMap::new(),
                read_sent: HashSet::new(),
            seen_letter_envelopes: HashSet::new(),
            };
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent)?;
            }
            let eng = Self {
                state_path: path,
            staging: false,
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
            staging: false,
            storage_key,
            pickle_key,
            state,
        })
    }

    fn transaction(&mut self, operation: impl FnOnce(&mut Self) -> Result<Value>) -> Result<Value> {
        let old = self.state.clone();
        self.staging = true;
        let result = operation(self);
        self.staging = false;
        let committed = result.and_then(|value| self.persist().map(|_| value));
        if committed.is_err() { self.state = old; }
        committed
    }

    fn persist(&self) -> Result<()> {
        if self.staging { return Ok(()); }
        let mut snap = self.state.clone();
        let cur = now_secs();
        if cur > snap.max_trusted_utc_secs {
            snap.max_trusted_utc_secs = cur;
        }
        let json_bytes = serde_json::to_vec(&snap)?;
        let sealed = aes_gcm_seal(&self.storage_key, &json_bytes)?;
        let tmp = self.state_path.with_extension("tmp");
        use std::io::Write;
        let mut file = fs::File::create(&tmp)?;
        file.write_all(&sealed)?;
        file.sync_all()?;
        fs::rename(&tmp, &self.state_path)?;
        Ok(())
    }

    pub fn carta_pair_domain(&self) -> Option<String> {
        self.state
            .binding
            .as_ref()
            .map(|b| format!("{}.{}", b.domain_id.to_ascii_lowercase(), CARTA_PAIR_ROOT_DOMAIN))
    }

    pub fn opaque_private_address(&self, ed25519_pub_b64: &str) -> String {
        let Some(ref b) = self.state.binding else {
            return String::new();
        };
        let canon = canonical_b64(ed25519_pub_b64).unwrap_or_else(|_| ed25519_pub_b64.to_string());
        let domain = format!("{}.{}", b.domain_id.to_ascii_lowercase(), CARTA_PAIR_ROOT_DOMAIN);
        let digest = sha256_bytes(format!("AURUM-CARTA-MAILBOX-V1|{}|{}", b.domain_id, canon).as_bytes());
        format!("u-{}@{}", hex_lower(&digest[..6]), domain)
    }

    pub fn self_private_address(&self) -> String {
        self.opaque_private_address(&self.state.ed25519_b64)
    }

    pub fn peer_private_address(&self) -> String {
        let Some(ref b) = self.state.binding else {
            return String::new();
        };
        self.opaque_private_address(&b.peer_ed25519_b64)
    }

    pub fn private_address(&self, who: &str) -> String {
        let Some(ref b) = self.state.binding else {
            return String::new();
        };
        if who == self.state.display_name || who == self.state.v_id {
            return self.self_private_address();
        }
        if who == b.peer_name || who == b.peer_vid {
            return self.peer_private_address();
        }
        let domain = format!("{}.{}", b.domain_id.to_ascii_lowercase(), CARTA_PAIR_ROOT_DOMAIN);
        let digest = sha256_bytes(format!("AURUM-CARTA-MAILBOX-V1|{}|{}", b.domain_id, who).as_bytes());
        format!("u-{}@{}", hex_lower(&digest[..6]), domain)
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
        // Both peers must address the same relationship in call and handoff signaling.
        // This is a public identifier, independent of session keys and the safety number.
        let mut participants = [self.state.v_id.as_str(), peer_vid];
        participants.sort_unstable();
        let scope = serde_json::to_vec(&("aurum/relationship/v1", &domain_id, participants))?;
        let rel_id = format!("rel_{}", hex_lower(&sha256_bytes(&scope)[..16]));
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

        let pair_domain = format!("{}.{}", domain_id.to_ascii_lowercase(), CARTA_PAIR_ROOT_DOMAIN);
        Ok(json!({
            "bound": true,
            "domain_id": domain_id,
            "carta_pair_domain": pair_domain,
            "vmail_private_domain": pair_domain,
            "aurum_domain_uri": format!("aurum://{domain_id}"),
            "legacy_aurum_uri": format!("aurum://{domain_id}"),
            "relay_endpoint": format!("https://{pair_domain}/v1"),
            "safety_number": safety,
            "self_private_email": self.self_private_address(),
            "peer_private_email": self.peer_private_address(),
            "olm_session_id": self.state.olm_session_id,
        }))
    }

    pub fn unbind(&mut self) -> Result<Value> {
        let Some(old) = self.state.binding.take() else {
            bail!("not currently bound");
        };
        let (account, next) = crate::crypto::renew_invitation(&self.state.olm_account_pickle, &self.pickle_key)?;
        self.state.olm_account_pickle = account;
        self.state.published_otks = vec![next];
        self.state.retired_domains.insert(old.domain_id.clone());
        self.state.outbox.clear();
        self.state.received.clear();
        self.state.read_sent.clear();
        self.state.seen_letter_envelopes.clear();
        for status in self.state.delivery.values_mut() {
            if status == "queued" || status == "relay_accepted" { *status = "cancelled".into(); }
        }
        self.state.olm_session_id = None;
        self.state.olm_session_pickle = None;
        self.persist()?;
        Ok(json!({
            "unbound": true,
            "retired_domain": old.domain_id,
            "retired_domains": self.state.retired_domains.iter().cloned().collect::<Vec<_>>(),
        }))
    }

    pub fn seal_olm_envelope(&mut self, kind: &str, plaintext: &str) -> Result<Value> {
        self.seal_olm_envelope_with_attachment(kind, plaintext, None)
    }

    pub fn seal_olm_envelope_with_attachment(
        &mut self,
        kind: &str,
        plaintext: &str,
        attachment: Option<Value>,
    ) -> Result<Value> {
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

        let mut payload = json!({
            "kind": kind,
            "body": plaintext,
            "domain_id": binding.domain_id,
            "sender_vid": self.state.v_id,
            "timestamp": now_secs(),
        });
        if let Some(att) = attachment.clone() {
            if matches!(kind, "message_edit" | "message_recall" | "message_react") {
                if let Some(obj) = att.as_object() {
                    for (k, v) in obj {
                        payload[k] = v.clone();
                    }
                }
            } else {
                payload["attachment"] = att;
            }
        }
        let msg_id = format!("msg_{}", hex_lower(&random_bytes::<16>()?));
        payload["msg_id"] = json!(msg_id);
        let payload_json = serde_json::to_vec(&payload)?;
        let (updated_pickle, msg_type, ct_b64) =
            olm_encrypt(&spickle, &self.pickle_key, &payload_json)?;
        self.state.olm_session_pickle = Some(updated_pickle);

        if kind == "chat" || kind == "file" {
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
                reactions: BTreeMap::new(),
                attachment_domain: attachment.as_ref().map(|_| binding.domain_id.clone()),
                attachment: attachment.clone(),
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
            "peer_vid": binding.peer_vid,
            "relationship_id": binding.relationship_id,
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

        if inner["domain_id"] != domain_id || inner["sender_vid"] != sender_vid ||
            (inner.get("msg_id").is_some() && inner["msg_id"] != msg_id) {
            bail!("ENVELOPE_IDENTITY_MISMATCH");
        }
        if kind == "session_ready" {
            if inner["msg_id"] != msg_id || body != binding.relationship_id {
                bail!("INVALID_SESSION_CONFIRMATION");
            }
            self.persist()?;
            return Ok(json!({"kind":kind,"msg_id":msg_id}));
        }
        if kind == "delivery_receipt" || kind == "read_receipt" {
            if inner.get("msg_id").is_none() { bail!("receipt requires authenticated ID"); }
            if let Some(status) = self.state.delivery.get_mut(body) {
                if status != "cancelled" && status != "read" {
                    *status = if kind == "read_receipt" { "read" } else { "delivered" }.into();
                }
            }
            self.persist()?;
            return Ok(json!({"kind":kind,"msg_id":msg_id}));
        }
        if kind == "message_edit" {
            let target = inner
                .get("target_msg_id")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let new_text = inner
                .get("new_text")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if target.is_empty() || new_text.is_empty() {
                bail!("message_edit requires target_msg_id and new_text");
            }
            let msg = self
                .state
                .messages
                .iter_mut()
                .find(|m| m.msg_id == target)
                .ok_or_else(|| anyhow!("edit target not found: {target}"))?;
            if msg.recalled {
                bail!("recalled message cannot be edited");
            }
            msg.body = new_text.to_string();
            msg.edited = true;
            self.persist()?;
            return Ok(json!({
                "msg_id": target,
                "kind": kind,
                "sender_vid": sender_vid,
                "body": new_text,
                "protocol": PROTOCOL_OLM,
                "edited": true,
            }));
        }

        if kind == "message_recall" {
            let target = inner
                .get("target_msg_id")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if target.is_empty() {
                bail!("message_recall requires target_msg_id");
            }
            let msg = self
                .state
                .messages
                .iter_mut()
                .find(|m| m.msg_id == target)
                .ok_or_else(|| anyhow!("recall target not found: {target}"))?;
            msg.body.clear();
            msg.recalled = true;
            self.persist()?;
            return Ok(json!({
                "msg_id": target,
                "kind": kind,
                "sender_vid": sender_vid,
                "body": "",
                "protocol": PROTOCOL_OLM,
                "recalled": true,
            }));
        }

        if kind == "message_react" {
            let target = inner
                .get("target_msg_id")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let emoji = inner
                .get("emoji")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if target.is_empty() || emoji.is_empty() {
                bail!("message_react requires target_msg_id and emoji");
            }
            let actor = inner
                .get("actor_vid")
                .and_then(|v| v.as_str())
                .unwrap_or(sender_vid);
            let msg = self
                .state
                .messages
                .iter_mut()
                .find(|m| m.msg_id == target)
                .ok_or_else(|| anyhow!("react target not found: {target}"))?;
            msg.reactions.insert(actor.to_string(), emoji.to_string());
            self.persist()?;
            return Ok(json!({
                "msg_id": target,
                "kind": kind,
                "sender_vid": sender_vid,
                "emoji": emoji,
                "protocol": PROTOCOL_OLM,
            }));
        }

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
            let att = inner.get("attachment").cloned();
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
                reactions: BTreeMap::new(),
                attachment_domain: att.as_ref().map(|_| binding.domain_id.clone()),
                attachment: att,
            });
        }
        self.persist()?;

        Ok(json!({
            "msg_id": msg_id,
            "kind": kind,
            "sender_vid": sender_vid,
            "body": body,
            "protocol": PROTOCOL_OLM,
            "attachment": inner.get("attachment").cloned().unwrap_or(Value::Null),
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


    pub fn carta_pair_register_request(&self) -> Result<Value> {
        let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("not bound"))?;
        let domain_id = b.domain_id.to_ascii_lowercase();
        let pair_domain = format!("{domain_id}.{CARTA_PAIR_ROOT_DOMAIN}");
        let my_pub = canonical_b64(&self.state.ed25519_b64)?;
        let peer_pub = canonical_b64(&b.peer_ed25519_b64)?;
        let mut sorted = [my_pub.clone(), peer_pub.clone()];
        sorted.sort();
        let ts = now_secs();
        let msg = format!(
            "AURUM-CARTA-REGISTER-V1|{pair_domain}|{domain_id}|{}|{}|{}|{ts}",
            b.relationship_id, sorted[0], sorted[1]
        );
        let sig = ed25519_sign(&self.state.olm_account_pickle, &self.pickle_key, msg.as_bytes())?;
        Ok(json!({
            "url": format!("https://{pair_domain}/v1/pair/register"),
            "pair_domain": pair_domain,
            "body": {
                "pair_domain": pair_domain,
                "domain_id": domain_id,
                "relationship_id": b.relationship_id,
                "member_a_ed25519_pub": sorted[0],
                "member_b_ed25519_pub": sorted[1],
                "signer_ed25519_pub": my_pub,
                "timestamp": ts,
                "signature_b64": sig,
            }
        }))
    }

    pub fn carta_fetch_auth(&self) -> Result<Value> {
        let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("not bound"))?;
        let pair_domain = format!("{}.{CARTA_PAIR_ROOT_DOMAIN}", b.domain_id.to_ascii_lowercase());
        let my_pub = canonical_b64(&self.state.ed25519_b64)?;
        let ts = now_secs();
        let msg = format!("AURUM-CARTA-FETCH-V1|{pair_domain}|{my_pub}|{ts}");
        let sig = ed25519_sign(&self.state.olm_account_pickle, &self.pickle_key, msg.as_bytes())?;
        Ok(json!({
            "url": format!("https://{pair_domain}/v1/letter/envelopes"),
            "pair_domain": pair_domain,
            "headers": {
                "X-Aurum-Pub": my_pub,
                "X-Aurum-Timestamp": ts.to_string(),
                "X-Aurum-Signature": sig,
            }
        }))
    }

    pub fn carta_ack_request(&self, envelope_id: &str) -> Result<Value> {
        let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("not bound"))?;
        let env_id = envelope_id.trim();
        if env_id.is_empty() {
            bail!("envelope_id cannot be empty");
        }
        let pair_domain = format!("{}.{CARTA_PAIR_ROOT_DOMAIN}", b.domain_id.to_ascii_lowercase());
        let my_pub = canonical_b64(&self.state.ed25519_b64)?;
        let ts = now_secs();
        let msg = format!("AURUM-CARTA-ACK-V1|{pair_domain}|{env_id}|{my_pub}|{ts}");
        let sig = ed25519_sign(&self.state.olm_account_pickle, &self.pickle_key, msg.as_bytes())?;
        Ok(json!({
            "url": format!("https://{pair_domain}/v1/letter/ack"),
            "pair_domain": pair_domain,
            "body": {
                "envelope_id": env_id,
                "recipient_ed25519_pub": my_pub,
                "timestamp": ts,
                "signature_b64": sig,
            }
        }))
    }

    pub fn carta_delete_pair_request(&self) -> Result<Value> {
        let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("not bound"))?;
        let pair_domain = format!("{}.{CARTA_PAIR_ROOT_DOMAIN}", b.domain_id.to_ascii_lowercase());
        let my_pub = canonical_b64(&self.state.ed25519_b64)?;
        let ts = now_secs();
        let msg = format!("AURUM-CARTA-DELETE-PAIR-V1|{pair_domain}|{my_pub}|{ts}");
        let sig = ed25519_sign(&self.state.olm_account_pickle, &self.pickle_key, msg.as_bytes())?;
        Ok(json!({
            "url": format!("https://{pair_domain}/v1/pair"),
            "pair_domain": pair_domain,
            "headers": {
                "X-Aurum-Pub": my_pub,
                "X-Aurum-Timestamp": ts.to_string(),
                "X-Aurum-Signature": sig,
            }
        }))
    }

    pub fn seal_carta_letter_envelope(
        &mut self,
        subject: &str,
        body: &str,
        attachments: Option<Value>,
        deliver_at: Option<u64>,
    ) -> Result<Value> {
        if body.trim().is_empty() {
            bail!("letter body cannot be empty");
        }
        let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("not bound"))?.clone();
        let spickle = self
            .state
            .olm_session_pickle
            .as_ref()
            .ok_or_else(|| anyhow!("no active Olm session — bind with peer one-time key or receive PreKey first"))?
            .clone();

        let domain_id = b.domain_id.to_ascii_lowercase();
        let pair_domain = format!("{domain_id}.{CARTA_PAIR_ROOT_DOMAIN}");
        let sender_pub = canonical_b64(&self.state.ed25519_b64)?;
        let recipient_pub = canonical_b64(&b.peer_ed25519_b64)?;
        let envelope_id = format!("cltr_{}", hex_lower(&random_bytes::<16>()?));
        let now = now_secs();
        let from_addr = self.self_private_address();
        let to_addr = self.peer_private_address();

        let inner_payload = json!({
            "protocol": PROTOCOL_CARTA_LETTER,
            "kind": "carta_letter",
            "envelope_id": envelope_id,
            "pair_domain": pair_domain,
            "domain_id": domain_id,
            "relationship_id": b.relationship_id,
            "sender_vid": self.state.v_id,
            "sender_ed25519_pub": sender_pub,
            "recipient_ed25519_pub": recipient_pub,
            "from_addr": from_addr,
            "to_addr": to_addr,
            "subject": subject.trim(),
            "body": body,
            "attachments": attachments.unwrap_or(Value::Null),
            "created_at": now,
            "deliver_at": deliver_at,
        });
        let inner_bytes = serde_json::to_vec(&inner_payload)?;
        let (updated_pickle, olm_msg_type, olm_ct_b64) =
            olm_encrypt(&spickle, &self.pickle_key, &inner_bytes)?;
        self.state.olm_session_pickle = Some(updated_pickle);

        let aad_obj = json!({
            "protocol": PROTOCOL_CARTA_LETTER,
            "pair_domain": pair_domain,
            "domain_id": domain_id,
            "relationship_id": b.relationship_id,
            "envelope_id": envelope_id,
            "sender_ed25519_pub": sender_pub,
            "recipient_ed25519_pub": recipient_pub,
        });
        let aad_bytes = serde_json::to_vec(&aad_obj)?;

        let salt = random_bytes::<32>()?;
        let outer_key = derive_carta_letter_outer_key(
            &salt,
            &pair_domain,
            &domain_id,
            &b.relationship_id,
            &envelope_id,
            &sender_pub,
            &recipient_pub,
            &self.state.curve25519_b64,
            &b.peer_curve25519_b64,
        )?;
        let outer_inner = serde_json::to_vec(&json!({
            "olm_msg_type": olm_msg_type,
            "olm_ciphertext_b64": olm_ct_b64,
            "sender_curve25519_b64": self.state.curve25519_b64,
        }))?;
        let aead_blob = aes_gcm_seal_with_aad(&outer_key, &aad_bytes, &outer_inner)?;

        let mut wire_ct = Vec::with_capacity(32 + aead_blob.len());
        wire_ct.extend_from_slice(&salt);
        wire_ct.extend_from_slice(&aead_blob);

        let mut signed_input = Vec::with_capacity(aad_bytes.len() + wire_ct.len());
        signed_input.extend_from_slice(&aad_bytes);
        signed_input.extend_from_slice(&wire_ct);
        let signature_b64 =
            ed25519_sign(&self.state.olm_account_pickle, &self.pickle_key, &signed_input)?;

        let letter = PrivateLetter {
            letter_id: envelope_id.clone(),
            direction: "out".to_string(),
            from_addr,
            to_addr,
            subject: subject.trim().to_string(),
            body: body.to_string(),
            created_at: now,
            deliver_at,
            starred: false,
        };
        self.state.letters.push(letter.clone());
        self.persist()?;

        Ok(json!({
            "url": format!("https://{pair_domain}/v1/letter/envelopes"),
            "envelope": {
                "protocol": PROTOCOL_CARTA_LETTER,
                "pair_domain": pair_domain,
                "domain_id": domain_id,
                "relationship_id": b.relationship_id,
                "envelope_id": envelope_id,
                "sender_ed25519_pub": sender_pub,
                "recipient_ed25519_pub": recipient_pub,
                "aad_b64": b64_encode_std(&aad_bytes),
                "ciphertext_b64": b64_encode_std(&wire_ct),
                "signature_b64": signature_b64,
            },
            "letter": letter,
        }))
    }

    pub fn open_carta_letter_envelope(&mut self, envelope: &Value) -> Result<Value> {
        let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("not bound"))?.clone();
        let expected_domain_id = b.domain_id.to_ascii_lowercase();
        let expected_pair_domain = format!("{expected_domain_id}.{CARTA_PAIR_ROOT_DOMAIN}");
        let expected_sender_pub = canonical_b64(&b.peer_ed25519_b64)?;
        let expected_recipient_pub = canonical_b64(&self.state.ed25519_b64)?;

        let env_pair_domain = envelope
            .get("pair_domain")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let env_domain_id = envelope
            .get("domain_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let env_rel_id = envelope
            .get("relationship_id")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let envelope_id = envelope
            .get("envelope_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let sender_pub = canonical_b64(
            envelope
                .get("sender_ed25519_pub")
                .and_then(|v| v.as_str())
                .unwrap_or(""),
        )?;
        let recipient_pub = canonical_b64(
            envelope
                .get("recipient_ed25519_pub")
                .and_then(|v| v.as_str())
                .unwrap_or(""),
        )?;

        if env_pair_domain != expected_pair_domain
            || env_domain_id != expected_domain_id
            || env_rel_id != b.relationship_id
        {
            bail!("CARTA_DOMAIN_MISMATCH: envelope does not match bound pair domain");
        }
        if sender_pub != expected_sender_pub || recipient_pub != expected_recipient_pub {
            bail!("CARTA_UNAUTHORIZED_SENDER: sender or recipient Ed25519 key does not match pinned partner");
        }
        if envelope_id.is_empty() {
            bail!("MISSING_ENVELOPE_ID");
        }
        if self.state.seen_letter_envelopes.contains(envelope_id) {
            bail!("CARTA_ENVELOPE_REPLAY_REJECTED: envelope_id already processed");
        }

        let aad_bytes = b64_decode_std(
            envelope
                .get("aad_b64")
                .and_then(|v| v.as_str())
                .ok_or_else(|| anyhow!("missing aad_b64"))?,
        )?;
        let wire_ct = b64_decode_std(
            envelope
                .get("ciphertext_b64")
                .and_then(|v| v.as_str())
                .ok_or_else(|| anyhow!("missing ciphertext_b64"))?,
        )?;
        let sig_b64 = envelope
            .get("signature_b64")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("missing signature_b64"))?;

        let mut signed_input = Vec::with_capacity(aad_bytes.len() + wire_ct.len());
        signed_input.extend_from_slice(&aad_bytes);
        signed_input.extend_from_slice(&wire_ct);
        ed25519_verify(&expected_sender_pub, &signed_input, sig_b64)?;

        let aad_json: Value = serde_json::from_slice(&aad_bytes)
            .map_err(|_| anyhow!("INVALID_AAD_JSON"))?;
        if aad_json.get("protocol").and_then(|v| v.as_str()) != Some(PROTOCOL_CARTA_LETTER)
            || aad_json
                .get("pair_domain")
                .and_then(|v| v.as_str())
                .map(|s| s.to_ascii_lowercase())
                .as_deref()
                != Some(expected_pair_domain.as_str())
            || aad_json
                .get("domain_id")
                .and_then(|v| v.as_str())
                .map(|s| s.to_ascii_lowercase())
                .as_deref()
                != Some(expected_domain_id.as_str())
            || aad_json.get("relationship_id").and_then(|v| v.as_str())
                != Some(b.relationship_id.as_str())
            || aad_json.get("envelope_id").and_then(|v| v.as_str()) != Some(envelope_id)
            || canonical_b64(aad_json.get("sender_ed25519_pub").and_then(|v| v.as_str()).unwrap_or(""))
                .ok()
                .as_deref()
                != Some(expected_sender_pub.as_str())
            || canonical_b64(aad_json.get("recipient_ed25519_pub").and_then(|v| v.as_str()).unwrap_or(""))
                .ok()
                .as_deref()
                != Some(expected_recipient_pub.as_str())
        {
            bail!("CARTA_AAD_BINDING_MISMATCH: AAD fields do not match bound pair");
        }

        if wire_ct.len() < 32 + 32 {
            bail!("CARTA_CIPHERTEXT_TRUNCATED");
        }
        let mut salt = [0u8; 32];
        salt.copy_from_slice(&wire_ct[..32]);
        let outer_key = derive_carta_letter_outer_key(
            &salt,
            &expected_pair_domain,
            &expected_domain_id,
            &b.relationship_id,
            envelope_id,
            &expected_sender_pub,
            &expected_recipient_pub,
            &b.peer_curve25519_b64,
            &self.state.curve25519_b64,
        )?;
        let outer_pt = aes_gcm_open_with_aad(&outer_key, &aad_bytes, &wire_ct[32..])?;
        let outer_json: Value = serde_json::from_slice(&outer_pt)?;
        let olm_msg_type = outer_json
            .get("olm_msg_type")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| anyhow!("missing olm_msg_type"))? as u8;
        let olm_ct_b64 = outer_json
            .get("olm_ciphertext_b64")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("missing olm_ciphertext_b64"))?;

        let pt_bytes = if let Some(ref spickle) = self.state.olm_session_pickle {
            let (updated, pt) =
                olm_decrypt_existing(spickle, &self.pickle_key, olm_msg_type, olm_ct_b64)?;
            self.state.olm_session_pickle = Some(updated);
            pt
        } else {
            if olm_msg_type != 0 {
                bail!("no existing Olm session and incoming letter is not a PreKey (type 0)");
            }
            let (updated_acct, sid, spickle, pt) = olm_create_inbound_and_decrypt(
                &self.state.olm_account_pickle,
                &self.pickle_key,
                &b.peer_curve25519_b64,
                olm_ct_b64,
            )?;
            self.state.olm_account_pickle = updated_acct;
            self.state.olm_session_id = Some(sid);
            self.state.olm_session_pickle = Some(spickle);
            pt
        };

        let inner: Value = serde_json::from_slice(&pt_bytes)?;
        if inner.get("protocol").and_then(|v| v.as_str()) != Some(PROTOCOL_CARTA_LETTER)
            || inner.get("envelope_id").and_then(|v| v.as_str()) != Some(envelope_id)
            || inner
                .get("pair_domain")
                .and_then(|v| v.as_str())
                .map(|s| s.to_ascii_lowercase())
                .as_deref()
                != Some(expected_pair_domain.as_str())
            || inner.get("relationship_id").and_then(|v| v.as_str())
                != Some(b.relationship_id.as_str())
        {
            bail!("CARTA_INNER_METADATA_MISMATCH");
        }

        let subject = inner
            .get("subject")
            .and_then(|v| v.as_str())
            .unwrap_or("私人书信")
            .to_string();
        let body = inner
            .get("body")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let created_at = inner
            .get("created_at")
            .and_then(|v| v.as_u64())
            .unwrap_or_else(now_secs);
        let deliver_at = inner.get("deliver_at").and_then(|v| v.as_u64());

        let letter = PrivateLetter {
            letter_id: envelope_id.to_string(),
            direction: "in".to_string(),
            from_addr: self.peer_private_address(),
            to_addr: self.self_private_address(),
            subject,
            body,
            created_at,
            deliver_at,
            starred: false,
        };
        self.state.seen_letter_envelopes.insert(envelope_id.to_string());
        self.state.letters.push(letter.clone());
        self.persist()?;

        let ack_req = self.carta_ack_request(envelope_id)?;
        Ok(json!({
            "letter": letter,
            "attachments": inner.get("attachments").cloned().unwrap_or(Value::Null),
            "ack_request": ack_req,
        }))
    }

    pub fn snapshot(&self) -> Value {
        let binding_val = match &self.state.binding {
            Some(b) => {
                let pair_domain = format!("{}.{}", b.domain_id.to_ascii_lowercase(), CARTA_PAIR_ROOT_DOMAIN);
                json!({
                    "bound": true,
                    "relationship_id": b.relationship_id,
                    "peer_vid": b.peer_vid,
                    "peer_name": b.peer_name,
                    "domain_id": b.domain_id,
                    "carta_pair_domain": pair_domain,
                    "vmail_private_domain": pair_domain,
                    "aurum_domain_uri": format!("aurum://{}", b.domain_id),
                    "legacy_aurum_uri": format!("aurum://{}", b.domain_id),
                    "relay_endpoint": format!("https://{pair_domain}/v1"),
                    "domain_alias": b.domain_alias,
                    "safety_number": b.safety_number,
                    "bound_at": b.bound_at,
                    "self_private_email": self.self_private_address(),
                    "peer_private_email": self.peer_private_address(),
                })
            },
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
            "delivery": self.state.delivery,
            "read_sent": self.state.read_sent,
            "pending_count": self.state.outbox.len(),
            "devices": self.state.devices,
            "messages": self.state.messages,
            "letters": self.state.letters,
            "memories": self.state.memories,
            "notes": self.state.notes,
            "events": self.state.events,
            "todos": self.state.todos,
            "book": self.book_unlock_status(None, 0),
            "settings": {
                "quiet_mode": self.state.quiet_mode,
                "read_receipts": self.state.read_receipts,
                "theme": self.state.theme,
                "quiet_hours": {
                    "enabled": self.state.quiet_hours.enabled,
                    "start": self.state.quiet_hours.start,
                    "end": self.state.quiet_hours.end,
                },
            }
        })
    }

    fn visible_attachment<'a>(&self, msg: &'a ChatMessage, binding: &PeerBinding) -> Option<&'a Value> {
        if msg.recalled || self.state.imported_media.contains(&msg.msg_id) { return None; }
        match msg.attachment_domain.as_ref() {
            Some(id) if id != &binding.domain_id => return None,
            // Legacy vaults have no domain tag. Do not guess after an unbind.
            None if !self.state.retired_domains.is_empty() => return None,
            _ => {}
        }
        if (msg.direction == "in" && msg.sender_vid == binding.peer_vid) ||
            (msg.direction == "out" && msg.sender_vid == self.state.v_id) {
            return msg.attachment.as_ref().filter(|a| a.is_object());
        }
        None
    }

    // Count the whole persisted queue, not only the next batch. No payloads
    // or identifiers cross the UI boundary for the delivery summary.
    fn pending_summary(&self) -> Value {
        let (mut messages, mut attachments, mut updates) = (0usize, 0usize, 0usize);
        for item in &self.state.outbox {
            if item.get("upload").is_some_and(Value::is_object) {
                attachments += 1;
            } else if item["msg_id"].as_str().is_some_and(|id| self.state.delivery.contains_key(id)) {
                messages += 1;
            } else {
                updates += 1;
            }
        }
        json!({"messages": messages, "attachments": attachments, "updates": updates})
    }

    pub fn invoke(&mut self, op: &str, args: &Value) -> Result<Value> {
        match op {
            "core.snapshot" => Ok(self.snapshot()),
            // The polling path must not copy history, attachment keys or private notes into Swift.
            "delivery.media" => {
                let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("NOT_BOUND"))?;
                let items = self.state.messages.iter().rev().filter_map(|m| {
                    let a = self.visible_attachment(m, b)?;
                    Some(json!({
                        "id": m.msg_id, "outgoing": m.direction == "out", "timestamp": m.timestamp,
                        "name": a["filename"], "mime": a["mime_type"], "size": a["size_bytes"],
                        "caption": m.body, "favorite": m.starred
                    }))
                }).collect::<Vec<_>>();
                Ok(json!({"relationship_id":b.relationship_id,"items":items}))
            }
            "delivery.attachment" => {
                let b = self.state.binding.as_ref().ok_or_else(|| anyhow!("NOT_BOUND"))?;
                let m = self.state.messages.iter().find(|m| args["msg_id"] == m.msg_id)
                    .ok_or_else(|| anyhow!("UNKNOWN_MESSAGE"))?;
                let a = self.visible_attachment(m, b).ok_or_else(|| anyhow!("ATTACHMENT_UNAVAILABLE"))?;
                Ok(json!({"domain_id": b.domain_id, "relationship_id": b.relationship_id, "attachment": a}))
            }
            "delivery.status" => Ok(json!({
                "binding": self.state.binding.as_ref().map(|b| json!({
                    "domain_id": b.domain_id, "peer_vid": b.peer_vid,
                    "relationship_id": b.relationship_id,
                    "session_ready": self.state.olm_session_pickle.is_some(),
                })),
                "pending_count": self.state.outbox.len(),
                "pending_summary": self.pending_summary(),
                "quiet_mode": self.state.quiet_mode,
                "quiet_hours": self.state.quiet_hours,
            })),
            "identity.bundle" => Ok(self.public_bundle()),
            "binding.bind" => self.transaction(|eng| {
                let bound = eng.bind_unique(
                    args.get("peer_vid").and_then(|v| v.as_str()).unwrap_or(""),
                    args.get("peer_name").and_then(|v| v.as_str()).unwrap_or("Partner"),
                    args.get("peer_ed25519_b64").and_then(|v| v.as_str()).unwrap_or(""),
                    args.get("peer_curve25519_b64").and_then(|v| v.as_str()).unwrap_or(""),
                    args.get("peer_otk_b64").and_then(|v| v.as_str()),
                    args.get("domain_id").and_then(|v| v.as_str()),
                )?;
                // Only the invitation reader can originate a PreKey. Never fabricate
                // a chat, a read receipt, or a message to a legacy invitation.
                if args["bootstrap"].as_bool() == Some(true) {
                    if args["domain_id"].is_string() || eng.state.olm_session_pickle.is_none() {
                        bail!("INVALID_BOOTSTRAP_ROLE");
                    }
                    let relationship = eng.state.binding.as_ref().unwrap().relationship_id.clone();
                    let control = eng.seal_olm_envelope("session_ready", &relationship)?;
                    eng.state.outbox.push(control);
                }
                Ok(bound)
            }),
            "binding.unbind" => self.transaction(|eng| eng.unbind()),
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
            // Read only the selected pending ciphertext. Never send the whole queue to the UI.
            "delivery.queued_blob" => {
                let id = args["msg_id"].as_str().filter(|s| !s.is_empty()).ok_or_else(|| anyhow!("INVALID_ID"))?;
                let blob = self.state.outbox.iter()
                    .find(|e| e["msg_id"] == id && e["upload"]["id"].is_string()
                        && e["upload"]["id"] == args["attachment_id"])
                    .and_then(|e| e["upload"]["cipher"].as_str());
                Ok(json!({"cipher":blob}))
            }
            "delivery.file" => self.transaction(|eng| {
                let mime = match args.get("media") {
                    None => "application/octet-stream",
                    Some(Value::String(kind)) if kind == "voice" => "audio/mp4",
                    Some(Value::String(kind)) if kind == "video" => "video/mp4",
                    _ => bail!("INVALID_MEDIA_KIND"),
                };
                let encoded = args["data_b64"].as_str().ok_or_else(|| anyhow!("MISSING_FILE"))?;
                let filename = args["filename"].as_str().filter(|s| !s.is_empty() && s.len()<=255)
                    .ok_or_else(|| anyhow!("INVALID_FILENAME"))?;
                let caption = args["caption"].as_str().filter(|s| !s.is_empty()).unwrap_or(filename);
                let backlog: usize = eng.state.outbox.iter()
                    .filter_map(|e| e["upload"]["cipher"].as_str()).map(str::len).sum();
                if encoded.is_empty() || encoded.len() > 20*1024*1024 || caption.len()>65536 ||
                    eng.state.outbox.len() >= 1000 || backlog + encoded.len() > 32*1024*1024 {
                    bail!("ATTACHMENT_OR_QUEUE_LIMIT");
                }
                let encrypted = eng.encrypt_attachment(encoded)?;
                let bytes = B64.decode(encrypted["cipher_b64"].as_str().unwrap())?;
                if bytes.len() > 15*1024*1024 { bail!("FILE_TOO_LARGE"); }
                let att_id = format!("att_{}",hex_lower(&random_bytes::<16>()?));
                let digest = hex_lower(&sha256_bytes(&bytes));
                let mut meta = json!({
                    "attachment_id":att_id, "filename":filename,
                    "mime_type":mime,"size_bytes":encrypted["plaintext_bytes"],
                    "file_key_b64":encrypted["file_key_b64"],"sha256":encrypted["sha256"],
                    "cipher_sha256":digest
                });
                if let Some(parts) = args["parts"].as_array() {
                    if parts.is_empty() || parts.len()>25 || mime != "application/octet-stream" ||
                        !(1..=104857600).contains(&args["length"].as_u64().unwrap_or(0)) ||
                        parts.iter().any(|p| !p["id"].is_string() || !p["digest"].is_string()) {
                        bail!("INVALID_PARTS");
                    }
                    meta["size_bytes"] = args["length"].clone();
                    meta["part_count"] = json!(parts.len());
                    meta["mime_type"] = json!("application/vnd.aurum.parts-v1");
                }
                let mut envelope = eng.seal_olm_envelope_with_attachment("file",caption,Some(meta))?;
                let id = envelope["msg_id"].as_str().unwrap().to_string();
                envelope["upload"] = json!({"id":att_id,"cipher":encrypted["cipher_b64"],"digest":digest});
                if let Some(parts) = args["parts"].as_array() {
                    envelope["upload"]["parts"] = json!(parts.iter().map(|p| json!({"id":p["id"],"digest":p["digest"]})).collect::<Vec<_>>());
                }
                eng.state.delivery.insert(id.clone(),"queued".into());
                eng.state.outbox.push(envelope);
                Ok(json!({"msg_id":id,"attachment_id":att_id}))
            }),
            "delivery.enqueue" => self.transaction(|eng| {
                let body = args["body"].as_str().unwrap_or("").trim();
                let kind = args["kind"].as_str().unwrap_or("chat");
                if !matches!(kind, "chat" | "letter" | "message_edit" | "message_recall" | "message_react") || (matches!(kind,"chat"|"letter") && body.is_empty()) || body.len() > 65536 {
                    bail!("INVALID_MESSAGE");
                }
                if eng.state.outbox.len() >= 1000 { bail!("OUTBOX_FULL"); }
                let envelope = eng.seal_olm_envelope_with_attachment(kind, body, args.get("attachment").cloned())?;
                let id = envelope["msg_id"].as_str().unwrap().to_string();
                if matches!(kind,"chat" | "letter" | "file") {
                    eng.state.delivery.insert(id.clone(), "queued".into());
                }
                eng.state.outbox.push(envelope.clone());
                Ok(envelope)
            }),
            "delivery.read" => self.transaction(|eng| {
                let id = args["msg_id"].as_str().ok_or_else(|| anyhow!("INVALID_MESSAGE_ID"))?;
                if !eng.state.read_receipts || !eng.state.received.contains_key(id) ||
                    !eng.state.messages.iter().any(|m| m.msg_id == id && m.direction == "in") {
                    bail!("READ_RECEIPT_DISABLED_OR_INVALID");
                }
                let queued = eng.state.read_sent.insert(id.to_string());
                if queued {
                    let receipt = eng.seal_olm_envelope("read_receipt",id)?;
                    eng.state.outbox.push(receipt);
                }
                Ok(json!({"queued":queued}))
            }),
            "delivery.items" => Ok(json!({"items":self.state.outbox.iter().filter_map(|item| {
                let id = item["msg_id"].as_str()?;
                if self.state.delivery.get(id)?.as_str() != "queued" { return None; }
                Some(json!({"id":id,"file":item["upload"].is_object(),"attempted":item["attempted"] == true}))
            }).collect::<Vec<_>>()})),
            "delivery.cancel" => self.transaction(|eng| {
                let id = args["msg_id"].as_str().ok_or_else(|| anyhow!("INVALID_ID"))?;
                let index = eng.state.outbox.iter().position(|item| item["msg_id"] == id)
                    .ok_or_else(|| anyhow!("NOT_PENDING"))?;
                if eng.state.outbox[index]["attempted"] == true ||
                    eng.state.delivery.get(id).map(String::as_str) != Some("queued") {
                    bail!("DELIVERY_ALREADY_STARTED");
                }
                eng.state.outbox.remove(index);
                eng.state.delivery.insert(id.into(), "cancelled".into());
                Ok(json!({"cancelled":true}))
            }),
            "delivery.begin" => self.transaction(|eng| {
                let item = eng.state.outbox.first_mut().ok_or_else(|| anyhow!("EMPTY_OUTBOX"))?;
                if item["msg_id"] != args["msg_id"] { bail!("OUTBOX_ORDER"); }
                item["attempted"] = json!(true);
                Ok(json!({"started":true}))
            }),
            "delivery.checkpoint" => self.transaction(|eng| {
                let item = eng.state.outbox.first_mut().ok_or_else(|| anyhow!("EMPTY_OUTBOX"))?;
                if item["msg_id"] != args["msg_id"] || item["attempted"] != true { bail!("OUTBOX_ORDER"); }
                let upload = &mut item["upload"];
                let index = upload["next"].as_u64().unwrap_or(0) as usize;
                if upload["parts"].get(index).is_none() || upload["parts"][index]["id"] != args["part"] {
                    bail!("INVALID_PART");
                }
                upload["next"] = json!(index+1);
                Ok(json!({"next":index+1}))
            }),
            "delivery.pending" => Ok(json!({"envelopes":self.state.outbox.iter().take(32).collect::<Vec<_>>()})),
            "delivery.accept" => self.transaction(|eng| {
                let first = eng.state.outbox.first().ok_or_else(|| anyhow!("EMPTY_OUTBOX"))?;
                if first["msg_id"] != args["msg_id"] { bail!("OUTBOX_ORDER"); }
                if let Some(status) = eng.state.delivery.get_mut(first["msg_id"].as_str().unwrap()) {
                    if status == "queued" { *status = "relay_accepted".into(); }
                }
                eng.state.outbox.remove(0);
                Ok(json!({"accepted":true}))
            }),
            "delivery.receive" => {
                let id = args["msg_id"].as_str().filter(|s| !s.is_empty() && s.len() <= 128)
                    .ok_or_else(|| anyhow!("INVALID_MESSAGE_ID"))?.to_string();
                let digest = hex_lower(&sha256_bytes(&serde_json::to_vec(args)?));
                if let Some(old) = self.state.received.get(&id) {
                    if old != &digest { bail!("MESSAGE_ID_CONFLICT"); }
                    return Ok(json!({"duplicate":true,"msg_id":id}));
                }
                self.transaction(|eng| {
                    let opened = eng.open_olm_envelope(args)?;
                    let kind = opened["kind"].as_str().unwrap_or("");
                    if matches!(kind, "chat" | "file" | "letter") {
                        let receipt = eng.seal_olm_envelope("delivery_receipt", &id)?;
                        eng.state.outbox.push(receipt);
                    }
                    eng.state.received.insert(id.clone(), digest);
                    Ok(json!({"received":true,"msg_id":id,"kind":kind}))
                })
            }
            "message.seal" => {
                let kind = args.get("kind").and_then(|v| v.as_str()).unwrap_or("chat");
                let text = args.get("body").and_then(|v| v.as_str()).unwrap_or("");
                let att = args.get("attachment").cloned();
                self.seal_olm_envelope_with_attachment(kind, text, att)
            }
            "message.open" => self.transaction(|eng| eng.open_olm_envelope(args)),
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
                    reactions: BTreeMap::new(),
                    attachment_domain: None,
                    attachment: None,
                };
                self.state.messages.push(item.clone());
                self.persist()?;
                Ok(serde_json::to_value(item)?)
            }
            "message.edit" => {
                let msg_id = args.get("msg_id").and_then(|v| v.as_str()).unwrap_or("");
                let new_text = args
                    .get("new_text")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                if msg_id.is_empty() || new_text.is_empty() {
                    bail!("msg_id and non-empty new_text required");
                }
                let own_vid = self.state.v_id.clone();
                let msg = self
                    .state
                    .messages
                    .iter_mut()
                    .find(|m| m.msg_id == msg_id)
                    .ok_or_else(|| anyhow!("message not found: {msg_id}"))?;
                if msg.sender_vid != own_vid {
                    bail!("only your own sent message can be edited");
                }
                if msg.recalled {
                    bail!("recalled message cannot be edited");
                }
                msg.body = new_text.to_string();
                msg.edited = true;
                let out = serde_json::to_value(msg.clone())?;
                self.persist()?;
                Ok(out)
            }
            "message.recall" => {
                let msg_id = args.get("msg_id").and_then(|v| v.as_str()).unwrap_or("");
                if msg_id.is_empty() {
                    bail!("msg_id required");
                }
                let own_vid = self.state.v_id.clone();
                let msg = self
                    .state
                    .messages
                    .iter_mut()
                    .find(|m| m.msg_id == msg_id)
                    .ok_or_else(|| anyhow!("message not found: {msg_id}"))?;
                if msg.sender_vid != own_vid {
                    bail!("only your own sent message can be recalled");
                }
                msg.body.clear();
                msg.recalled = true;
                let out = json!({
                    "msg_id": msg_id,
                    "recalled": true,
                    "recall_boundary_note": "撤回无法删除对方此前已保存或截图的内容",
                });
                self.persist()?;
                Ok(out)
            }
            "message.favorite" => {
                let msg_id = args.get("msg_id").and_then(|v| v.as_str()).unwrap_or("");
                if msg_id.is_empty() {
                    bail!("msg_id required");
                }
                let favorited = args
                    .get("favorited")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let msg = self
                    .state
                    .messages
                    .iter_mut()
                    .find(|m| m.msg_id == msg_id)
                    .ok_or_else(|| anyhow!("message not found: {msg_id}"))?;
                msg.starred = favorited;
                let out = serde_json::to_value(msg.clone())?;
                self.persist()?;
                Ok(out)
            }
            "message.react" => {
                let msg_id = args.get("msg_id").and_then(|v| v.as_str()).unwrap_or("");
                let emoji = args
                    .get("emoji")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                if msg_id.is_empty() || emoji.is_empty() {
                    bail!("msg_id and emoji required");
                }
                let actor = self.state.v_id.clone();
                let msg = self
                    .state
                    .messages
                    .iter_mut()
                    .find(|m| m.msg_id == msg_id)
                    .ok_or_else(|| anyhow!("message not found: {msg_id}"))?;
                msg.reactions
                    .insert(actor, emoji.chars().take(12).collect());
                let out = serde_json::to_value(msg.clone())?;
                self.persist()?;
                Ok(out)
            }
            "message.delete_local" => {
                let msg_id = args.get("msg_id").and_then(|v| v.as_str()).unwrap_or("");
                if msg_id.is_empty() {
                    bail!("msg_id required");
                }
                let before = self.state.messages.len();
                self.state.messages.retain(|m| m.msg_id != msg_id);
                if self.state.messages.len() == before {
                    bail!("message not found: {msg_id}");
                }
                self.state.mirror.hidden.insert(msg_id.into());
                self.state.imported_media.remove(msg_id);
                self.persist()?;
                Ok(json!({
                    "deleted": true,
                    "msg_id": msg_id,
                    "scope": "local_device_only",
                }))
            }
            "attachment.encrypt" => self.encrypt_attachment(
                args.get("data_b64").and_then(|v| v.as_str()).unwrap_or(""),
            ),
            "attachment.decrypt" => self.decrypt_attachment(
                args.get("cipher_b64").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("file_key_b64").and_then(|v| v.as_str()).unwrap_or(""),
                args.get("sha256").and_then(|v| v.as_str()).unwrap_or(""),
            ),
            "carta.pair_register_request" => self.carta_pair_register_request(),
            "carta.fetch_auth" => self.carta_fetch_auth(),
            "carta.ack_request" => self.carta_ack_request(
                args.get("envelope_id").and_then(|v| v.as_str()).unwrap_or(""),
            ),
            "carta.delete_pair_request" => self.carta_delete_pair_request(),
            "letter.seal_carta_envelope" => {
                if args.get("cc").is_some() || args.get("bcc").is_some() {
                    bail!("V_MAIL_PRIVATE_ISOLATION: CC/BCC and multi-recipient forwarding are forbidden");
                }
                self.seal_carta_letter_envelope(
                    args.get("subject").and_then(|v| v.as_str()).unwrap_or("私人书信"),
                    args.get("body").and_then(|v| v.as_str()).unwrap_or(""),
                    args.get("attachments").cloned(),
                    args.get("deliver_at").and_then(|v| v.as_u64()),
                )
            }
            "letter.open_carta_envelope" => {
                let env_val = args.get("envelope").unwrap_or(&args);
                self.open_carta_letter_envelope(env_val)
            }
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
                    starred: args.get("star").and_then(|v| v.as_bool()).unwrap_or(false),
                    comments: Vec::new(),
                };
                self.state.memories.push(entry.clone());
                self.persist()?;
                Ok(serde_json::to_value(entry)?)
            }
            "memory.toggle_star" => {
                let entry_id = args.get("entry_id").and_then(|v| v.as_str()).unwrap_or("");
                if entry_id.is_empty() {
                    bail!("entry_id required");
                }
                let entry = self
                    .state
                    .memories
                    .iter_mut()
                    .find(|m| m.entry_id == entry_id)
                    .ok_or_else(|| anyhow!("memory not found: {entry_id}"))?;
                entry.starred = !entry.starred;
                let out = serde_json::to_value(entry.clone())?;
                self.persist()?;
                Ok(out)
            }
            "memory.comment" => {
                let entry_id = args.get("entry_id").and_then(|v| v.as_str()).unwrap_or("");
                let body = args
                    .get("body")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                if entry_id.is_empty() || body.is_empty() {
                    bail!("entry_id and non-empty body required");
                }
                let entry = self
                    .state
                    .memories
                    .iter_mut()
                    .find(|m| m.entry_id == entry_id)
                    .ok_or_else(|| anyhow!("memory not found: {entry_id}"))?;
                entry.comments.push(body.to_string());
                let out = serde_json::to_value(entry.clone())?;
                self.persist()?;
                Ok(out)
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
                if let Some(qh) = args.get("quiet_hours") {
                    if let Some(en) = qh.get("enabled").and_then(|v| v.as_bool()) {
                        self.state.quiet_hours.enabled = en;
                    }
                    if let Some(st) = qh.get("start").and_then(|v| v.as_str()) {
                        self.state.quiet_hours.start = st.chars().take(5).collect();
                    }
                    if let Some(ed) = qh.get("end").and_then(|v| v.as_str()) {
                        self.state.quiet_hours.end = ed.chars().take(5).collect();
                    }
                }
                self.persist()?;
                Ok(json!({
                    "quiet_mode": self.state.quiet_mode,
                    "read_receipts": self.state.read_receipts,
                    "theme": self.state.theme,
                    "quiet_hours": {
                        "enabled": self.state.quiet_hours.enabled,
                        "start": self.state.quiet_hours.start,
                        "end": self.state.quiet_hours.end,
                    },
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
            "mirror.post" => self.transaction(|eng| {
                let body = args["body"].as_str().unwrap_or("").trim();
                if body.is_empty() || body.len() > 65536 { bail!("INVALID_DEVICE_MESSAGE"); }
                let item = eng.invoke("message.local_send", &json!({"body":body}))?;
                let id = item["msg_id"].as_str().ok_or_else(|| anyhow!("MISSING_ID"))?;
                if let Some(file) = args.get("attachment") {
                    if file["mime_type"] != "application/vnd.aurum.parts-v1" ||
                       !(1..=104857600).contains(&file["size_bytes"].as_u64().unwrap_or(0)) {
                        bail!("INVALID_DEVICE_FILE");
                    }
                    let msg = eng.state.messages.last_mut().ok_or_else(||anyhow!("NO_MESSAGE"))?;
                    msg.attachment = Some(file.clone());
                    eng.state.imported_media.insert(id.into());
                }
                eng.state.delivery.insert(id.into(),"device".into());
                Ok(json!({"msg_id":id}))
            }),
            "mirror.version" => self.mirror_version(),
            "mirror.export" => self.mirror_export(args),
            "mirror.merge" => self.transaction(|eng| eng.mirror_merge(args)),
            "history.attachment" => {
                let id = args["msg_id"].as_str().ok_or_else(|| anyhow!("INVALID_ID"))?;
                if !self.state.imported_media.contains(id) { return Ok(json!({})); }
                let msg = self.state.messages.iter().find(|m| m.msg_id==id && !m.recalled)
                    .ok_or_else(|| anyhow!("ATTACHMENT_UNAVAILABLE"))?;
                Ok(json!({"attachment":msg.attachment}))
            }
            // Import documents only. Never replace this device's account, session or transport queue.
            "history.export" => {
                if !self.state.outbox.is_empty() { bail!("PENDING_DELIVERIES"); }
                let documents = json!({
                    "messages":self.state.messages, "letters":self.state.letters,
                    "memories":self.state.memories, "notes":self.state.notes,
                    "events":self.state.events, "todos":self.state.todos, "delivery":self.state.delivery,
                });
                crate::parity::seal_encrypted_backup(&serde_json::to_vec(&documents)?,
                    args["backup_passphrase"].as_str().unwrap_or(""))
            }
            "history.import" => self.transaction(|eng| {
                let dst = &mut eng.state;
                if dst.binding.is_some() || !dst.messages.is_empty() || !dst.outbox.is_empty() ||
                   !dst.letters.is_empty() || !dst.notes.is_empty() || !dst.memories.is_empty() ||
                   !dst.todos.is_empty() || !dst.events.is_empty() { bail!("EMPTY_VAULT_REQUIRED"); }
                let plain = crate::parity::open_encrypted_backup(
                    args["backup_b64"].as_str().unwrap_or(""), args["backup_passphrase"].as_str().unwrap_or(""))?;
                let old: History = serde_json::from_slice(&plain)?;
                if !old.outbox.is_empty() { bail!("PENDING_DELIVERIES"); }
                for m in &old.messages {
                    if m.attachment.is_some() && !m.recalled &&
                       old.delivery.get(&m.msg_id).map(String::as_str) != Some("cancelled") {
                        dst.imported_media.insert(m.msg_id.clone());
                    }
                }
                dst.messages = old.messages;
                dst.letters = old.letters;
                dst.notes = old.notes;
                dst.memories = old.memories;
                dst.events = old.events;
                dst.todos = old.todos;
                dst.delivery = old.delivery;
                Ok(json!({"messages":dst.messages.len(),"attachments":dst.imported_media.len()}))
            }),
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
