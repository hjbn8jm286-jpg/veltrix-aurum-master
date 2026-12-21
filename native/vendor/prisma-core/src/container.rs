//! Single-file Prisma container.
//!
//! Public partition bytes sit in the clear. Private and restricted partitions
//! each have their own random data key, wrapped by the Argon2id master key.
//! `inspect` can show public records without a password and reports integrity
//! as unchecked. `verify` requires the password.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use sha2::{Digest, Sha256};

use crate::access::{self, Grant, ADMIN};
use crate::error::{Error, Result};
use crate::identity::{TestSubject, ADAPTER};
use crate::object::{self, Record};
use crate::pbe::{self, Value};
use crate::seal::{self, Class, NONCE_LEN};

const MAGIC: &[u8; 4] = b"PRSM";
const VERSION: u16 = 1;

#[derive(Clone, Debug)]
struct Partition {
    class: Class,
    data_key: Option<[u8; 32]>,
    wrap_nonce: [u8; NONCE_LEN],
    records: Vec<Record>,
}

#[derive(Clone, Debug)]
struct Revocation {
    subject: String,
    partition: String,
    rights: u32,
}

pub struct Container {
    path: PathBuf,
    master: [u8; 32],
    salt: [u8; 16],
    generation: u64,
    loaded_generation: u64,
    signing: SigningKey,
    partitions: BTreeMap<String, Partition>,
    grants: Vec<Grant>,
    kdf_id: u16,
    container_id: [u8; 16],
    auth_generation: u64,
    revocations: Vec<Revocation>,
    /// 1 keeps the historical signing-key wrap. 2 uses a separate derived key.
    key_schedule: u8,
    auth_trusted: bool,
    adapter: String,
}

impl Drop for Container {
    fn drop(&mut self) {
        seal::wipe(&mut self.master);
        for part in self.partitions.values_mut() {
            if let Some(key) = part.data_key.as_mut() {
                seal::wipe(key);
            }
            for record in &mut part.records {
                seal::wipe(&mut record.body);
            }
        }
    }
}

#[derive(Clone, Debug)]
pub struct Inspection {
    pub integrity_checked: bool,
    pub generation: u64,
    pub adapter: String,
    pub public_names: Vec<String>,
}

impl Container {
    pub fn create(path: &Path, password: &[u8]) -> Result<Self> {
        Self::create_kdf(path, password, seal::KDF_DEPLOY_CANDIDATE)
    }

    pub fn create_kdf(path: &Path, password: &[u8], kdf_id: u16) -> Result<Self> {
        if kdf_id == seal::KDF_TEST_ONLY {
            return Err(Error::Unsupported("TEST_ONLY kdf refused"));
        }
        Self::create_kdf_policy(path, password, kdf_id, seal::OpenPolicy::DEPLOY)
    }

    pub fn create_kdf_policy(
        path: &Path,
        password: &[u8],
        kdf_id: u16,
        policy: seal::OpenPolicy,
    ) -> Result<Self> {
        let _ = seal::kdf_params(kdf_id)?;
        let salt = seal::random::<16>()?;
        let master = seal::derive_master(password, &salt, kdf_id, policy)?;
        let mut secret = [0u8; 32];
        getrandom::getrandom(&mut secret).map_err(|_| Error::Random)?;
        let signing = SigningKey::from_bytes(&secret);
        seal::wipe(&mut secret);
        let mut partitions = BTreeMap::new();
        for (id, class) in [
            ("public", Class::Public),
            ("private", Class::Private),
            ("restricted", Class::Restricted),
        ] {
            let data_key = if class.encrypted() {
                Some(seal::random::<32>()?)
            } else {
                None
            };
            partitions.insert(
                id.to_string(),
                Partition {
                    class,
                    data_key,
                    wrap_nonce: seal::random::<NONCE_LEN>()?,
                    records: Vec::new(),
                },
            );
        }
        let grants = ["public", "private", "restricted"]
            .into_iter()
            .map(|partition| Grant {
                subject: "owner".into(),
                partition: partition.into(),
                rights: ADMIN,
            })
            .collect();
        let mut container = Self {
            path: path.to_path_buf(),
            master,
            salt,
            generation: 0,
            loaded_generation: 0,
            signing,
            partitions,
            grants,
            kdf_id,
            container_id: seal::random()?,
            auth_generation: 1,
            revocations: Vec::new(),
            key_schedule: 2,
            auth_trusted: true,
            adapter: ADAPTER.into(),
        };
        container.generation = 1;
        container.write_file(None, false)?;
        container.loaded_generation = 1;
        Ok(container)
    }

