//! AURUM IV UNIFICATIO 0.7.0 — Unified Portable Rust Business & Cryptography Core.

pub mod crypto;
pub mod engine;
pub mod ffi;
pub mod parity;

#[cfg(test)]
mod tests {
    use crate::engine::{AurumEngine, ONE_YEAR_SECONDS};
    use crate::ffi::{
        aurum_core_version, aurum_engine_close, aurum_engine_invoke_json, aurum_engine_open,
        aurum_string_free,
    };
    use base64::engine::general_purpose::STANDARD as B64;
    use base64::Engine;
    use serde_json::{json, Value};
    use std::ffi::{CStr, CString};
    use std::fs;
    use std::path::PathBuf;

    fn temp_state(tag: &str) -> PathBuf {
        let mut p = std::env::temp_dir();
        let rnd = crate::crypto::hex_lower(&crate::crypto::random_bytes::<6>().unwrap());
        p.push(format!("aurum-unificatio-{tag}-{rnd}.vault"));
        p
    }

    #[test]
    fn test_dual_engine_vodozemac_olm_e2ee_and_persistence() {
        let path_a = temp_state("alice");
        let path_b = temp_state("bob");

        let mut alice = AurumEngine::open(&path_a, "pass-alice-strong", "Alice", "MacBook").unwrap();
        let mut bob = AurumEngine::open(&path_b, "pass-bob-strong", "Bob", "iPhone").unwrap();

        let bundle_a = alice.public_bundle();
        let bundle_b = bob.public_bundle();

        // Alice binds to Bob using Bob's published Olm One-Time Key
        let bind_a = alice
            .bind_unique(
                bundle_b["v_id"].as_str().unwrap(),
                "Bob",
                bundle_b["ed25519_b64"].as_str().unwrap(),
                bundle_b["curve25519_b64"].as_str().unwrap(),
                bundle_b["one_time_key"]["curve25519_b64"].as_str(),
                None,
            )
            .unwrap();
        let domain_id = bind_a["domain_id"].as_str().unwrap().to_string();

        // Bob binds to Alice on the exact same AURUM DOMAIN
        let bind_b = bob
            .bind_unique(
                bundle_a["v_id"].as_str().unwrap(),
                "Alice",
                bundle_a["ed25519_b64"].as_str().unwrap(),
                bundle_a["curve25519_b64"].as_str().unwrap(),
                None,
                Some(&domain_id),
            )
            .unwrap();

        assert_eq!(bind_a["safety_number"], bind_b["safety_number"]);

        // Second binding MUST be refused (strict 1:1 invariant)
        assert!(alice
            .bind_unique("vid:aurum:mallory", "Mallory", bundle_b["ed25519_b64"].as_str().unwrap(), bundle_b["curve25519_b64"].as_str().unwrap(), None, None)
            .is_err());

        // Real vodozemac 0.12 Olm PreKey encryption -> Bob inbound decryption
        let env1 = alice.seal_olm_envelope("chat", "Hello Bob over real Rust vodozemac 0.12 Olm!").unwrap();
        assert_eq!(env1["olm_msg_type"], 0);
        let opened1 = bob.open_olm_envelope(&env1).unwrap();
        assert_eq!(opened1["body"], "Hello Bob over real Rust vodozemac 0.12 Olm!");

        // Bob replies back over the established Double Ratchet
        let env2 = bob.seal_olm_envelope("letter", "V-Mail Private Title\n\nStrictly isolated private letter body.").unwrap();
        let opened2 = alice.open_olm_envelope(&env2).unwrap();
        assert_eq!(opened2["kind"], "letter");

        // Anti-downgrade enforcement: aurum-iv/1 rejected
        let mut forged = env1.clone();
        forged["protocol"] = json!("aurum-iv/1");
        assert!(bob.open_olm_envelope(&forged).is_err());

        // Encrypted attachment roundtrip + SHA-256 tamper detection
        let att = alice.encrypt_attachment(&B64.encode(b"original-photo-bytes")).unwrap();
        let dec = bob
            .decrypt_attachment(
                att["cipher_b64"].as_str().unwrap(),
                att["file_key_b64"].as_str().unwrap(),
                att["sha256"].as_str().unwrap(),
            )
            .unwrap();
        assert_eq!(B64.decode(dec["data_b64"].as_str().unwrap()).unwrap(), b"original-photo-bytes");

        // Memory + 1-year LIBER MEMORIAE gate
        alice.invoke("memory.publish", &json!({"title": "Day 1", "body": "Text-first native memory"})).unwrap();
        let book_locked = alice.book_unlock_status(None);
        assert_eq!(book_locked["unlocked"], false);
        assert_eq!(book_locked["personal_export_allowed"], true);
        let bound_at = alice.snapshot()["binding"]["bound_at"].as_u64().unwrap();
        let book_unlocked = alice.book_unlock_status(Some(bound_at + ONE_YEAR_SECONDS + 1));
        assert_eq!(book_unlocked["unlocked"], true);

        // Cold reopen encrypted vault file -> wrong passphrase fails, right passphrase restores everything
        drop(alice);
        assert!(AurumEngine::open(&path_a, "wrong-pass", "Alice", "MacBook").is_err());
        let alice_reopened = AurumEngine::open(&path_a, "pass-alice-strong", "Alice", "MacBook").unwrap();
        let snap = alice_reopened.snapshot();
        assert_eq!(snap["binding"]["domain_id"], domain_id);
        assert_eq!(snap["messages"].as_array().unwrap().len(), 1);
        assert_eq!(snap["letters"].as_array().unwrap().len(), 1);
        assert_eq!(snap["memories"].as_array().unwrap().len(), 1);

        let _ = fs::remove_file(path_a);
        let _ = fs::remove_file(path_b);
    }

