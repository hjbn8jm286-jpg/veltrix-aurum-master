//! Credential checks for Prisma.
//!
//! This stores public keys and verifies an Ed25519 signature. It does not
//! replace `test-not-vid`, and it is not the kernel `sysinfo` probe.

use alloc::string::String;
use alloc::vec::Vec;

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use sha2::{Digest, Sha256};

use crate::access::{self, Grant};
use crate::error::{Error, Result};
use crate::seal;

pub const NATIVE_ADAPTER: &str = "native-vid";

pub struct VidKey {
    secret: [u8; 32],
}

impl Drop for VidKey {
    fn drop(&mut self) {
        seal::wipe(&mut self.secret);
    }
}

impl VidKey {
    #[cfg(feature = "std")]
    pub fn generate() -> Result<Self> {
        Ok(Self {
            secret: seal::random::<32>()?,
        })
    }

    pub fn public_key(&self) -> [u8; 32] {
        let key = SigningKey::from_bytes(&self.secret);
        key.verifying_key().to_bytes()
    }

    pub fn from_seed(secret: [u8; 32]) -> Self {
        Self { secret }
    }

    pub fn sign(
        &self,
        container: &[u8; 16],
        challenge: &[u8; 16],
        auth_generation: u64,
        partition: &str,
        action: &str,
        subject: &str,
        not_after: u64,
    ) -> Result<[u8; 64]> {
        let message = statement(
            container,
            challenge,
            auth_generation,
            partition,
            action,
            subject,
            not_after,
        )?;
        let key = SigningKey::from_bytes(&self.secret);
        Ok(key.sign(&message).to_bytes())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Entry {
    id: [u8; 16],
    public_key: [u8; 32],
    subject: String,
    revoked: bool,
}

#[derive(Clone, Debug, Default)]
pub struct VidRegistry {
    entries: Vec<Entry>,
}

impl VidRegistry {
    pub fn enroll(&mut self, public_key: &[u8; 32], subject: &str) -> Result<[u8; 16]> {
        check_label(subject)?;
        let id = identity_id(public_key);
        if self.entries.iter().any(|entry| entry.id == id) {
            return Err(Error::Conflict);
        }
        self.entries.push(Entry {
            id,
            public_key: *public_key,
            subject: subject.into(),
            revoked: false,
        });
        Ok(id)
    }

    pub fn revoke(&mut self, id: &[u8; 16]) -> Result<()> {
        let entry = self.entries.iter_mut().find(|entry| entry.id == *id).ok_or(Error::NotFound)?;
        entry.revoked = true;
        Ok(())
    }

    pub fn authorize(
        &self,
        grants: &[Grant],
        id: &[u8; 16],
        signature: &[u8; 64],
        container: &[u8; 16],
        challenge: &[u8; 16],
        auth_generation: u64,
        partition: &str,
        action: &str,
        not_after: u64,
        need: u32,
    ) -> Result<()> {
        check_label(partition)?;
        check_label(action)?;
        if not_after < auth_generation {
            return Err(Error::Identity);
        }
        let entry = self.entries.iter().find(|entry| entry.id == *id).ok_or(Error::NotFound)?;
        if entry.revoked {
            return Err(Error::Identity);
        }
        let message = statement(
            container,
            challenge,
            auth_generation,
            partition,
            action,
            &entry.subject,
            not_after,
        )?;
        let key = VerifyingKey::from_bytes(&entry.public_key).map_err(|_| Error::Identity)?;
        let signature = Signature::from_bytes(signature);
        key.verify(&message, &signature).map_err(|_| Error::Identity)?;
        access::require(grants, &entry.subject, partition, need)
    }

    pub fn export_public(&self) -> Vec<u8> {
        let mut out = Vec::new();
        for entry in &self.entries {
            out.extend_from_slice(&entry.id);
            out.extend_from_slice(&entry.public_key);
            out.push(u8::from(entry.revoked));
            let name = entry.subject.as_bytes();
            out.extend_from_slice(&(name.len() as u32).to_le_bytes());
            out.extend_from_slice(name);
        }
        out
    }
}

pub fn identity_id(public_key: &[u8; 32]) -> [u8; 16] {
    let mut hasher = Sha256::new();
    hasher.update(b"VELTRIX-VID-ID-V1");
    hasher.update(public_key);
    let digest = hasher.finalize();
    let mut id = [0u8; 16];
    id.copy_from_slice(&digest[..16]);
    id
}

fn statement(
    container: &[u8; 16],
    challenge: &[u8; 16],
    auth_generation: u64,
    partition: &str,
    action: &str,
    subject: &str,
    not_after: u64,
) -> Result<Vec<u8>> {
    check_label(partition)?;
    check_label(action)?;
    check_label(subject)?;
    let mut out = Vec::new();
    out.extend_from_slice(b"VELTRIX-VID-POP-V2");
    out.extend_from_slice(NATIVE_ADAPTER.as_bytes());
    out.extend_from_slice(container);
    out.extend_from_slice(challenge);
    out.extend_from_slice(&auth_generation.to_le_bytes());
    out.extend_from_slice(&not_after.to_le_bytes());
    push_label(&mut out, partition);
    push_label(&mut out, action);
    push_label(&mut out, subject);
    Ok(out)
}

fn check_label(value: &str) -> Result<()> {
    if value.is_empty() || value.len() > 64 || value.bytes().any(|byte| byte < 0x20) {
        Err(Error::BadLength)
    } else {
        Ok(())
    }
}

fn push_label(out: &mut Vec<u8>, value: &str) {
    let bytes = value.as_bytes();
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
}