    pub fn open(path: &Path, password: &[u8]) -> Result<Self> {
        Self::load(path, password, true, seal::OpenPolicy::DEPLOY)
    }

    pub fn open_policy(path: &Path, password: &[u8], policy: seal::OpenPolicy) -> Result<Self> {
        Self::load(path, password, true, policy)
    }

    pub fn inspect(path: &Path) -> Result<Inspection> {
        let bytes = fs::read(path).map_err(|e| Error::Io(e.to_string()))?;
        let body = split(&bytes)?.2;
        let value = pbe::decode_exact(body)?;
        let generation = uint_field(&value, "generation")?;
        let adapter = text_field(&value, "adapter")?;
        let mut public_names = Vec::new();
        if let Some(part) = partition_value(&value, "public") {
            if part.class == Class::Public {
                for record in decode_records(&part.payload)? {
                    public_names.push(record.name);
                }
            }
        }
        Ok(Inspection {
            integrity_checked: false,
            generation,
            adapter,
            public_names,
        })
    }

    pub fn verify(&self) -> Result<()> {
        let bytes = fs::read(&self.path).map_err(|e| Error::Io(e.to_string()))?;
        check_file(&bytes, &self.master)?;
        Ok(())
    }

    pub fn import_raw(
        &mut self,
        subject: &TestSubject,
        partition: &str,
        name: &str,
        bytes: &[u8],
    ) -> Result<[u8; 16]> {
        self.require_current_auth()?;
        access::require(&self.grants, &subject.name, partition, access::WRITE)?;
        let id = self.put(partition, None, name, bytes, false)?;
        self.write_file(None, false)?;
        Ok(id)
    }

    pub fn append_raw(
        &mut self,
        subject: &TestSubject,
        partition: &str,
        id: [u8; 16],
        bytes: &[u8],
    ) -> Result<[u8; 32]> {
        self.require_current_auth()?;
        access::require(&self.grants, &subject.name, partition, access::APPEND)?;
        let name = self.latest(partition, id)?.name;
        self.put(partition, Some(id), &name, bytes, true)?;
        let revision = self.latest(partition, id)?.revision;
        self.write_file(None, false)?;
        Ok(revision)
    }

    pub fn update_raw(
        &mut self,
        subject: &TestSubject,
        partition: &str,
        id: [u8; 16],
        name: &str,
        bytes: &[u8],
    ) -> Result<[u8; 32]> {
        self.require_current_auth()?;
        access::require(&self.grants, &subject.name, partition, access::WRITE)?;
        self.put(partition, Some(id), name, bytes, true)?;
        let revision = self.latest(partition, id)?.revision;
        self.write_file(None, false)?;
        Ok(revision)
    }

    pub fn read(
        &self,
        subject: &TestSubject,
        partition: &str,
        id: [u8; 16],
    ) -> Result<Vec<u8>> {
        self.require_current_auth()?;
        access::require(&self.grants, &subject.name, partition, access::READ)?;
        let record = self.latest(partition, id)?;
        if object::content_hash(&record.body) != record.content_hash {
            return Err(Error::Integrity);
        }
        Ok(record.body)
    }

    pub fn grant(
        &mut self,
        grantor: &TestSubject,
        subject: &str,
        partition: &str,
        rights: u32,
    ) -> Result<()> {
        if subject.is_empty() || subject.len() > 64 {
            return Err(Error::Identity);
        }
        self.require_current_auth()?;
        access::grant_to(&mut self.grants, &grantor.name, subject, partition, rights)?;
        self.auth_generation = self.auth_generation.saturating_add(1);
        self.write_file(None, false)
    }

    pub fn revoke(
        &mut self,
        grantor: &TestSubject,
        subject: &str,
        partition: &str,
        rights: u32,
    ) -> Result<()> {
        self.require_current_auth()?;
        access::revoke_from(&mut self.grants, &grantor.name, subject, partition, rights)?;
        self.revocations.push(Revocation {
            subject: subject.to_string(),
            partition: partition.to_string(),
            rights,
        });
        self.auth_generation = self.auth_generation.saturating_add(1);
        self.write_file(None, false)
    }