    #[test]
    fn test_c_abi_ffi_roundtrip_and_cleanup() {
        let p = temp_state("ffi");
        unsafe {
            let ver_ptr = aurum_core_version();
            let ver = CStr::from_ptr(ver_ptr).to_str().unwrap().to_string();
            aurum_string_free(ver_ptr);
            assert_eq!(ver, "0.7.0-unificatio");

            let c_path = CString::new(p.to_str().unwrap()).unwrap();
            let c_pw = CString::new("ffi-passphrase").unwrap();
            let c_name = CString::new("SwiftCaller").unwrap();
            let c_dev = CString::new("iPhone Simulator").unwrap();
            let mut err_ptr: *mut std::os::raw::c_char = std::ptr::null_mut();

            let h = aurum_engine_open(c_path.as_ptr(), c_pw.as_ptr(), c_name.as_ptr(), c_dev.as_ptr(), &mut err_ptr);
            assert!(!h.is_null());

            let req = CString::new(r#"{"op":"memory.publish","args":{"title":"FFI","body":"Real Rust FFI"}}"#).unwrap();
            let resp_ptr = aurum_engine_invoke_json(h, req.as_ptr());
            let resp: Value = serde_json::from_str(CStr::from_ptr(resp_ptr).to_str().unwrap()).unwrap();
            aurum_string_free(resp_ptr);
            assert_eq!(resp["ok"], true);
            assert_eq!(resp["data"]["title"], "FFI");

            aurum_engine_close(h);
        }
        let _ = fs::remove_file(p);
    }

    #[test]
    fn test_zero_python_rust_parity_full_suite() {
        let p = temp_state("parity");
        let mut eng = AurumEngine::open(&p, "parity-pass-strong", "Claire", "MacBook Pro").unwrap();

        // 1. Real JPEG with synthetic APP1(EXIF) + COM segments -> pure-Rust stripper removes both
        let mut fake_jpeg = vec![0xFF, 0xD8]; // SOI
        fake_jpeg.extend_from_slice(&[0xFF, 0xE1, 0x00, 0x0C]); // APP1 len=12
        fake_jpeg.extend_from_slice(b"Exif\0\0GPS!");
        fake_jpeg.extend_from_slice(&[0xFF, 0xFE, 0x00, 0x08]); // COM len=8
        fake_jpeg.extend_from_slice(b"SECRET");
        fake_jpeg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0xAA, 0xBB, 0xFF, 0xD9]);
        let stripped = eng
            .invoke("media.strip_exif", &json!({ "data_b64": B64.encode(&fake_jpeg) }))
            .unwrap();
        assert_eq!(stripped["format"], "jpeg");
        assert_eq!(stripped["removed_segments"].as_array().unwrap().len(), 2);
        let cleaned = B64.decode(stripped["cleaned_b64"].as_str().unwrap()).unwrap();
        assert!(!cleaned.windows(4).any(|w| w == b"Exif"));
        assert!(!cleaned.windows(6).any(|w| w == b"SECRET"));
        assert_eq!(&cleaned[..2], &[0xFF, 0xD8]);
        assert_eq!(&cleaned[cleaned.len() - 2..], &[0xFF, 0xD9]);

