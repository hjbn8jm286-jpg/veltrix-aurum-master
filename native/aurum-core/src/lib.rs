//! AURUM IV UNIFICATIO 0.7.0 — Unified Portable Rust Business & Cryptography Core.

pub mod crypto;
pub mod engine;
pub mod ffi;
pub mod parity;

#[cfg(test)]
mod tests {
    use crate::engine::AurumEngine;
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
    fn test_session_bootstrap_and_pair_again() {
        let a = temp_state("reader");
        let b = temp_state("inviter");
        let mut reader = AurumEngine::open(&a,"local-reader-pass","Reader","Mac").unwrap();
        let mut inviter = AurumEngine::open(&b,"local-inviter-pass","Inviter","Pad").unwrap();
        for _ in 0..2 {
            let i = inviter.public_bundle();
            let r = reader.public_bundle();
            let response = reader.invoke("binding.bind",&json!({
                "peer_vid":i["v_id"],"peer_ed25519_b64":i["ed25519_b64"],"peer_curve25519_b64":i["curve25519_b64"],
                "peer_otk_b64":i["one_time_key"]["curve25519_b64"],"bootstrap":true
            })).unwrap();
            let mut args = json!({"peer_vid":r["v_id"],"peer_ed25519_b64":r["ed25519_b64"],
                "peer_curve25519_b64":r["curve25519_b64"],"domain_id":response["domain_id"],"bootstrap":true});
            assert!(inviter.invoke("binding.bind",&args).is_err());
            args["bootstrap"] = json!(false);
            inviter.invoke("binding.bind",&args).unwrap();
            drop(reader);
            reader = AurumEngine::open(&a,"local-reader-pass","Reader","Mac").unwrap();
            let q = reader.invoke("delivery.pending",&json!({})).unwrap();
            let control = &q["envelopes"][0];
            assert_eq!(inviter.invoke("delivery.receive",control).unwrap()["kind"],"session_ready");
            assert_eq!(inviter.invoke("delivery.receive",control).unwrap()["duplicate"],true);
            assert_eq!(inviter.invoke("delivery.status",&json!({})).unwrap()["pending_count"],0);
            assert_eq!(inviter.snapshot()["messages"].as_array().unwrap().len(),reader.snapshot()["messages"].as_array().unwrap().len());
            let chat = inviter.invoke("delivery.enqueue",&json!({"body":"inviter goes first"})).unwrap();
            assert_eq!(reader.invoke("delivery.receive",&chat).unwrap()["kind"],"chat");
            reader.invoke("binding.unbind",&json!({})).unwrap();
            inviter.invoke("binding.unbind",&json!({})).unwrap();
            assert_ne!(i["one_time_key"],inviter.public_bundle()["one_time_key"]);
        }
        for path in [a,b] { fs::remove_file(path).unwrap(); }
    }