    pub fn save_with_budget(&mut self, budget: usize) -> Result<()> {
        self.require_current_auth()?;
        self.write_file(Some(budget), false)
    }

    pub fn save(&mut self) -> Result<()> {
        self.require_current_auth()?;
        self.write_file(None, false)
    }

    pub fn read_named(&self, subject: &TestSubject, partition: &str, name: &str) -> Result<Vec<u8>> {
        self.require_current_auth()?;
        access::require(&self.grants, &subject.name, partition, access::READ)?;
        let record = self
            .partitions
            .get(partition)
            .ok_or(Error::NotFound)?
            .records
            .iter()
            .rev()
            .find(|record| record.name == name)
            .ok_or(Error::NotFound)?;
        if object::content_hash(&record.body) != record.content_hash {
            return Err(Error::Integrity);
        }
        Ok(record.body.clone())
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn container_id(&self) -> [u8; 16] {
        self.container_id
    }

    pub fn auth_generation(&self) -> u64 {
        self.auth_generation
    }

    pub fn read_vid(
        &self,
        registry: &crate::vid::VidRegistry,
        key_id: &[u8; 16],
        signature: &[u8; 64],
        challenge: &[u8; 16],
        partition: &str,
        object: [u8; 16],
        not_after: u64,
    ) -> Result<Vec<u8>> {
        self.require_current_auth()?;
        registry.authorize(
            &self.grants,
            key_id,
            signature,
            &self.container_id,
            challenge,
            self.auth_generation,
            partition,
            "read",
            not_after,
            access::READ,
        )?;
        let record = self.latest(partition, object)?;
        if object::content_hash(&record.body) != record.content_hash {
            return Err(Error::Integrity);
        }
        Ok(record.body)
    }

    fn put(
        &mut self,
        partition: &str,
        existing: Option<[u8; 16]>,
        name: &str,
        bytes: &[u8],
        link_parent: bool,
    ) -> Result<[u8; 16]> {
        if bytes.len() > pbe::MAX_BYTES {
            return Err(Error::TooLarge);
        }
        if name.is_empty() || name.len() > 256 || name.contains('/') || name.contains('\0') {
            return Err(Error::BadLength);
        }
        let part = self.partitions.get_mut(partition).ok_or(Error::NotFound)?;
        let (id, parent, n) = if let Some(id) = existing {
            let previous = latest_in(&part.records, id).ok_or(Error::NotFound)?.clone();
            let n = part.records.iter().filter(|r| r.id == id).count() as u64;
            let parent = if link_parent { Some(previous.revision) } else { None };
            (id, parent, n)
        } else {
            (object::random_id()?, None, 0)
        };
        let hash = object::content_hash(bytes);
        let revision = object::revision_id(&id, parent.as_ref(), &hash, n);
        part.records.push(Record {
            id,
            revision,
            parent,
            object_type: "file.raw".into(),
            content_hash: hash,
            name: name.into(),
            kind: "raw".into(),
            body: bytes.to_vec(),
        });
        Ok(id)
    }

    fn latest(&self, partition: &str, id: [u8; 16]) -> Result<Record> {
        let part = self.partitions.get(partition).ok_or(Error::NotFound)?;
        latest_in(&part.records, id).cloned().ok_or(Error::NotFound)
    }

    fn require_current_auth(&self) -> Result<()> {
        if self.key_schedule >= 2 && !self.auth_trusted {
            Err(Error::Denied)
        } else {
            Ok(())
        }
    }

    fn write_file(&mut self, budget: Option<usize>, replace_corrupt: bool) -> Result<()> {
        if self.path.exists() {
            let bytes = fs::read(&self.path).map_err(|e| Error::Io(e.to_string()))?;
            match authenticated_generation(&bytes, &self.master) {
                Ok(generation) if generation != self.loaded_generation => return Err(Error::Conflict),
                Ok(_) => {}
                Err(_) if replace_corrupt => {}
                Err(err) => return Err(err),
            }
        }
        let auth_file = auth_path(&self.path);
        if self.key_schedule >= 2 && (self.path.exists() || auth_file.exists()) {
            match read_auth(&auth_file, &self.master, &self.container_id) {
                Ok(state) if state.generation > self.auth_generation => return Err(Error::Denied),
                Ok(state) => apply_revocations(&mut self.grants, &state.revocations),
                Err(_) => return Err(Error::Denied),
            }
        }
        self.generation = self.generation.max(1);
        if self.loaded_generation != 0 {
            self.generation = self.loaded_generation + 1;
        }
        let body = self.encode_body()?;
        let sig = self.signing.sign(&signed_message(self.kdf_id, &self.salt, &body)).to_bytes();
        let mut signed = Vec::new();
        push_frame(&mut signed, self.kdf_id, &self.salt, &body, &sig);
        let tag = seal::mac(&self.master, &signed)?;
        signed.extend_from_slice(&tag);
        write_atomic(&self.path, &signed, budget)?;
        self.loaded_generation = self.generation;
        if self.key_schedule >= 2 {
            write_auth(self)?;
        }
        Ok(())
    }

    fn encode_body(&self) -> Result<Vec<u8>> {
        let mut parts = Vec::new();
        for (id, part) in &self.partitions {
            let records = encode_records(&part.records)?;
            let (wrap_nonce, wrapped, data_nonce, payload) = if part.class.encrypted() {
                let key = part.data_key.ok_or(Error::Crypto)?;
                let data_nonce = seal::random::<NONCE_LEN>()?;
                let payload = seal::seal(
                    &key,
                    &data_nonce,
                    &data_aad(id, part.class, self.generation),
                    &records,
                )?;
                let wrapped = seal::wrap_key(&self.master, id, &part.wrap_nonce, &key)?;
                (part.wrap_nonce.to_vec(), wrapped, data_nonce.to_vec(), payload)
            } else {
                (Vec::new(), Vec::new(), Vec::new(), records)
            };
            parts.push(pbe::map(vec![
                ("class", Value::Text(part.class.as_str().into())),
                ("data_nonce", Value::Bytes(data_nonce)),
                ("id", Value::Text(id.clone())),
                ("payload", Value::Bytes(payload)),
                ("wrap_nonce", Value::Bytes(wrap_nonce)),
                ("wrapped_key", Value::Bytes(wrapped)),
            ])?);
        }
        let mut grants = Vec::new();
        for grant in &self.grants {
            grants.push(pbe::map(vec![
                ("partition", Value::Text(grant.partition.clone())),
                ("rights", Value::Uint(u64::from(grant.rights))),
                ("subject", Value::Text(grant.subject.clone())),
            ])?);
        }
        let sign_nonce = seal::random::<NONCE_LEN>()?;
        let wrapping = if self.key_schedule >= 2 {
            seal::sign_wrap_key(&self.master)?
        } else {
            self.master
        };
        let sign_wrapped = seal::seal(&wrapping, &sign_nonce, b"prisma-sign-v1", &self.signing.to_bytes())?;
        let mut revocations = Vec::new();
        for rev in &self.revocations {
            revocations.push(pbe::map(vec![
                ("partition", Value::Text(rev.partition.clone())),
                ("rights", Value::Uint(u64::from(rev.rights))),
                ("subject", Value::Text(rev.subject.clone())),
            ])?);
        }
        let value = pbe::map(vec![
            ("adapter", Value::Text(self.adapter.clone())),
            ("auth_generation", Value::Uint(self.auth_generation)),
            ("container_id", Value::Bytes(self.container_id.to_vec())),
            ("generation", Value::Uint(self.generation)),
            ("grants", Value::Array(grants)),
            ("key_schedule", Value::Uint(u64::from(self.key_schedule))),
            ("partitions", Value::Array(parts)),
            ("revocations", Value::Array(revocations)),
            ("sign_nonce", Value::Bytes(sign_nonce.to_vec())),
            ("sign_pub", Value::Bytes(self.signing.verifying_key().to_bytes().to_vec())),
            ("sign_wrap", Value::Text(if self.key_schedule >= 2 { "purpose-v1" } else { "legacy" }.into())),
            ("sign_wrapped", Value::Bytes(sign_wrapped)),
        ])?;
        pbe::encode(&value)
    }

    fn load(path: &Path, password: &[u8], check: bool, policy: seal::OpenPolicy) -> Result<Self> {
        let bytes = fs::read(path).map_err(|e| Error::Io(e.to_string()))?;
        let (kdf_id, salt, body, mac_ok_prefix) = split(&bytes)?;
        let master = seal::derive_master(password, &salt, kdf_id, policy)?;
        if check {
            check_mac_bytes(&bytes, &master)?;
        }
        let value = pbe::decode_exact(body)?;
        let adapter = text_field(&value, "adapter")?;
        if adapter != ADAPTER && adapter != crate::vid::NATIVE_ADAPTER {
            return Err(Error::Identity);
        }
        let generation = uint_field(&value, "generation")?;
        let key_schedule = optional_uint(&value, "key_schedule")?.unwrap_or(1) as u8;
        let auth_generation = optional_uint(&value, "auth_generation")?.unwrap_or(generation);
        let container_id = optional_id(&value, "container_id")?;
        let signing = unwrap_signing(&master, &value, key_schedule)?;
        let mut partitions = BTreeMap::new();
        let Value::Array(part_values) = field(&value, "partitions")? else {
            return Err(Error::BadLength);
        };
        for part_value in part_values {
            let parsed = parse_partition(part_value)?;
            let _records = if parsed.class.encrypted() {
                let key = seal::unwrap_key(&master, &parsed.id, &parsed.wrap_nonce, &parsed.wrapped_key)?;
                let plain = seal::open(
                    &key,
                    &parsed.data_nonce,
                    &data_aad(&parsed.id, parsed.class, generation),
                    &parsed.payload,
                )?;
                let records = decode_records(&plain)?;
                partitions.insert(
                    parsed.id,
                    Partition {
                        class: parsed.class,
                        data_key: Some(key),
                        wrap_nonce: parsed.wrap_nonce,
                        records,
                    },
                );
            } else {
                let records = decode_records(&parsed.payload)?;
                partitions.insert(
                    parsed.id,
                    Partition {
                        class: parsed.class,
                        data_key: None,
                        wrap_nonce: [0u8; NONCE_LEN],
                        records,
                    },
                );
            };
        }
        let mut grants = Vec::new();
        let Value::Array(grant_values) = field(&value, "grants")? else {
            return Err(Error::BadLength);
        };
        for grant_value in grant_values {
            grants.push(Grant {
                subject: text_field(grant_value, "subject")?,
                partition: text_field(grant_value, "partition")?,
                rights: u32::try_from(uint_field(grant_value, "rights")?).map_err(|_| Error::Overflow)?,
            });
        }
        let mut revocations = Vec::new();
        if let Some(Value::Array(items)) = optional_field(&value, "revocations") {
            for item in items {
                revocations.push(Revocation {
                    subject: text_field(item, "subject")?,
                    partition: text_field(item, "partition")?,
                    rights: u32::try_from(uint_field(item, "rights")?).map_err(|_| Error::Overflow)?,
                });
            }
        }
        apply_revocations(&mut grants, &revocations);
        let (auth_generation, auth_trusted, revocations) = if key_schedule >= 2 {
            match read_auth(&auth_path(path), &master, &container_id) {
                Ok(state) => {
                    let mut merged = revocations;
                    merged.extend(state.revocations);
                    apply_revocations(&mut grants, &merged);
                    (auth_generation.max(state.generation), true, merged)
                }
                Err(_) => (auth_generation, false, revocations),
            }
        } else {
            (auth_generation, true, revocations)
        };
        let pub_bytes = bytes_field(&value, "sign_pub")?;
        if pub_bytes.as_slice() != signing.verifying_key().as_bytes() {
            return Err(Error::Integrity);
        }
        let _ = mac_ok_prefix;
        verify_signature(kdf_id, &salt, body, &bytes, &signing.verifying_key())?;
        Ok(Self {
            path: path.to_path_buf(),
            master,
            salt,
            generation,
            loaded_generation: generation,
            signing,
            partitions,
            grants,
            kdf_id,
            container_id,
            auth_generation,
            revocations,
            key_schedule,
            auth_trusted,
            adapter,
        })
    }
}

pub fn recover(path: &Path, password: &[u8]) -> Result<()> {
    recover_policy(path, password, seal::OpenPolicy::DEPLOY)
}

pub fn recover_policy(path: &Path, password: &[u8], policy: seal::OpenPolicy) -> Result<()> {
    let bytes = fs::read(path).map_err(|e| Error::Io(e.to_string()))?;
    if password_opens(&bytes, password, policy) {
        return Ok(());
    }
    let bak = backup_path(path);
    let previous = fs::read(&bak).map_err(|_| Error::NotFound)?;
    if !password_opens(&previous, password, policy) {
        return Err(Error::Integrity);
    }
    let stage = path.with_extension("stage");
    write_atomic(&stage, &previous, None)?;
    let loaded = Container::load(&stage, password, true, policy);
    let _ = fs::remove_file(auth_path(&stage));
    let _ = fs::remove_file(&stage);
    let mut loaded = loaded?;
    if loaded.key_schedule >= 2 {
        match read_auth(&auth_path(path), &loaded.master, &loaded.container_id) {
            Ok(state) => {
                loaded.revocations.extend(state.revocations);
                apply_revocations(&mut loaded.grants, &loaded.revocations);
                loaded.auth_generation = loaded.auth_generation.max(state.generation);
                loaded.auth_trusted = true;
            }
            Err(_) => return Err(Error::Denied),
        }
    }
    loaded.path = path.to_path_buf();
    loaded.write_file(None, true)?;
    Ok(())
}

pub fn write_atomic(path: &Path, bytes: &[u8], budget: Option<usize>) -> Result<()> {
    if let Some(limit) = budget {
        if bytes.len() > limit {
            return Err(Error::DiskFull);
        }
    }
    let tmp = temp_path(path);
    {
        let mut file = File::create(&tmp).map_err(|e| Error::Io(e.to_string()))?;
        file.write_all(bytes).map_err(|e| Error::Io(e.to_string()))?;
        file.sync_all().map_err(|e| Error::Io(e.to_string()))?;
    }
    if path.exists() {
        let bak = backup_path(path);
        let _ = fs::remove_file(&bak);
        fs::rename(path, &bak).map_err(|e| Error::Io(e.to_string()))?;
    }
    fs::rename(&tmp, path).map_err(|e| Error::Io(e.to_string()))?;
    Ok(())
}

fn password_opens(bytes: &[u8], password: &[u8], policy: seal::OpenPolicy) -> bool {
    let Ok((kdf_id, salt, _, _)) = split(bytes) else {
        return false;
    };
    let Ok(master) = seal::derive_master(password, &salt, kdf_id, policy) else {
        return false;
    };
    check_mac_bytes(bytes, &master).is_ok()
}

fn check_file(bytes: &[u8], master: &[u8; 32]) -> Result<()> {
    check_mac_bytes(bytes, master)
}

fn check_mac_bytes(bytes: &[u8], master: &[u8; 32]) -> Result<()> {
    if bytes.len() < 4 + 2 + 2 + 16 + 4 + 64 + 32 {
        return Err(Error::Truncated);
    }
    let (body, tag) = bytes.split_at(bytes.len() - 32);
    seal::check_mac(master, body, tag)
}

fn split(bytes: &[u8]) -> Result<(u16, [u8; 16], &[u8], &[u8])> {
    if bytes.len() < 4 + 2 + 2 + 16 + 4 + 64 + 32 || &bytes[0..4] != MAGIC {
        return Err(Error::BadLength);
    }
    let version = u16::from_le_bytes([bytes[4], bytes[5]]);
    if version != VERSION {
        return Err(Error::Unsupported("container version"));
    }
    let kdf_id = u16::from_le_bytes([bytes[6], bytes[7]]);
    let mut salt = [0u8; 16];
    salt.copy_from_slice(&bytes[8..24]);
    let body_len = u32::from_le_bytes(bytes[24..28].try_into().unwrap()) as usize;
    let body_end = 28 + body_len;
    let sig_end = body_end + 64;
    if sig_end + 32 != bytes.len() {
        return Err(Error::BadLength);
    }
    Ok((kdf_id, salt, &bytes[28..body_end], &bytes[..sig_end]))
}

fn authenticated_generation(bytes: &[u8], master: &[u8; 32]) -> Result<u64> {
    check_mac_bytes(bytes, master)?;
    let body = split(bytes)?.2;
    uint_field(&pbe::decode_exact(body)?, "generation")
}

fn push_frame(out: &mut Vec<u8>, kdf_id: u16, salt: &[u8; 16], body: &[u8], sig: &[u8; 64]) {
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&kdf_id.to_le_bytes());
    out.extend_from_slice(salt);
    out.extend_from_slice(&(body.len() as u32).to_le_bytes());
    out.extend_from_slice(body);
    out.extend_from_slice(sig);
}

