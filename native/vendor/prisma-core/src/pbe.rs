//! Prisma Binary Encoding, version 1.
//!
//! Little-endian. Unsigned and zigzag integers use minimal unsigned LEB128.
//! Maps are text-keyed, strictly increasing by raw UTF-8 bytes, and reject
//! duplicates. Decoding rejects non-canonical input instead of repairing it.

use alloc::string::String;
use alloc::vec::Vec;

use crate::error::{Error, Result};

pub const MAX_DEPTH: usize = 32;
pub const MAX_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_ITEMS: usize = 100_000;

const TAG_NULL: u8 = 0;
const TAG_BOOL: u8 = 1;
const TAG_INT: u8 = 2;
const TAG_UINT: u8 = 3;
const TAG_TEXT: u8 = 4;
const TAG_BYTES: u8 = 5;
const TAG_ARRAY: u8 = 6;
const TAG_MAP: u8 = 7;
const TAG_REF: u8 = 8;
const TAG_TIME: u8 = 9;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Value {
    Null,
    Bool(bool),
    Int(i64),
    Uint(u64),
    Text(String),
    Bytes(Vec<u8>),
    Array(Vec<Value>),
    /// Canonical maps keep keys sorted by raw UTF-8 bytes.
    Map(Vec<(String, Value)>),
    Reference([u8; 16]),
    /// Unix time in milliseconds.
    Timestamp(i64),
}

pub fn encode(value: &Value) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    encode_into(value, &mut out, 0)?;
    if out.len() > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    Ok(out)
}

pub fn decode_exact(input: &[u8]) -> Result<Value> {
    let (value, used) = decode_at(input, 0, 0)?;
    if used != input.len() {
        return Err(Error::Trailing);
    }
    Ok(value)
}

fn encode_into(value: &Value, out: &mut Vec<u8>, depth: usize) -> Result<()> {
    if depth > MAX_DEPTH {
        return Err(Error::Depth);
    }
    if out.len() > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    match value {
        Value::Null => out.push(TAG_NULL),
        Value::Bool(v) => {
            out.push(TAG_BOOL);
            out.push(u8::from(*v));
        }
        Value::Int(v) => {
            out.push(TAG_INT);
            encode_uleb(zigzag(*v), out)?;
        }
        Value::Uint(v) => {
            out.push(TAG_UINT);
            encode_uleb(*v, out)?;
        }
        Value::Text(v) => {
            out.push(TAG_TEXT);
            encode_uleb(v.len() as u64, out)?;
            out.extend_from_slice(v.as_bytes());
        }
        Value::Bytes(v) => {
            out.push(TAG_BYTES);
            encode_uleb(v.len() as u64, out)?;
            out.extend_from_slice(v);
        }
        Value::Array(items) => {
            if items.len() > MAX_ITEMS {
                return Err(Error::TooLarge);
            }
            out.push(TAG_ARRAY);
            encode_uleb(items.len() as u64, out)?;
            for item in items {
                encode_into(item, out, depth + 1)?;
            }
        }
        Value::Map(entries) => {
            if entries.len() > MAX_ITEMS {
                return Err(Error::TooLarge);
            }
            let mut keys: Vec<&str> = entries.iter().map(|(k, _)| k.as_str()).collect();
            let before = keys.clone();
            keys.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
            keys.dedup();
            if keys.len() != entries.len() {
                return Err(Error::DuplicateKey);
            }
            if keys.iter().map(|k| *k).collect::<Vec<_>>() != before {
                return Err(Error::UnsortedMap);
            }
            out.push(TAG_MAP);
            encode_uleb(entries.len() as u64, out)?;
            for (k, v) in entries {
                encode_uleb(k.len() as u64, out)?;
                out.extend_from_slice(k.as_bytes());
                encode_into(v, out, depth + 1)?;
            }
        }
        Value::Reference(id) => {
            out.push(TAG_REF);
            out.extend_from_slice(id);
        }
        Value::Timestamp(ms) => {
            out.push(TAG_TIME);
            out.extend_from_slice(&ms.to_le_bytes());
        }
    }
    if out.len() > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    Ok(())
}

fn decode_at(input: &[u8], mut i: usize, depth: usize) -> Result<(Value, usize)> {
    if depth > MAX_DEPTH {
        return Err(Error::Depth);
    }
    if i >= input.len() {
        return Err(Error::Truncated);
    }
    let tag = input[i];
    i += 1;
    let value = match tag {
        TAG_NULL => Value::Null,
        TAG_BOOL => {
            let b = take(input, &mut i, 1)?[0];
            match b {
                0 => Value::Bool(false),
                1 => Value::Bool(true),
                _ => return Err(Error::BadBool),
            }
        }
        TAG_INT => Value::Int(unzigzag(decode_uleb(input, &mut i)?)),
        TAG_UINT => Value::Uint(decode_uleb(input, &mut i)?),
        TAG_TEXT => {
            let n = expect_len(decode_uleb(input, &mut i)?)?;
            let bytes = take(input, &mut i, n)?.to_vec();
            let text = String::from_utf8(bytes).map_err(|_| Error::BadUtf8)?;
            Value::Text(text)
        }
        TAG_BYTES => {
            let n = expect_len(decode_uleb(input, &mut i)?)?;
            Value::Bytes(take(input, &mut i, n)?.to_vec())
        }
        TAG_ARRAY => {
            let n = expect_items(decode_uleb(input, &mut i)?)?;
            let mut items = Vec::with_capacity(n);
            for _ in 0..n {
                let (item, next) = decode_at(input, i, depth + 1)?;
                i = next;
                items.push(item);
            }
            Value::Array(items)
        }
        TAG_MAP => {
            let n = expect_items(decode_uleb(input, &mut i)?)?;
            let mut entries = Vec::with_capacity(n);
            let mut prev: Option<Vec<u8>> = None;
            for _ in 0..n {
                let kn = expect_len(decode_uleb(input, &mut i)?)?;
                let key_bytes = take(input, &mut i, kn)?.to_vec();
                if let Some(p) = &prev {
                    if key_bytes.as_slice() <= p.as_slice() {
                        if key_bytes == *p {
                            return Err(Error::DuplicateKey);
                        }
                        return Err(Error::UnsortedMap);
                    }
                }
                prev = Some(key_bytes.clone());
                let key = String::from_utf8(key_bytes).map_err(|_| Error::BadUtf8)?;
                let (item, next) = decode_at(input, i, depth + 1)?;
                i = next;
                entries.push((key, item));
            }
            Value::Map(entries)
        }
        TAG_REF => {
            let mut id = [0u8; 16];
            id.copy_from_slice(take(input, &mut i, 16)?);
            Value::Reference(id)
        }
        TAG_TIME => {
            let mut buf = [0u8; 8];
            buf.copy_from_slice(take(input, &mut i, 8)?);
            Value::Timestamp(i64::from_le_bytes(buf))
        }
        other => return Err(Error::UnknownType(other)),
    };
    Ok((value, i))
}

