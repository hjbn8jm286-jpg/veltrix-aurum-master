use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use sha2::{Digest, Sha256};

use crate::error::Result;
use crate::pbe::{self, Value};

pub const ID_LEN: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Record {
    pub id: [u8; 16],
    pub revision: [u8; 32],
    pub parent: Option<[u8; 32]>,
    pub object_type: String,
    pub content_hash: [u8; 32],
    pub name: String,
    /// `raw` bytes round-trip. `value` is canonical PBE.
    pub kind: String,
    pub body: Vec<u8>,
}

pub fn content_hash(bytes: &[u8]) -> [u8; 32] {
    let dig = Sha256::digest(bytes);
    let mut out = [0u8; 32];
    out.copy_from_slice(&dig);
    out
}

pub fn revision_id(id: &[u8; 16], parent: Option<&[u8; 32]>, hash: &[u8; 32], n: u64) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(id);
    match parent {
        Some(p) => hasher.update(p),
        None => hasher.update([0u8; 32]),
    }
    hasher.update(hash);
    hasher.update(n.to_le_bytes());
    let dig = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&dig);
    out
}

#[cfg(feature = "std")]
pub fn random_id() -> Result<[u8; 16]> {
    let mut id = [0u8; 16];
    getrandom::getrandom(&mut id).map_err(|_| crate::error::Error::Random)?;
    Ok(id)
}

impl Record {
    pub fn to_value(&self) -> Result<Value> {
        pbe::map(vec![
            ("body", Value::Bytes(self.body.clone())),
            ("hash", Value::Bytes(self.content_hash.to_vec())),
            ("id", Value::Bytes(self.id.to_vec())),
            ("kind", Value::Text(self.kind.clone())),
            ("name", Value::Text(self.name.clone())),
            (
                "parent",
                match self.parent {
                    Some(p) => Value::Bytes(p.to_vec()),
                    None => Value::Null,
                },
            ),
            ("rev", Value::Bytes(self.revision.to_vec())),
            ("type", Value::Text(self.object_type.clone())),
        ])
    }

    pub fn from_value(value: &Value) -> Result<Self> {
        let map = match value {
            Value::Map(entries) => entries,
            _ => return Err(crate::error::Error::BadLength),
        };
        let get = |key: &str| map.iter().find(|(k, _)| k == key).map(|(_, v)| v);
        let id = bytes16(get("id"))?;
        let revision = bytes32(get("rev"))?;
        let parent = match get("parent") {
            Some(Value::Null) | None => None,
            Some(Value::Bytes(b)) if b.len() == 32 => {
                let mut a = [0u8; 32];
                a.copy_from_slice(b);
                Some(a)
            }
            _ => return Err(crate::error::Error::BadLength),
        };
        Ok(Self {
            id,
            revision,
            parent,
            object_type: text(get("type"))?,
            content_hash: bytes32(get("hash"))?,
            name: text(get("name"))?,
            kind: text(get("kind"))?,
            body: match get("body") {
                Some(Value::Bytes(b)) => b.clone(),
                _ => return Err(crate::error::Error::BadLength),
            },
        })
    }
}

fn text(value: Option<&Value>) -> Result<String> {
    match value {
        Some(Value::Text(s)) => Ok(s.clone()),
        _ => Err(crate::error::Error::BadLength),
    }
}

fn bytes16(value: Option<&Value>) -> Result<[u8; 16]> {
    match value {
        Some(Value::Bytes(b)) if b.len() == 16 => {
            let mut a = [0u8; 16];
            a.copy_from_slice(b);
            Ok(a)
        }
        _ => Err(crate::error::Error::BadLength),
    }
}

fn bytes32(value: Option<&Value>) -> Result<[u8; 32]> {
    match value {
        Some(Value::Bytes(b)) if b.len() == 32 => {
            let mut a = [0u8; 32];
            a.copy_from_slice(b);
            Ok(a)
        }
        _ => Err(crate::error::Error::BadLength),
    }
}