fn signed_message(kdf_id: u16, salt: &[u8; 16], body: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(MAGIC);
    hasher.update(VERSION.to_le_bytes());
    hasher.update(kdf_id.to_le_bytes());
    hasher.update(salt);
    hasher.update(body);
    let dig = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&dig);
    out
}

fn verify_signature(kdf_id: u16, salt: &[u8; 16], body: &[u8], file: &[u8], key: &VerifyingKey) -> Result<()> {
    let (_, _, _, signed_prefix) = split(file)?;
    let sig_bytes = &signed_prefix[signed_prefix.len() - 64..];
    let mut sig = [0u8; 64];
    sig.copy_from_slice(sig_bytes);
    let signature = Signature::from_bytes(&sig);
    key.verify(&signed_message(kdf_id, salt, body), &signature)
        .map_err(|_| Error::Integrity)
}

fn unwrap_signing(master: &[u8; 32], value: &Value, key_schedule: u8) -> Result<SigningKey> {
    let nonce = bytes_n::<NONCE_LEN>(&bytes_field(value, "sign_nonce")?)?;
    let wrapped = bytes_field(value, "sign_wrapped")?;
    let key = if key_schedule >= 2 {
        seal::sign_wrap_key(master)?
    } else {
        *master
    };
    let secret = seal::open(&key, &nonce, b"prisma-sign-v1", &wrapped)?;
    if secret.len() != 32 {
        return Err(Error::Crypto);
    }
    let mut raw = [0u8; 32];
    raw.copy_from_slice(&secret);
    let mut secret = secret;
    seal::wipe(&mut secret);
    let key = SigningKey::from_bytes(&raw);
    seal::wipe(&mut raw);
    Ok(key)
}

