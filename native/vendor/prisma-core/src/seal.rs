//! Partition sealing with RustCrypto primitives.
//!
//! XChaCha20-Poly1305 for data keys and payloads. HKDF-SHA256 splits the
//! Argon2id master key. HMAC-SHA256 covers the clear container body.
//! No cipher here is home-grown.

use alloc::vec::Vec;

use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hmac::{Hmac, Mac};
use hkdf::Hkdf;
use sha2::Sha256;

use crate::error::{Error, Result};

pub const SALT_LEN: usize = 16;
pub const NONCE_LEN: usize = 24;

/// Explicit test parameter. Unlocking it requires `OpenPolicy::allow_test_kdf`.
pub const KDF_TEST_ONLY: u16 = 1;
/// Argon2id 19 MiB, 2 iterations, parallelism 1. Host deployment candidate.
pub const KDF_DEPLOY_CANDIDATE: u16 = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OpenPolicy {
    pub allow_test_kdf: bool,
}

impl OpenPolicy {
    pub const DEPLOY: Self = Self { allow_test_kdf: false };
    pub const TEST: Self = Self { allow_test_kdf: true };
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KdfParams {
    pub id: u16,
    pub m_kib: u32,
    pub t: u32,
    pub p: u32,
}

pub fn kdf_params(id: u16) -> Result<KdfParams> {
    match id {
        KDF_TEST_ONLY => Ok(KdfParams { id, m_kib: 64, t: 2, p: 1 }),
        KDF_DEPLOY_CANDIDATE => Ok(KdfParams { id, m_kib: 19 * 1024, t: 2, p: 1 }),
        _ => Err(Error::Unsupported("kdf id")),
    }
}

type HmacSha256 = Hmac<Sha256>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Class {
    Public,
    Private,
    Restricted,
}

impl Class {
    pub fn as_str(self) -> &'static str {
        match self {
            Class::Public => "public",
            Class::Private => "private",
            Class::Restricted => "restricted",
        }
    }

    pub fn parse(text: &str) -> Result<Self> {
        match text {
            "public" => Ok(Class::Public),
            "private" => Ok(Class::Private),
            "restricted" => Ok(Class::Restricted),
            "sovereign" => Err(Error::Unsupported("L3 Sovereign is not implemented")),
            "sealed" => Err(Error::Unsupported("L4 Sealed is not implemented")),
            _ => Err(Error::Unsupported("unknown seal class")),
        }
    }

    pub fn encrypted(self) -> bool {
        !matches!(self, Class::Public)
    }
}

pub fn derive_master(password: &[u8], salt: &[u8], kdf_id: u16, policy: OpenPolicy) -> Result<[u8; 32]> {
    let spec = kdf_params(kdf_id)?;
    if spec.id == KDF_TEST_ONLY && !policy.allow_test_kdf {
        return Err(Error::Unsupported("TEST_ONLY kdf refused"));
    }
    if spec.m_kib > 64 * 1024 || spec.t > 8 || spec.p != 1 {
        return Err(Error::Unsupported("kdf resource limit"));
    }
    let params = Params::new(spec.m_kib, spec.t, spec.p, Some(32)).map_err(|_| Error::Crypto)?;
    let argon = Argon2::new(Algorithm::Argon2id, Version::V0x13, params);
    let mut out = [0u8; 32];
    argon
        .hash_password_into(password, salt, &mut out)
        .map_err(|_| Error::Crypto)?;
    Ok(out)
}

pub fn wipe(buf: &mut [u8]) {
    for byte in buf {
        unsafe { core::ptr::write_volatile(byte, 0) };
    }
}

fn expand(master: &[u8; 32], info: &[u8]) -> Result<[u8; 32]> {
    let hk = Hkdf::<Sha256>::new(None, master);
    let mut out = [0u8; 32];
    hk.expand(info, &mut out).map_err(|_| Error::Crypto)?;
    Ok(out)
}