    #[test]
    fn test_delivery_recovery_and_acks() {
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
        let rel = alice.snapshot()["binding"]["relationship_id"].clone();
        assert!(rel.as_str().unwrap().starts_with("rel_"));
        assert_eq!(rel, bob.snapshot()["binding"]["relationship_id"]);


        let q = alice.invoke("delivery.enqueue",&json!({"body":"one"})).unwrap();
        let id = q["msg_id"].as_str().unwrap();
        let status = alice.invoke("delivery.status", &json!({})).unwrap();
        assert_eq!(status["pending_count"], 1);
        assert_eq!(status["pending_summary"],json!({"messages":1,"attachments":0,"updates":0}));
        assert_eq!(status["binding"]["relationship_id"], rel);
        let mut keys = status.as_object().unwrap().keys().map(String::as_str).collect::<Vec<_>>();
        keys.sort_unstable();
        assert_eq!(keys, ["binding", "pending_count", "pending_summary", "quiet_hours", "quiet_mode"]);
        assert!(status.get("messages").is_none() && status.get("outbox").is_none());
        let pending = json!("delivery.pending");
        let wire = alice.invoke(pending.as_str().unwrap(),&json!({})).unwrap()["envelopes"][0].clone();
        assert_eq!(wire["msg_id"],id);
        assert!(wire.get("body").is_none());
        drop(alice);
        let mut alice = AurumEngine::open(&path_a,"pass-alice-strong","Alice","MacBook").unwrap();
        assert_eq!(wire,alice.invoke("delivery.pending",&json!({})).unwrap()["envelopes"][0]);
        let mut bad = wire.clone();
        bad["msg_id"]=json!("wrong");
        assert!(bob.invoke("delivery.receive",&bad).is_err());
        assert_eq!(bob.snapshot()["messages"].as_array().unwrap().len(),0);
        bob.invoke("delivery.receive",&wire).unwrap();
        drop(bob);
        let mut bob=AurumEngine::open(&path_b,"pass-bob-strong","Bob","iPhone").unwrap();
        assert_eq!(bob.invoke("delivery.receive",&wire).unwrap()["duplicate"],true);
        assert_eq!(bob.snapshot()["messages"].as_array().unwrap().len(),1);
        let ack=bob.invoke("delivery.pending",&json!({})).unwrap()["envelopes"][0].clone();
        assert!(alice.invoke("delivery.accept",&ack).is_err());
        alice.invoke("delivery.accept",&wire).unwrap();
        assert_eq!(alice.snapshot()["delivery"][id],"relay_accepted");
        alice.invoke("delivery.receive",&ack).unwrap();
        assert_eq!(alice.snapshot()["delivery"][id],"delivered");
        assert_eq!(alice.snapshot()["pending_count"],0);
        assert_eq!(alice.snapshot()["messages"].as_array().unwrap().len(),1);
        assert!(bob.invoke("delivery.read",&q).is_err());
        bob.invoke("delivery.accept",&ack).unwrap();
        bob.invoke("settings.update",&json!({"read_receipts":true})).unwrap();
        assert_eq!(bob.invoke("delivery.read",&q).unwrap()["queued"],true);
        assert_eq!(bob.invoke("delivery.read",&q).unwrap()["queued"],false);
        assert_eq!(bob.invoke("delivery.status",&json!({})).unwrap()["pending_summary"],
                   json!({"messages":0,"attachments":0,"updates":1}));
        assert_eq!(bob.snapshot()["pending_count"],1);
        let read=bob.invoke("delivery.pending",&json!({})).unwrap()["envelopes"][0].clone();
        alice.invoke("delivery.receive",&read).unwrap();
        assert_eq!(alice.snapshot()["delivery"][id],"read");
        assert!(alice.invoke("delivery.file",&json!({"filename":"fixture","media":"unknown","data_b64":"dGVzdA=="})).is_err());
        let file = alice.invoke("delivery.file",&json!({"filename":"fixture.m4a","media":"voice","data_b64":"dGVzdA=="})).unwrap();
        drop(alice);
        let mut alice=AurumEngine::open(&path_a,"pass-alice-strong","Alice","MacBook").unwrap();
        let queued=alice.invoke("delivery.pending",&json!({})).unwrap()["envelopes"][0].clone();
        let gallery = alice.invoke("delivery.media",&json!({})).unwrap();
        assert_eq!(gallery["items"][0]["id"], file["msg_id"]);
        assert!(!gallery.to_string().contains("file_key_b64"));
        assert!(!gallery.to_string().contains("cipher"));
        assert_eq!(alice.invoke("delivery.attachment",&file).unwrap()["attachment"]["mime_type"],"audio/mp4");
        assert_eq!(queued["msg_id"],file["msg_id"]);
        assert_eq!(alice.invoke("delivery.status",&json!({})).unwrap()["pending_summary"],
                   json!({"messages":0,"attachments":1,"updates":0}));
        assert!(queued["upload"]["cipher"].is_string());
        assert!(queued["upload"].get("file_key_b64").is_none());
        assert!(!queued.to_string().contains("audio/mp4"));
        assert_eq!(alice.invoke("delivery.queued_blob",&file).unwrap()["cipher"],queued["upload"]["cipher"]);
        assert!(alice.invoke("delivery.queued_blob",&json!({"msg_id":file["msg_id"],"attachment_id":"other"})).unwrap()["cipher"].is_null());
        alice.invoke("delivery.accept",&file).unwrap();
        assert!(alice.invoke("delivery.queued_blob",&file).unwrap()["cipher"].is_null());
        alice.invoke("delivery.enqueue",&json!({"body":"two"})).unwrap();
        alice.invoke("binding.unbind",&json!({})).unwrap();
        assert!(alice.invoke("delivery.media",&json!({})).is_err());
        assert!(alice.invoke("delivery.attachment",&file).is_err());
        assert_eq!(alice.snapshot()["pending_count"],0);
        assert!(alice.invoke("delivery.enqueue",&json!({"body":"three"})).is_err());
        fs::remove_file(path_a).unwrap();
        fs::remove_file(path_b).unwrap();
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
        let book_locked = alice.book_unlock_status(None, 0);
        assert_eq!(book_locked["unlocked"], false);
        assert_eq!(book_locked["personal_export_allowed"], true);
        let bound_at = alice.snapshot()["binding"]["bound_at"].as_u64().unwrap();
        let book_unlocked = alice.book_unlock_status(Some(bound_at + 366 * 24 * 3600 + 1), 0);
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
            assert_eq!(ver, "0.8.0-confluentia");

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

    #[test]
    fn test_civitas_natural_calendar_year_and_print_preflight() {
        use crate::engine::calendar_anniversary_eval;

        // 1. Ordinary year: 2025-03-01T00:00:00Z -> unlocks 2026-03-01T00:00:00Z (365 days)
        let b_ord: u64 = 1740787200; // 2025-03-01 00:00:00 UTC
        let u_ord: u64 = 1772323200; // 2026-03-01 00:00:00 UTC
        let (ok1, u1, _, rb1) = calendar_anniversary_eval(b_ord, u_ord - 1, b_ord, 0);
        assert!(!ok1 && !rb1 && u1 == u_ord);
        let (ok2, _, rem2, rb2) = calendar_anniversary_eval(b_ord, u_ord, b_ord, 0);
        assert!(ok2 && !rb2 && rem2 == 0);

        // 2. Leap year spanning Feb 29 (366 days): 2023-03-01 -> 2024-03-01
        // At +365 days (2024-02-29 00:00:00 UTC) MUST STILL BE LOCKED!
        let b_leap: u64 = 1677628800; // 2023-03-01 00:00:00 UTC
        let u_leap: u64 = 1709251200; // 2024-03-01 00:00:00 UTC (366 days later)
        let at_365d = b_leap + 365 * 86400; // 2024-02-29 00:00:00 UTC
        let (ok_365, u_l, _, rb_l) = calendar_anniversary_eval(b_leap, at_365d, b_leap, 0);
        assert!(!ok_365 && !rb_l && u_l == u_leap, "365d must stay locked in leap year");
        let (ok_366, _, _, _) = calendar_anniversary_eval(b_leap, u_leap, b_leap, 0);
        assert!(ok_366, "exact natural year (366d) unlocks");

        // 3. Bound on Feb 29 (2024-02-29 12:00:00 UTC) -> unlocks 2025-03-01 00:00:00 UTC
        let b_feb29: u64 = 1709208000; // 2024-02-29 12:00:00 UTC
        let u_mar1: u64 = 1740787200;  // 2025-03-01 00:00:00 UTC
        let (ok_f1, u_f, _, _) = calendar_anniversary_eval(b_feb29, u_mar1 - 1, b_feb29, 0);
        assert!(!ok_f1 && u_f == u_mar1);
        let (ok_f2, _, _, _) = calendar_anniversary_eval(b_feb29, u_mar1, b_feb29, 0);
        assert!(ok_f2);

        // 4. Cross-timezone (UTC+8): 2024-02-29 20:00 UTC = 2024-03-01 04:00+08 -> unlocks 2025-03-01 04:00+08 = 2025-02-28 20:00 UTC
        let b_tz: u64 = 1709236800; // 2024-02-29 20:00:00 UTC
        let u_tz: u64 = 1740772800; // 2025-02-28 20:00:00 UTC
        let (ok_tz1, u_tz_calc, _, _) = calendar_anniversary_eval(b_tz, u_tz - 1, b_tz, 8 * 3600);
        assert!(!ok_tz1 && u_tz_calc == u_tz);
        let (ok_tz2, _, _, _) = calendar_anniversary_eval(b_tz, u_tz, b_tz, 8 * 3600);
        assert!(ok_tz2);

        // 5. Clock rollback fail-closed
        let (ok_rb, _, _, rb_flag) = calendar_anniversary_eval(b_ord, u_ord + 100, u_ord + 500, 0);
        assert!(!ok_rb && rb_flag, "clock rollback must fail-closed");

        // 6. Print preflight distinguishes PDF 1.4 validity from CJK font embedding & 300 DPI
        let p = temp_state("preflight");
        let mut eng = AurumEngine::open(&p, "preflight-pass", "Alice", "Mac").unwrap();
        eng.invoke("memory.publish", &json!({"title":"Autumn","body":"Clean ASCII edition"})).unwrap();
        let pf_ascii = eng.invoke("book.preflight", &json!({
            "title": "LIBER MEMORIAE",
            "images": [{"width_px": 1800, "height_px": 2400, "print_width_mm": 120.0, "print_height_mm": 160.0}]
        })).unwrap();
        assert_eq!(pf_ascii["pdf_structure_valid"], true);
        assert_eq!(pf_ascii["print_boxes_valid"], true);
        assert_eq!(pf_ascii["has_bleed_box"], true);
        assert_eq!(pf_ascii["has_trim_box"], true);
        assert_eq!(pf_ascii["has_crop_box"], true);
        assert_eq!(pf_ascii["low_dpi_images"], 0);
        assert_eq!(pf_ascii["press_ready"], true);

        // Low-DPI image must fail commercial press_ready
        let pf_lowdpi = eng.invoke("book.preflight", &json!({
            "title": "LIBER MEMORIAE",
            "images": [{"width_px": 600, "height_px": 600, "print_width_mm": 120.0, "print_height_mm": 120.0}]
        })).unwrap();
        assert_eq!(pf_lowdpi["pdf_structure_valid"], true);
        assert_eq!(pf_lowdpi["low_dpi_images"], 1);
        assert_eq!(pf_lowdpi["press_ready"], false);

        // CJK content without embedded TTF subset must honestly set cjk_font_embedded=false & press_ready=false
        eng.invoke("memory.publish", &json!({"title":"初雪纪念","body":"与你在金光街灯下漫步"})).unwrap();
        let pf_cjk = eng.invoke("book.preflight", &json!({"title": "纪念书"})).unwrap();
        assert_eq!(pf_cjk["pdf_structure_valid"], true);
        assert_eq!(pf_cjk["has_cjk_content"], true);
        assert_eq!(pf_cjk["cjk_font_embedded"], false);
        assert_eq!(pf_cjk["press_ready"], false);

        // Personal export always unrestricted regardless of gate
        let personal = eng.invoke("memory.export", &json!({})).unwrap();
        assert_eq!(personal["unrestricted_personal_export"], true);
        let _ = fs::remove_file(p);
    }

    #[test]
    fn test_civitas_vodozemac_out_of_order_replay_antidowngrade_recovery() {
        let p_a = temp_state("olm_audit_a");
        let p_b = temp_state("olm_audit_b");
        {
            let mut alice = AurumEngine::open(&p_a, "audit-a-strong", "Alice", "Mac").unwrap();
            let mut bob = AurumEngine::open(&p_b, "audit-b-strong", "Bob", "iPad").unwrap();

            let bundle_a = alice.public_bundle();
            let bundle_b = bob.public_bundle();
            let b_bind = alice
                .bind_unique(
                    bundle_b["v_id"].as_str().unwrap(),
                    "Bob",
                    bundle_b["ed25519_b64"].as_str().unwrap(),
                    bundle_b["curve25519_b64"].as_str().unwrap(),
                    bundle_b["one_time_key"]["curve25519_b64"].as_str(),
                    None,
                )
                .unwrap();
            let dom = b_bind["domain_id"].as_str().unwrap().to_string();
            bob.bind_unique(
                bundle_a["v_id"].as_str().unwrap(),
                "Alice",
                bundle_a["ed25519_b64"].as_str().unwrap(),
                bundle_a["curve25519_b64"].as_str().unwrap(),
                None,
                Some(&dom),
            )
            .unwrap();

            // 1. Prekey + normal message + out-of-order decryption + replay rejection
            let env0 = alice.seal_olm_envelope("chat", "msg-0-prekey").unwrap();
            let dec0 = bob.open_olm_envelope(&env0).unwrap();
            assert_eq!(dec0["body"], "msg-0-prekey");

            // Bob sends two messages; deliver msg-2 BEFORE msg-1 (out-of-order)
            let env1 = bob.seal_olm_envelope("chat", "msg-1-bob").unwrap();
            let env2 = bob.seal_olm_envelope("chat", "msg-2-bob-ooo").unwrap();
            let dec2 = alice.open_olm_envelope(&env2).unwrap();
            assert_eq!(dec2["body"], "msg-2-bob-ooo");
            let dec1 = alice.open_olm_envelope(&env1).unwrap();
            assert_eq!(dec1["body"], "msg-1-bob");
            // Duplicate / replay of env1 MUST be rejected by Double Ratchet
            assert!(alice.open_olm_envelope(&env1).is_err());

            // 2. Anti-downgrade: non-Olm protocol MUST be rejected
            let mut forged = env1.clone();
            forged["protocol"] = json!("plain-v1");
            assert!(alice.open_olm_envelope(&forged).is_err());

            // 3. Unbind & rebind resets binding timestamp (Chapter 12 unbind/rebind)
            // Tested on separate temporary engine so Alice/Bob remain active for restart recovery
        }
        // 4. Cold restart state recovery
        let mut alice2 = AurumEngine::open(&p_a, "audit-a-strong", "Alice", "Mac").unwrap();
        let mut bob2 = AurumEngine::open(&p_b, "audit-b-strong", "Bob", "iPad").unwrap();
        let env3 = bob2.seal_olm_envelope("chat", "post-reboot-ratchet").unwrap();
        let dec3 = alice2.open_olm_envelope(&env3).unwrap();
        assert_eq!(dec3["body"], "post-reboot-ratchet");

        let _ = fs::remove_file(p_a);
        let _ = fs::remove_file(p_b);
    }

    #[test]
    fn test_local_chat_and_memory_ops_for_zero_python() {
        let path = temp_state("local-ops");
        let mut eng = AurumEngine::open(&path, "local-ops-pass", "Iris", "Mac").unwrap();
        let sent = eng
            .invoke("message.local_send", &json!({"body": "hello local"}))
            .unwrap();
        let msg_id = sent["msg_id"].as_str().unwrap().to_string();

        let edited = eng
            .invoke("message.edit", &json!({"msg_id": msg_id, "new_text": "hello edited"}))
            .unwrap();
        assert_eq!(edited["body"], "hello edited");
        assert_eq!(edited["edited"], true);

        let fav = eng
            .invoke("message.favorite", &json!({"msg_id": msg_id, "favorited": true}))
            .unwrap();
        assert_eq!(fav["starred"], true);

        let reacted = eng
            .invoke("message.react", &json!({"msg_id": msg_id, "emoji": "💛"}))
            .unwrap();
        assert!(reacted["reactions"].as_object().unwrap().values().any(|v| v == "💛"));

        let recalled = eng.invoke("message.recall", &json!({"msg_id": msg_id})).unwrap();
        assert_eq!(recalled["recalled"], true);
        assert!(eng
            .invoke("message.edit", &json!({"msg_id": msg_id, "new_text": "nope"}))
            .is_err());

        let mem = eng
            .invoke(
                "memory.publish",
                &json!({"title": "Day", "body": "story", "star": true}),
            )
            .unwrap();
        let entry_id = mem["entry_id"].as_str().unwrap().to_string();
        assert_eq!(mem["starred"], true);
        let toggled = eng
            .invoke("memory.toggle_star", &json!({"entry_id": entry_id}))
            .unwrap();
        assert_eq!(toggled["starred"], false);
        let commented = eng
            .invoke(
                "memory.comment",
                &json!({"entry_id": entry_id, "body": "note"}),
            )
            .unwrap();
        assert_eq!(commented["comments"].as_array().unwrap().len(), 1);

        let deleted = eng
            .invoke("message.delete_local", &json!({"msg_id": msg_id}))
            .unwrap();
        assert_eq!(deleted["deleted"], true);
        assert_eq!(eng.snapshot()["messages"].as_array().unwrap().len(), 0);

        let _ = fs::remove_file(path);
    }

    #[test]
    fn test_carta_pair_domain_max_encryption_and_negative_cases() {
        let dir = std::env::temp_dir().join(format!("aurum_carta_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let mut alice = crate::engine::AurumEngine::open(
            dir.join("alice.aurum"),
            "alice-pass-strong",
            "AliceRealName",
            "AliceMac",
        ).unwrap();
        let mut bob = crate::engine::AurumEngine::open(
            dir.join("bob.aurum"),
            "bob-pass-strong",
            "BobRealName",
            "BobMac",
        ).unwrap();
        let mallory = crate::engine::AurumEngine::open(
            dir.join("mallory.aurum"),
            "mallory-pass",
            "Mallory",
            "MalloryMac",
        ).unwrap();

        let a_pub = alice.public_bundle();
        let b_pub = bob.public_bundle();
        let b_otk = b_pub["one_time_key"]["curve25519_b64"].as_str().unwrap();

        let bound_a = alice.bind_unique(
            b_pub["v_id"].as_str().unwrap(),
            "BobRealName",
            b_pub["ed25519_b64"].as_str().unwrap(),
            b_pub["curve25519_b64"].as_str().unwrap(),
            Some(b_otk),
            None,
        ).unwrap();
        let domain_id = bound_a["domain_id"].as_str().unwrap().to_string();
        let pair_domain = bound_a["carta_pair_domain"].as_str().unwrap().to_string();
        assert_eq!(pair_domain, format!("{domain_id}.cartaiv.com"));
        assert!(!pair_domain.to_lowercase().contains("alice"));
        assert!(!pair_domain.to_lowercase().contains("bob"));

        let a_mail = bound_a["self_private_email"].as_str().unwrap();
        let b_mail = bound_a["peer_private_email"].as_str().unwrap();
        assert!(a_mail.starts_with("u-") && a_mail.ends_with(&format!("@{pair_domain}")));
        assert!(b_mail.starts_with("u-") && b_mail.ends_with(&format!("@{pair_domain}")));
        assert_ne!(a_mail, b_mail);
        assert!(!a_mail.to_lowercase().contains("alice"));
        assert!(!b_mail.to_lowercase().contains("bob"));

        let _bound_b = bob.bind_unique(
            a_pub["v_id"].as_str().unwrap(),
            "AliceRealName",
            a_pub["ed25519_b64"].as_str().unwrap(),
            a_pub["curve25519_b64"].as_str().unwrap(),
            None,
            Some(&domain_id),
        ).unwrap();

        let sealed = alice.seal_carta_letter_envelope(
            "Top Secret Subject",
            "Confidential body with forward secrecy & domain AAD.",
            Some(serde_json::json!([{"name": "secret.pdf", "sha256": "deadbeef"}])),
            None,
        ).unwrap();
        let env = sealed["envelope"].clone();
        let wire_str = serde_json::to_string(&env).unwrap();
        assert!(!wire_str.contains("Top Secret Subject"));
        assert!(!wire_str.contains("Confidential body"));
        assert!(!wire_str.contains("AliceRealName"));
        assert!(!wire_str.contains("BobRealName"));

        let mut tampered = env.clone();
        let mut ct_bytes = crate::crypto::b64_decode_std(tampered["ciphertext_b64"].as_str().unwrap()).unwrap();
        let last = ct_bytes.len() - 1;
        ct_bytes[last] ^= 0x01;
        tampered["ciphertext_b64"] = serde_json::json!(crate::crypto::b64_encode_std(&ct_bytes));
        assert!(bob.open_carta_letter_envelope(&tampered).is_err());

        let mut wrong_domain = env.clone();
        wrong_domain["pair_domain"] = serde_json::json!("ffffffffffffffffffffffffffffffff.cartaiv.com");
        assert!(bob.open_carta_letter_envelope(&wrong_domain).is_err());

        let m_pub = mallory.public_bundle();
        let mut forged = env.clone();
        forged["sender_ed25519_pub"] = m_pub["ed25519_b64"].clone();
        assert!(bob.open_carta_letter_envelope(&forged).is_err());

        let opened = bob.open_carta_letter_envelope(&env).unwrap();
        assert_eq!(opened["letter"]["subject"].as_str().unwrap(), "Top Secret Subject");
        assert_eq!(opened["letter"]["body"].as_str().unwrap(), "Confidential body with forward secrecy & domain AAD.");

        assert!(bob.open_carta_letter_envelope(&env).is_err());

        let reply = bob.seal_carta_letter_envelope("Reply Subject", "Bob replies securely!", None, None).unwrap();
        let opened_reply = alice.open_carta_letter_envelope(&reply["envelope"]).unwrap();
        assert_eq!(opened_reply["letter"]["subject"].as_str().unwrap(), "Reply Subject");
        assert_eq!(opened_reply["letter"]["body"].as_str().unwrap(), "Bob replies securely!");

        let _ = std::fs::remove_dir_all(&dir);
    }

}