struct ParsedPart {
    id: String,
    class: Class,
    wrap_nonce: [u8; NONCE_LEN],
    wrapped_key: Vec<u8>,
    data_nonce: [u8; NONCE_LEN],
    payload: Vec<u8>,
}

fn parse_partition(value: &Value) -> Result<ParsedPart> {
    let id = text_field(value, "id")?;
    let class = Class::parse(&text_field(value, "class")?)?;
    let wrap_raw = bytes_field(value, "wrap_nonce")?;
    let data_raw = bytes_field(value, "data_nonce")?;
    let wrap_nonce = if class.encrypted() {
        bytes_n::<NONCE_LEN>(&wrap_raw)?
    } else {
        [0u8; NONCE_LEN]
    };
    let data_nonce = if class.encrypted() {
        bytes_n::<NONCE_LEN>(&data_raw)?
    } else {
        [0u8; NONCE_LEN]
    };
    Ok(ParsedPart {
        id,
        class,
        wrap_nonce,
        wrapped_key: bytes_field(value, "wrapped_key")?,
        data_nonce,
        payload: bytes_field(value, "payload")?,
    })
}

fn partition_value(root: &Value, id: &str) -> Option<ParsedPart> {
    let Value::Array(parts) = field(root, "partitions").ok()? else {
        return None;
    };
    for part in parts {
        if let Ok(parsed) = parse_partition(part) {
            if parsed.id == id {
                return Some(parsed);
            }
        }
    }
    None
}

