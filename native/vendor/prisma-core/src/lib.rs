//! Prisma Genesis 0.0.1.
//!
//! The byte format is available without std so a VOS EL0 program can use it.
//! File helpers stay behind the `std` feature. `test-not-vid` remains the
//! container adapter. `native-vid` only checks an Ed25519 possession proof.

#![cfg_attr(not(feature = "std"), no_std)]

extern crate alloc;

pub mod access;
#[cfg(feature = "std")]
pub mod container;
pub mod error;
pub mod identity;
pub mod vid;
pub mod object;
pub mod pbe;
pub mod portable;
pub mod seal;
pub mod witness;

pub use access::{Grant, ADMIN, APPEND, GRANT, READ, WRITE};
#[cfg(feature = "std")]
pub use container::{recover, recover_policy, write_atomic, Container, Inspection};
pub use error::{Error, Result};
pub use identity::{TestSubject, ADAPTER};
pub use vid::{VidKey, VidRegistry, NATIVE_ADAPTER};
pub use pbe::Value;
