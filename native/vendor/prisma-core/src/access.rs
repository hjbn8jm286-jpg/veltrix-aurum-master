use alloc::string::{String, ToString};
use alloc::vec::Vec;

use crate::error::{Error, Result};

pub const READ: u32 = 1;
pub const APPEND: u32 = 2;
pub const WRITE: u32 = 4;
pub const GRANT: u32 = 8;
pub const ADMIN: u32 = 16;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Grant {
    pub subject: String,
    pub partition: String,
    pub rights: u32,
}

pub fn normalize(rights: u32) -> u32 {
    if rights & ADMIN != 0 {
        READ | APPEND | WRITE | GRANT | ADMIN
    } else {
        rights & (READ | APPEND | WRITE | GRANT | ADMIN)
    }
}

pub fn allows(rights: u32, need: u32) -> bool {
    let held = normalize(rights);
    held & need == need
}

pub fn require(grants: &[Grant], subject: &str, partition: &str, need: u32) -> Result<()> {
    let rights = grants
        .iter()
        .find(|g| g.subject == subject && g.partition == partition)
        .map(|g| g.rights)
        .unwrap_or(0);
    if allows(rights, need) {
        Ok(())
    } else {
        Err(Error::Denied)
    }
}

/// GRANT may add only rights the grantor already holds, and cannot invent ADMIN.
pub fn grant_to(
    grants: &mut Vec<Grant>,
    grantor: &str,
    subject: &str,
    partition: &str,
    add: u32,
) -> Result<()> {
    require(grants, grantor, partition, GRANT)?;
    let held = grants
        .iter()
        .find(|g| g.subject == grantor && g.partition == partition)
        .map(|g| normalize(g.rights))
        .unwrap_or(0);
    let add = add & (READ | APPEND | WRITE | GRANT);
    if held & add != add {
        return Err(Error::Denied);
    }
    if let Some(existing) = grants
        .iter_mut()
        .find(|g| g.subject == subject && g.partition == partition)
    {
        existing.rights = normalize(existing.rights | add);
    } else {
        grants.push(Grant {
            subject: subject.to_string(),
            partition: partition.to_string(),
            rights: add,
        });
    }
    Ok(())
}

pub fn revoke_from(grants: &mut [Grant], grantor: &str, subject: &str, partition: &str, remove: u32) -> Result<()> {
    require(grants, grantor, partition, GRANT)?;
    let Some(existing) = grants.iter_mut().find(|g| g.subject == subject && g.partition == partition) else {
        return Err(Error::NotFound);
    };
    if existing.rights & ADMIN != 0 {
        return Err(Error::Denied);
    }
    existing.rights &= !remove;
    Ok(())
}