fn encode_records(records: &[Record]) -> Result<Vec<u8>> {
    let mut values = Vec::new();
    for record in records {
        values.push(record.to_value()?);
    }
    pbe::encode(&Value::Array(values))
}

fn decode_records(bytes: &[u8]) -> Result<Vec<Record>> {
    let value = pbe::decode_exact(bytes)?;
    let Value::Array(items) = value else {
        return Err(Error::BadLength);
    };
    let mut records = Vec::new();
    for item in &items {
        let record = Record::from_value(item)?;
        if object::content_hash(&record.body) != record.content_hash {
            return Err(Error::Integrity);
        }
        records.push(record);
    }
    Ok(records)
}

fn latest_in(records: &[Record], id: [u8; 16]) -> Option<&Record> {
    records.iter().rev().find(|r| r.id == id)
}

fn data_aad(partition: &str, class: Class, generation: u64) -> Vec<u8> {
    let mut out = b"prisma-data-v1".to_vec();
    out.extend_from_slice(partition.as_bytes());
    out.push(0);
    out.extend_from_slice(class.as_str().as_bytes());
    out.extend_from_slice(&generation.to_le_bytes());
    out
}

fn field<'a>(value: &'a Value, key: &str) -> Result<&'a Value> {
    let Value::Map(entries) = value else {
        return Err(Error::BadLength);
    };
    entries
        .iter()
        .find(|(k, _)| k == key)
        .map(|(_, v)| v)
        .ok_or(Error::NotFound)
}

