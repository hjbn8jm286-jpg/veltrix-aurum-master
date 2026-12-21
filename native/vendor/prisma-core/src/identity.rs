//! Isolated test identity. This is not Native V-ID.

use alloc::string::String;

pub const ADAPTER: &str = "test-not-vid";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TestSubject {
    pub name: String,
}

impl TestSubject {
    pub fn new(name: impl Into<String>) -> Self {
        Self { name: name.into() }
    }
}
