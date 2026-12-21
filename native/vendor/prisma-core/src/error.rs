use alloc::string::String;
use core::fmt;

/// Recoverable Prisma failure. Library paths do not panic on hostile input.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    Truncated,
    NonMinimal,
    Overflow,
    BadUtf8,
    BadBool,
    BadLength,
    UnknownType(u8),
    Depth,
    TooLarge,
    DuplicateKey,
    UnsortedMap,
    Trailing,
    Unsupported(&'static str),
    Denied,
    NotFound,
    Conflict,
    Integrity,
    Crypto,
    DiskFull,
    Io(String),
    Random,
    Identity,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Truncated => write!(f, "truncated input"),
            Error::NonMinimal => write!(f, "non-minimal integer encoding"),
            Error::Overflow => write!(f, "integer overflow"),
            Error::BadUtf8 => write!(f, "text is not utf-8"),
            Error::BadBool => write!(f, "boolean byte is not 0 or 1"),
            Error::BadLength => write!(f, "length does not match the value"),
            Error::UnknownType(t) => write!(f, "unknown type tag {t}"),
            Error::Depth => write!(f, "nesting exceeds the limit"),
            Error::TooLarge => write!(f, "object exceeds the size limit"),
            Error::DuplicateKey => write!(f, "map contains a duplicate key"),
            Error::UnsortedMap => write!(f, "map keys are not in canonical order"),
            Error::Trailing => write!(f, "trailing bytes after the value"),
            Error::Unsupported(what) => write!(f, "unsupported: {what}"),
            Error::Denied => write!(f, "permission denied"),
            Error::NotFound => write!(f, "object not found"),
            Error::Conflict => write!(f, "stale generation"),
            Error::Integrity => write!(f, "integrity check failed"),
            Error::Crypto => write!(f, "decryption or key unwrap failed"),
            Error::DiskFull => write!(f, "write budget exhausted"),
            Error::Io(msg) => write!(f, "io: {msg}"),
            Error::Random => write!(f, "random source failed"),
            Error::Identity => write!(f, "identity proof rejected"),
        }
    }
}

pub type Result<T> = core::result::Result<T, Error>;