fn text_field(value: &Value, key: &str) -> Result<String> {
    match field(value, key)? {
        Value::Text(s) => Ok(s.clone()),
        _ => Err(Error::BadLength),
    }
}

fn uint_field(value: &Value, key: &str) -> Result<u64> {
    match field(value, key)? {
        Value::Uint(n) => Ok(*n),
        _ => Err(Error::BadLength),
    }
}

fn bytes_field(value: &Value, key: &str) -> Result<Vec<u8>> {
    match field(value, key)? {
        Value::Bytes(b) => Ok(b.clone()),
        _ => Err(Error::BadLength),
    }
}

fn bytes_n<const N: usize>(bytes: &[u8]) -> Result<[u8; N]> {
    if bytes.len() != N {
        return Err(Error::BadLength);
    }
    let mut out = [0u8; N];
    out.copy_from_slice(bytes);
    Ok(out)
}

fn temp_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(".tmp");
    PathBuf::from(os)
}

fn backup_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(".bak");
    PathBuf::from(os)
}

fn auth_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(".auth");
    PathBuf::from(os)
}

struct AuthState {
    generation: u64,
    revocations: Vec<Revocation>,
}

fn optional_field<'a>(value: &'a Value, key: &str) -> Option<&'a Value> {
    let Value::Map(entries) = value else {
        return None;
    };
    entries.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

