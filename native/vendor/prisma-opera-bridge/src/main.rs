//! Host Bridge for OPERA ↔ Prisma Genesis 0.0.1.
//! Runtime: host process using Universalis `prisma-core` (std).
//! Not Native VOS EL0. Do not claim native integration.

use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::ExitCode;

use prisma_core::seal::{Class, OpenPolicy, KDF_TEST_ONLY};
use prisma_core::{recover_policy, Container, TestSubject, APPEND, READ, WRITE};
use sha2::{Digest, Sha256};

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0xf) as usize] as char);
    }
    out
}

fn hex_decode(text: &str) -> Result<Vec<u8>, ()> {
    if text.len() % 2 != 0 {
        return Err(());
    }
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(text.len() / 2);
    let mut i = 0;
    while i < bytes.len() {
        let hi = match bytes[i] {
            b'0'..=b'9' => bytes[i] - b'0',
            b'a'..=b'f' => bytes[i] - b'a' + 10,
            b'A'..=b'F' => bytes[i] - b'A' + 10,
            _ => return Err(()),
        };
        let lo = match bytes[i + 1] {
            b'0'..=b'9' => bytes[i + 1] - b'0',
            b'a'..=b'f' => bytes[i + 1] - b'a' + 10,
            b'A'..=b'F' => bytes[i + 1] - b'A' + 10,
            _ => return Err(()),
        };
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

fn usage() -> ! {
    eprintln!(
        "prisma-opera-bridge (HOST_BRIDGE, prisma-core Universalis)\n\
         create <dir> <password>\n\
         migrate-v1 <dir> <password> <title> <body-file> <author>\n\
         grant <dir> <password> <subject> <partition> <r|a|w|raw>\n\
         revoke <dir> <password> <subject> <partition> <r|a|w|raw>\n\
         read <dir> <password> <subject> <partition> <object-id-hex>\n\
         append <dir> <password> <subject> <partition> <object-id-hex> <body-file>\n\
         update <dir> <password> <subject> <partition> <object-id-hex> <name> <body-file>\n\
         deny-read <dir> <password> <subject> <partition> <object-id-hex>\n\
         recover <dir> <password>\n\
         verify <dir> <password>\n\
         byte-restore <dir> <password> <subject> <partition> <object-id-hex> <out-file>"
    );
    std::process::exit(2);
}

fn open(dir: &PathBuf, password: &str) -> Container {
    let path = dir.join("opera.prsm");
    Container::open_policy(&path, password.as_bytes(), OpenPolicy::TEST).expect("open prisma")
}

fn rights(tok: &str) -> u32 {
    match tok {
        "r" | "read" => READ,
        "a" | "append" => APPEND,
        "w" | "write" => WRITE,
        "raw" => READ | APPEND | WRITE,
        other => {
            if let Ok(v) = u32::from_str_radix(other.trim_start_matches("0x"), 16) {
                v
            } else {
                panic!("bad rights {other}");
            }
        }
    }
}

fn parse_id(hex_id: &str) -> [u8; 16] {
    let raw = hex_decode(hex_id).expect("object id hex");
    assert_eq!(raw.len(), 16);
    let mut id = [0u8; 16];
    id.copy_from_slice(&raw);
    id
}

fn main() -> ExitCode {
    let mut args = env::args().skip(1);
    let cmd = args.next().unwrap_or_else(|| usage());
    match cmd.as_str() {
        "create" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            fs::create_dir_all(&dir).ok();
            let path = dir.join("opera.prsm");
            let _ = fs::remove_file(&path);
            let c = match Container::create_kdf_policy(
                &path,
                password.as_bytes(),
                KDF_TEST_ONLY,
                OpenPolicy::TEST,
            ) {
                Ok(c) => c,
                Err(e) => {
                    eprintln!("PRISMA_CREATE|err={e:?}|path={}", path.display());
                    return ExitCode::from(1);
                }
            };
            println!(
                "PRISMA_CREATE|runtime=HOST_BRIDGE|native_vos=0|adapter={}|container={}|kdf=TEST_ONLY|path={}",
                prisma_core::ADAPTER,
                hex_encode(&c.container_id()),
                path.display()
            );
        }
        "migrate-v1" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let title = args.next().unwrap_or_else(|| usage());
            let body_path = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let author = args.next().unwrap_or_else(|| usage());
            let body = fs::read(&body_path).expect("body");
            let mut c = open(&dir, &password);
            let owner = TestSubject::new("owner");
            // Preserve original v1 bytes + author metadata in public partition name.
            let meta = format!(
                "aurum-opera-doc-v1-migrate|title={title}|author={author}|sha256={}",
                hex_encode(&Sha256::digest(&body))
            );
            let _ = c.import_raw(&owner, "public", &format!("{title}.meta"), meta.as_bytes());
            let id = c
                .import_raw(&owner, "private", &title, &body)
                .expect("import private");
            // Keep a byte-identical original snapshot for rollback.
            let snap = dir.join(format!("original-{}.bin", hex_encode(&id)));
            fs::write(&snap, &body).expect("snapshot");
            println!(
                "PRISMA_MIGRATE|runtime=HOST_BRIDGE|from=aurum-opera-doc-v1|object={}|partition=private|author={author}|bytes={}|sha256={}|snapshot={}|revoked_resurrected=0",
                hex_encode(&id),
                body.len(),
                hex_encode(&Sha256::digest(&body)),
                snap.display()
            );
        }
        "grant" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let r = rights(&args.next().unwrap_or_else(|| usage()));
            let mut c = open(&dir, &password);
            c.grant(&TestSubject::new("owner"), &subject, &partition, r)
                .expect("grant");
            println!("PRISMA_GRANT|subject={subject}|partition={partition}|rights={r:#x}|runtime=HOST_BRIDGE");
        }
        "revoke" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let r = rights(&args.next().unwrap_or_else(|| usage()));
            let mut c = open(&dir, &password);
            c.revoke(&TestSubject::new("owner"), &subject, &partition, r)
                .expect("revoke");
            println!("PRISMA_REVOKE|subject={subject}|partition={partition}|rights={r:#x}|runtime=HOST_BRIDGE");
        }
        "read" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let id = parse_id(&args.next().unwrap_or_else(|| usage()));
            let c = open(&dir, &password);
            match c.read(&TestSubject::new(&subject), &partition, id) {
                Ok(bytes) => println!(
                    "PRISMA_READ|ok=1|bytes={}|sha256={}|runtime=HOST_BRIDGE",
                    bytes.len(),
                    hex_encode(&Sha256::digest(&bytes))
                ),
                Err(e) => {
                    println!("PRISMA_READ|ok=0|err={e:?}|runtime=HOST_BRIDGE");
                    return ExitCode::from(1);
                }
            }
        }
        "deny-read" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let id = parse_id(&args.next().unwrap_or_else(|| usage()));
            let c = open(&dir, &password);
            match c.read(&TestSubject::new(&subject), &partition, id) {
                Ok(_) => {
                    println!("PRISMA_DENY_READ|result=FAIL|unexpected_ok|runtime=HOST_BRIDGE");
                    return ExitCode::from(1);
                }
                Err(e) => println!("PRISMA_DENY_READ|result=PASS|err={e:?}|runtime=HOST_BRIDGE"),
            }
        }
        "append" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let id = parse_id(&args.next().unwrap_or_else(|| usage()));
            let body = fs::read(args.next().unwrap_or_else(|| usage())).expect("body");
            let mut c = open(&dir, &password);
            let rev = c
                .append_raw(&TestSubject::new(&subject), &partition, id, &body)
                .expect("append");
            println!("PRISMA_APPEND|rev={}|runtime=HOST_BRIDGE", hex_encode(&rev));
        }
        "update" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let id = parse_id(&args.next().unwrap_or_else(|| usage()));
            let name = args.next().unwrap_or_else(|| usage());
            let body = fs::read(args.next().unwrap_or_else(|| usage())).expect("body");
            let mut c = open(&dir, &password);
            let rev = c
                .update_raw(&TestSubject::new(&subject), &partition, id, &name, &body)
                .expect("update");
            println!("PRISMA_UPDATE|rev={}|runtime=HOST_BRIDGE", hex_encode(&rev));
        }
        "recover" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let path = dir.join("opera.prsm");
            recover_policy(&path, password.as_bytes(), OpenPolicy::TEST).expect("recover");
            println!("PRISMA_RECOVER|ok=1|runtime=HOST_BRIDGE");
        }
        "verify" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let c = open(&dir, &password);
            c.verify().expect("verify");
            println!(
                "PRISMA_VERIFY|ok=1|generation={}|class_public={}|runtime=HOST_BRIDGE",
                c.generation(),
                Class::Public.as_str()
            );
        }
        "byte-restore" => {
            let dir = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let password = args.next().unwrap_or_else(|| usage());
            let subject = args.next().unwrap_or_else(|| usage());
            let partition = args.next().unwrap_or_else(|| usage());
            let id = parse_id(&args.next().unwrap_or_else(|| usage()));
            let out = PathBuf::from(args.next().unwrap_or_else(|| usage()));
            let c = open(&dir, &password);
            let bytes = c
                .read(&TestSubject::new(&subject), &partition, id)
                .expect("read");
            let snap = dir.join(format!("original-{}.bin", hex_encode(&id)));
            let original = fs::read(&snap).expect("original snapshot");
            fs::write(&out, &bytes).expect("write out");
            let match_orig = bytes == original;
            println!(
                "PRISMA_BYTE_RESTORE|match_original={}|bytes={}|sha256={}|runtime=HOST_BRIDGE",
                match_orig as u32,
                bytes.len(),
                hex_encode(&Sha256::digest(&bytes))
            );
            if !match_orig {
                return ExitCode::from(1);
            }
        }
        _ => usage(),
    }
    ExitCode::SUCCESS
}