fn take<'a>(input: &'a [u8], i: &mut usize, n: usize) -> Result<&'a [u8]> {
    let end = i.checked_add(n).ok_or(Error::Overflow)?;
    if end > input.len() || end > MAX_BYTES {
        return Err(if end > input.len() { Error::Truncated } else { Error::TooLarge });
    }
    let slice = &input[*i..end];
    *i = end;
    Ok(slice)
}

fn expect_len(n: u64) -> Result<usize> {
    if n > MAX_BYTES as u64 {
        return Err(Error::TooLarge);
    }
    Ok(n as usize)
}

fn expect_items(n: u64) -> Result<usize> {
    if n > MAX_ITEMS as u64 {
        return Err(Error::TooLarge);
    }
    Ok(n as usize)
}

fn encode_uleb(mut n: u64, out: &mut Vec<u8>) -> Result<()> {
    loop {
        let mut byte = (n & 0x7f) as u8;
        n >>= 7;
        if n != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if n == 0 {
            break;
        }
    }
    Ok(())
}

fn decode_uleb(input: &[u8], i: &mut usize) -> Result<u64> {
    let mut result = 0u64;
    let mut shift = 0;
    let start = *i;
    loop {
        if *i >= input.len() {
            return Err(Error::Truncated);
        }
        if *i - start >= 10 {
            return Err(Error::Overflow);
        }
        let byte = input[*i];
        *i += 1;
        let piece = (byte & 0x7f) as u64;
        if shift == 63 && piece > 1 {
            return Err(Error::Overflow);
        }
        result |= piece << shift;
        if byte & 0x80 == 0 {
            if byte == 0 && *i - start > 1 {
                return Err(Error::NonMinimal);
            }
            return Ok(result);
        }
        shift += 7;
        if shift > 63 {
            return Err(Error::Overflow);
        }
    }
}

fn zigzag(n: i64) -> u64 {
    ((n << 1) ^ (n >> 63)) as u64
}

fn unzigzag(n: u64) -> i64 {
    ((n >> 1) as i64) ^ -((n & 1) as i64)
}

/// Build a canonical map. Insertion order does not matter. Duplicate keys fail.
pub fn map(entries: Vec<(impl Into<String>, Value)>) -> Result<Value> {
    let mut pairs: Vec<(String, Value)> = entries.into_iter().map(|(k, v)| (k.into(), v)).collect();
    pairs.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    for window in pairs.windows(2) {
        if window[0].0 == window[1].0 {
            return Err(Error::DuplicateKey);
        }
    }
    Ok(Value::Map(pairs))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn null_bool_and_uint_are_canonical() {
        assert_eq!(encode(&Value::Null).unwrap(), vec![0x00]);
        assert_eq!(encode(&Value::Bool(true)).unwrap(), vec![0x01, 0x01]);
        assert_eq!(encode(&Value::Uint(300)).unwrap(), vec![0x03, 0xac, 0x02]);
    }

    #[test]
    fn map_order_does_not_change_bytes() {
        let a = map(vec![
            ("b", Value::Uint(1)),
            ("a", Value::Uint(2)),
        ])
        .unwrap();
        let b = map(vec![
            ("a", Value::Uint(2)),
            ("b", Value::Uint(1)),
        ])
        .unwrap();
        assert_eq!(encode(&a).unwrap(), encode(&b).unwrap());
    }

    #[test]
    fn rejects_duplicate_unsorted_unknown_and_deep_input() {
        assert_eq!(map(vec![("a", Value::Null), ("a", Value::Null)]), Err(Error::DuplicateKey));
        let unsorted = vec![0x07, 0x02, 0x01, b'b', 0x00, 0x01, b'a', 0x00];
        assert_eq!(decode_exact(&unsorted), Err(Error::UnsortedMap));
        assert!(matches!(decode_exact(&[0x7f]), Err(Error::UnknownType(0x7f))));
        let mut deep = vec![0x00];
        for _ in 0..33 {
            let mut wrapped = vec![TAG_ARRAY, 0x01];
            wrapped.extend_from_slice(&deep);
            deep = wrapped;
        }
        assert_eq!(decode_exact(&deep), Err(Error::Depth));
        assert_eq!(decode_exact(&[0x03, 0x80, 0x00]), Err(Error::NonMinimal));
        assert_eq!(decode_exact(&[0x04, 0x01, 0xff]), Err(Error::BadUtf8));
        assert_eq!(decode_exact(&[0x00, 0x00]), Err(Error::Trailing));
    }
}