fn optional_uint(value: &Value, key: &str) -> Result<Option<u64>> {
    match optional_field(value, key) {
        None => Ok(None),
        Some(Value::Uint(n)) => Ok(Some(*n)),
        Some(_) => Err(Error::BadLength),
    }
}

fn optional_id(value: &Value, key: &str) -> Result<[u8; 16]> {
    match optional_field(value, key) {
        None => Ok([0u8; 16]),
        Some(Value::Bytes(bytes)) => bytes_n(bytes),
        Some(_) => Err(Error::BadLength),
    }
}

fn apply_revocations(grants: &mut [Grant], revocations: &[Revocation]) {
    for rev in revocations {
        if let Some(grant) = grants
            .iter_mut()
            .find(|grant| grant.subject == rev.subject && grant.partition == rev.partition)
        {
            if grant.rights & ADMIN == 0 {
                grant.rights &= !rev.rights;
            }
        }
    }
}

fn write_auth(container: &Container) -> Result<()> {
    let revocations: Vec<crate::witness::Revocation> = container
        .revocations
        .iter()
        .map(|rev| crate::witness::Revocation {
            subject: rev.subject.clone(),
            partition: rev.partition.clone(),
            rights: rev.rights,
        })
        .collect();
    let bytes = crate::witness::encode(
        &container.master,
        &container.container_id,
        container.auth_generation,
        &revocations,
    )?;
    fs::write(auth_path(&container.path), bytes).map_err(|err| Error::Io(err.to_string()))
}

fn read_auth(path: &Path, master: &[u8; 32], container_id: &[u8; 16]) -> Result<AuthState> {
    let bytes = fs::read(path).map_err(|_| Error::NotFound)?;
    let (generation, revocations) = crate::witness::decode(&bytes, master, container_id)?;
    Ok(AuthState {
        generation,
        revocations: revocations
            .into_iter()
            .map(|rev| Revocation {
                subject: rev.subject,
                partition: rev.partition,
                rights: rev.rights,
            })
            .collect(),
    })
}