pub fn random_from<const N: usize>(fill: &mut dyn FnMut(&mut [u8]) -> Result<()>) -> Result<[u8; N]> {
    let mut buf = [0u8; N];
    fill(&mut buf)?;
    Ok(buf)
}

#[cfg(feature = "std")]
pub fn random<const N: usize>() -> Result<[u8; N]> {
    random_from(&mut |buf| {
        getrandom::getrandom(buf).map_err(|_| Error::Random)?;
        Ok(())
    })
}

pub fn seal(key: &[u8; 32], nonce: &[u8; NONCE_LEN], aad: &[u8], plain: &[u8]) -> Result<Vec<u8>> {
    let cipher = XChaCha20Poly1305::new(key.into());
    let nonce = XNonce::from_slice(nonce);
    cipher
        .encrypt(nonce, Payload { msg: plain, aad })
        .map_err(|_| Error::Crypto)
}

pub fn open(key: &[u8; 32], nonce: &[u8; NONCE_LEN], aad: &[u8], cipher_text: &[u8]) -> Result<Vec<u8>> {
    let cipher = XChaCha20Poly1305::new(key.into());
    let nonce = XNonce::from_slice(nonce);
    cipher
        .decrypt(nonce, Payload { msg: cipher_text, aad })
        .map_err(|_| Error::Crypto)
}

pub fn wrap_key(master: &[u8; 32], partition: &str, nonce: &[u8; NONCE_LEN], data_key: &[u8; 32]) -> Result<Vec<u8>> {
    let kek = expand(master, b"prisma-wrap-v1")?;
    let mut aad = b"prisma-wrap-v1".to_vec();
    aad.extend_from_slice(partition.as_bytes());
    seal(&kek, nonce, &aad, data_key)
}

pub fn unwrap_key(master: &[u8; 32], partition: &str, nonce: &[u8; NONCE_LEN], wrapped: &[u8]) -> Result<[u8; 32]> {
    let kek = expand(master, b"prisma-wrap-v1")?;
    let mut aad = b"prisma-wrap-v1".to_vec();
    aad.extend_from_slice(partition.as_bytes());
    let plain = open(&kek, nonce, &aad, wrapped)?;
    if plain.len() != 32 {
        return Err(Error::Crypto);
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(&plain);
    Ok(key)
}

pub fn sign_wrap_key(master: &[u8; 32]) -> Result<[u8; 32]> {
    expand(master, b"prisma-sign-wrap-v1")
}

pub fn auth_key(master: &[u8; 32]) -> Result<[u8; 32]> {
    expand(master, b"prisma-auth-v1")
}

pub fn mac(master: &[u8; 32], body: &[u8]) -> Result<[u8; 32]> {
    let key = expand(master, b"prisma-mac-v1")?;
    let mut hmac = <HmacSha256 as Mac>::new_from_slice(&key).map_err(|_| Error::Crypto)?;
    hmac.update(body);
    let bytes = hmac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}

pub fn mac_key(key: &[u8; 32], body: &[u8]) -> Result<[u8; 32]> {
    let mut hmac = <HmacSha256 as Mac>::new_from_slice(key).map_err(|_| Error::Crypto)?;
    hmac.update(body);
    let bytes = hmac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}

pub fn check_mac_key(key: &[u8; 32], body: &[u8], tag: &[u8]) -> Result<()> {
    let mut hmac = <HmacSha256 as Mac>::new_from_slice(key).map_err(|_| Error::Crypto)?;
    hmac.update(body);
    hmac.verify_slice(tag).map_err(|_| Error::Integrity)?;
    Ok(())
}

pub fn check_mac(master: &[u8; 32], body: &[u8], tag: &[u8]) -> Result<()> {
    let key = expand(master, b"prisma-mac-v1")?;
    let mut hmac = <HmacSha256 as Mac>::new_from_slice(&key).map_err(|_| Error::Crypto)?;
    hmac.update(body);
    hmac.verify_slice(tag).map_err(|_| Error::Integrity)?;
    Ok(())
}
