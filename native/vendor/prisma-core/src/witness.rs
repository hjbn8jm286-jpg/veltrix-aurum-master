//! Authorization witness shared by `Container` and `portable`.
//!
//! The record is an HMAC over the container id, generation, and revocations.
//! It lives beside the container. Replacing both files together is not detected.

use alloc::string::String;
use alloc::vec::Vec;

use crate::access::Grant;
use crate::error::{Error, Result};
use crate::seal;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Revocation {
    pub subject: String,
    pub partition: String,
    pub rights: u32,
}

pub fn encode(
    master: &[u8; 32],
    container_id: &[u8; 16],
    generation: u64,
    revocations: &[Revocation],
) -> Result<Vec<u8>> {
    let mut key = seal::auth_key(master)?;
    let mut body = Vec::new();
    body.extend_from_slice(b"PRAU");
    body.extend_from_slice(&1u16.to_le_bytes());
    body.extend_from_slice(container_id);
    body.extend_from_slice(&generation.to_le_bytes());
    body.extend_from_slice(&(revocations.len() as u32).to_le_bytes());
    for rev in revocations {
        push_str(&mut body, &rev.subject)?;
        push_str(&mut body, &rev.partition)?;
        body.extend_from_slice(&rev.rights.to_le_bytes());
    }
    let tag = seal::mac_key(&key, &body)?;
    seal::wipe(&mut key);
    body.extend_from_slice(&tag);
    Ok(body)
}

pub fn decode(bytes: &[u8], master: &[u8; 32], container_id: &[u8; 16]) -> Result<(u64, Vec<Revocation>)> {
    if bytes.len() < 4 + 2 + 16 + 8 + 4 + 32 || &bytes[0..4] != b"PRAU" {
        return Err(Error::Integrity);
    }
    let mut key = seal::auth_key(master)?;
    let (body, tag) = bytes.split_at(bytes.len() - 32);
    let checked = seal::check_mac_key(&key, body, tag);
    seal::wipe(&mut key);
    checked?;
    if &body[6..22] != container_id {
        return Err(Error::Integrity);
    }
    let generation = u64::from_le_bytes(body[22..30].try_into().unwrap());
    let count = u32::from_le_bytes(body[30..34].try_into().unwrap()) as usize;
    let mut cursor = 34;
    let mut revocations = Vec::new();
    for _ in 0..count {
        let (subject, next) = take_str(body, cursor)?;
        let (partition, next) = take_str(body, next)?;
        if next + 4 > body.len() {
            return Err(Error::Truncated);
        }
        let rights = u32::from_le_bytes(body[next..next + 4].try_into().unwrap());
        cursor = next + 4;
        revocations.push(Revocation { subject, partition, rights });
    }
    Ok((generation, revocations))
}

pub fn restrict(grants: &mut [Grant], revocations: &[Revocation]) {
    for rev in revocations {
        if let Some(grant) = grants
            .iter_mut()
            .find(|grant| grant.subject == rev.subject && grant.partition == rev.partition)
        {
            if grant.rights & crate::access::ADMIN == 0 {
                grant.rights &= !rev.rights;
            }
        }
    }
}

fn push_str(out: &mut Vec<u8>, value: &str) -> Result<()> {
    if value.len() > 64 {
        return Err(Error::BadLength);
    }
    out.push(value.len() as u8);
    out.extend_from_slice(value.as_bytes());
    Ok(())
}

fn take_str(bytes: &[u8], at: usize) -> Result<(String, usize)> {
    if at >= bytes.len() {
        return Err(Error::Truncated);
    }
    let len = bytes[at] as usize;
    let start = at + 1;
    let end = start + len;
    if end > bytes.len() {
        return Err(Error::Truncated);
    }
    let text = core::str::from_utf8(&bytes[start..end]).map_err(|_| Error::BadUtf8)?;
    Ok((String::from(text), end))
}