        // 2. Shared Collab (Notes, Calendar Events, Todos)
        eng.invoke("collab.note_upsert", &json!({"title":"Trip Plan","content":"Kyoto Autumn"})).unwrap();
        eng.invoke("collab.event_upsert", &json!({"title":"Anniversary","date_iso":"2027-05-20","notes":"Dinner"})).unwrap();
        let td = eng.invoke("collab.todo_upsert", &json!({"title":"Print LIBER MEMORIAE"})).unwrap();
        let td_toggled = eng.invoke("collab.todo_toggle", &json!({"todo_id": td["todo_id"]})).unwrap();
        assert_eq!(td_toggled["done"], true);

        // 3. Memories & LIBER MEMORIAE PDF 1.4 + EPUB 3.0
        eng.invoke("memory.publish", &json!({"title":"First Snow","body":"Walking together under warm gold streetlights."})).unwrap();
        // Locked print PDF rejected without personal_preview when unbound
        assert!(eng.invoke("book.export_pdf", &json!({"title":"LIBER MEMORIAE"})).is_err());
        let pdf_res = eng
            .invoke("book.export_pdf", &json!({"title":"LIBER MEMORIAE", "personal_preview": true}))
            .unwrap();
        let pdf_bytes = B64.decode(pdf_res["pdf_b64"].as_str().unwrap()).unwrap();
        assert!(pdf_bytes.starts_with(b"%PDF-1.4\n"));
        assert!(String::from_utf8_lossy(&pdf_bytes).contains("%%EOF"));
        assert_eq!(pdf_res["preflight"]["preflight_passed"], true);

        let epub_res = eng.invoke("book.export_epub", &json!({"title":"LIBER MEMORIAE"})).unwrap();
        let epub_bytes = B64.decode(epub_res["epub_b64"].as_str().unwrap()).unwrap();
        assert_eq!(&epub_bytes[0..4], b"PK\x03\x04");
        assert!(epub_bytes.windows(20).any(|w| w == b"application/epub+zip"));

        // 4. Encrypted Backup & Restore + wrong passphrase hard rejection
        let bk = eng.invoke("backup.export", &json!({"backup_passphrase":"backup-secret-2026"})).unwrap();
        let bk_b64 = bk["backup_b64"].as_str().unwrap();
        assert!(eng.invoke("backup.restore", &json!({"backup_b64": bk_b64, "backup_passphrase":"wrong-pass"})).is_err());
        let rest = eng.invoke("backup.restore", &json!({"backup_b64": bk_b64, "backup_passphrase":"backup-secret-2026"})).unwrap();
        assert_eq!(rest["restored"], true);
        assert_eq!(rest["memories"], 1);

        // 5. Legacy JSON migration
        let mig = eng
            .invoke("storage.import_legacy_json", &json!({"memories":[{"title":"Old Note","body":"Migrated from Python SQLite"}]}))
            .unwrap();
        assert_eq!(mig["imported_records"], 1);

        let _ = fs::remove_file(p);
    }
}
